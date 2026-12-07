// Execute both emitted machine gates in a disposable Windows process.
// The actual CET image is never executed or modified. The entry fixture
// reproduces both chain-register choices and active/empty successor edges.
#define NOMINMAX
#include <windows.h>
#include <intrin.h>
#include "CETStacklessGate.hpp"
#include "CETObserverInvocation.hpp"
#include <array>
#include <iostream>
#include <new>
#include <thread>
#include <algorithm>
#include <chrono>
#include "CETObserverIslands.hpp"
#include <cstdlib>
using namespace gcet::cet_dispatch;
void Check(bool ok,const char* reason){if(!ok){std::cerr<<reason<<"\n";std::abort();}}
struct Chain {
    std::array<std::byte,120> bytes{};
    alignas(8) uintptr_t callback=0x5000;
    void Word(size_t at,uintptr_t v){std::memcpy(bytes.data()+at,&v,8);}
    void Vector(size_t at,uintptr_t first,uintptr_t last,uintptr_t end){
        Word(at+8,first);Word(at+16,last);Word(at+24,end);
    }
    Chain(){Word(0,0x2000);Word(8,0x3000);
        auto first=reinterpret_cast<uintptr_t>(&callback);Vector(16,first,first+8,first+8);}
    SoleBeforeIdentity Identity(){
        return CompiledChainView::Read(reinterpret_cast<uintptr_t>(bytes.data()),bytes,
            [&](uintptr_t at,uintptr_t& v) noexcept{
                if(at!=reinterpret_cast<uintptr_t>(&callback))return false;v=callback;return true;
            });
    }
};
struct Arena {
    uint8_t* p=static_cast<uint8_t*>(VirtualAlloc(nullptr,GuardArena::Bytes,MEM_RESERVE|MEM_COMMIT,PAGE_READWRITE));
    ~Arena(){if(p)VirtualFree(p,0,MEM_RELEASE);}
};
struct Data {
    DispatchEpoch epoch;
    LiveObserverBinding binding{epoch};
    LiveIndividualObserverBinding individual{epoch};
};
using Run=int(*)(const void*);
// Executable Windows x64 fixture for the individual loop. The original
// iterator and callback argument load execute as emitted machine code;
// a C++ callback stands in for the Lua invocation, not the actual CET ASI.
struct MultiData {
    DispatchEpoch epoch;
    IndividualObserverBindings<256> bindings{epoch};
};
struct alignas(16) FakeContext {uint64_t reserved[2]{};uint32_t tag=0;};
static_assert(offsetof(FakeContext,tag)==16);
struct MultiArgs {
    uintptr_t chain=0;
    uintptr_t* begin=nullptr;
    uintptr_t* end=nullptr;
    void (*callback)(MultiArgs*,uintptr_t,uint32_t)=nullptr;
    MultiData* data=nullptr;
    std::array<uint64_t,35> handles{};
    std::array<uint32_t,36> trace{};
    uint64_t calls=0;
    size_t used=0;
    bool record=false,wake=false;
};
static_assert(offsetof(MultiArgs,chain)==0&&offsetof(MultiArgs,begin)==8&&
              offsetof(MultiArgs,end)==16&&offsetof(MultiArgs,callback)==24);
void MultiInvoke(MultiArgs* a,uintptr_t context,uint32_t tag){
    Check(reinterpret_cast<const FakeContext*>(context)->tag==tag,"original argument load changed");
    ++a->calls;
    if(a->record){Check(a->used<a->trace.size(),"trace overflow");a->trace[a->used++]=tag;}
    if(a->wake&&tag==0)Check(a->data->bindings.SetDemand(GetCurrentThreadId(),a->handles[2],true),"same-dispatch wake");
}
void IndividualLoop(ObserverPhase observerPhase=ObserverPhase::Before,
                    ObserverIterator profiledIterator=ObserverIterator::Rsi){
    auto* p=static_cast<uint8_t*>(VirtualAlloc(nullptr,65536,MEM_RESERVE|MEM_COMMIT,PAGE_READWRITE));
    Check(p!=nullptr,"multi-context fixture arena");
    auto* data=new(p+4096) MultiData;
    auto emit=[](uint8_t* at,std::initializer_list<uint8_t> bytes){
        std::copy(bytes.begin(),bytes.end(),at);return at+bytes.size();
    };
    using Dispatch=void(*)(MultiArgs*);
    Dispatch run[4]{};
    for(int i=0;i<4;++i){
        const bool profiled=i>=2,guarded=(i&1)!=0;
        const auto iterator=profiled?profiledIterator:ObserverIterator::Rsi;
        const uint8_t chainSlot=profiled?0x58:0x68;
        auto* e=p+i*1024;auto* loop=e+64;auto* active=e+128;auto* tail=e+192;auto* exit=e+256;
        auto* island=e+320;auto* getter=e+768;auto* fail=e+288;
        emit(fail,{0xcc});
        if(profiled)emit(getter,{0xb8,0x26,0x59,0x41,0x31,0xb9,0x7c,0,0,0,0xc3});
        auto jump=[&](uint8_t* at,uint8_t* dst){*at=0xe9;WriteRelative(at+1,reinterpret_cast<uintptr_t>(dst));};
        // Three saved registers + 128-byte frame preserve Win64 alignment,
        // original stack slot +0x68 and callback home-space.
        auto* b=emit(e,{0x57,0x56,0x53,0x41,0x54,0x41,0x55,0x48,0x81,0xec,0x80,0,0,0,
            0x48,0x89,0xcb,0x48,0x8b,0x03,0x48,0x89,0x44,0x24,chainSlot});
        if(iterator==ObserverIterator::Rdi)b=emit(b,{0x48,0x8b,0x7b,0x08});
        else if(iterator==ObserverIterator::R12)b=emit(b,{0x4c,0x8b,0x63,0x08});
        else b=emit(b,{0x48,0x8b,0x73,0x08});
        b=emit(b,{0x48,0x8b,0x43,0x10,0x48,0x89,0x44,0x24,0x70});
        if(iterator==ObserverIterator::Rdi)b=emit(b,{0x48,0x39,0xc7});
        else if(iterator==ObserverIterator::R12)b=emit(b,{0x49,0x39,0xc4});
        else b=emit(b,{0x48,0x39,0xc6});
        b=emit(b,{0x0f,0x84,0,0,0,0});
        WriteRelative(b-4,reinterpret_cast<uintptr_t>(exit));
        if(profiled)b=emit(b,{iterator==ObserverIterator::Rdi?uint8_t{0xbe}:uint8_t{0xbf},0x78,0x56,0x34,0x12}); // original nonvolatile lifetime flags
        jump(b,loop);
        if(!guarded){
            if(profiled){auto* x=emit(loop,{0xe8,0,0,0,0});WriteRelative(x-4,reinterpret_cast<uintptr_t>(getter));jump(x,active);}
            else{auto* x=emit(loop,{0x48,0x8b,0x3e,0x8b,0x47,0x10});jump(x,active);}
        }else{
            jump(loop,island);
            StacklessGate gate(reinterpret_cast<uintptr_t>(island),data->bindings,data->epoch,
                reinterpret_cast<uintptr_t>(active),reinterpret_cast<uintptr_t>(tail),chainSlot,
                profiled?reinterpret_cast<uintptr_t>(getter):0,observerPhase,iterator);
            Check(gate.Code().size()<448,"individual gate capacity");
            Check(bool(gate.RelocatedReturn())==profiled,"relocated getter return identity");
            std::memcpy(island,gate.Code().data(),gate.Code().size());
            std::cout<<"Individual "<<(profiled?"profiled":"official")<<" guard bytes="<<gate.Code().size()<<"\n";
        }
        // Actual machine call only when the individual gate admits it.
        if(profiled){
            b=emit(active,{0x3d,0x26,0x59,0x41,0x31,0x0f,0x85,0,0,0,0});
            WriteRelative(b-4,reinterpret_cast<uintptr_t>(fail)); // original getter RAX preserved
            if(iterator==ObserverIterator::Rdi)b=emit(b,{0x48,0x8b,0x17});
            else if(iterator==ObserverIterator::R12)b=emit(b,{0x49,0x8b,0x14,0x24});
            else b=emit(b,{0x48,0x8b,0x16});
            b=emit(b,{0x44,0x8b,0x42,0x10,0x48,0x89,0xd9,0xff,0x53,0x18});
        }else b=emit(active,{0x48,0x89,0xd9,0x48,0x89,0xfa,0x41,0x89,0xc0,0xff,0x53,0x18});
        jump(b,tail);
        b=tail;
        if(profiled){
            b=emit(b,{0x81,iterator==ObserverIterator::Rdi?uint8_t{0xfe}:uint8_t{0xff},0x78,0x56,0x34,0x12,0x0f,0x85,0,0,0,0});
            WriteRelative(b-4,reinterpret_cast<uintptr_t>(fail)); // RDI untouched on both edges
        }
        if(iterator==ObserverIterator::Rdi)b=emit(b,{0x48,0x83,0xc7,0x08,0x48,0x3b,0x7c,0x24,0x70});
        else if(iterator==ObserverIterator::R12)b=emit(b,{0x49,0x83,0xc4,0x08,0x4c,0x3b,0x64,0x24,0x70});
        else b=emit(b,{0x48,0x83,0xc6,0x08,0x48,0x3b,0x74,0x24,0x70});
        b=emit(b,{0x0f,0x85,0,0,0,0});
        WriteRelative(b-4,reinterpret_cast<uintptr_t>(loop));jump(b,exit);
        emit(exit,{0x48,0x81,0xc4,0x80,0,0,0,0x41,0x5d,0x41,0x5c,0x5b,0x5e,0x5f,0xc3});
        run[i]=reinterpret_cast<Dispatch>(e);
    }
    DWORD old=0;Check(VirtualProtect(p,4096,PAGE_EXECUTE_READ,&old)!=0,"individual RX code");
    Check(FlushInstructionCache(GetCurrentProcess(),p,4096)!=0,"individual flush");
    std::array<FakeContext,36> contexts{};
    std::array<uintptr_t,36> pointers{};
    Chain chainFixture,foreignFixture;
    MultiArgs a;a.chain=reinterpret_cast<uintptr_t>(chainFixture.bytes.data());a.begin=pointers.data();a.end=a.begin+pointers.size();
    chainFixture.Vector(observerPhase==ObserverPhase::After?48:16,reinterpret_cast<uintptr_t>(a.begin),reinterpret_cast<uintptr_t>(a.end),reinterpret_cast<uintptr_t>(a.end));
    a.data=data;a.callback=&MultiInvoke;
    const auto thread=GetCurrentThreadId();
    for(size_t i=0;i<35;++i){
        contexts[i].tag=static_cast<uint32_t>(i);
        auto id=IndividualIdentity{a.chain,reinterpret_cast<uintptr_t>(&contexts[i]),observerPhase};
        a.handles[i]=data->bindings.Bind(thread,data->epoch.Current(),id);
        Check(a.handles[i]!=0,"individual distinct live storage");
        pointers[i+(i>=1?1:0)]=id.context;
    }
    contexts[35].tag=99;pointers[1]=reinterpret_cast<uintptr_t>(&contexts[35]);
    a.record=true;run[0](&a);
    Check(a.used==36&&a.trace[0]==0&&a.trace[1]==99&&a.trace[3]==2,"original loop order");
    a.used=0;a.calls=0;
    for(auto handle:a.handles)Check(data->bindings.SetDemand(thread,handle,false),"sleep all");
    Check(data->bindings.SetDemand(thread,a.handles[0],true),"wake first");
    a.wake=true;run[1](&a);
    Check(a.calls==3&&a.used==3&&a.trace[0]==0&&a.trace[1]==99&&a.trace[2]==2,
          "emitted mixed-context skip/order/immediate wake");
    a.wake=false;a.record=true;a.calls=0;a.used=0;
    // Run the actual emitted loop on a different dispatch thread, then
    // revoke one authorization from that thread and observe it on main.
    std::thread mixedThread([&]{
        run[1](&a);
        Check(a.calls==3&&a.used==3&&a.trace[0]==0&&a.trace[1]==99&&a.trace[2]==2,"cross-thread emitted individual skip/order");
        Check(data->bindings.SetDemand(GetCurrentThreadId(),a.handles[3],true),"cross-thread emitted individual wake");
    });mixedThread.join();
    a.calls=0;a.used=0;run[1](&a);
    Check(a.calls==4&&a.used==4&&a.trace[3]==3,"completed individual wake reaches machine gate");
    a.record=false;a.calls=0;
    // Foreign chain using the same pointers still executes every callback.
    auto chain=a.chain;a.chain=reinterpret_cast<uintptr_t>(foreignFixture.bytes.data());run[1](&a);
    Check(a.calls==36,"foreign chain identity");
    a.chain=chain;a.calls=0;
    // Same emitted lookup, different exact stock replay and frame slot.
    for(auto h:a.handles)Check(data->bindings.SetDemand(thread,h,false),"profiled sleep all");
    Check(data->bindings.SetDemand(thread,a.handles[0],true),"profiled wake first");
    a.record=true;a.wake=true;a.used=0;run[3](&a);
    Check(a.calls==3&&a.used==3&&a.trace[0]==0&&a.trace[1]==99&&a.trace[2]==2,"profiled mixed same-dispatch order");
    a.record=false;a.wake=false;a.calls=0;
    if(observerPhase==ObserverPhase::After){
        // An original function runs between the Before and After phases.
        // Its completed wake must be visible to the emitted After loop.
        for(auto h:a.handles)Check(data->bindings.SetDemand(thread,h,false),"After idle");
        auto original=[&]{Check(data->bindings.SetDemand(thread,a.handles[4],true),"original function wakes After");};
        original();a.record=true;a.used=0;run[1](&a);
        Check(a.calls==2&&a.trace[0]==99&&a.trace[1]==4,"After sees original-function wake and foreign observer");
        a.calls=0;a.used=0;run[3](&a);
        Check(a.calls==2&&a.trace[0]==99&&a.trace[1]==4,"profiled After sees original wake");
        a.record=false;a.calls=0;
        // Same chain/context in the opposite phase is not authorization.
        Check(!data->bindings.CanSkip(thread,{a.chain,reinterpret_cast<uintptr_t>(&contexts[0]),ObserverPhase::Before}),"phase identity");
    }
    chainFixture.bytes[CompiledChainView::GC]=std::byte{1};
    run[1](&a);run[3](&a);Check(a.calls==72,"late GC obligation keeps all callbacks");
    chainFixture.bytes[CompiledChainView::GC]=std::byte{0};a.calls=0;
    chainFixture.Vector(80,0x8000,0x8008,0x8010);
    run[1](&a);run[3](&a);Check(a.calls==72,"late Override keeps all callbacks");
    chainFixture.Vector(80,0,0,0);a.calls=0;
    run[2](&a);Check(a.calls==36,"profiled stock replay callback count");
    a.calls=0;
    {DispatchEpoch::Invalidation invalidate(data->epoch);run[1](&a);run[3](&a);}
    Check(a.calls==72,"invalid epoch stock execution on both layouts");
    for(size_t i=0;i<35;++i){
        a.handles[i]=data->bindings.Bind(thread,data->epoch.Current(),
            {a.chain,reinterpret_cast<uintptr_t>(&contexts[i]),observerPhase});
        Check(a.handles[i]!=0,"new epoch bind");
    }
    // Report CPU cost, never make wall-clock timing a CI pass threshold.
    // Both paths invoke the same no-allocation C++ callback. The second
    // measurement includes the full identity lookup on a foreign chain.
    constexpr size_t passes=20000;
    auto measure=[&](Dispatch fn){
        const auto before=a.calls;const auto start=std::chrono::steady_clock::now();
        for(size_t i=0;i<passes;++i)fn(&a);
        const auto elapsed=std::chrono::duration<double,std::nano>(std::chrono::steady_clock::now()-start).count();
        Check(a.calls-before==passes*36,"all-active benchmark callback count");
        return elapsed/(passes*36);
    };
    std::array<double,5> stock{},guard{},lookup{};
    for(size_t i=0;i<stock.size();++i){
        stock[i]=measure(run[0]);guard[i]=measure(run[1]);
    }
    Check(data->bindings.SetDemand(thread,a.handles[0],false),"one dormant entry");
    a.chain=reinterpret_cast<uintptr_t>(foreignFixture.bytes.data());
    for(auto& value:lookup)value=measure(run[1]);
    std::sort(stock.begin(),stock.end());std::sort(guard.begin(),guard.end());std::sort(lookup.begin(),lookup.end());
    std::cout<<"Individual guard synthetic ns/slot: stock="<<stock[2]
        <<", no sleepers="<<guard[2]<<", unknown chain with sleeper="<<lookup[2]<<"\n";
    std::cout<<"Both emitted individual guards: 36 -> 3 callback invocations, shared marshalling not eliminated (synthetic fixture) PASS\n";
    data->~MultiData();VirtualFree(p,0,MEM_RELEASE);
}
struct ColdProbeArgs {
    uintptr_t image,chain;
    BeforeInvocationFrame frame;
    BeforeFrameResult result{};
};
__declspec(noinline) uintptr_t ColdProbe(ColdProbeArgs* a){
    a->result=CaptureBeforeInvocation(a->image,a->frame,a->chain);
    return a->result.iterator;
}
void ColdInvocationFrame(ObserverIterator iterator=ObserverIterator::Rsi){
    auto* p=static_cast<uint8_t*>(VirtualAlloc(nullptr,4096,MEM_RESERVE|MEM_COMMIT,PAGE_READWRITE));
    Check(p!=nullptr,"cold frame arena");
    // Preserve RSI, allocate actual Win64 shadow space + chain slot.
    // RCX=chain, RDX=iterator, R8=probe. Call into real C++ unwinder.
    uint8_t code[]={0x40,0x56,0x48,0x83,0xec,0x30,
        0x48,0x8b,0xf2,0x48,0x89,0x4c,0x24,0x28,0x49,0x8b,0xc8,
        0x48,0xb8,0,0,0,0,0,0,0,0,0xff,0xd0,
        0x48,0x83,0xc4,0x30,0x40,0x5e,0xc3};
    uint8_t reg=6;
    if(iterator==ObserverIterator::Rdi){code[1]=0x57;code[8]=0xfa;code[34]=0x5f;reg=7;}
    if(iterator==ObserverIterator::R12){code[0]=0x41;code[1]=0x54;code[6]=0x4c;code[8]=0xe2;code[33]=0x41;code[34]=0x5c;reg=12;}
    std::memcpy(p,code,sizeof(code));
    const auto fn=reinterpret_cast<uintptr_t>(&ColdProbe);
    std::memcpy(p+19,&fn,8);
    // UWOP_ALLOC_SMALL 48; UWOP_PUSH_NONVOL RSI. Both prologue ops proved.
    const uint8_t unwind[]={1,6,2,0,6,0x52,2,static_cast<uint8_t>(reg<<4)};
    std::memcpy(p+128,unwind,sizeof(unwind));
    RUNTIME_FUNCTION function{0,static_cast<DWORD>(sizeof(code)),128};
    DWORD old=0;Check(VirtualProtect(p,4096,PAGE_EXECUTE_READ,&old)!=0,"cold frame RX");
    Check(FlushInstructionCache(GetCurrentProcess(),p,4096)!=0,"cold frame flush");
    Check(RtlAddFunctionTable(&function,1,reinterpret_cast<DWORD64>(p))!=0,"cold frame unwind table");
    using Invoke=uintptr_t(*)(uintptr_t,uintptr_t,ColdProbeArgs*);
    auto invoke=reinterpret_cast<Invoke>(p);
    ColdProbeArgs a{reinterpret_cast<uintptr_t>(p),0x1000,{0,static_cast<uint32_t>(sizeof(code)),128,0x28,{29,29},iterator}};
    Check(invoke(0x1000,0x4008,&a)==0x4008&&a.result.status==BeforeFrameStatus::Found,"actual unwind recovers iterator and saved chain");
    Check(invoke(0x2000,0x4008,&a)==0&&a.result.status==BeforeFrameStatus::WrongChain,"wrong innermost chain refused");
    a.frame.returns={30,30};
    Check(invoke(0x1000,0x4008,&a)==0&&a.result.status==BeforeFrameStatus::WrongInvocation,"unapproved return address refused");
    a.frame.returns={29,29};a.frame.unwind=132;
    Check(invoke(0x1000,0x4008,&a)==0&&a.result.status==BeforeFrameStatus::UnsupportedFrame,"foreign unwind layout refused");
    Check(RtlDeleteFunctionTable(&function)!=0,"cold frame unwind retirement");
    VirtualFree(p,0,MEM_RELEASE);
    std::cout<<"Cold real Windows unwind: exact iterator, chain, invocation and frame refusal PASS\n";
}
void ObserverSiteTransaction(){
    auto* p=static_cast<uint8_t*>(VirtualAlloc(nullptr,4096,MEM_RESERVE|MEM_COMMIT,PAGE_READWRITE));
    Check(p!=nullptr,"six-site transaction arena");
    std::array<GuardEdit,7> edits{};
    for(size_t i=0;i<edits.size();++i){
        auto& edit=edits[i];
        edit.address=p+32*i;
        edit.stock={0x90,0x90,0x90,0x90,0x90,0x90,0x90,0x90,0x90,0x90,0x90};
        edit.length=i<2?11:i>=5?6:5;
        edit.installed=Redirect(reinterpret_cast<uintptr_t>(edit.address),reinterpret_cast<uintptr_t>(p+512));
        std::memcpy(edit.address,edit.stock.data(),edit.stock.size());
    }
    p[512]=0xc3;
    DWORD old=0;Check(VirtualProtect(p,4096,PAGE_EXECUTE_READ,&old)!=0,"six-site RX");
    SRWLOCK owner=SRWLOCK_INIT;
    GuardTransaction<7> tx(&owner,p,MEM_PRIVATE,edits);
    auto all=[&](bool installed){
        for(const auto& edit:edits)
            if(std::memcmp(edit.address,(installed?edit.installed:edit.stock).data(),edit.length)!=0)return false;
        return true;
    };
    {
        ExistingMutexLease lease(&owner);
        Check(static_cast<bool>(lease),"six-site existing CET-shaped lease");
        Check(tx.Change(lease,true,5)==GuardResult::RolledBack&&all(false),"sixth-site attach rollback restores prior five");
        Check(tx.Change(lease,true,6)==GuardResult::RolledBack&&all(false),"seventh-site attach rollback restores prior six");
        Check(tx.Change(lease,true)==GuardResult::Success&&all(true),"seven-site install");
        Check(tx.Change(lease,false,5)==GuardResult::RolledBack&&all(true),"sixth-site restore rollback retains complete transaction");
        Check(tx.Change(lease,false,6)==GuardResult::RolledBack&&all(true),"seventh-site restore rollback retains complete transaction");
        Check(tx.Change(lease,false)==GuardResult::Success&&all(false)&&!tx.MustRetain(),"seven-site exact restoration");
    }
    VirtualFree(p,0,MEM_RELEASE);
    std::cout<<"Seven-site original-owner transaction rollback and exact restoration PASS\\n";
}
int main(){
    ObserverSiteTransaction();
    ColdInvocationFrame();
    IndividualLoop();
    IndividualLoop(ObserverPhase::After);
    ColdInvocationFrame(ObserverIterator::Rdi);
    ColdInvocationFrame(ObserverIterator::R12);
    IndividualLoop(ObserverPhase::Before,ObserverIterator::Rdi);
    IndividualLoop(ObserverPhase::After,ObserverIterator::R12);
    Check(__readgsqword(0x48)==GetCurrentThreadId(),"TEB owner thread identity");
    Arena a;Check(a.p!=nullptr,"allocate research gate arena");
    auto* d=new(a.p+GuardArena::CodeBytes) Data;
    // Fixture prologue: push preserved chain register; mov r14/r15,rcx;
    // jmp island. Active successor tests the original cmp flags (ZF=1).
    // Empty successor overwrites flags as in CET and returns 2.
    Run runs[2]{};
    for(int i=0;i<2;++i){
        bool r15=i==1;
        auto* entry=a.p+i*GuardArena::GateStride;
        uint8_t prologue[]={0x41,r15?uint8_t{0x57}:uint8_t{0x56},
                            0x49,0x89,r15?uint8_t{0xcf}:uint8_t{0xce},
                            0xe9,0,0,0,0};
        // island at +128; jump displacement from end of prologue.
        int32_t displacement=128-sizeof(prologue);
        std::memcpy(prologue+6,&displacement,4);std::memcpy(entry,prologue,sizeof(prologue));
        uint8_t active[]={0x0f,0x94,0xc0,0x0f,0xb6,0xc0,0x41,r15?uint8_t{0x5f}:uint8_t{0x5e},0xc3};
        uint8_t empty[]={0xb8,2,0,0,0,0x41,r15?uint8_t{0x5f}:uint8_t{0x5e},0xc3};
        std::memcpy(entry+32,active,sizeof(active));std::memcpy(entry+64,empty,sizeof(empty));
        StacklessGate gate(reinterpret_cast<uintptr_t>(entry+128),r15,d->binding.Guard(),d->epoch,
            reinterpret_cast<uintptr_t>(entry+32),reinterpret_cast<uintptr_t>(entry+64),&d->individual.AggregateGuard());
        Check(gate.Code().size()<GuardArena::GateStride-128,"gate fixture overflow");
        std::memcpy(entry+128,gate.Code().data(),gate.Code().size());
        std::cout<<"Stackless gate "<<(r15?"r15":"r14")<<" bytes="<<gate.Code().size()<<"\n";
        runs[i]=reinterpret_cast<Run>(entry);
    }
    DWORD old=0;Check(VirtualProtect(a.p,GuardArena::CodeBytes,PAGE_EXECUTE_READ,&old)!=0,"W^X code page");
    Check(FlushInstructionCache(GetCurrentProcess(),a.p,GuardArena::CodeBytes)!=0,"flush fixture");
    alignas(8) Chain f;alignas(8) Chain foreign;
    const auto thread=GetCurrentThreadId();
    auto verify=[&](Chain& chain,int expected,const char* reason){
        for(auto run:runs)Check(run(chain.bytes.data())==expected,reason);
    };
    verify(f,1,"no binding must preserve stock active");
    f.bytes[112]=std::byte{1};verify(f,2,"stock empty always wins");f.bytes[112]=std::byte{0};
    auto id=f.Identity();Check(static_cast<bool>(id),"fixture membership");
    auto handle=d->binding.Bind(thread,d->epoch.Current(),id);
    Check(handle!=0,"bind");verify(f,1,"new binding starts active");
    Check(d->binding.SetDemand(thread,handle,false),"sleep");
    verify(f,2,"dormant bypass");verify(foreign,1,"unmanaged chain");
    std::array<Chain,128> extra{};
    Chain* second=nullptr;
    for(auto& x:extra)if(LiveObserverBinding::Index(x.Identity().chain)!=LiveObserverBinding::Index(id.chain)){second=&x;break;}
    Check(second!=nullptr,"distinct second actual gate bucket");
    const auto secondHandle=d->binding.Bind(thread,d->epoch.Current(),second->Identity());
    Check(secondHandle&&secondHandle!=handle&&d->binding.SetDemand(thread,secondHandle,false),"independent second target");
    verify(*second,2,"second dormant target");
    Check(d->binding.SetDemand(thread,handle,true),"wake only first target");
    verify(f,1,"first active");verify(*second,2,"second still asleep");
    Check(d->binding.SetDemand(thread,handle,false),"sleep first again");
    Check(d->binding.Release(thread,secondHandle),"release only second");
    verify(*second,1,"released second stock");verify(f,2,"first unaffected");
    f.bytes[113]=std::byte{1};verify(f,1,"GC obligation");f.bytes[113]=std::byte{0};
    f.Word(32,id.storage+16);f.Word(40,id.storage+16);verify(f,1,"mixed Before");
    f.Word(32,id.storage+8);f.Word(40,id.storage+8);
    f.Vector(48,0x6000,0x6008,0x6010);verify(f,1,"After");
    f.Vector(48,0x6000,0x6000,0x6010);verify(f,2,"allocated empty After");
    f.Vector(48,0,0,8);verify(f,1,"malformed After capacity");f.Vector(48,0,0,0);
    f.Vector(80,0x7000,0x7008,0x7010);verify(f,1,"Override");f.Vector(80,0,0,0);
    f.callback+=8;verify(f,1,"different Context");f.callback-=8;
    f.Word(24,0x8000);verify(f,1,"unknown vector storage must not dereference");f.Word(24,id.storage);
    f.Word(0,0x9000);verify(f,1,"different trampoline");f.Word(0,id.trampoline);
    std::thread other([&]{
        Check(__readgsqword(0x48)==GetCurrentThreadId(),"foreign TEB identity");
        verify(f,2,"exact dormant chain on callback thread");
        verify(foreign,1,"unmanaged chain on callback thread");
        Check(d->binding.SetDemand(GetCurrentThreadId(),handle,true),"cross-thread wake");
        verify(f,1,"callback thread sees own wake");
    });other.join();
    verify(f,1,"preparation thread sees completed cross-thread wake");
    Check(d->binding.SetDemand(thread,handle,false),"sleep again");verify(f,2,"immediate sleep");
    {DispatchEpoch::Invalidation clear(d->epoch);verify(f,1,"Clear in progress");}
    verify(f,1,"pointer reuse after Clear");
    auto next=d->binding.Bind(thread,d->epoch.Current(),id);
    Check(next&&next!=handle,"new handle");verify(f,1,"rebound active");
    Check(!d->binding.SetDemand(thread,handle,false),"stale transition");
    Check(d->binding.SetDemand(thread,next,false),"new sleep");verify(f,2,"new sleep executes");
    Check(d->binding.Release(thread,next),"release");verify(f,1,"released fallback");
    // Actual emitted pre-marshalling guards: two independent managed
    // contexts, exact cold seal, foreign append and original obligations.
    alignas(8) Chain mixed;
    std::array<uintptr_t,3> members{0x4000,0x4010,0x4020};
    const auto first=reinterpret_cast<uintptr_t>(members.data());
    mixed.Vector(16,first,first+16,first+24);
    auto view=CompiledChainView::ReadBefore(reinterpret_cast<uintptr_t>(mixed.bytes.data()),mixed.bytes);
    auto reader=[&](uintptr_t at,uintptr_t& value)noexcept{
        if(at<first||at>=first+24||(at&7))return false;
        value=members[(at-first)/8];return true;
    };
    auto ha=d->individual.Bind(thread,d->epoch.Current(),{view.chain,members[0],ObserverPhase::Before});
    Check(ha&&!d->individual.SealBefore(view,reader),"foreign member cannot seal");verify(mixed,1,"foreign stock");
    auto hb=d->individual.Bind(thread,d->epoch.Current(),{view.chain,members[1],ObserverPhase::Before});
    Check(hb&&d->individual.SealBefore(view,reader),"exact full mixed membership");
    Check(d->individual.SetDemand(thread,ha,false),"first mixed sleep");verify(mixed,1,"active neighbor");
    Check(d->individual.SetDemand(thread,hb,false),"second mixed sleep");verify(mixed,2,"both managed asleep before marshalling");
    mixed.Vector(16,first,first+24,first+24);verify(mixed,1,"foreign append stock");
    mixed.Vector(16,first,first+16,first+24);
    mixed.Vector(48,0x6000,0x6008,0x6010);verify(mixed,1,"mixed After stock");mixed.Vector(48,0,0,0);
    mixed.Vector(80,0x7000,0x7008,0x7010);verify(mixed,1,"mixed Override stock");mixed.Vector(80,0,0,0);
    mixed.bytes[113]=std::byte{1};verify(mixed,1,"mixed GC stock");mixed.bytes[113]=std::byte{0};
    mixed.Word(0,0x9000);verify(mixed,1,"mixed foreign trampoline stock");mixed.Word(0,view.trampoline);
    mixed.Vector(16,first+8,first+24,first+24);verify(mixed,1,"changed vector storage stock");
    mixed.Vector(16,first,first+16,first+24);
    std::thread wakeMixed([&]{Check(d->individual.SetDemand(GetCurrentThreadId(),hb,true),"cross-thread mixed wake");});
    wakeMixed.join();verify(mixed,1,"completed wake revokes whole bypass");
    Check(d->individual.SetDemand(thread,hb,false),"mixed sleep");verify(mixed,2,"mixed sleep again");
    Check(d->individual.Release(thread,ha),"mixed release");verify(mixed,1,"released mixed stock");
    {DispatchEpoch::Invalidation clear(d->epoch);verify(mixed,1,"mixed Clear stock");}
    d->~Data();
    std::cout<<"Both emitted x64 stackless guards: stock, dormant, wake, foreign, GC, reload PASS\n";
}
