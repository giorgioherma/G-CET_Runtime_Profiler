#define NOMINMAX
#include "CETLiveObserver.hpp"
#include "CrashCheckpoint.hpp"
#include "CETDispatchIdentity.hpp"
#include "CETGuardTransaction.hpp"
#include "CETStacklessGate.hpp"
#include "CETObserverIslands.hpp"
#include "CETObserverInvocation.hpp"
#include "CETObserverRequests.hpp"
#include <windows.h>
#include <atomic>
#include <array>
#include <vector>
#include <memory>
#include <filesystem>
#include <limits>
#include <cstring>
#include <cstdio>
#include <exception>
#include <mutex>

namespace gcet::cet_dispatch {
namespace {
using ExecuteFn=bool (*)(const void*,void*,void*,void*,void*,void*,void*,void*,char*,uint8_t);
struct ModuleRef {
    HMODULE h=nullptr;
    ~ModuleRef(){if(h)FreeLibrary(h);}
};
struct Discovery {std::atomic<uint8_t> armed{0};std::atomic<uint64_t> names{0};};
using Request=ObserverRequests<>::Request;
constexpr uint64_t IndividualHandleBit=uint64_t{1}<<30;
static_assert(sizeof(Discovery)<=GuardArena::Bytes-GuardArena::DiscoveryOffset);
static_assert(sizeof(std::atomic<uint8_t>)==1&&std::atomic<uint8_t>::is_always_lock_free);
struct Session {
    ModuleRef cet,self;
    const DispatchImageLayout* layout=nullptr;
    uintptr_t root=0;
    std::mutex requestsLock;
    ObserverRequests<> requests;
    void* mutex=nullptr;
    ExecuteFn execute=nullptr;
    std::unique_ptr<GuardArena> arena;
    Discovery* discovery=nullptr;
    std::unique_ptr<GuardTransaction<7>> patches;
    std::atomic<unsigned> scopes{0},handlers{0};
    std::atomic<bool> retiring{false};
};
std::atomic<Session*> session{nullptr};
std::atomic<ExecuteFn> originalEntry{nullptr};
std::atomic<bool> closed{false};
// Control-only serialization. Never acquired by a dispatcher, callback
// scope, demand transition, or exception handler.
SRWLOCK lifecycle=SRWLOCK_INIT;
thread_local const void* currentChain=nullptr;
thread_local char observerStatus[256]="not-attempted";
thread_local const char* discoveryStatus="no eligible ExecuteChain entry";
void Status(const char* message)noexcept{
    std::snprintf(observerStatus,sizeof(observerStatus),"%s",message);
}
bool Refuse(const char* message)noexcept{Status(message);return false;}
bool ImageRefusal(const ProbeDetail& detail,Identity identity)noexcept{
    std::snprintf(observerStatus,sizeof(observerStatus),
        "image-refused code=%d stage=%s rva=0x%x offset=0x%x error=%u expected=%02x actual=%02x",
        static_cast<int>(identity),detail.stage,detail.rva,detail.offset,detail.error,
        static_cast<unsigned>(detail.expected),static_cast<unsigned>(detail.actual));
    return false;
}

template<class T> bool Read(uintptr_t p,T& value) noexcept {
    SIZE_T read=0;
    return p&&p<=UINTPTR_MAX-sizeof(T)&&
           ReadProcessMemory(GetCurrentProcess(),reinterpret_cast<void*>(p),&value,sizeof(T),&read)&&read==sizeof(T);
}
bool Root(Session& s) noexcept {
    const auto base=reinterpret_cast<uintptr_t>(s.cet.h);
    uintptr_t value=0;
    return s.layout&&InspectOwnerSnapshot(s.cet.h,s.layout->kind)==OwnerStatus::ReadySnapshot&&
           Read(base+s.layout->rootSlot,value)&&value==s.root;
}
template<class Identity>
bool Target(Session& s,const Identity& id,uintptr_t& parent,uint64_t& name)noexcept {
    if(!id||id.scripting!=s.root+OwnerLayout::ScriptingOffset)return false;
    return ReadTrampolineTarget(s.layout->kind,id.trampoline,parent,name,
        [](uintptr_t address,auto& value) noexcept{return Read(address,value);});
}
// All request operations are cold and serialized; never hold this lock
// across original CET execution or an exclusive CET lease acquisition.
void RefreshDiscovery(Session& s)noexcept{
    uint64_t mask=0;
    if(s.arena->Epoch().Current()&&!s.retiring&&!closed){
        for(const auto& r:s.requests)if(r.Pending())mask|=uint64_t{1}<<(r.name&63);
    }
    s.discovery->names.store(mask,std::memory_order_release);
    s.discovery->armed.store(mask?1:0,std::memory_order_release);
}
bool AddRequest(Session& s,uintptr_t parent,uint64_t name,bool ticketed,int32_t& ticket,bool after)noexcept{
    std::lock_guard lock(s.requestsLock);
    if(s.retiring||closed||!s.arena->Epoch().Current())return false;
    auto* r=s.requests.Add(parent,name,ticketed,after);
    if(!r)return false;
    ticket=r->ticket;RefreshDiscovery(s);return true;
}
SoleBeforeIdentity Chain(const void* chain)noexcept {
    std::array<std::byte,CompiledChainView::Size> bytes{};
    if(!Read(reinterpret_cast<uintptr_t>(chain),bytes))return {};
    return CompiledChainView::Read(reinterpret_cast<uintptr_t>(chain),bytes,
                                  [](uintptr_t at,uintptr_t& out)noexcept{return Read(at,out);});
}
BeforeChainIdentity ObserverChain(const void* chain,ObserverPhase phase=ObserverPhase::Before)noexcept{
    std::array<std::byte,CompiledChainView::Size> bytes{};
    if(!Read(reinterpret_cast<uintptr_t>(chain),bytes))return {};
    return CompiledChainView::ReadPhase(reinterpret_cast<uintptr_t>(chain),bytes,phase);
}
// Cold exact context discovery for BOTH sole and mixed membership. Unknown/JIT frames or a foreign
// invocation refuse; never guess a Context from target or vector count.
uintptr_t ResolveInvocationObserver(Session& s,const void* chain,uintptr_t expectedParent,uint64_t expectedName,
                             uintptr_t& parent,uint64_t& name,ObserverPhase phase,
                             const SoleBeforeIdentity* sole=nullptr)noexcept{
    const bool after=phase==ObserverPhase::After;
    const auto view=ObserverChain(chain,phase);
    if(!Target(s,view,parent,name)||(expectedParent&&(parent!=expectedParent||name!=expectedName))){
        Status(after?"mixed-after-target-refused":"mixed-before-target-refused");return 0;
    }
    const auto* frame=after?AfterFrame(s.layout->kind):BeforeFrame(s.layout->kind);
    if(!frame){Status(after?"mixed-after-frame-layout-refused":"mixed-before-frame-layout-refused");return 0;}
    const auto found=CaptureBeforeInvocation(reinterpret_cast<uintptr_t>(s.cet.h),*frame,view.chain);
    if(found.status!=BeforeFrameStatus::Found){
        std::snprintf(observerStatus,sizeof(observerStatus),"mixed-%s-frame-refused code=%u",
                      after?"after":"before",static_cast<unsigned>(found.status));return 0;
    }
    const auto context=CompiledChainView::ReadInvocationContext(view,found.iterator,sole,
        [](uintptr_t address,uintptr_t& value)noexcept{return Read(address,value);});
    if(!context)Status(after?"mixed-after-iterator-refused":"mixed-before-iterator-refused");
    return context;
}
bool SetBindingDemand(Session& s,uint64_t h,bool active)noexcept{
    if(h&IndividualHandleBit)
        return s.arena->Individual().SetDemand(GetCurrentThreadId(),h&~IndividualHandleBit,active);
    return s.arena->Binding().SetDemand(GetCurrentThreadId(),h,active);
}
bool ReleaseBinding(Session& s,uint64_t h)noexcept{
    if(h&IndividualHandleBit)
        return s.arena->Individual().Release(GetCurrentThreadId(),h&~IndividualHandleBit);
    return s.arena->Binding().Release(GetCurrentThreadId(),h);
}
// Keep C++ mutex RAII in a separate function from the Windows SEH
// callback scope. MSVC /EHsc rejects destructible locals in __try.
bool PendingTarget(Session& s,uintptr_t parent,uint64_t name)noexcept{
    std::lock_guard requests(s.requestsLock);
    return s.requests.PendingTarget(parent,name)&&s.arena->Epoch().Current();
}
// The two callsites execute with the original shared SRW ownership.
// The tail enters here only during discovery; no copied CET prologue.
bool ExecuteScope(const void* chain,void* lock,void* context,void* args,void* result,
                  void* out,void* stack,void* frame,char* code,uint8_t parameter){
    const auto original=originalEntry.load(std::memory_order_acquire);
    auto* s=session.load(std::memory_order_acquire);
    if(!s||s->retiring.load(std::memory_order_acquire)||
       !s->discovery->armed.load(std::memory_order_acquire))
        return original(chain,lock,context,args,result,out,stack,frame,code,parameter);
    // Only the existing armed discovery path reaches here; no extra reads
    // or logging in ordinary OnAction dispatch.
    const auto id=Chain(chain);
    uintptr_t parent=0;uint64_t name=0;
    if(!(id?Target(*s,id,parent,name):
         (Target(*s,ObserverChain(chain),parent,name)||Target(*s,ObserverChain(chain,ObserverPhase::After),parent,name)))){
        discoveryStatus="target RTTI or scripting identity mismatch";
        return original(chain,lock,context,args,result,out,stack,frame,code,parameter);
    }
    if(!PendingTarget(*s,parent,name))
        return original(chain,lock,context,args,result,out,stack,frame,code,parameter);
    discoveryStatus=id?"exact sole Before scope entered":"individual observer cold discovery scope entered";
    const void* previous=currentChain;
    s->scopes.fetch_add(1,std::memory_order_acq_rel);
    currentChain=chain;
    bool answer=false;
    __try {answer=original(chain,lock,context,args,result,out,stack,frame,code,parameter);}
    __finally {currentChain=previous;s->scopes.fetch_sub(1,std::memory_order_release);}
    return answer;
}
EXCEPTION_DISPOSITION NTAPI Bridge(PEXCEPTION_RECORD record,PVOID frame,PCONTEXT context,PVOID opaque){
    auto* s=session.load(std::memory_order_acquire);
    if(!s)return ExceptionContinueSearch;
    s->handlers.fetch_add(1,std::memory_order_acq_rel);
    auto* dispatch=static_cast<PDISPATCHER_CONTEXT>(opaque);
    DISPATCHER_CONTEXT mapped{};
    EXCEPTION_DISPOSITION result=ExceptionContinueSearch;
    __try {
        for(size_t i=0;i<s->arena->Maps().size();++i){
            auto& map=s->arena->Map(i);
            if(map.Translate(*dispatch,mapped)){result=map.Forward(record,frame,context,*dispatch,mapped);break;}
        }
    }__finally{s->handlers.fetch_sub(1,std::memory_order_release);}
    return result;
}
std::unique_ptr<GuardArena> NearArena(uintptr_t base,uint32_t imageSize){
    SYSTEM_INFO info{};GetSystemInfo(&info);const uintptr_t gran=info.dwAllocationGranularity;
    if(!gran||base>UINTPTR_MAX-0x70000000)return {};
    auto align=[&](uintptr_t x){return (x+gran-1)&~(gran-1);};
    uintptr_t at=align(base+imageSize),limit=base+0x70000000;
    while(at<limit){
        MEMORY_BASIC_INFORMATION mbi{};
        if(VirtualQuery(reinterpret_cast<void*>(at),&mbi,sizeof(mbi))!=sizeof(mbi))return {};
        const auto end=reinterpret_cast<uintptr_t>(mbi.BaseAddress)+mbi.RegionSize;
        if(end<=at)return {};
        if(mbi.State==MEM_FREE&&end-at>=GuardArena::Bytes){
            auto a=std::make_unique<GuardArena>(reinterpret_cast<void*>(at),base);
            if(a->Base())return a;
        }
        at=align(end);
    }
    return {};
}
uint32_t RVA(uintptr_t base,uintptr_t address){
    GuardRequire(address>=base&&address-base<=UINT32_MAX,"observer RVA");
    return static_cast<uint32_t>(address-base);
}
uint32_t FindExecuteCall(const uint8_t* image,const DispatchSite& site,uint32_t execute){
    uint32_t found=0;
    // The exact-image admission and matched-PDB CI prove this unique E8
    // search against actual decoded boundaries and locked CFG paths.
    for(uint32_t r=site.start;r+5<=site.end;++r){
        if(image[r]!=0xe8)continue;
        int32_t delta=0;std::memcpy(&delta,image+r+1,4);
        if(int64_t(r)+5+delta!=execute)continue;
        GuardRequire(!found,"ambiguous ExecuteChain callsite");found=r;
    }
    GuardRequire(found!=0,"missing ExecuteChain callsite");return found;
}
RUNTIME_FUNCTION Original(uintptr_t base,uint32_t pc,uint32_t begin,uint32_t unwind){
    DWORD64 actualBase=0;auto* entry=RtlLookupFunctionEntry(base+pc,&actualBase,nullptr);
    GuardRequire(entry&&actualBase==base&&entry->BeginAddress==begin&&
                 entry->UnwindData==unwind&&pc<entry->EndAddress,"original CET unwind identity");
    return *entry;
}
std::vector<uint8_t> Completed(uintptr_t base,const RUNTIME_FUNCTION& original,uint32_t guard,
                               uint32_t handlerRva,uint32_t originalHandler){
    const auto* info=reinterpret_cast<const uint8_t*>(base+original.UnwindData);
    GuardRequire(guard-original.BeginAddress>info[1],"incomplete original prologue");
    const size_t end=4+2*((info[2]+1)&~1u);
    if(handlerRva){
        uint32_t handler=0;std::memcpy(&handler,info+end,4);
        GuardRequire(handler==originalHandler,"original CET personality changed");
    }
    std::vector<uint8_t> completed;
    GuardRequire(BuildCompletedFrameUnwind(std::span<const uint8_t>(info,end+(handlerRva?4:0)),
                                           handlerRva,completed),"completed CET frame");
    return completed;
}
bool PrepareCode(Session& s){
    auto* image=reinterpret_cast<uint8_t*>(s.cet.h);
    const auto base=reinterpret_cast<uintptr_t>(image);
    if(!s.layout)return false;
    const auto& layout=*s.layout;
    s.arena=NearArena(base,layout.imageSize);if(!s.arena)return false;
    auto* p=s.arena->Base();const auto address=reinterpret_cast<uintptr_t>(p);
    s.discovery=new(p+GuardArena::DiscoveryOffset) Discovery;
    std::array<RUNTIME_FUNCTION,5> functions{};
    std::array<GuardEdit,7> edits{};
    constexpr uint32_t Tail=2*GuardArena::GateStride;
    constexpr uint32_t BridgeThunk=Tail+1280,CallThunk=Tail+1024,ClearIsland=Tail,ClearInfo=Tail+768;
    AbsoluteTail(p+BridgeThunk,reinterpret_cast<uintptr_t>(&Bridge));
    EmitDiscoveryTail(p+CallThunk,reinterpret_cast<uintptr_t>(&s.discovery->armed),
                      reinterpret_cast<uintptr_t>(&s.discovery->names),
                      reinterpret_cast<uintptr_t>(&ExecuteScope),base+layout.execute);
    for(size_t i=0;i<2;++i){
        const auto& site=layout.sites[i];const uint32_t island=static_cast<uint32_t>(i*GuardArena::GateStride);
        const uint32_t metadata=Tail+256+static_cast<uint32_t>(i*128);
        GuardRequire(Equal(image+site.guard,site.bytes),"CET guard bytes changed");
        StacklessGate gate(address+island,site.r15,s.arena->Binding().Guard(),s.arena->Epoch(),
                           base+site.active,base+site.empty,&s.arena->Individual().AggregateGuard());
        GuardRequire(gate.Code().size()<GuardArena::GateStride,"observer gate capacity");
        std::memcpy(p+island,gate.Code().data(),gate.Code().size());
        const auto original=Original(base,site.guard,site.start,site.unwind);
        GuardRequire(original.EndAddress==site.end,"CET dispatcher extent changed");
        auto completed=Completed(base,original,site.guard,RVA(base,address+BridgeThunk),layout.personality);
        GuardRequire(completed.size()<128,"observer unwind capacity");
        std::memcpy(p+metadata,completed.data(),completed.size());
        functions[i]={RVA(base,address+island),RVA(base,address+island+gate.Code().size()),
                      RVA(base,address+metadata)};
        auto& map=s.arena->Map(i);
        const auto* info=reinterpret_cast<const uint8_t*>(base+original.UnwindData);
        const size_t end=4+2*((info[2]+1)&~1u);
        map.imageBase=base;map.original=original;map.island=functions[i];
        map.originalPc=base+site.guard;map.originalHandler=reinterpret_cast<PEXCEPTION_ROUTINE>(base+layout.personality);
        map.originalHandlerData=const_cast<uint8_t*>(info+end+4);
        edits[i]={image+site.guard,site.bytes,Redirect(base+site.guard,address+island)};
        const auto call=FindExecuteCall(image,site,layout.execute);
        auto& edit=edits[i+2];edit.address=image+call;edit.length=5;
        std::memcpy(edit.stock.data(),edit.address,5);
        edit.installed=Redirect(base+call,address+CallThunk);edit.installed[0]=0xe8;
    }
    GuardRequire(std::memcmp(image+layout.clear,layout.clearStock.data(),5)==0,"CET Clear locked span changed");
    EmitLockedClear(p+ClearIsland,reinterpret_cast<uintptr_t>(&s.arena->Epoch().ClearDepthWord()),
                    reinterpret_cast<uintptr_t>(&s.discovery->armed),layout.clearStock,base+layout.clear+5);
    auto clear=Original(base,layout.clear,layout.clearStart,layout.clearUnwind);
    GuardRequire(clear.EndAddress>=layout.clear+5,"Clear locked span outside original function");
    auto completed=Completed(base,clear,layout.clear,
        layout.clearHandler?RVA(base,address+BridgeThunk):0,layout.clearHandler);
    GuardRequire(completed.size()<128,"Clear completed unwind capacity");
    std::memcpy(p+ClearInfo,completed.data(),completed.size());
    functions[2]={RVA(base,address+ClearIsland),RVA(base,address+ClearIsland+LockedClearIslandSize),
                  RVA(base,address+ClearInfo)};
    // Preserve the profiler's original unwind-only FH4 cleanup.
    if(layout.clearHandler){
        auto& map=s.arena->Map(2);
        const auto* info=reinterpret_cast<const uint8_t*>(base+clear.UnwindData);
        const size_t end=4+2*((info[2]+1)&~1u);
        map.imageBase=base;map.original=clear;map.island=functions[2];
        map.originalPc=base+layout.clear;
        map.originalHandler=reinterpret_cast<PEXCEPTION_ROUTINE>(base+layout.clearHandler);
        map.originalHandlerData=const_cast<uint8_t*>(info+end+4);
    }
    edits[4].address=image+layout.clear;edits[4].length=5;
    std::memcpy(edits[4].stock.data(),layout.clearStock.data(),5);
    edits[4].installed=Redirect(base+layout.clear,address+ClearIsland);
    // Extend the same CET-exclusive transaction. The actual individual
    // Before loop has its own original completed frame, not a dispatcher
    // frame or a profiler-owned execution bridge.
    auto attachIndividual=[&](ObserverPhase phase,uint32_t IndividualCode,uint32_t IndividualInfo,size_t mapIndex,size_t editIndex){
        const bool after=phase==ObserverPhase::After;
        const auto* individual=after?IndividualAfter(layout.kind):IndividualBefore(layout.kind);
        const auto* invocation=after?AfterFrame(layout.kind):BeforeFrame(layout.kind);
        GuardRequire(individual&&invocation&&individual->iterator==invocation->iterator,"individual observer layout unavailable");
        GuardRequire(std::memcmp(image+individual->guard,individual->stock.data(),individual->length)==0,
                     "individual observer stock bytes changed");
        StacklessGate mixed(address+IndividualCode,s.arena->Individual(),s.arena->Epoch(),
            base+individual->active,base+individual->next,static_cast<uint8_t>(invocation->chainStackOffset),
            individual->getter?base+individual->getter:0,phase,individual->iterator);
        GuardRequire(mixed.Code().size()<768,"individual gate capacity");
        std::memcpy(p+IndividualCode,mixed.Code().data(),mixed.Code().size());
        auto originalMixed=Original(base,individual->guard,invocation->start,invocation->unwind);
        GuardRequire(originalMixed.EndAddress==invocation->end,"ExecuteChain frame extent changed");
        auto mixedCompleted=Completed(base,originalMixed,individual->guard,
            RVA(base,address+BridgeThunk),layout.personality);
        GuardRequire(mixedCompleted.size()<128,"individual completed frame capacity");
        std::memcpy(p+IndividualInfo,mixedCompleted.data(),mixedCompleted.size());
        functions[mapIndex]={RVA(base,address+IndividualCode),RVA(base,address+IndividualCode+mixed.Code().size()),
                      RVA(base,address+IndividualInfo)};
        auto& mixedMap=s.arena->Map(mapIndex);
        const auto* mixedInfo=reinterpret_cast<const uint8_t*>(base+originalMixed.UnwindData);
        const size_t mixedEnd=4+2*((mixedInfo[2]+1)&~1u);
        mixedMap.imageBase=base;mixedMap.original=originalMixed;mixedMap.island=functions[mapIndex];
        mixedMap.originalPc=base+individual->guard;
        mixedMap.originalHandler=reinterpret_cast<PEXCEPTION_ROUTINE>(base+layout.personality);
        mixedMap.originalHandlerData=const_cast<uint8_t*>(mixedInfo+mixedEnd+4);
        if(individual->getter){
            GuardRequire(mixed.RelocatedReturn()!=0,"profiler getter return unavailable");
            mixedMap.mode=ControlPcMode::GuardWithRelocatedReturn;
            mixedMap.islandReturn=mixed.RelocatedReturn();
            mixedMap.originalReturn=base+individual->active;
        }
        edits[editIndex].address=image+individual->guard;edits[editIndex].length=individual->length;
        std::memcpy(edits[editIndex].stock.data(),individual->stock.data(),individual->length);
        edits[editIndex].installed=Redirect(base+individual->guard,address+IndividualCode);
    };
    gcet::crash_trace::Checkpoint("observer.individual.before.prepare");
    attachIndividual(ObserverPhase::Before,Tail+1536,Tail+896,3,5);
    gcet::crash_trace::Checkpoint("observer.individual.after.prepare");
    attachIndividual(ObserverPhase::After,Tail+2304,Tail+1152,4,6);
    gcet::crash_trace::Checkpoint("observer.individual.prepare.done");
    s.patches=std::make_unique<GuardTransaction<7>>(s.mutex,s.cet.h,MEM_IMAGE,edits);
    gcet::crash_trace::Checkpoint("observer.arena.seal.begin");
    const bool sealed=s.arena->Seal(functions,5);
    gcet::crash_trace::Checkpoint("observer.arena.seal.return",sealed?"success":"failure");
    return sealed;
}
void Disable(Session& s)noexcept {
    s.retiring.store(true,std::memory_order_release);
    if(s.arena)s.arena->Epoch().Disable();
    if(s.discovery)s.discovery->armed.store(0,std::memory_order_release);
}
void RetainOnUncertain(std::unique_ptr<Session>& s)noexcept {
    if(!s)return;
    Disable(*s);
    session.store(s.release(),std::memory_order_release);
    closed.store(true,std::memory_order_release);
}
}

static bool PrepareObserverImpl(uintptr_t parent,uint64_t fullName,bool ticketed,int32_t& ticket,bool after=false) noexcept {
    gcet::crash_trace::Checkpoint("observer.prepare.enter");
    discoveryStatus="no eligible ExecuteChain entry";
    if(!parent||!fullName)return Refuse("invalid-target");
    if(closed.load(std::memory_order_acquire))return Refuse("already-retired");
    ExistingMutexLease control(&lifecycle);
    if(!control)return Refuse("lifecycle-lock-busy");
    if(closed.load(std::memory_order_acquire))return Refuse("retired-during-prepare");
    if(auto* s=session.load(std::memory_order_acquire)){
        if(s->retiring||!Root(*s))return Refuse("existing-session-owner-refused");
        // Reset recyclable identities only under the actual exclusive CET
        // lock; no dispatcher can retain a prior published identity.
        ExistingMutexLease lease(s->mutex);
        if(!lease||!Root(*s))return Refuse("CET-exclusive-lock-busy");
        if(!s->arena->Epoch().Current()){
            std::lock_guard requests(s->requestsLock);
            if(s->retiring||closed)return Refuse("retired-during-clear");
            s->arena->Binding().ResetAfterLockedClear();
            s->arena->Individual().ResetAfterLockedClear();
            s->requests.ResetAfterLockedClear();
            if(!s->arena->Epoch().CompleteLockedClear())return Refuse("clear-epoch-refused");
        }
        if(!AddRequest(*s,parent,fullName,ticketed,ticket,after))return Refuse("target-already-owned-or-capacity");
        if(closed.load(std::memory_order_acquire)){Disable(*s);return Refuse("retired-during-rearm");}
        Status("existing-session-target-accepted");return true;
    }
    std::unique_ptr<Session> s;
    try{
        s=std::make_unique<Session>();
        if(!GetModuleHandleExW(0,L"cyber_engine_tweaks.asi",&s->cet.h))return Refuse("CET-module-absent");
        wchar_t path[32768];
        const auto n=GetModuleFileNameW(s->cet.h,path,static_cast<DWORD>(std::size(path)));
        ProbeDetail detail;
        if(!n||n>=std::size(path))return Refuse("CET-module-path-unavailable");
        gcet::crash_trace::Checkpoint("observer.image.check.begin");
        auto imageIdentity=CheckImage(std::filesystem::path(std::wstring(path,n)),s->cet.h,&detail);
        gcet::crash_trace::Checkpoint("observer.image.check.return");
        if(imageIdentity!=Identity::ExactImage)return ImageRefusal(detail,imageIdentity);
        s->layout=ImageLayout(detail.kind);
        if(!s->layout)return Refuse("verified-image-layout-unavailable");
        const auto base=reinterpret_cast<uintptr_t>(s->cet.h);
        if(!Read(base+s->layout->rootSlot,s->root))return Refuse("owner-root-read-failed");
        if(!Root(*s)){
            std::snprintf(observerStatus,sizeof(observerStatus),"owner-snapshot-refused code=%d image=%u",
                static_cast<int>(InspectOwnerSnapshot(s->cet.h,s->layout->kind)),
                static_cast<unsigned>(s->layout->kind));
            return false;
        }
        // Exact upstream owner persists through normal loaded lifetime:
        // hold ordinary module references, not permanent Windows PINs.
        if(!GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS,
              reinterpret_cast<LPCWSTR>(&PrepareObserver),&s->self.h))return Refuse("native-module-reference-failed");
        gcet::crash_trace::Checkpoint("observer.owner.ready");
        s->mutex=reinterpret_cast<void*>(s->root+OwnerLayout::MutexOffset);
        s->execute=reinterpret_cast<ExecuteFn>(base+s->layout->execute);
        ExistingMutexLease lease(s->mutex);
        if(!lease)return Refuse("CET-exclusive-lock-busy");
        if(!Root(*s))return Refuse("owner-changed-under-lock");
        gcet::crash_trace::Checkpoint("observer.lock.acquired");
        imageIdentity=CheckImage(std::filesystem::path(std::wstring(path,n)),s->cet.h,&detail);
        if(imageIdentity!=Identity::ExactImage)return ImageRefusal(detail,imageIdentity);
        if(detail.kind!=s->layout->kind)return Refuse("image-kind-changed-under-lock");
        gcet::crash_trace::Checkpoint("observer.code.prepare.begin");
        if(!PrepareCode(*s)){
            if(s->arena&&s->arena->MustRetain())RetainOnUncertain(s);
            return Refuse("native-arena-or-metadata-preparation-failed");
        }
        if(closed.load(std::memory_order_acquire)){
            if(!s->arena->ReclaimMetadataAfterDrain())RetainOnUncertain(s);
            return Refuse("retired-before-publish");
        }
        gcet::crash_trace::Checkpoint("observer.code.prepare.done");
        originalEntry.store(s->execute,std::memory_order_release);
        gcet::crash_trace::Checkpoint("observer.patch.commit.begin");
        const auto result=s->patches->Change(lease,true);
        gcet::crash_trace::Checkpoint("observer.patch.commit.return");
        if(result==GuardResult::Success){
            auto* stable=s.release();
            session.store(stable,std::memory_order_release);
            gcet::crash_trace::Checkpoint("observer.session.published");
            if(!AddRequest(*stable,parent,fullName,ticketed,ticket,after)){
                Disable(*stable);closed.store(true,std::memory_order_release);
                return Refuse("initial-target-refused");
            }
            // No guard/callsite executes until the existing exclusive
            // lease releases. Retirement can now safely see stable state.
            if(closed.load(std::memory_order_acquire)){Disable(*stable);return Refuse("retired-after-publish");}
            gcet::crash_trace::Checkpoint("observer.prepare.success");
            Status(stable->layout->kind==ImageKind::Official?"attached-official":"attached-pinned-profiler");
            return true;
        }
        std::snprintf(observerStatus,sizeof(observerStatus),"patch-transaction-refused code=%d",static_cast<int>(result));
        if(s->patches->MustRetain()||!s->arena->ReclaimMetadataAfterDrain()){
            RetainOnUncertain(s);return false;
        }
        return false;
    }catch(const std::exception& e){
        std::snprintf(observerStatus,sizeof(observerStatus),"prepare-exception: %s",e.what());
        if(s&&s->arena&&s->arena->MustRetain())RetainOnUncertain(s);
        return false;
    }catch(...){
        if(s&&s->arena&&s->arena->MustRetain())RetainOnUncertain(s);
        return Refuse("prepare-unknown-exception");
    }
}
bool PrepareObserver(uintptr_t parent,uint64_t fullName)noexcept{
    int32_t ticket=0;return PrepareObserverImpl(parent,fullName,false,ticket);
}
int32_t PrepareObserverLane(uintptr_t parent,uint64_t fullName)noexcept{
    int32_t ticket=0;return PrepareObserverImpl(parent,fullName,true,ticket)?ticket:0;
}
int32_t PrepareObserverAfterLane(uintptr_t parent,uint64_t fullName)noexcept{
    int32_t ticket=0;return PrepareObserverImpl(parent,fullName,true,ticket,true)?ticket:0;
}
const char* ObserverLastStatus() noexcept {return observerStatus;}
// Legacy no-argument Bind remains available to the installed #119 Lua
// lane. Multi-lane generated hosts pass their own exact RTTI target, so
// a nested/foreign callback cannot accidentally claim another pending lane.
static int32_t BindObserverImpl(uintptr_t expectedParent,uint64_t expectedName,int32_t ticket)noexcept{
    auto* s=session.load(std::memory_order_acquire);
    if(!s||s->retiring||closed){Status("bind-no-live-owner-session");return 0;}
    if(!currentChain||!s->discovery->armed.load(std::memory_order_acquire)){
        Status(discoveryStatus);return 0;
    }
    std::lock_guard requests(s->requestsLock);
    auto* ticketRequest=ticket?s->requests.Ticket(ticket):nullptr;
    if(ticket&&(!ticketRequest||!ticketRequest->Pending())){Status("bind-ticket-not-pending");return 0;}
    const auto phase=ticketRequest&&ticketRequest->after?ObserverPhase::After:ObserverPhase::Before;
    const auto id=phase==ObserverPhase::Before?Chain(currentChain):SoleBeforeIdentity{};
    uintptr_t parent=0,context=0;uint64_t name=0;
    // Sole membership is a fast-path dispatch authorization, not proof
    // that the requesting Lua callback is the actual running sole member.
    // Recover the innermost protected invocation even for legacy Bind.
    // A nested native call can retain an outer TLS scope: chain size alone
    // cannot authorize binding its Context to the nested Lua caller.
    context=ResolveInvocationObserver(*s,currentChain,expectedParent,expectedName,parent,name,phase,id?&id:nullptr);
    if(!context)return 0;
    if(!expectedParent&&!ticket){
        size_t pending=0;for(const auto& r:s->requests)if(r.Pending()&&!r.ticket)++pending;
        if(pending!=1){Status("legacy-bind-ambiguous");return 0;}
    }
    auto* request=ticket?ticketRequest:s->requests.Legacy(parent,name);
    auto& epoch=s->arena->Epoch();
    if(!request||!request->Pending()||request->parent!=parent||request->name!=name||!epoch.Current()||s->retiring||closed){
        Status("bind-target-not-pending");return 0;
    }
    const auto chainAddress=reinterpret_cast<uintptr_t>(currentChain);
    const auto contextAddress=context;
    if(auto* claimed=s->requests.Claimed(chainAddress,contextAddress)){
        if(claimed->handle)ReleaseBinding(*s,static_cast<uint64_t>(claimed->handle));
        s->requests.Poison(*claimed);
        *request={};RefreshDiscovery(*s);Status("bind-duplicate-context-refused");return 0;
    }
    const auto token=epoch.Current();
    const auto internal=id?s->arena->Binding().Bind(GetCurrentThreadId(),token,id):
        s->arena->Individual().Bind(GetCurrentThreadId(),token,
            {reinterpret_cast<uintptr_t>(currentChain),context,phase});
    if(!internal||internal>=IndividualHandleBit){
        // Preserve the positive Int32 ABI, with disjoint, never-reused
        // sole/individual handle domains. Overflow cannot alias a lane.
        if(internal){
            if(id)s->arena->Binding().Release(GetCurrentThreadId(),internal);
            else s->arena->Individual().Release(GetCurrentThreadId(),internal);
        }
        *request={};RefreshDiscovery(*s);Status("bind-record-refused");return 0;
    }
    const auto handle=internal|(id?0:IndividualHandleBit);
    if(s->retiring||closed){
        ReleaseBinding(*s,handle);
        *request={};RefreshDiscovery(*s);Status("bind-lifetime-refused");return 0;
    }
    request->chain=chainAddress;request->context=contextAddress;
    request->handle=static_cast<int32_t>(handle);
    // Still in the exact original shared invocation scope. Seal only when
    // every actual Before member has an independent individual binding.
    const bool sealed=phase==ObserverPhase::Before&&!id&&s->arena->Individual().SealBefore(ObserverChain(currentChain),
        [](uintptr_t address,uintptr_t& value)noexcept{return Read(address,value);});
    RefreshDiscovery(*s);
    Status(phase==ObserverPhase::After?"bound-exact-individual-after":id?"bound-exact-sole-before":
           sealed?"bound-exact-individual-before-sealed":"bound-exact-individual-before");
    return request->handle;
}
int32_t BindObserverTarget(uintptr_t parent,uint64_t name)noexcept{return BindObserverImpl(parent,name,0);}
int32_t BindObserver() noexcept{return BindObserverImpl(0,0,0);}
int32_t BindObserverLane(int32_t ticket)noexcept{
    if(ticket<=0){Status("invalid-request-ticket");return 0;}
    return BindObserverImpl(0,0,ticket);
}
bool CancelObserverLane(int32_t ticket)noexcept{
    auto* s=session.load(std::memory_order_acquire);
    if(!s||ticket<=0)return Refuse("cancel-no-session-or-ticket");
    std::lock_guard requests(s->requestsLock);
    auto* r=s->requests.Ticket(ticket);
    if(!r||!r->Pending())return Refuse("cancel-no-pending-ticket");
    *r={};RefreshDiscovery(*s);Status("cancelled-pending-ticket");return true;
}
bool CancelObserverTarget(uintptr_t parent,uint64_t fullName)noexcept{
    auto* s=session.load(std::memory_order_acquire);
    if(!s||!parent||!fullName)return Refuse("cancel-no-session-or-target");
    std::lock_guard requests(s->requestsLock);
    auto* r=s->requests.Legacy(parent,fullName);
    if(!r||r->handle)return Refuse("cancel-no-pending-target");
    *r={};RefreshDiscovery(*s);Status("cancelled-pending-target");return true;
}
bool SetObserverDemand(int32_t handle,bool active) noexcept {
    auto* s=session.load(std::memory_order_acquire);
    if(!s||s->retiring||closed)return Refuse("demand-no-live-session");
    const bool ok=handle>0&&SetBindingDemand(*s,static_cast<uint64_t>(handle),active);
    // Unique handles cannot authorize another record. Invalid/stale
    // transitions must not revoke a different target's live sleep state.
    Status(ok?(active?"wake-accepted":"sleep-accepted"):"demand-handle-refused");
    return ok;
}
bool ReleaseObserver(int32_t handle) noexcept {
    auto* s=session.load(std::memory_order_acquire);
    if(!s||handle<=0)return Refuse("release-no-session-or-handle");
    std::lock_guard requests(s->requestsLock);
    const bool ok=ReleaseBinding(*s,static_cast<uint64_t>(handle));
    for(auto& r:s->requests)if(r.handle==handle){r={};break;}
    RefreshDiscovery(*s);
    Status(ok?"released":"release-handle-refused");return ok;
}
void RetireObserver() noexcept {
    closed.store(true,std::memory_order_release);
    ExistingMutexLease control(&lifecycle);
    auto* s=session.load(std::memory_order_acquire);
    if(!s)return;
    Disable(*s);
    if(!control)return; // stable published state retained; no unsafe mutation
    if(!Root(*s))return;
    ExistingMutexLease lease(s->mutex);
    if(!lease||!Root(*s)||s->patches->Change(lease,false)!=GuardResult::Success)return;
    if(s->scopes.load(std::memory_order_acquire)||s->handlers.load(std::memory_order_acquire))return;
    if(!s->arena->ReclaimMetadataAfterDrain())return;
    // Unload may be a loader callback. Keep the single bounded session and
    // normal module references until process exit, rather than FreeLibrary
    // inside loader teardown or race a previously entered native API.
    session.store(nullptr,std::memory_order_release);
}
}
