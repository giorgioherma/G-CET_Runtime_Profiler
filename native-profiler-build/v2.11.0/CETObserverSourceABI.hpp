#pragma once
#include <cstdint>
#include <cstddef>

namespace gcet::cet_dispatch {
// Versioned, explicitly exported source-owner contract. Never permits
// patching unknown instruction bytes. Identities are opaque and borrowed
// under CET's existing dispatch lock.
inline constexpr uint32_t SourceObserverVersion=1;
inline constexpr uint32_t SourceBefore=0,SourceAfter=1;
struct SourceObserverContext {
    uintptr_t chain=0,context=0,parent=0;
    uint64_t fullName=0;
    uint32_t phase=0,reserved=0;
};
struct SourceObserverCallbacks {
    uint32_t version,size;
    bool (*canBypass)(uintptr_t,uint64_t,uint64_t,uint64_t,bool) noexcept;
    bool (*canSkip)(uintptr_t,uintptr_t,uint32_t) noexcept;
    void (*invalidate)() noexcept;
};
struct SourceObserverAPI {
    uint32_t version,size;
    bool (*attach)(const SourceObserverCallbacks*) noexcept;
    void (*detach)(const SourceObserverCallbacks*) noexcept;
    bool (*current)(SourceObserverContext*) noexcept;
};
using SourceObserverQuery=const SourceObserverAPI* (*)() noexcept;
static_assert(sizeof(uintptr_t)==8 && sizeof(SourceObserverContext)==40);
static_assert(sizeof(SourceObserverCallbacks)==32 && sizeof(SourceObserverAPI)==32);
}
