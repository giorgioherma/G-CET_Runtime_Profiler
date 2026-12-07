#pragma once
// Research-only x64 branch-island emitter. No patch installer. The only
// writable state is ObserverBinding's existing atomic GuardState.
// A production installer must establish lock, identity, address range,
// unwind/EH, thread quiescence and complete restoration independently.
#include "CETObserverBinding.hpp"
#include "CETDispatchIdentity.hpp"
#include <initializer_list>
#include <stdexcept>
#include <vector>
#include <type_traits>

namespace gcet::cet_dispatch {
class StacklessGate {
    static_assert(sizeof(std::atomic<uint64_t>)==8&&std::atomic<uint64_t>::is_always_lock_free);
    uintptr_t base_;
    bool r15_;
    uintptr_t relocatedReturn_=0;
    std::vector<uint8_t> code_;
    std::vector<size_t> fallback_,sleep_;
    void Bytes(std::initializer_list<uint8_t> v){code_.insert(code_.end(),v);}
    void Dword(uint32_t v){for(int i=0;i<4;++i)code_.push_back(static_cast<uint8_t>(v>>(8*i)));}
    void Fix(size_t at,uintptr_t dest){
        const auto from=base_+at+4;
        // Integer address difference without unsigned wrap.
        int64_t delta=dest>=from?static_cast<int64_t>(dest-from):-static_cast<int64_t>(from-dest);
        if(delta<INT32_MIN||delta>INT32_MAX)throw std::runtime_error("gate target outside rel32");
        uint32_t bits=static_cast<uint32_t>(static_cast<int32_t>(delta));
        for(int i=0;i<4;++i)code_[at+i]=static_cast<uint8_t>(bits>>(8*i));
    }
    void Rip(uintptr_t target){size_t at=code_.size();Dword(0);Fix(at,target);}
    void Branch(uint8_t condition,std::vector<size_t>& list){
        Bytes({0x0f,condition});list.push_back(code_.size());Dword(0);
    }
    void NE(){Branch(0x85,fallback_);}
    void E(){Branch(0x84,fallback_);}
    void Exit(uint8_t condition,uintptr_t target){Bytes({0x0f,condition});Rip(target);}
    uint8_t ModRM() const {return r15_?0x47:0x46;}
    void Load(uint8_t off){Bytes({0x49,0x8b,ModRM(),off});} // mov rax,[r14/r15+disp8]
    void CmpChain(uint8_t off){Bytes({0x49,0x3b,ModRM(),off});}
    void CmpState(uintptr_t at){Bytes({0x48,0x3b,0x05});Rip(at);}
    // RIP-relative group instructions have a trailing immediate byte.
    void CmpZero(uintptr_t at,bool wide){
        if(wide)Bytes({0x48,0x83,0x3d});else Bytes({0x80,0x3d});
        size_t disp=code_.size();Dword(0);Bytes({0});
        // rel32 base is AFTER the trailing imm8.
        auto from=base_+disp+5;
        int64_t delta=at>=from?static_cast<int64_t>(at-from):-static_cast<int64_t>(from-at);
        if(delta<INT32_MIN||delta>INT32_MAX)throw std::runtime_error("gate state outside rel32");
        uint32_t bits=static_cast<uint32_t>(static_cast<int32_t>(delta));
        for(int i=0;i<4;++i)code_[disp+i]=static_cast<uint8_t>(bits>>(8*i));
    }
    void LoadState(uintptr_t at){Bytes({0x48,0x8b,0x05});Rip(at);}
    void StockCompare(){Bytes({0x41,0x80,r15_?uint8_t{0x7f}:uint8_t{0x7e},0x70,0});}
    void Epoch(uintptr_t epoch,uintptr_t depth,uintptr_t token){
        CmpZero(depth,true);NE();LoadState(epoch);CmpState(token);NE();
    }
    void AlignedChainWord(uint8_t off){
        Bytes({0x41,0xf6,r15_?uint8_t{0x47}:uint8_t{0x46},off,7});NE();
    }
    void EmptyVector(uint8_t first,uint8_t last,uint8_t end){
        Load(first);CmpChain(last);NE();
        CmpChain(end);Branch(0x87,fallback_); // begin > capacity
        AlignedChainWord(first);AlignedChainWord(end);
        // If begin==0 capacity must also be zero; otherwise valid.
        Bytes({0x48,0x85,0xc0});
        // jne local skip (five-byte cmp + six-byte jne = 11)
        Bytes({0x75,0x0b});
        Bytes({0x49,0x83,r15_?uint8_t{0x7f}:uint8_t{0x7e},end,0});NE();
    }
public:
    template<class State>
    StacklessGate(uintptr_t base,bool r15,const State& state,const DispatchEpoch& epoch,
                  uintptr_t activeEdge,uintptr_t emptyEdge,
                  const LiveIndividualObserverBinding::AggregateGuardState* aggregate=nullptr):base_(base),r15_(r15){
        static_assert(std::is_standard_layout_v<State>);
        constexpr size_t capacity=State::Capacity;
        static_assert(capacity>=1&&capacity<=64&&(capacity&(capacity-1))==0);
        using Entry=typename std::remove_cvref_t<decltype(state.slots)>::value_type;
        static_assert(std::is_standard_layout_v<Entry>);
        const auto mask=reinterpret_cast<uintptr_t>(&state.mask);
        const auto ep=reinterpret_cast<uintptr_t>(&epoch.EpochWord());
        const auto depth=reinterpret_cast<uintptr_t>(&epoch.ClearDepthWord());
        // Preserve original empty edge, and one cheap no-sleepers test.
        StockCompare();Branch(0x85,sleep_);
        CmpZero(mask,true);E();
        if constexpr(capacity>1){
            // RAX only: ((chain >> 4) ^ (chain >> 12)) & (capacity-1).
            Bytes({0x4c,0x89,r15_?uint8_t{0xf8}:uint8_t{0xf0}});
            Bytes({0x48,0xc1,0xe8,8,0x4c,0x31,r15_?uint8_t{0xf8}:uint8_t{0xf0}});
            Bytes({0x48,0xc1,0xe8,4,0x83,0xe0,static_cast<uint8_t>(capacity-1)});
            // BT memory is safe only after the index is masked to 0..63.
            Bytes({0x48,0x0f,0xa3,0x05});Rip(mask);
            Branch(0x83,fallback_); // JNC: no dormant record in this bucket
        }
        // A fixed-depth decision tree selects RIP-relative immutable
        // records without a second scratch register, stack spill, indirect
        // jump or subscriber scan. Same validation body for every slot.
        auto leaf=[&](size_t slot){
            const auto at=reinterpret_cast<uintptr_t>(&state.slots[slot]);
            const auto id=at+offsetof(Entry,identity);
            const auto token=at+offsetof(Entry,token);
            const auto sleeping=at+offsetof(Entry,sleeping);
            CmpZero(sleeping,true);E();
            Bytes({0x4c,0x3b,r15_?uint8_t{0x3d}:uint8_t{0x35}});
            Rip(id+offsetof(SoleBeforeIdentity,chain));NE();
            Epoch(ep,depth,token);
            Bytes({0x41,0x80,r15_?uint8_t{0x7f}:uint8_t{0x7e},0x71,0});NE();
            Load(0);CmpState(id+offsetof(SoleBeforeIdentity,trampoline));NE();
            Load(8);CmpState(id+offsetof(SoleBeforeIdentity,scripting));NE();
            Load(24);CmpState(id+offsetof(SoleBeforeIdentity,storage));NE();
            Bytes({0x48,0x85,0xc0});E();
            Bytes({0xa8,7});NE();
            Bytes({0x48,0x83,0xc0,8});Branch(0x82,fallback_);
            CmpChain(32);NE();CmpChain(40);Branch(0x87,fallback_);
            AlignedChainWord(40);
            EmptyVector(56,64,72);EmptyVector(88,96,104);
            Load(24);Bytes({0x48,0x8b,0});CmpState(id+offsetof(SoleBeforeIdentity,context));NE();
            Epoch(ep,depth,token);
            // Final sleep authorization read is the decision point.
            CmpZero(sleeping,true);E();
            Bytes({0x39,0xc0});Branch(0x84,sleep_);
        };
        auto tree=[&](auto&& self,size_t lo,size_t hi)->void{
            if(hi-lo==1){leaf(lo);return;}
            const auto mid=(lo+hi)/2;
            Bytes({0x83,0xf8,static_cast<uint8_t>(mid),0x0f,0x83});
            const auto right=code_.size();Dword(0);
            self(self,lo,mid);Fix(right,base_+code_.size());
            self(self,mid,hi);
        };
        tree(tree,0,capacity);
        if(aggregate){
            // All failures in the existing sole path may try the exact
            // sealed aggregate. No-sleepers remains a bounded mask test;
            // all ordinary stock flags are restored on final fallback.
            const auto aggregateStart=base_+code_.size();
            for(auto at:fallback_)Fix(at,aggregateStart);
            fallback_.clear();
            using A=LiveIndividualObserverBinding::AggregateGuardState;
            using C=typename std::remove_cvref_t<decltype(aggregate->slots)>::value_type;
            static_assert(A::BucketCount==64&&std::is_standard_layout_v<C>);
            const auto amask=reinterpret_cast<uintptr_t>(&aggregate->mask);
            CmpZero(amask,true);E();
            Bytes({0x4c,0x89,r15_?uint8_t{0xf8}:uint8_t{0xf0}});
            Bytes({0x48,0xc1,0xe8,8,0x4c,0x31,r15_?uint8_t{0xf8}:uint8_t{0xf0}});
            Bytes({0x48,0xc1,0xe8,4,0x83,0xe0,63});
            Bytes({0x48,0x0f,0xa3,0x05});Rip(amask);Branch(0x83,fallback_);
            auto aggregateLeaf=[&](size_t slot){
                const auto at=reinterpret_cast<uintptr_t>(&aggregate->slots[slot]);
                const auto ready=at+offsetof(C,ready);
                const auto token=at+offsetof(C,token);
                CmpZero(ready,true);E();
                Bytes({0x4c,0x3b,r15_?uint8_t{0x3d}:uint8_t{0x35}});
                Rip(at+offsetof(C,chain));NE();
                Epoch(ep,depth,token);
                Bytes({0x41,0x80,r15_?uint8_t{0x7f}:uint8_t{0x7e},0x71,0});NE();
                Load(0);CmpState(at+offsetof(C,trampoline));NE();
                Load(8);CmpState(at+offsetof(C,scripting));NE();
                Load(24);CmpState(at+offsetof(C,first));NE();
                Bytes({0x48,0x85,0xc0});E();
                Load(32);CmpState(at+offsetof(C,last));NE();
                CmpChain(24);Branch(0x86,fallback_); // last <= first
                CmpChain(40);Branch(0x87,fallback_); // last > capacity
                AlignedChainWord(24);AlignedChainWord(32);AlignedChainWord(40);
                EmptyVector(56,64,72);EmptyVector(88,96,104);
                Epoch(ep,depth,token);
                // Exact live positive count versus final atomic all-asleep
                // authorization. No per-dispatch member scan or lock.
                Load(32);Bytes({0x49,0x2b,ModRM(),24,0x48,0xc1,0xe8,3});
                CmpState(ready);NE();
                Bytes({0x39,0xc0});Branch(0x84,sleep_);
            };
            auto aggregateTree=[&](auto&& self,size_t lo,size_t hi)->void{
                if(hi-lo==1){aggregateLeaf(lo);return;}
                const auto mid=(lo+hi)/2;
                Bytes({0x83,0xf8,static_cast<uint8_t>(mid),0x0f,0x83});
                const auto right=code_.size();Dword(0);
                self(self,lo,mid);Fix(right,base_+code_.size());
                self(self,mid,hi);
            };
            aggregateTree(aggregateTree,0,A::BucketCount);
        }
        const auto empty=base_+code_.size();
        // No unconditional tail interpreted as a Windows x64 epilogue.
        Bytes({0x39,0xc0});Exit(0x84,emptyEdge);
        const auto fallback=base_+code_.size();
        StockCompare();Exit(0x84,activeEdge);Exit(0x85,emptyEdge);
        for(auto at:fallback_)Fix(at,fallback);
        for(auto at:sleep_)Fix(at,empty);
    }
    // Individual Before loop gate for the actual CET 1.37.1 instruction
    // boundary: mov rdi,[rsi]; mov eax,[rdi+0x10]. Chain is in the original
    // stack slot [rsp+0x68]. Both outgoing paths use the original frame.
    // Caller must prove exact loop identity/liveness/unwind and lifetime;
    // this constructor alone does not authorize a live patch.
    template<size_t Capacity>
    StacklessGate(uintptr_t base,const IndividualObserverBindings<Capacity>& bindings,
                  const DispatchEpoch& epoch,uintptr_t activeEdge,uintptr_t nextEdge,
                  uint8_t chainStackOffset=0x68,uintptr_t originalGetter=0,
                  ObserverPhase observerPhase=ObserverPhase::Before,
                  ObserverIterator iterator=ObserverIterator::Rsi)
        :base_(base),r15_(false){
        using Entry=typename IndividualObserverBindings<Capacity>::Entry;
        static_assert(std::is_standard_layout_v<Entry> && sizeof(Entry)<=127 && Capacity<=0x7fffffff);
        constexpr auto id=offsetof(Entry,id);
        constexpr auto chain=id+offsetof(IndividualIdentity,chain);
        constexpr auto context=id+offsetof(IndividualIdentity,context);
        constexpr auto phase=id+offsetof(IndividualIdentity,phase);
        constexpr auto token=offsetof(Entry,token),authorized=offsetof(Entry,sleeping);
        static_assert(authorized<=127&&token<=127&&context<=127&&chain<=127&&phase<=127);
        const auto sleeping=reinterpret_cast<uintptr_t>(&bindings.SleepingWord());
        const auto table=reinterpret_cast<uintptr_t>(bindings.Entries().data());
        const auto ep=reinterpret_cast<uintptr_t>(&epoch.EpochWord());
        const auto depth=reinterpret_cast<uintptr_t>(&epoch.ClearDepthWord());
        // Official CET loads the Context into RDI. The profiler uses RDI
        // for original lifetime flags: never overwrite it on that image.
        if(!originalGetter&&iterator!=ObserverIterator::Rsi)
            throw std::invalid_argument("unsupported stock iterator");
        auto loadContext=[&](bool rcx){
            switch(iterator){
                case ObserverIterator::Rsi: Bytes(rcx?std::initializer_list<uint8_t>{0x48,0x8b,0x0e}:std::initializer_list<uint8_t>{0x48,0x8b,0x06});break;
                case ObserverIterator::Rdi: Bytes(rcx?std::initializer_list<uint8_t>{0x48,0x8b,0x0f}:std::initializer_list<uint8_t>{0x48,0x8b,0x07});break;
                case ObserverIterator::R12: Bytes(rcx?std::initializer_list<uint8_t>{0x49,0x8b,0x0c,0x24}:std::initializer_list<uint8_t>{0x49,0x8b,0x04,0x24});break;
                default:throw std::invalid_argument("unsupported profiler iterator");
            }
        };
        if(!originalGetter)Bytes({0x48,0x8b,0x3e});
        CmpZero(sleeping,true);E();
        CmpZero(depth,true);NE();
        // Actual current chain is protected by the original CET lease.
        // A late GC/Override obligation must retain the complete stock loop.
        Bytes({0x48,0x8b,0x4c,0x24,chainStackOffset});
        Bytes({0x48,0x85,0xc9});E();
        Bytes({0x80,0x79,0x71,0});NE();
        Bytes({0x48,0x8b,0x41,0x58,0x48,0x3b,0x41,0x60});NE();
        Bytes({0x48,0x3b,0x41,0x68});Branch(0x87,fallback_);
        // Same direct-mapped index as IndividualObserverBindings::Index.
        // Phase is a compile-time island property, never a Lua predicate.
        if(originalGetter)loadContext(false);
        else Bytes({0x48,0x89,0xf8});
        Bytes({0x48,0xc1,0xe8,4});
        Bytes({0x48,0x8b,0x4c,0x24,chainStackOffset,0x48,0xc1,0xe9,4,0x48,0x31,0xc8});
        if(originalGetter)loadContext(true);
        else Bytes({0x48,0x89,0xf9});
        Bytes({0x48,0xc1,0xe9,13,0x48,0x31,0xc8});
        if(observerPhase==ObserverPhase::After){
            Bytes({0x35});Dword(0x7f4a7c15u); // low bits of phase hash
        }
        Bytes({0x25});Dword(static_cast<uint32_t>(Capacity-1));
        Bytes({0x48,0x6b,0xc0,static_cast<uint8_t>(sizeof(Entry))});
        Bytes({0x48,0x8d,0x0d});Rip(table);Bytes({0x48,0x01,0xc8});
        // Acquire-published sleep precedes any immutable identity read.
        Bytes({0x48,0x83,0x78,static_cast<uint8_t>(authorized),0});E();
        if(originalGetter){
            loadContext(true);Bytes({0x48,0x39,0x48,static_cast<uint8_t>(context)});NE();
        }else{
            Bytes({0x48,0x39,0x78,static_cast<uint8_t>(context)});NE();
        }
        Bytes({0x48,0x8b,0x4c,0x24,chainStackOffset});
        Bytes({0x48,0x39,0x48,static_cast<uint8_t>(chain)});NE();
        Bytes({0x80,0x78,static_cast<uint8_t>(phase),static_cast<uint8_t>(observerPhase)});NE();
        Bytes({0x48,0x8b,0x0d});Rip(ep);
        Bytes({0x48,0x39,0x48,static_cast<uint8_t>(token)});NE();
        CmpZero(depth,true);NE();
        // Final authorization is the decision point. A completed wake on
        // another thread or in an earlier callback must remain visible.
        Bytes({0x48,0x83,0x78,static_cast<uint8_t>(authorized),0});E();
        // Skip BEFORE any callback temporary or Lua stack object is made.
        // Original iterator advance overwrites flags; conditional tails
        // avoid the Windows x64 epilogue interpretation of a bare JMP.
        Bytes({0x39,0xc0});Exit(0x84,nextEdge);
        const auto fallback=base_+code_.size();
        if(originalGetter){
            // Replay the actual no-argument getter, including its returned
            // RAX and original call ABI. The exception adapter maps this
            // relocated return PC back to the original CET call return.
            Bytes({0xe8});Rip(originalGetter);relocatedReturn_=base_+code_.size();
        }else Bytes({0x8b,0x47,0x10});
        // Flags are overwritten at the independently verified active edge.
        Bytes({0x48,0x39,0xc9});Exit(0x84,activeEdge);
        for(auto at:fallback_)Fix(at,fallback);
    }
    uintptr_t RelocatedReturn()const noexcept{return relocatedReturn_;}
    const std::vector<uint8_t>& Code() const noexcept {return code_;}
};
}
