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
enum class ObserverPhase : uint8_t { Before, After };

struct SoleBeforeIdentity {
    uintptr_t chain=0, trampoline=0, scripting=0, context=0, storage=0;
    bool operator==(const SoleBeforeIdentity&) const = default;
    explicit operator bool() const noexcept {
        return chain&&trampoline&&scripting&&context&&storage;
    }
};

// Cold discovery view, not a whole-chain sleep authorization.
struct BeforeChainIdentity {
    uintptr_t chain=0,trampoline=0,scripting=0,first=0,last=0;
    explicit operator bool()const noexcept{return chain&&trampoline&&scripting&&first&&last>first;}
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

    // A mixed Before chain can be identified without guessing which of
    // its contexts is running. Refuse Override/GC obligations; preserve
    // After even when the Before lane is eventually individually skipped.
    static BeforeChainIdentity ReadPhase(uintptr_t chain,Bytes bytes,ObserverPhase phase)noexcept{
        if(!chain||(chain&7)||bytes[Empty]!=std::byte{0}||bytes[GC]!=std::byte{0})return {};
        const auto b=Vector(bytes,Before),a=Vector(bytes,After),o=Vector(bytes,Overrides);
        const auto& selected=phase==ObserverPhase::After?a:b;
        if(!b.Valid()||!a.Valid()||!o.Valid()||!selected.first||selected.last<=selected.first||o.first!=o.last)return {};
        BeforeChainIdentity result{chain,ReadWord(bytes,0),ReadWord(bytes,8),selected.first,selected.last};
        if(!result||((result.trampoline|result.scripting)&7))return {};
        return result;
    }
    static BeforeChainIdentity ReadBefore(uintptr_t chain,Bytes bytes)noexcept{
        return ReadPhase(chain,bytes,ObserverPhase::Before);
    }
    template<class ReadPointer>
    static uintptr_t ReadBeforeContext(const BeforeChainIdentity& chain,uintptr_t iterator,
                                       ReadPointer&& readPointer)noexcept{
        if(!chain||(iterator&7)||iterator<chain.first||iterator>=chain.last)return 0;
        uintptr_t context=0;
        if(!readPointer(iterator,context)||!context||(context&7))return 0;
        return context;
    }

    // At cold binding, the stack-recovered iterator must identify exactly
    // the running Context, including for a one-member vector. A sole-chain
    // snapshot from an outer TLS scope is not authority for a nested call.
    template<class ReadPointer>
    static uintptr_t ReadInvocationContext(const BeforeChainIdentity& chain,uintptr_t iterator,
                                           const SoleBeforeIdentity* sole,
                                           ReadPointer&& readPointer)noexcept{
        if(sole&&(!*sole||!chain||chain.chain!=sole->chain||
            chain.trampoline!=sole->trampoline||chain.scripting!=sole->scripting||
            chain.first!=sole->storage||chain.last-chain.first!=sizeof(uintptr_t)||
            iterator!=sole->storage))return 0;
        const auto context=ReadBeforeContext(chain,iterator,readPointer);
        return sole&&context!=sole->context?0:context;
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
 struct IndividualIdentity {
     uintptr_t chain=0, context=0;
     ObserverPhase phase=ObserverPhase::Before;
     bool operator==(const IndividualIdentity&)const=default;
     explicit operator bool()const noexcept{return chain&&context;}
 };
 // The same cross-thread sleep publication contract as the live sole-Before
 // table. Immutable identity storage is retained until the actual exclusive
 // CET Clear boundary. Neither individual dispatch nor aggregate reads lock.
 template<size_t Capacity=256>
 class IndividualObserverBindings {
     static_assert(Capacity>=2 && (Capacity&(Capacity-1))==0);
 public:
     using Handle=uint64_t;
     static constexpr size_t AggregateCapacity=Capacity<64?Capacity:64;
     struct Entry {
         IndividualIdentity id{};
         std::atomic<DispatchEpoch::Token> token{0};
         std::atomic<Handle> sleeping{0};
     };
     // Same cold-updated chain aggregate. A seal requires every live Before
     // member to have an exact individual binding under the original CET
     // shared lease. The gate checks the sealed live vector extent and
     // current all-asleep authorization; no hot membership scan.
     struct ChainSleep {
         std::atomic<uintptr_t> chain{0},trampoline{0},scripting{0},first{0},last{0};
         std::atomic<DispatchEpoch::Token> token{0};
         std::atomic<uint64_t> count{0},members{0},ready{0};
     };
     struct AggregateGuardState {
         static constexpr size_t BucketCount=AggregateCapacity;
         std::atomic<uint64_t> mask{0};
         std::array<ChainSleep,BucketCount> slots{};
     };
 private:
     const DispatchEpoch& epoch_;
     std::array<Entry,Capacity> entries_{};
     std::array<Handle,Capacity> handles_{};
     mutable std::mutex control_;
     Handle next_=0;
     std::atomic<uint64_t> sleeping_{0};
     // All aggregate changes are serialized on the cold control path. A
     // reader takes one bounded sequence snapshot; overlapping mutation is
     // a stock fallback, never a retry or a dispatcher lock.
     AggregateGuardState aggregate_{};
     DispatchEpoch::Token tableEpoch_=0;
     std::atomic<uint64_t> revision_{0};
     std::atomic<bool> epochConsistencyLost_{false};
     struct Mutation {
         std::atomic<uint64_t>& revision;
         explicit Mutation(std::atomic<uint64_t>& value)noexcept:revision(value){
             revision.fetch_add(1);
         }
         ~Mutation(){revision.fetch_add(1);}
     };
     static size_t ChainIndex(uintptr_t chain)noexcept{
         return static_cast<size_t>((chain>>4)^(chain>>12))&(AggregateCapacity-1);
     }
     static size_t Index(IndividualIdentity id)noexcept{
         auto h=(id.context>>4)^(id.chain>>4)^(id.context>>13);
         h^=static_cast<uint64_t>(id.phase)*0x9e3779b97f4a7c15ull;
         return static_cast<size_t>(h)&(Capacity-1);
     }
     void ResetAuthorization(DispatchEpoch::Token token)noexcept{
         for(size_t i=0;i<Capacity;++i){
             entries_[i].sleeping.store(0,std::memory_order_release);
             entries_[i].token.store(0,std::memory_order_relaxed);
             handles_[i]=0;
         }
         aggregate_.mask.store(0,std::memory_order_release);
         for(auto& c:aggregate_.slots){
             c.ready.store(0,std::memory_order_release);
             c.count.store(0);c.members.store(0);c.token.store(0);c.chain.store(0);
             c.trampoline.store(0);c.scripting.store(0);c.first.store(0);c.last.store(0);
         }
         sleeping_.store(0);tableEpoch_=token;epochConsistencyLost_.store(false);
     }
     void RefreshEpoch(DispatchEpoch::Token token)noexcept{
         if(tableEpoch_!=token)ResetAuthorization(token);
     }
     void ClearReady(size_t slot)noexcept{
         aggregate_.slots[slot].ready.store(0,std::memory_order_release);
         aggregate_.mask.fetch_and(~(uint64_t{1}<<slot),std::memory_order_release);
     }
     void PublishReady(size_t slot)noexcept{
         auto& c=aggregate_.slots[slot];
         const auto members=c.members.load();
         if(members>=2&&c.count.load()==members&&epoch_.Matches(c.token.load())&&!epochConsistencyLost_.load()){
             c.ready.store(members,std::memory_order_release);
             aggregate_.mask.fetch_or(uint64_t{1}<<slot,std::memory_order_release);
         }
     }
     ChainSleep* ReserveChain(uintptr_t chain,DispatchEpoch::Token token)noexcept{
         auto& c=aggregate_.slots[ChainIndex(chain)];
         if(!c.chain.load()){
             c.chain.store(chain);c.token.store(token);
         }
         // No reuse of a colliding slot within an epoch.
         return c.chain.load()==chain&&c.token.load()==token?&c:nullptr;
     }
     void ChangeSleep(const Entry& e,bool sleep)noexcept{
         if(e.id.phase!=ObserverPhase::Before)return;
         const auto slot=ChainIndex(e.id.chain);
         auto* c=ReserveChain(e.id.chain,e.token.load(std::memory_order_relaxed));
         if(!c)return;
         ClearReady(slot);
         if(sleep)c->count.fetch_add(1);
         else if(c->count.load())c->count.fetch_sub(1);
         else epochConsistencyLost_.store(true);
     }
     void PublishChain(const Entry& e)noexcept{
         if(e.id.phase!=ObserverPhase::Before)return;
         const auto slot=ChainIndex(e.id.chain);
         const auto& c=aggregate_.slots[slot];
         if(c.chain.load()==e.id.chain&&c.token.load()==e.token.load())PublishReady(slot);
     }
     Entry* ByHandle(Handle h)noexcept{
         if(!h)return nullptr;
         const auto i=h&(Capacity-1);
         auto& e=entries_[i];
         return handles_[i]==h&&epoch_.Matches(e.token.load(std::memory_order_relaxed))?&e:nullptr;
     }
     void Revoke(Entry& e)noexcept{
         if(e.sleeping.load(std::memory_order_relaxed)){
             // Revoke whole-chain authorization before publishing individual
             // wake, so no completed wake can leave the aggregate dormant.
             ChangeSleep(e,false);
             e.sleeping.store(0,std::memory_order_release);sleeping_.fetch_sub(1);
         }
     }
 public:
     static_assert(std::atomic<Handle>::is_always_lock_free);
     explicit IndividualObserverBindings(const DispatchEpoch& epoch)noexcept:epoch_(epoch){}
     const auto& Entries()const noexcept{return entries_;}
     const AggregateGuardState& AggregateGuard()const noexcept{return aggregate_;}
     const std::atomic<uint64_t>& SleepingWord()const noexcept{return sleeping_;}
     IndividualObserverBindings(const IndividualObserverBindings&)=delete;
     IndividualObserverBindings& operator=(const IndividualObserverBindings&)=delete;
     // Caller proves exact callback ownership and holds the actual shared
     // CET lifetime lease. Only locked Clear may recycle identity storage.
     Handle Bind(uint64_t thread,DispatchEpoch::Token token,IndividualIdentity id)noexcept{
         if(!thread||!id||!epoch_.Matches(token))return 0;
         std::lock_guard lock(control_);
         if(!epoch_.Matches(token))return 0;
         Mutation mutation(revision_);
         RefreshEpoch(token);
         const auto slot=Index(id);auto& e=entries_[slot];
         if(e.id&&e.id!=id)return 0;
         if(handles_[slot])return handles_[slot];
         if(next_>=(std::numeric_limits<Handle>::max()/Capacity)-1)return 0;
         if(!e.id)e.id=id;
         e.token.store(token,std::memory_order_relaxed);
         handles_[slot]=(++next_)*Capacity+slot;
         return handles_[slot];
     }
     bool SetDemand(uint64_t thread,Handle h,bool active)noexcept{
         if(!thread)return false;
         std::lock_guard lock(control_);
         auto* e=ByHandle(h);if(!e)return false;
         Mutation mutation(revision_);
         if(active)Revoke(*e);
         else if(!e->sleeping.load(std::memory_order_relaxed)){
             ChangeSleep(*e,true);
             e->sleeping.store(h,std::memory_order_release);
             sleeping_.fetch_add(1);
             PublishChain(*e);
         }
         return true;
     }
     bool Release(uint64_t thread,Handle h)noexcept{
         if(!thread)return false;
         std::lock_guard lock(control_);
         auto* e=ByHandle(h);if(!e)return false;
         Mutation mutation(revision_);
         Revoke(*e);handles_[h&(Capacity-1)]=0;
         return true;
     }
     // Caller holds the actual shared CET lease; its exact image is
     // admitted separately. CET 1.37.1 Override only appends contexts under
     // the exclusive lock; Clear removes them under that lock and advances
     // the epoch. The existing profiler patch does not mutate membership.
     // Thus exact cold member proof plus an unchanged live vector extent,
     // chain/trampoline/scripting identity and epoch proves membership.
     template<class ReadPointer>
     bool SealBefore(BeforeChainIdentity view,ReadPointer&& read)noexcept{
         if(!view||((view.first|view.last)&7))return false;
         const auto members=(view.last-view.first)/sizeof(uintptr_t);
         if(members<2||members>Capacity)return false;
         std::lock_guard lock(control_);
         const auto token=epoch_.Current();
         if(!token||token!=tableEpoch_)return false;
         std::array<bool,Capacity> seen{};
         for(auto at=view.first;at<view.last;at+=sizeof(uintptr_t)){
             auto context=CompiledChainView::ReadBeforeContext(view,at,read);
             if(!context)return false;
             const IndividualIdentity id{view.chain,context,ObserverPhase::Before};
             const auto slot=Index(id);const auto& e=entries_[slot];
             if(seen[slot]||e.id!=id||!handles_[slot]||e.token.load()!=token)return false;
             seen[slot]=true;
         }
         // Refuse extraneous live bindings, not just equal counts.
         for(size_t i=0;i<Capacity;++i){
             const auto& e=entries_[i];
             if(handles_[i]&&e.token.load()==token&&e.id.chain==view.chain&&
                e.id.phase==ObserverPhase::Before&&!seen[i])return false;
         }
         auto* c=ReserveChain(view.chain,token);if(!c)return false;
         Mutation mutation(revision_);
         const auto slot=ChainIndex(view.chain);
         ClearReady(slot);
         c->trampoline.store(view.trampoline);c->scripting.store(view.scripting);
         c->first.store(view.first);c->last.store(view.last);c->members.store(members);
         PublishReady(slot);
         return true;
     }
     // Portable model of the emitted sealed aggregate guard.
     bool CanBypassSealed(BeforeChainIdentity view,uint64_t after=0,uint64_t overrides=0,bool gc=false)const noexcept{
         if(!view||after||overrides||gc)return false;
         const auto slot=ChainIndex(view.chain);
         if(!(aggregate_.mask.load(std::memory_order_acquire)&(uint64_t{1}<<slot)))return false;
         const auto& c=aggregate_.slots[slot];
         const auto ready=c.ready.load(std::memory_order_acquire);
         return ready>=2&&c.chain.load()==view.chain&&c.trampoline.load()==view.trampoline&&
             c.scripting.load()==view.scripting&&c.first.load()==view.first&&c.last.load()==view.last&&
             ready==(view.last-view.first)/sizeof(uintptr_t)&&epoch_.Matches(c.token.load())&&
             c.ready.load(std::memory_order_acquire)==ready;
     }
     // Exclusive CET lease, after invalidation and before admitting any
     // new invocation: ordinary release/epoch refresh never writes live IDs.
     void ResetAfterLockedClear()noexcept{
         std::lock_guard lock(control_);
         Mutation mutation(revision_);
         ResetAuthorization(0);
         for(auto& e:entries_)e.id={};
     }
     // Still research-only. Caller must separately prove exact append-only
     // membership and a stable chain lifetime; count alone is not identity.
     bool CanBypassBefore(uint64_t thread,uintptr_t chain,uint64_t before,
                          uint64_t after,uint64_t overrides,bool gc)const noexcept{
         if(!thread||!chain||!before||before>Capacity||after||overrides||gc)return false;
         const auto revision=revision_.load();
         if(revision&1)return false;
         if(epochConsistencyLost_.load()||sleeping_.load()<before)return false;
         const auto& c=aggregate_.slots[ChainIndex(chain)];
         const auto token=c.token.load();
         const bool exact=c.chain.load()==chain&&c.count.load()==before;
         return exact&&epoch_.Matches(token)&&revision_.load()==revision;
     }
     bool CanSkip(uint64_t thread,IndividualIdentity id)const noexcept{
         if(!thread||!id||!sleeping_.load(std::memory_order_acquire))return false;
         const auto& e=entries_[Index(id)];
         const auto sleeping=e.sleeping.load(std::memory_order_acquire);
         return sleeping&&e.id==id&&epoch_.Matches(e.token.load(std::memory_order_acquire))&&
             e.sleeping.load(std::memory_order_acquire)==sleeping;
     }
 };
using LiveIndividualObserverBinding=IndividualObserverBindings<256>;
}
