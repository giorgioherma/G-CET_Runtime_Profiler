#pragma once
// Compiled-layout admission building block for official CET 1.37.1.
// It is deliberately NOT an exposed RTTI function or live hook yet.
// Native entry/branch adapters must supply proven current CET lock ownership,
// dispatch identity and lifetime. No scheduler, no CET object mutation.
#include <atomic>
#include <array>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <limits>
#include <mutex>
#include <span>

namespace gcet::cet_dispatch {
static_assert(sizeof(uintptr_t)==8,"official CET target is x64");

struct SoleBeforeIdentity {
    uintptr_t chain=0, trampoline=0, scripting=0, context=0, storage=0;
    bool operator==(const SoleBeforeIdentity&) const = default;
    explicit operator bool() const noexcept {
        return chain&&trampoline&&scripting&&context&&storage;
    }
};

class CompiledChainView {
public:
    static constexpr size_t Size=120;
    static constexpr size_t Before=16,After=48,Overrides=80;
    static constexpr size_t Empty=112,GC=113;
    using Bytes=std::span<const std::byte,Size>;

    // Caller proves stable readable chain under CET's existing lock. Reader
    // copies ONE owning Context pointer from that same protected vector.
    // No cross-DLL std::vector/unique_ptr construction, no scans, no writes.
    template<class ReadPointer>
    static SoleBeforeIdentity Read(uintptr_t chain,Bytes bytes,ReadPointer&& readPointer) noexcept {
        if(!chain||(chain&7)||bytes[Empty]!=std::byte{0}||bytes[GC]!=std::byte{0})return {};
        const auto b=Vector(bytes,Before),a=Vector(bytes,After),o=Vector(bytes,Overrides);
        if(!b.Valid()||!a.Valid()||!o.Valid()||b.last-b.first!=8||
            a.first!=a.last||o.first!=o.last)return {};
        SoleBeforeIdentity result{chain,ReadWord(bytes,0),ReadWord(bytes,8),0,b.first};
        if(!readPointer(b.first,result.context)||!result||((result.context|result.trampoline|result.scripting)&7))
            return {};
        return result;
    }

private:
    struct Extent {
        uintptr_t first,last,end;
        bool Valid() const noexcept {
            if(!first)return !last&&!end;
            return !((first|last|end)&7)&&first<=last&&last<=end;
        }
    };
    static uintptr_t ReadWord(Bytes bytes,size_t offset) noexcept {
        uintptr_t value=0;
        std::memcpy(&value,bytes.data()+offset,sizeof(value));
        return value;
    }
    static Extent Vector(Bytes bytes,size_t offset) noexcept {
        // PDB: 32-byte vector; begin/end/capacity fields at +8/+16/+24.
        return {ReadWord(bytes,offset+8),ReadWord(bytes,offset+16),ReadWord(bytes,offset+24)};
    }
};

// A process-local epoch for CET Clear/reload. Multiple/nested invalidations
// fail open until the last completes. A stale pointer can never reauthorize
// an old handle just because the CET allocator reuses the same address.
// Clear may begin on any thread. The live sole-Before mirror publishes
// immutable identity and atomic sleep authorization across threads.
class DispatchEpoch {
public:
    using Token=uint64_t;
    class Invalidation {
    public:
        explicit Invalidation(DispatchEpoch& owner) noexcept : owner_(owner){
            owner_.clearDepth_.fetch_add(1,std::memory_order_acq_rel);
            owner_.Advance();
        }
        ~Invalidation(){
            owner_.Advance();
            owner_.clearDepth_.fetch_sub(1,std::memory_order_release);
        }
        Invalidation(const Invalidation&)=delete;
        Invalidation& operator=(const Invalidation&)=delete;
    private:DispatchEpoch& owner_;
    };
    Token Current() const noexcept {
        if(clearDepth_.load(std::memory_order_acquire))return 0;
        auto a=epoch_.load(std::memory_order_acquire);
        if(!a||a==std::numeric_limits<Token>::max()||
           clearDepth_.load(std::memory_order_acquire)||
           a!=epoch_.load(std::memory_order_acquire))return 0;
        return a;
    }
    bool Matches(Token token) const noexcept {return token&&Current()==token;}
    // The compiled Clear site already holds exclusive CET ownership. Its
    // stackless island writes this sentinel without touching registers/flags.
    // Only a verified new invocation under the shared lock may rearm it.
    static constexpr uint64_t LockedClearSentinel=std::numeric_limits<uint64_t>::max();
    void Disable() noexcept {clearDepth_.store(LockedClearSentinel,std::memory_order_release);}
    bool CompleteLockedClear() noexcept {
        if(clearDepth_.load(std::memory_order_acquire)!=LockedClearSentinel)return false;
        Advance();clearDepth_.store(0,std::memory_order_release);return Current()!=0;
    }
    // Read-only access for a verified x64 machine gate. The epoch remains
    // authoritative here; no separate invalidation mirror.
    const std::atomic<Token>& EpochWord() const noexcept {return epoch_;}
    const std::atomic<uint64_t>& ClearDepthWord() const noexcept {return clearDepth_;}
private:
    void Advance() noexcept {
        auto v=epoch_.load(std::memory_order_relaxed);
        while(v!=std::numeric_limits<Token>::max()&&
              !epoch_.compare_exchange_weak(v,v+1,std::memory_order_acq_rel,std::memory_order_relaxed)){}
    }
    std::atomic<Token> epoch_{1};
    std::atomic<uint64_t> clearDepth_{0};
};

// Same sole-Before identity and cross-thread publication contract, now
// independently indexed per target. One cold writer lock; dispatch never
// acquires it. Direct-map collisions refuse only the incoming binding.
// Identity is immutable until a proven CET exclusive Clear boundary.
// Every sleep bit is a hint; the selected record, epoch, live membership
// and final sleeping handle are still independently verified.
template<size_t Count>
class ObserverBindingTable {
    static_assert(Count>=1&&Count<=64&&(Count&(Count-1))==0);
public:
    using Handle=uint64_t;
    using Thread=uint64_t;
    struct Entry {
        std::atomic<Handle> sleeping{0};
        std::atomic<DispatchEpoch::Token> token{0};
        SoleBeforeIdentity identity{};
    };
    struct GuardState {
        static constexpr size_t Capacity=Count;
        std::atomic<uint64_t> mask{0};
        std::array<Entry,Count> slots{};
    };
    static_assert(std::atomic<Handle>::is_always_lock_free);
    static constexpr size_t Index(uintptr_t chain) noexcept {
        return ((chain>>4)^(chain>>12))&(Count-1);
    }
    const GuardState& Guard() const noexcept{return state_;}
    explicit ObserverBindingTable(const DispatchEpoch& epoch)noexcept:epoch_(epoch){}
    ObserverBindingTable(const ObserverBindingTable&)=delete;
    ObserverBindingTable& operator=(const ObserverBindingTable&)=delete;
    Handle Bind(Thread thread,DispatchEpoch::Token token,SoleBeforeIdentity identity)noexcept {
        if(!thread||!identity||!epoch_.Matches(token))return 0;
        std::lock_guard lock(control_);
        if(!epoch_.Matches(token))return 0;
        const auto slot=Index(identity.chain);
        auto& e=state_.slots[slot];
        if(e.identity&&e.identity!=identity)return 0;
        if(Valid(handles_[slot],slot))return handles_[slot];
        if(next_>=static_cast<uint64_t>(INT32_MAX)/Count-1)return 0;
        Revoke(slot);
        if(!e.identity)e.identity=identity;
        e.token.store(token,std::memory_order_relaxed);
        handles_[slot]=next_++*Count+slot+1;
        // Preserve existing first-handle ABI (positive Int32 only).
        return handles_[slot];
    }
    bool HasLiveBinding()const noexcept{
        std::lock_guard lock(control_);
        for(size_t i=0;i<Count;++i)if(Valid(handles_[i],i))return true;
        return false;
    }
    bool SetDemand(Thread thread,Handle handle,bool active)noexcept{
        if(!thread||!handle)return false;
        std::lock_guard lock(control_);
        const auto slot=Slot(handle);
        if(!Valid(handle,slot))return false;
        if(active)Revoke(slot);
        else{
            state_.slots[slot].sleeping.store(handle,std::memory_order_release);
            state_.mask.fetch_or(Bit(slot),std::memory_order_release);
        }
        return true;
    }
    bool Release(Thread thread,Handle handle)noexcept{
        if(!thread||!handle)return false;
        std::lock_guard lock(control_);
        const auto slot=Slot(handle);
        if(!Valid(handle,slot))return false;
        Revoke(slot);handles_[slot]=0;return true;
    }
    bool CanBypass(Thread thread,SoleBeforeIdentity actual)const noexcept{
        if(!thread||!actual)return false;
        const auto slot=Index(actual.chain);
        if(!(state_.mask.load(std::memory_order_acquire)&Bit(slot)))return false;
        const auto& e=state_.slots[slot];
        const auto sleeping=e.sleeping.load(std::memory_order_acquire);
        return sleeping&&epoch_.Matches(e.token.load(std::memory_order_acquire))&&
            actual==e.identity&&e.sleeping.load(std::memory_order_acquire)==sleeping;
    }
    // ONLY under the existing CET exclusive lock after locked Clear. All
    // original shared dispatch readers have drained. No slot recycling on
    // ordinary release, pointer drift, or while a dispatch can read identity.
    void ResetAfterLockedClear()noexcept{
        std::lock_guard lock(control_);
        state_.mask.store(0,std::memory_order_release);
        for(size_t i=0;i<Count;++i){
            auto& e=state_.slots[i];
            e.sleeping.store(0,std::memory_order_release);
            e.token.store(0,std::memory_order_relaxed);
            e.identity={};handles_[i]=0;
        }
        // next_ remains monotonic across Clear and release.
    }
private:
    static constexpr uint64_t Bit(size_t i)noexcept{return uint64_t{1}<<i;}
    static constexpr size_t Slot(Handle h)noexcept{return (h-1)&(Count-1);}
    bool Valid(Handle h,size_t slot)const noexcept{
        return h&&h==handles_[slot]&&epoch_.Matches(state_.slots[slot].token.load(std::memory_order_relaxed));
    }
    void Revoke(size_t slot)noexcept{
        state_.slots[slot].sleeping.store(0,std::memory_order_release);
        state_.mask.fetch_and(~Bit(slot),std::memory_order_release);
    }
    const DispatchEpoch& epoch_;
    GuardState state_{};
    mutable std::mutex control_;
    std::array<Handle,Count> handles_{};
    Handle next_=0;
};
using ObserverBinding=ObserverBindingTable<1>;
using LiveObserverBinding=ObserverBindingTable<64>;

 // Generic individual-context mirror. Experimental until the live
 // registration/slot identity and authoritative mutation boundary are proven.
 // No native gameplay predicate, scheduler or per-dispatch subscriber scan.
 enum class ObserverPhase : uint8_t { Before, After };
 struct IndividualIdentity {
     uintptr_t chain=0, context=0;
     ObserverPhase phase=ObserverPhase::Before;
     bool operator==(const IndividualIdentity&)const=default;
     explicit operator bool()const noexcept{return chain&&context;}
 };
 template<size_t Capacity=256>
 class IndividualObserverBindings {
     static_assert(Capacity>=2 && (Capacity&(Capacity-1))==0);
 public:
     using Handle=uint64_t;
     struct Entry {
         IndividualIdentity id{};
         DispatchEpoch::Token token=0;
         Handle handle=0;
         bool active=true;
     };
 private:
     const DispatchEpoch& epoch_;
     const uint64_t owner_;
     std::array<Entry,Capacity> entries_{};
     Handle next_=0;
     uint64_t sleeping_=0;
     // Cold-updated, bounded aggregate. A collision refuses only complete
     // chain bypass; individual entries remain independently eligible.
     struct ChainSleep {uintptr_t chain=0;DispatchEpoch::Token token=0;uint64_t count=0;};
     std::array<ChainSleep,Capacity> chains_{};
     DispatchEpoch::Token tableEpoch_=0;
     bool epochConsistencyLost_=false;
     void RefreshEpoch(DispatchEpoch::Token token)noexcept{
         if(tableEpoch_==token)return;
         entries_={};chains_={};sleeping_=0;tableEpoch_=token;epochConsistencyLost_=false;
     }
     static size_t ChainIndex(uintptr_t chain)noexcept{
         return static_cast<size_t>((chain>>4)^(chain>>13))&(Capacity-1);
     }
     void ChangeSleep(const Entry& e,bool sleep)noexcept{
         if(e.id.phase!=ObserverPhase::Before)return;
         auto& c=chains_[ChainIndex(e.id.chain)];
         if(c.token!=e.token||!c.chain){
             if(!sleep)return;
             c={e.id.chain,e.token,0};
         }
         // Never recycle a colliding chain slot within an epoch.
         if(c.chain!=e.id.chain)return;
         if(sleep)++c.count;
         else if(c.count)--c.count;
         else epochConsistencyLost_=true;
     }
     bool Owner(uint64_t thread)const noexcept{return owner_&&thread==owner_;}
     static size_t Index(IndividualIdentity id)noexcept{
         // Direct-mapped bounded lookup; collision refuses only the affected
         // binding. No probing, allocation or chain-wide search on dispatch.
         auto h=(id.context>>4)^(id.chain>>4)^(id.context>>13);
         h^=static_cast<uint64_t>(id.phase)*0x9e3779b97f4a7c15ull;
         return static_cast<size_t>(h)&(Capacity-1);
     }
     Entry* ByHandle(Handle h)noexcept{
         if(!h)return nullptr;
         auto& e=entries_[h&(Capacity-1)];
         return e.handle==h&&epoch_.Matches(e.token)?&e:nullptr;
     }
 public:
     IndividualObserverBindings(const DispatchEpoch& epoch,uint64_t owner)noexcept:epoch_(epoch),owner_(owner){}
     const auto& Entries()const noexcept{return entries_;}
     const uint64_t& OwnerWord()const noexcept{return owner_;}
     const uint64_t& SleepingWord()const noexcept{return sleeping_;}
     IndividualObserverBindings(const IndividualObserverBindings&)=delete;
     IndividualObserverBindings& operator=(const IndividualObserverBindings&)=delete;
     // The caller must prove exact original callback ownership, and invalidate
     // the epoch before any mutation that can destroy/reuse a Context.
     Handle Bind(uint64_t thread,DispatchEpoch::Token token,IndividualIdentity id)noexcept{
         if(!Owner(thread)||!id||!epoch_.Matches(token))return 0;
         RefreshEpoch(token);
         const auto slot=Index(id);auto& e=entries_[slot];
         if(e.handle&&epoch_.Matches(e.token))return e.id==id?e.handle:0;
         if(next_>=(std::numeric_limits<Handle>::max()/Capacity)-1)return 0;
         const auto handle=(++next_)*Capacity+slot;
         if(e.handle&&!e.active)--sleeping_;
         e={id,token,handle,true};return handle;
     }
     bool SetDemand(uint64_t thread,Handle h,bool active)noexcept{
         if(!Owner(thread))return false;
         auto* e=ByHandle(h);if(!e)return false;
         if(e->active!=active){
             if(active)--sleeping_;else ++sleeping_;
             ChangeSleep(*e,!active);
             e->active=active;
         }
         return true;
     }
     bool Release(uint64_t thread,Handle h)noexcept{
         if(!Owner(thread))return false;
         auto* e=ByHandle(h);if(!e)return false;
         if(!e->active){--sleeping_;ChangeSleep(*e,false);}
         *e={};return true;
     }
     // Caller proves immutable membership until invalidation. The external adapter must
     // establish a stable chain identity and append-only registration.
     // A new/unknown Before changes live count; After can be woken by
     // original execution, so its presence always prevents whole bypass.
     bool CanBypassBefore(uint64_t thread,uintptr_t chain,uint64_t before,
                          uint64_t after,uint64_t overrides,bool gc)const noexcept{
         if(!Owner(thread)||!chain||!before||before>Capacity||after||overrides||gc||
            epochConsistencyLost_||sleeping_<before)return false;
         const auto& c=chains_[ChainIndex(chain)];
         return c.chain==chain&&c.count==before&&epoch_.Matches(c.token);
     }
     bool CanSkip(uint64_t thread,IndividualIdentity id)const noexcept{
         if(!Owner(thread)||!id||!sleeping_)return false;
         const auto& e=entries_[Index(id)];
         return e.handle&&!e.active&&e.id==id&&epoch_.Matches(e.token);
     }
 };
}
