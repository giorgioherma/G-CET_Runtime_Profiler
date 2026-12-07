#pragma once
// Read-only identity gate for official CET 1.37.1. Verified image/PDB in
// run 45589763013. A successful probe is NOT permission to install a hook.
#include <cstdint>
#include <array>
#include <filesystem>

namespace gcet::cet_dispatch {
enum class Identity : int32_t {
    Unavailable = 0,
    ExactImage = 1,
    UnsupportedFile = -1,
    LoadedCodeMismatch = -2,
    ReadFailure = -3
};

// Exact official CET 1.37.1 owner data, independently derived from the
// matched PDB. A coherent snapshot is NOT an owner-lifetime/attachment lease.
struct OwnerLayout {
    static constexpr uint32_t RootSlot = 0x6dd8f0;
    static constexpr uint32_t OverrideSlot = 0x6dd930;
    static constexpr uint32_t CETSize = 13272;
    static constexpr uint32_t ScriptingOffset = 11232;
    static constexpr uint32_t OverrideOffset = 11928;
    static constexpr uint32_t MutexOffset = 12184;
    static constexpr uint32_t ScriptingBackPointer = 248;
    static constexpr uint32_t StartupMarker = 12216;
};
// Two independently matched PE/PDB images, one external gate. Native
// image identity is separate from mod-source eligibility.
enum class ImageKind : uint8_t { Unknown, Official, PinnedProfiler104, CorrectedProfiler };
// Backport the CP2.5 descriptor-type proof using the exact CP2.31 SDK.
// CGlobalFunction::regIndex aliases CClassFunction::parent at 0xb0.
// CET's original non-native static descriptor cannot supply class ownership.
inline constexpr uint32_t TrampolineParentOffset(ImageKind kind) noexcept {
    switch(kind){
    case ImageKind::Official:case ImageKind::PinnedProfiler104:
    case ImageKind::CorrectedProfiler:return 0xb0;
    default:return 0;
    }
}
template<class Read>
bool ReadTrampolineTarget(ImageKind kind,uintptr_t trampoline,uintptr_t& parent,uint64_t& name,Read&& read) noexcept {
    parent=0;name=0;
    const auto offset=TrampolineParentOffset(kind);
    if(!offset||!trampoline||(trampoline&7)||trampoline>UINTPTR_MAX-offset-sizeof(uintptr_t))return false;
    uint32_t flags=0;
    if(!read(trampoline+0xa8,flags)||(flags&3u)==2u)return false;
    uint64_t actualName=0;uintptr_t actualParent=0;
    if(!read(trampoline+8,actualName)||!read(trampoline+offset,actualParent)||
       !actualName||!actualParent||(actualParent&7))return false;
    parent=actualParent;name=actualName;return true;
}
struct DispatchSite {
    uint32_t guard,active,empty,start,end,unwind;
    bool r15;
    std::array<uint8_t,11> bytes;
};
struct DispatchImageLayout {
    ImageKind kind;
    const char* sha256;
    uint32_t imageSize,rootSlot,overrideSlot,execute,clear,clearStart,clearUnwind,clearHandler,personality;
    std::array<uint8_t,5> clearStock;
    std::array<DispatchSite,2> sites;
};
inline constexpr DispatchImageLayout OfficialImage{
    ImageKind::Official,"43a7b94698979703f9dfa2b0950607c9a88f53b84bbf09a8e593c7e218d41059",
    7536640,OwnerLayout::RootSlot,OwnerLayout::OverrideSlot,0x1092d0,0x107f0c,0x107ee0,0x6751c4,0,0x564a28,
    {0x49,0x8b,0x5c,0x24,0x30},
    {{
        {0x10834f,0x10835a,0x1087e9,0x1080b0,0x108882,0x675204,true,
         {0x41,0x80,0x7f,0x70,0,0x0f,0x85,0x8f,0x04,0,0}},
        {0x108b41,0x108b4c,0x109200,0x108890,0x1092c8,0x6752c4,false,
         {0x41,0x80,0x7e,0x70,0,0x0f,0x85,0xb4,0x06,0,0}}
    }}
};
// Existing pinned profiler #104, matched PE/PDB proof #33.
// Identical chain/owner members, but distinct code addresses and Clear FH4.
inline constexpr DispatchImageLayout PinnedProfilerImage{
    ImageKind::PinnedProfiler104,"9408a598fc5d3bc4f38f6a6cb78e0639eb829291aeb93d16dedcbe118b241045",
    21094400,0x13bdab0,0x13bdaf0,0x1147e0,0x1131a2,0x113160,0x6ce230,0x5b5736,0x5b51d0,
    {0x90,0x49,0x8b,0x5e,0x30},
    {{
        {0x11361f,0x11362a,0x113bb9,0x113380,0x113c52,0x6ce270,true,
         {0x41,0x80,0x7f,0x70,0,0x0f,0x85,0x8f,0x05,0,0}},
        {0x113f14,0x113f1f,0x114709,0x113c60,0x1147d1,0x6ce340,false,
         {0x41,0x80,0x7e,0x70,0,0x0f,0x85,0xea,0x07,0,0}}
    }}
};
// Exact corrected CET 1.37.1 profiler, matched build #114 PE/PDB.
inline constexpr DispatchImageLayout CorrectedProfilerImage{
    ImageKind::CorrectedProfiler,"97abf835e1a6717b1b1c855632d6346937c822fd444be819a93a51394bfbe6fa",
    0x141e000,0x13bdab0,0x13bdaf0,0x1148d0,0x113292,0x113250,0x6ce1e8,0x5b5e36,0x5b58d0,
    {0x90,0x49,0x8b,0x5e,0x30},
    {{
        {0x11370f,0x11371a,0x113ca9,0x113470,0x113d42,0x6ce228,true,
         {0x41,0x80,0x7f,0x70,0,0x0f,0x85,0x8f,0x05,0,0}},
        {0x114004,0x11400f,0x1147f9,0x113d50,0x1148c1,0x6ce2f8,false,
         {0x41,0x80,0x7e,0x70,0,0x0f,0x85,0xea,0x07,0,0}}
    }}
};
// Matched ExecuteChain frame and actual protected Lua invocation return
// sites. These are admission data for cold stack discovery, not skip edges.
enum class ObserverIterator : uint8_t { Rsi, Rdi, R12 };
struct BeforeInvocationFrame {
    uint32_t start,end,unwind,chainStackOffset;
    std::array<uint32_t,2> returns;
    ObserverIterator iterator=ObserverIterator::Rsi;
};
inline constexpr BeforeInvocationFrame OfficialBeforeFrame{
    0x1092d0,0x109fab,0x675380,0x68,{0x109462,0x1094ec}
};
inline constexpr BeforeInvocationFrame PinnedProfilerBeforeFrame{
    0x1147e0,0x11545a,0x6ce410,0x58,{0x114909,0x11494a}
};
// Actual After invocation returns independently verified in dispatch #44.
inline constexpr BeforeInvocationFrame OfficialAfterFrame{
    0x1092d0,0x109fab,0x675380,0x68,{0x109bf3,0x109cd2}
};
inline constexpr BeforeInvocationFrame PinnedProfilerAfterFrame{
    0x1147e0,0x11545a,0x6ce410,0x58,{0x1150bf,0x115162}
};
inline constexpr BeforeInvocationFrame CorrectedProfilerBeforeFrame{
    0x1148d0,0x115898,0x6ce3c8,0x58,{0x114a2c,0x114b93},ObserverIterator::Rdi
};
inline constexpr BeforeInvocationFrame CorrectedProfilerAfterFrame{
    0x1148d0,0x115898,0x6ce3c8,0x58,{0x115362,0x115542},ObserverIterator::R12
};
inline constexpr const BeforeInvocationFrame* AfterFrame(ImageKind kind)noexcept{
    return kind==ImageKind::Official?&OfficialAfterFrame:
           kind==ImageKind::PinnedProfiler104?&PinnedProfilerAfterFrame:
           kind==ImageKind::CorrectedProfiler?&CorrectedProfilerAfterFrame:nullptr;
}
inline constexpr const BeforeInvocationFrame* BeforeFrame(ImageKind kind)noexcept{
    return kind==ImageKind::Official?&OfficialBeforeFrame:
           kind==ImageKind::PinnedProfiler104?&PinnedProfilerBeforeFrame:
           kind==ImageKind::CorrectedProfiler?&CorrectedProfilerBeforeFrame:nullptr;
}
// Exact compiled Before loop entry and original iterator-advance edge.
struct IndividualBeforeSite {
    uint32_t guard,active,next,getter;
    uint8_t length;
    std::array<uint8_t,6> stock;
    ObserverIterator iterator=ObserverIterator::Rsi;
};
inline constexpr IndividualBeforeSite OfficialIndividualBefore{
    0x1093e0,0x1093e6,0x10961c,0,6,{0x48,0x8b,0x3e,0x8b,0x47,0x10}
};
inline constexpr IndividualBeforeSite PinnedProfilerIndividualBefore{
    0x1148e0,0x1148e5,0x114a96,0xa36f0,5,{0xe8,0x0b,0xee,0xf8,0xff,0}
};
inline constexpr IndividualBeforeSite OfficialIndividualAfter{
    0x109b70,0x109b76,0x109e1a,0,6,{0x48,0x8b,0x3e,0x8b,0x47,0x10}
};
inline constexpr IndividualBeforeSite PinnedProfilerIndividualAfter{
    0x115090,0x115095,0x1152a5,0xa36f0,5,{0xe8,0x5b,0xe6,0xf8,0xff,0}
};
inline constexpr IndividualBeforeSite CorrectedProfilerIndividualBefore{
    0x114a06,0x114a0b,0x114cf4,0xa37a0,5,{0xe8,0x95,0xed,0xf8,0xff},ObserverIterator::Rdi
};
inline constexpr IndividualBeforeSite CorrectedProfilerIndividualAfter{
    0x115330,0x115335,0x1156d1,0xa37a0,5,{0xe8,0x6b,0xe4,0xf8,0xff},ObserverIterator::R12
};
inline constexpr const IndividualBeforeSite* IndividualAfter(ImageKind kind)noexcept{
    return kind==ImageKind::Official?&OfficialIndividualAfter:
           kind==ImageKind::PinnedProfiler104?&PinnedProfilerIndividualAfter:
           kind==ImageKind::CorrectedProfiler?&CorrectedProfilerIndividualAfter:nullptr;
}
inline constexpr const IndividualBeforeSite* IndividualBefore(ImageKind kind)noexcept{
    return kind==ImageKind::Official?&OfficialIndividualBefore:
           kind==ImageKind::PinnedProfiler104?&PinnedProfilerIndividualBefore:
           kind==ImageKind::CorrectedProfiler?&CorrectedProfilerIndividualBefore:nullptr;
}
inline constexpr const DispatchImageLayout* ImageLayout(ImageKind kind) noexcept {
    return kind==ImageKind::Official?&OfficialImage:
           kind==ImageKind::PinnedProfiler104?&PinnedProfilerImage:
           kind==ImageKind::CorrectedProfiler?&CorrectedProfilerImage:nullptr;
}
enum class OwnerStatus : int32_t {
    AbsentModule = 0, ReadySnapshot = 1, NotInitialized = 2,
    UnsupportedImage = -1, ReadFailure = -2, Inconsistent = -3
};
// A read-only snapshot under a temporary module reference, never acquire
// the dispatcher lock or save a live pointer across the call.
OwnerStatus CheckLoadedOwner() noexcept;
// Inspect exact-layout owner storage. The caller must separately prove
// image identity; this helper alone neither admits a module nor grants a lock.
OwnerStatus InspectOwnerSnapshot(const void* verifiedImage, ImageKind kind=ImageKind::Official) noexcept;

// Explicit developer probe. No module load, no writes, no recurring work.
Identity CheckLoadedCET() noexcept;
// Same read-only gate used for official image mapping tests.
struct ProbeDetail {
    ImageKind kind=ImageKind::Unknown;
    const char* stage = "not started";
    uint32_t rva = 0;
    uint32_t offset = 0;
    uint32_t error = 0;
    uint8_t expected = 0, actual = 0;
    uint32_t imageBaseOffset = 0;
    uint64_t diskImageBase = 0, mappedImageBase = 0;
};
Identity CheckImage(const std::filesystem::path& file, const void* mappedImage,
                    ProbeDetail* detail = nullptr) noexcept;
}
