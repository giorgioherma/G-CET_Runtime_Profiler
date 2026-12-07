#define NOMINMAX
#include "CETDispatchIdentity.hpp"
#include <windows.h>
#include <bcrypt.h>
#include <array>
#include <cstring>
#include <cstddef>
#include <fstream>
#include <vector>
#include <stdexcept>
#include <iterator>
#include <span>

namespace gcet::cet_dispatch {
namespace {
// Verified image identities and attachment coordinates are defined together.
struct Range { uint32_t begin, end; bool executable=true; };
constexpr Range kOfficialRanges[] = {
    {0x1080b0, 0x108882}, // complete pure-script dispatch body
    {0x108890, 0x1092c8}, // complete native-stack dispatch body
    {0x1092d0, 0x109fab}, // complete ExecuteChain, including individual Before edge
    {0x10adf0, 0x10ae00}, // Override entry
    {0x107ee0, 0x107f11}, // Clear prologue, acquisition and locked invalidation site
    {0x564a28, 0x564a8c}, // original GS/FH4 personality
    {0x6751c4, 0x6751e0, false}, // Clear unwind header/slots
    {0x675204, 0x675234, false}, // pure dispatch unwind/handler data
    {0x6752c4, 0x6752f0, false}, // native dispatch unwind/handler data
    {0x675380, 0x6753a0, false}, // ExecuteChain completed frame and FH4 data
    {0x15f590, 0x15f5a0}  // ToLua entry
};
constexpr Range kProfilerRanges[] = {
    {0x113380,0x113c52},{0x113c60,0x1147d1},
    {0x1147e0,0x11545a},{0xa36f0,0xa3762},{0x116480,0x116490},
    {0x113160,0x1131a7},{0x5b51d0,0x5b5234},{0x5b5736,0x5b573c},
    {0x6ce230,0x6ce258,false},{0x6ce270,0x6ce2a0,false},
    {0x6ce340,0x6ce370,false},{0x6ce410,0x6ce434,false},{0x186b50,0x186b60}
};
constexpr Range kCorrectedProfilerRanges[] = {
    {0x113470,0x113d42},{0x113d50,0x1148c1},
    {0x1148d0,0x115898},{0xa37a0,0xa3812},{0x1169c0,0x1169d0},
    {0x113250,0x113297},{0x5b58d0,0x5b594f},{0x5b5e36,0x5b5e3c},
    {0x6ce1e8,0x6ce214,false},{0x6ce228,0x6ce250,false},
    {0x6ce2f8,0x6ce320,false},{0x6ce3c8,0x6ce3f0,false},{0x187430,0x187440}
};
struct ModuleRef {
    HMODULE value = nullptr;
    ~ModuleRef(){ if(value) FreeLibrary(value); }
};
struct Algorithm {
    BCRYPT_ALG_HANDLE value = nullptr;
    ~Algorithm(){ if(value) BCryptCloseAlgorithmProvider(value,0); }
};
const DispatchImageLayout* IdentifyFile(std::vector<unsigned char>& bytes) {
    Algorithm alg;
    if(BCryptOpenAlgorithmProvider(&alg.value,BCRYPT_SHA256_ALGORITHM,nullptr,0)!=0)
        throw std::runtime_error("SHA256 provider unavailable");
    std::array<unsigned char,32> digest{};
    if(BCryptHash(alg.value,nullptr,0,bytes.data(),
        static_cast<ULONG>(bytes.size()),digest.data(),static_cast<ULONG>(digest.size()))!=0)
        throw std::runtime_error("SHA256 failed");
    constexpr char digits[]="0123456789abcdef";
    for(auto* layout:{&OfficialImage,&PinnedProfilerImage,&CorrectedProfilerImage}){
        bool same=true;
        for(size_t i=0;i<digest.size();++i)
            if(layout->sha256[i*2]!=digits[digest[i]>>4]||layout->sha256[i*2+1]!=digits[digest[i]&15]){
                same=false;break;
            }
        if(same)return layout;
    }
    return nullptr;
}
template<class T> bool ReadAt(const std::vector<unsigned char>& bytes,size_t offset,T& value) {
    if(offset>bytes.size()||sizeof(T)>bytes.size()-offset)return false;
    std::memcpy(&value,bytes.data()+offset,sizeof(T));return true;
}
bool EqualMapped(const void* mapped,uint32_t imageSize,uint32_t rva,const unsigned char* expected,size_t count,
                 ProbeDetail* detail) {
    if(detail)detail->rva=rva;
    auto address=reinterpret_cast<uintptr_t>(mapped);
    if(!address||rva>imageSize||count>imageSize-rva||address>UINTPTR_MAX-rva)return false;
    std::vector<unsigned char> live(count);
    SIZE_T read=0;
    if(!ReadProcessMemory(GetCurrentProcess(),reinterpret_cast<const void*>(address+rva),
        live.data(),count,&read)||read!=count){
        if(detail)detail->error=GetLastError();
        return false;
    }
    for(size_t i=0;i<count;++i){
        if(live[i]==expected[i])continue;
        if(detail){detail->offset=static_cast<uint32_t>(i);detail->expected=expected[i];detail->actual=live[i];}
        return false;
    }
    return true;
}
template<class T> bool ReadProcessValue(uintptr_t address,T& value) noexcept {
    if(!address||address>UINTPTR_MAX-sizeof(T))return false;
    SIZE_T read=0;
    return ReadProcessMemory(GetCurrentProcess(),reinterpret_cast<const void*>(address),
                             &value,sizeof(T),&read)!=FALSE&&read==sizeof(T);
}
bool WritableOwnerRange(uintptr_t address,size_t size) noexcept {
    if(!address||address>UINTPTR_MAX-size)return false;
    MEMORY_BASIC_INFORMATION mbi{};
    if(VirtualQuery(reinterpret_cast<const void*>(address),&mbi,sizeof(mbi))!=sizeof(mbi))return false;
    const auto start=reinterpret_cast<uintptr_t>(mbi.BaseAddress);
    return mbi.State==MEM_COMMIT&&mbi.Type==MEM_PRIVATE&&mbi.Protect==PAGE_READWRITE&&
           address>=start&&address-start<=mbi.RegionSize&&size<=mbi.RegionSize-(address-start);
}
}

OwnerStatus InspectOwnerSnapshot(const void* verifiedImage,ImageKind kind) noexcept {
    auto* layout=ImageLayout(kind);
    if(!layout)return OwnerStatus::UnsupportedImage;
    const auto base=reinterpret_cast<uintptr_t>(verifiedImage);
    if(!base||base>UINTPTR_MAX-layout->overrideSlot-sizeof(uintptr_t))return OwnerStatus::ReadFailure;
    uintptr_t root=0,overrideOwner=0;
    if(!ReadProcessValue(base+layout->rootSlot,root)||
       !ReadProcessValue(base+layout->overrideSlot,overrideOwner))return OwnerStatus::ReadFailure;
    if(!root||!overrideOwner)return OwnerStatus::NotInitialized;
    if((root&7)||root>UINTPTR_MAX-OwnerLayout::CETSize||
       overrideOwner!=root+OwnerLayout::OverrideOffset)return OwnerStatus::Inconsistent;
    if(!WritableOwnerRange(root,OwnerLayout::CETSize))return OwnerStatus::ReadFailure;
    uintptr_t scripting=0,rootAgain=0,overrideAgain=0;
    uint8_t initialized=0,initializedAgain=0;
    if(!ReadProcessValue(overrideOwner+OwnerLayout::ScriptingBackPointer,scripting)||
       !ReadProcessValue(root+OwnerLayout::StartupMarker,initialized)||
       !ReadProcessValue(base+layout->rootSlot,rootAgain)||
       !ReadProcessValue(base+layout->overrideSlot,overrideAgain)||
       !ReadProcessValue(root+OwnerLayout::StartupMarker,initializedAgain))return OwnerStatus::ReadFailure;
    if(root!=rootAgain||overrideOwner!=overrideAgain||initialized!=initializedAgain||
       scripting!=root+OwnerLayout::ScriptingOffset||initialized>1)return OwnerStatus::Inconsistent;
    return initialized==1?OwnerStatus::ReadySnapshot:OwnerStatus::NotInitialized;
}

Identity CheckImage(const std::filesystem::path& file,const void* mappedImage,ProbeDetail* detail) noexcept {
    if(detail)*detail={};
    auto stage=[detail](const char* name){if(detail)detail->stage=name;};
    try {
        stage("open");
        std::ifstream in(file,std::ios::binary|std::ios::ate);
        if(!in)return Identity::ReadFailure;
        stage("size");
        auto length=in.tellg();
        if(length<=0||length>32*1024*1024)return Identity::UnsupportedFile;
        std::vector<unsigned char> bytes(static_cast<size_t>(length));
        stage("read");
        in.seekg(0);
        if(!in.read(reinterpret_cast<char*>(bytes.data()),static_cast<std::streamsize>(bytes.size())))
            return Identity::ReadFailure;
        stage("sha256");
        const auto* layout=IdentifyFile(bytes);
        if(!layout)return Identity::UnsupportedFile;
        stage("PE header");
        IMAGE_DOS_HEADER dos{};
        IMAGE_NT_HEADERS64 nt{};
        if(!ReadAt(bytes,0,dos)||dos.e_magic!=IMAGE_DOS_SIGNATURE||dos.e_lfanew<0||
            !ReadAt(bytes,static_cast<size_t>(dos.e_lfanew),nt)||
            nt.Signature!=IMAGE_NT_SIGNATURE||nt.FileHeader.Machine!=IMAGE_FILE_MACHINE_AMD64||
            nt.OptionalHeader.Magic!=IMAGE_NT_OPTIONAL_HDR64_MAGIC||
            nt.OptionalHeader.SizeOfImage!=layout->imageSize)
            return Identity::UnsupportedFile;
        stage("mapped headers");
        auto headers=nt.OptionalHeader.SizeOfHeaders;
        if(!headers||headers>bytes.size()||!mappedImage)return Identity::LoadedCodeMismatch;
        // Windows' image-section mapper can rewrite the preferred ImageBase
        // for ASLR. It is an address, not image identity. Prove the precise
        // PE field and normalize ONLY that aligned nonzero 64-bit address.
        // Every other header byte, exact on-disk SHA and code range stay strict.
        const size_t baseOffset=static_cast<size_t>(dos.e_lfanew)+
            offsetof(IMAGE_NT_HEADERS64,OptionalHeader)+offsetof(IMAGE_OPTIONAL_HEADER64,ImageBase);
        if(baseOffset>headers||sizeof(uint64_t)>headers-baseOffset)
            return Identity::UnsupportedFile;
        uint64_t liveBase=0;
        SIZE_T read=0;
        if(detail){
            detail->imageBaseOffset=static_cast<uint32_t>(baseOffset);
            detail->diskImageBase=nt.OptionalHeader.ImageBase;
        }
        auto address=reinterpret_cast<uintptr_t>(mappedImage);
        if(address>UINTPTR_MAX-baseOffset||
            !ReadProcessMemory(GetCurrentProcess(),reinterpret_cast<const void*>(address+baseOffset),
                               &liveBase,sizeof(liveBase),&read)||read!=sizeof(liveBase)){
            if(detail)detail->error=GetLastError();
            return Identity::LoadedCodeMismatch;
        }
        if(detail)detail->mappedImageBase=liveBase;
        if(!liveBase||(liveBase&0xffff)!=0)return Identity::LoadedCodeMismatch;
        std::vector<unsigned char> expectedHeader(bytes.begin(),bytes.begin()+headers);
        std::memcpy(expectedHeader.data()+baseOffset,&liveBase,sizeof(liveBase));
        if(!EqualMapped(mappedImage,layout->imageSize,0,expectedHeader.data(),headers,detail))
            return Identity::LoadedCodeMismatch;
        size_t sectionStart=static_cast<size_t>(dos.e_lfanew)+sizeof(DWORD)+
            sizeof(IMAGE_FILE_HEADER)+nt.FileHeader.SizeOfOptionalHeader;
        stage("mapped dispatch code");
        const std::span<const Range> ranges=layout->kind==ImageKind::Official?
            std::span<const Range>(kOfficialRanges):layout->kind==ImageKind::CorrectedProfiler?
            std::span<const Range>(kCorrectedProfilerRanges):std::span<const Range>(kProfilerRanges);
        for(auto range:ranges){
            bool found=false;
            for(uint16_t i=0;i<nt.FileHeader.NumberOfSections;++i){
                IMAGE_SECTION_HEADER section{};
                if(!ReadAt(bytes,sectionStart+i*sizeof(section),section))
                    return Identity::UnsupportedFile;
                if((range.executable&&!(section.Characteristics&IMAGE_SCN_MEM_EXECUTE))||range.begin<section.VirtualAddress)
                    continue;
                uint32_t offset=range.begin-section.VirtualAddress;
                size_t count=range.end-range.begin;
                if(offset>section.SizeOfRawData||count>section.SizeOfRawData-offset)continue;
                size_t raw=static_cast<size_t>(section.PointerToRawData)+offset;
                if(raw>bytes.size()||count>bytes.size()-raw)return Identity::UnsupportedFile;
                if(!EqualMapped(mappedImage,layout->imageSize,range.begin,bytes.data()+raw,count,detail))
                    return Identity::LoadedCodeMismatch;
                found=true;break;
            }
            if(!found)return Identity::UnsupportedFile;
        }
        if(detail)detail->kind=layout->kind;
        stage("verified");
        return Identity::ExactImage;
    }catch(...){return Identity::ReadFailure;}
}

OwnerStatus CheckLoadedOwner() noexcept {
    try {
        ModuleRef module;
        if(!GetModuleHandleExW(0,L"cyber_engine_tweaks.asi",&module.value))
            return OwnerStatus::AbsentModule;
        wchar_t path[32768];
        DWORD count=GetModuleFileNameW(module.value,path,static_cast<DWORD>(std::size(path)));
        if(!count||count>=std::size(path))return OwnerStatus::ReadFailure;
        ProbeDetail detail;
        const auto identity=CheckImage(std::filesystem::path(std::wstring(path,count)),module.value,&detail);
        if(identity!=Identity::ExactImage)
            return identity==Identity::ReadFailure?OwnerStatus::ReadFailure:OwnerStatus::UnsupportedImage;
        return InspectOwnerSnapshot(module.value,detail.kind);
    }catch(...){return OwnerStatus::ReadFailure;}
}

Identity CheckLoadedCET() noexcept {
    try {
        // Hold a reference only for the duration of the read. This never loads
        // an absent module or executes its initializer. No cached live pointer.
        ModuleRef module;
        if(!GetModuleHandleExW(0,L"cyber_engine_tweaks.asi",&module.value))
            return Identity::Unavailable;
        wchar_t path[32768];
        DWORD count=GetModuleFileNameW(module.value,path,static_cast<DWORD>(std::size(path)));
        if(!count||count>=std::size(path))return Identity::ReadFailure;
        return CheckImage(std::filesystem::path(std::wstring(path,count)),module.value);
    }catch(...){return Identity::ReadFailure;}
}
}
