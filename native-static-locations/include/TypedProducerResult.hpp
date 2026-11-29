#pragma once
#include <array>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <utility>

namespace gcet::producer {
// Fixed-size, allocation-free storage for the admitted scalar/vector RTTI
// representations only. Match CET's owned return lifetime, rather than
// treating a C++ default constructor as the engine's RTTI constructor.
template<size_t Size, size_t Alignment=16,class Type>
bool FitsTypedStorage(const Type* type) {
    if(!type||type->GetSize()!=Size)return false;
    const auto a=type->GetAlignment();
    return a&&a<=Alignment&&(a&(a-1))==0;
}

template<size_t Size,class Type,class Invoke,class Copy>
bool ReadTypedResult(Type* type,Invoke&& invoke,Copy&& copy) {
    if(!FitsTypedStorage<Size>(type))return false;
    alignas(16) std::array<std::byte,Size> storage;
    type->Construct(storage.data());
    struct Cleanup {
        Type* type;
        void* data;
        ~Cleanup(){type->Destruct(data);}
    } cleanup{type,storage.data()};
    if(!std::forward<Invoke>(invoke)(storage.data()))return false;
    return std::forward<Copy>(copy)(storage.data());
}

// Validate direct typed out-parameter storage before any producer runs.
// The CET opcode supplies the actual live RTTI type and data pointer.
enum class OutStorageStatus { Valid,Null,TypeMissing,TypeMismatch,SizeMismatch,AlignmentInvalid,AddressMisaligned,AddressOverflow };
template<class Type>
OutStorageStatus InspectOutStorage(const void* address,const Type* actual,const Type* expected,size_t size) {
    if(!address)return OutStorageStatus::Null;
    if(!actual)return OutStorageStatus::TypeMissing;
    if(actual!=expected)return OutStorageStatus::TypeMismatch;
    if(actual->GetSize()!=size)return OutStorageStatus::SizeMismatch;
    const auto a=actual->GetAlignment();
    const auto p=reinterpret_cast<uintptr_t>(address);
    if(!a||a>16||(a&(a-1))!=0)return OutStorageStatus::AlignmentInvalid;
    if((p&(a-1))!=0)return OutStorageStatus::AddressMisaligned;
    if(p>UINTPTR_MAX-size)return OutStorageStatus::AddressOverflow;
    return OutStorageStatus::Valid;
}
template<class Type>
bool ValidOutStorage(const void* address,const Type* actual,const Type* expected,size_t size) {
    return InspectOutStorage(address,actual,expected,size)==OutStorageStatus::Valid;
}
// CET 1.37.1 passes size-allocated, caller-owned float4 placeholders.
// Admit only the observed 8-byte-aligned slot, and only when the caller
// proved the raw ParamOp type/address matches the decoded direct slot.
// All other output types and unknown caller shapes retain strict admission.
template<class Type>
OutStorageStatus InspectCetFloat4OutStorage(const void* address,const Type* actual,
                                            const Type* expected,bool exactCetSlot) {
    auto status=InspectOutStorage(address,actual,expected,16);
    if(status!=OutStorageStatus::AddressMisaligned||!exactCetSlot)return status;
    const auto p=reinterpret_cast<uintptr_t>(address);
    if(actual->GetAlignment()!=16||(p%16)!=8)return status;
    if(p>UINTPTR_MAX-16)return OutStorageStatus::AddressOverflow;
    return OutStorageStatus::Valid;
}
// The destination is a byte range, never an aligned SDK Quaternion lvalue.
// The caller must admit all output ranges before invoking any engine getter.
inline void PublishFloat4(void* destination,float x,float y,float z,float w) noexcept {
    static_assert(sizeof(float)==4);
    const std::array<float,4> fields{x,y,z,w};
    std::memcpy(destination,fields.data(),sizeof(fields));
}
inline bool DisjointOut(const void* a,size_t as,const void* b,size_t bs) {
    const auto x=reinterpret_cast<uintptr_t>(a),y=reinterpret_cast<uintptr_t>(b);
    if(!x||!y||x>UINTPTR_MAX-as||y>UINTPTR_MAX-bs)return false;
    return x+as<=y||y+bs<=x;
}
}
