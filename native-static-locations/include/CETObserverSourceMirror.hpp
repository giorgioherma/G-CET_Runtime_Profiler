#pragma once
#include "CETObserverBinding.hpp"
#include "CETObserverSourceABI.hpp"

namespace gcet::cet_dispatch {
// Native mirror only. Source owner supplies exact callback identity under
// CET's lock. One pending preparation at a time: the existing Lua ABI
// has no pending-bind identifier.
class SourceObserverMirror {
public:
    explicit SourceObserverMirror(uint64_t owner) noexcept
        :owner_(owner),bindings_(epoch_,owner){}
    bool Prepare(uint64_t thread,uintptr_t parent,uint64_t fullName) noexcept {
        if(!Owner(thread)||!parent||!fullName||pending_)return false;
        pending_=true;parent_=parent;name_=fullName;preparedEpoch_=epoch_.Current();
        return true;
    }
    int32_t Bind(uint64_t thread,const SourceObserverContext& actual) noexcept {
        if(!Owner(thread)||!pending_)return 0;
        pending_=false;
        if(!actual.chain||!actual.context||actual.reserved||actual.parent!=parent_||
           actual.fullName!=name_||actual.phase>SourceAfter)return 0;
        // Never bind an old preparation into a new lifetime. Rearm only
        // from a proven live callback, after the source owner's Clear.
        if(preparedEpoch_&&!epoch_.Matches(preparedEpoch_))return 0;
        if(!epoch_.Current()&&!epoch_.CompleteLockedClear())return 0;
        auto h=bindings_.Bind(thread,epoch_.Current(),{actual.chain,actual.context,
            actual.phase==SourceBefore?ObserverPhase::Before:ObserverPhase::After});
        if(h>INT32_MAX){epoch_.Disable();return 0;}
        return static_cast<int32_t>(h);
    }
    bool Set(uint64_t thread,int32_t handle,bool active) noexcept {
        if(retired_.load(std::memory_order_acquire))return false;
        bool ok=handle>0&&bindings_.SetDemand(thread,static_cast<uint64_t>(handle),active);
        if(!ok)epoch_.Disable(); // Failed wake must revoke old sleep.
        return ok;
    }
    bool Release(uint64_t thread,int32_t handle) noexcept {
        if(retired_.load(std::memory_order_acquire))return false;
        bool ok=handle>0&&bindings_.Release(thread,static_cast<uint64_t>(handle));
        if(!ok)epoch_.Disable();
        return ok;
    }
    bool CanSkip(uint64_t thread,uintptr_t chain,uintptr_t context,uint32_t phase)const noexcept {
        return Owner(thread)&&phase<=SourceAfter&&bindings_.CanSkip(thread,{chain,context,
            phase==SourceBefore?ObserverPhase::Before:ObserverPhase::After});
    }
    bool CanBypass(uint64_t thread,uintptr_t chain,uint64_t before,uint64_t after,
                   uint64_t overrides,bool gc)const noexcept {
        return Owner(thread)&&bindings_.CanBypassBefore(thread,chain,before,after,overrides,gc);
    }
    void Invalidate() noexcept {epoch_.Disable();}
    void Retire() noexcept {
        retired_.store(true,std::memory_order_release);epoch_.Disable();
    }
private:
    bool Owner(uint64_t thread) const noexcept {
        return owner_&&thread==owner_&&!retired_.load(std::memory_order_acquire);
    }
    const uint64_t owner_;
    DispatchEpoch epoch_;
    IndividualObserverBindings<256> bindings_;
    std::atomic<bool> retired_{false};
    bool pending_=false;
    uintptr_t parent_=0;
    uint64_t name_=0;
    DispatchEpoch::Token preparedEpoch_=0;
};
}
