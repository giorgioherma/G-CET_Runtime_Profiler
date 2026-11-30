#pragma once
// Included only in CET's source-owned FunctionOverride.cpp. No raw binary
// patching, no changes to Context/CallChain layout, no Lua calls here.
#include "CETObserverSourceABI.hpp"
#include <atomic>
namespace gcet_source {
using namespace gcet::cet_dispatch;
inline std::atomic<const SourceObserverCallbacks*> callbacks{nullptr};

inline bool Attach(const SourceObserverCallbacks* cb) noexcept {
    if(!cb||cb->version!=SourceObserverVersion||cb->size!=sizeof(SourceObserverCallbacks)||
       !cb->canBypass||!cb->canSkip||!cb->invalidate)return false;
    const SourceObserverCallbacks* expected=nullptr;
    return callbacks.compare_exchange_strong(expected,cb,std::memory_order_release,
        std::memory_order_relaxed);
}
inline void Detach(const SourceObserverCallbacks* cb) noexcept {
    callbacks.compare_exchange_strong(cb,nullptr,std::memory_order_acq_rel);
}
inline void Invalidate() noexcept {
    if(auto* cb=callbacks.load(std::memory_order_acquire))cb->invalidate();
}

// CET's exact source: Context is created once, moved by owning pointer into
// an append-only Before/After/Overrides vector, destroyed by Clear. The map
// may relocate CallChain, so use the stable Trampoline instead of &chain.
// Clear invalidates under CET's exclusive lock before lifetime ends.
inline uintptr_t Key(const FunctionOverride::CallChain& chain) noexcept {
    return reinterpret_cast<uintptr_t>(chain.Trampoline);
}
inline bool Bypass(const FunctionOverride::CallChain& chain,uint32_t boundary) noexcept {
    auto* cb=callbacks.load(std::memory_order_acquire);
    if(!cb||!chain.Trampoline||chain.Trampoline->flags.isStatic||
       !chain.After.empty()||!chain.Overrides.empty()||chain.CollectGarbage||
       !cb->canBypass(Key(chain),chain.Before.size(),0,0,false))return false;
    // Count real bypasses separately; old marshalling counters retain
    // their original meaning. Capture OFF performs no counter update.
    CETRuntimeProfiler::Get().RecordObserverGate(boundary,chain.Trampoline->fullName.hash);
    return true;
}
inline bool Skip(const FunctionOverride::CallChain& chain,
                 const FunctionOverride::Context* context,uint32_t phase) noexcept {
    auto* cb=callbacks.load(std::memory_order_acquire);
    if(!cb||!chain.Trampoline||chain.Trampoline->flags.isStatic||
       !chain.Overrides.empty()||chain.CollectGarbage||
       !cb->canSkip(Key(chain),reinterpret_cast<uintptr_t>(context),phase))return false;
    CETRuntimeProfiler::Get().RecordObserverGate(2+phase,chain.Trampoline->fullName.hash);
    return true;
}
struct ContextScope;
inline thread_local const ContextScope* currentScope=nullptr;
// Scope surrounds only the protected observer invocation, never the
// engine original or a wrapped Override next() call. Restore nesting.
struct ContextScope {
    const ContextScope* previous=nullptr;
    const SourceObserverCallbacks* attached=nullptr;
    const FunctionOverride::CallChain* chain=nullptr;
    const FunctionOverride::Context* context=nullptr;
    uint32_t phase=0;
    ContextScope(const FunctionOverride::CallChain& c,
                 const FunctionOverride::Context* p,uint32_t f) noexcept {
        attached=callbacks.load(std::memory_order_acquire);
        if(!attached)return;
        previous=currentScope;chain=&c;context=p;phase=f;currentScope=this;
    }
    ~ContextScope(){if(attached)currentScope=previous;}
    ContextScope(const ContextScope&)=delete;
    ContextScope& operator=(const ContextScope&)=delete;
};
inline bool Current(SourceObserverContext* out) noexcept {
    auto* s=currentScope;
    if(!out||!s||!s->chain||!s->context||
       s->attached!=callbacks.load(std::memory_order_acquire))return false;
    auto* trampoline=s->chain->Trampoline;
    if(!trampoline||trampoline->flags.isStatic)return false;
    // Source contract is a non-static class function. No guessed RTTI
    // offsets, no Lua environment access, and no parent GetName() call.
    auto* klass=static_cast<RED4ext::CClassFunction*>(trampoline)->parent;
    if(!klass)return false;
    *out={Key(*s->chain),reinterpret_cast<uintptr_t>(s->context),
          reinterpret_cast<uintptr_t>(klass),trampoline->fullName.hash,s->phase,0};
    return true;
}
inline const SourceObserverAPI api{SourceObserverVersion,sizeof(SourceObserverAPI),
    &Attach,&Detach,&Current};
}
extern "C" __declspec(dllexport)
const gcet::cet_dispatch::SourceObserverAPI* GCETObserverSourceBridgeV1() noexcept {
    return &gcet_source::api;
}
