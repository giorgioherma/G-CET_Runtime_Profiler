#include "ProducerReads.hpp"
#include "NativeDiagnostics.hpp"
#include "OrderedProducerRead.hpp"
#include "MethodSlot.hpp"
#include "TypedProducerResult.hpp"
#include "RegisteredBoardHandle.hpp"
#include <type_traits>
#include <RED4ext/RED4ext.hpp>
#include <RED4ext/RTTITypes.hpp>
#include <RED4ext/Scripting/CProperty.hpp>
#include <RED4ext/Scripting/IScriptable.hpp>
#include <RED4ext/Scripting/Utils.hpp>
#include <RED4ext/Scripting/Stack.hpp>
#include <RED4ext/Scripting/Natives/Generated/Vector4.hpp>
#include <RED4ext/Scripting/Natives/Generated/Quaternion.hpp>
#include <RED4ext/Scripting/Natives/Generated/EulerAngles.hpp>
#include <RED4ext/Scripting/Natives/Generated/game/bb/ScriptID_Int32.hpp>
#include <RED4ext/Scripting/Natives/Generated/game/bb/ScriptID_Bool.hpp>
#include <array>
#include <initializer_list>
#include <atomic>
#include <cstring>
#include <RED4ext/Detail/AddressHashes.hpp>
#include <RED4ext/Relocation.hpp>

namespace gcet::producer {
namespace {
using namespace RED4ext;
using IntKey=game::bb::ScriptID_Int32;
using BoolKey=game::bb::ScriptID_Bool;
using Result=ReadResult;
using gcet::diagnostics::Lane;
using gcet::diagnostics::Code;
using gcet::diagnostics::Record;
void Reject(Lane lane,Code reason){Record(lane,reason);Record(lane,Code::Unsupported);}
void OrderedOutcome(Lane lane,Result result){Record(lane,result==Result::Complete?Code::Complete:result==Result::Unsupported?Code::Unsupported:Code::Failed);}
using Receiver=Handle<IScriptable>;

struct MethodAdapter {
    static CClass* Parent(CClass* cls){return cls->parent;}
    static uint32_t Size(CClass* cls,bool isStatic){
        return isStatic?cls->staticFuncs.Size():cls->funcs.Size();
    }
    static const void* Storage(CClass* cls,bool isStatic){
        if(!Size(cls,isStatic))return nullptr;
        return isStatic?static_cast<const void*>(&cls->staticFuncs[0]):
                        static_cast<const void*>(&cls->funcs[0]);
    }
    static CBaseFunction* At(CClass* cls,bool isStatic,uint32_t index){
        return isStatic?static_cast<CBaseFunction*>(cls->staticFuncs[index]):
                        static_cast<CBaseFunction*>(cls->funcs[index]);
    }
};
using Slot=MethodSlot<CClass,CBaseFunction,MethodAdapter>;
std::atomic<uint64_t> g_generation{1};
struct Bindings {
    uint64_t generation=0;
    CRTTISystem* registry=nullptr;
    rtti::IType *vec=nullptr,*quat=nullptr,*angles=nullptr,*floats=nullptr,*ints=nullptr,*intKey=nullptr,*bools=nullptr,*boolKey=nullptr;
    CClass *quaternionClass=nullptr,*entityClass=nullptr,*boardClass=nullptr;
    Slot position,orientation,euler,readInt,readBool;
    void Reset(CRTTISystem* current,uint64_t currentGeneration){
        generation=currentGeneration;registry=current;
        vec=current->GetType("Vector4");quat=current->GetType("Quaternion");
        angles=current->GetType("EulerAngles");quaternionClass=current->GetClass("Quaternion");
        entityClass=current->GetClass("entEntity");boardClass=current->GetClass("gameIBlackboard");
        floats=current->GetType("Float");ints=current->GetType("Int32");intKey=current->GetType(IntKey::NAME);
        bools=current->GetType("Bool");boolKey=current->GetType(BoolKey::NAME);
        position.Reset();orientation.Reset();euler.Reset();readInt.Reset();readBool.Reset();
    }
};
thread_local Bindings g_bindings;
Bindings* CurrentBindings(){
    auto* rtti=CRTTISystem::Get();
    if(!rtti)return nullptr;
    auto epoch=g_generation.load(std::memory_order_acquire);
    if(g_bindings.registry!=rtti||g_bindings.generation!=epoch)
        g_bindings.Reset(rtti,epoch);
    return &g_bindings;
}

// CET resolves a short name once and caches its exact function identity.
// Until a real RTTI mutation epoch is proven, verify the live matching-name
// set as well as the previously selected slot (no allocations or new cache).
// Do not claim this defensive scan is a speedup; measure before promotion.
// CET swaps the *contents* of the existing descriptor for observers;
// invoke that live descriptor via the original CET internal call path.
bool MatchesSignature(CBaseFunction* f,CName name,bool isStatic,
                      rtti::IType* result,rtti::IType* param) {
    if(!result||!f||f->shortName!=name||!f->flags.isNative||f->flags.isStatic!=isStatic||
       !f->returnType||f->returnType->type!=result||
       f->params.Size()!=(param?1u:0u))return false;
    if(param){
        auto* p=f->params[0];
        if(!p||p->type!=param||p->flags.isOut||p->flags.isOptional)return false;
    }
    return true;
}
CBaseFunction* Resolve(Slot& lease,CClass* cls,CName name,bool isStatic,
                      rtti::IType* result,rtti::IType* param=nullptr) {
    if(!cls||!result)return nullptr;
    auto check=[&](CBaseFunction* f){return MatchesSignature(f,name,isStatic,result,param);};
    auto matches=[&](CBaseFunction* f){return f->shortName==name;};
    auto same=[](CBaseFunction* a,CBaseFunction* b){return a->fullName==b->fullName;};
    if(auto* cached=lease.Get(cls,isStatic,check,matches,same))return cached;
    lease.Reset();
    CBaseFunction* candidate=nullptr;
    CClass* owner=nullptr;
    uint32_t slot=0;
    unsigned depth=0;
    for(auto* cur=cls;cur;cur=cur->parent){
        if(++depth>32)return nullptr;
        const auto size=MethodAdapter::Size(cur,isStatic);
        if(size>8192)return nullptr;
        for(uint32_t i=0;i<size;++i){
            auto* f=MethodAdapter::At(cur,isStatic,i);
            if(!f||f->shortName!=name)continue;
            if(candidate){
                if(candidate->fullName!=f->fullName)return nullptr;
                continue;
            }
            candidate=f;owner=cur;slot=i;
        }
    }
    if(!check(candidate)||!lease.Bind(cls,isStatic,owner,slot,candidate))return nullptr;
    return candidate;
}

// Generic same-receiver preflight only. The warm path validates all
// existing leases in one traversal; a cold/mutated/unsupported lease
// keeps the original independently resolving fallback. Never caches
// gameplay state or suppresses any read/observer.
struct MethodRequest {
    Slot* slot;
    CName name;
    rtti::IType* result;
    rtti::IType* param=nullptr;
};
template<size_t N>
std::array<CBaseFunction*,N> ResolveSameReceiver(CClass* cls,bool isStatic,
                                                const std::array<MethodRequest,N>& requests){
    std::array<const Slot*,N> leases{};
    std::array<CBaseFunction*,N> result{};
    for(size_t i=0;i<N;++i)leases[i]=requests[i].slot;
    if(Slot::GetGroup(leases,cls,isStatic,result,
        [&](size_t i,CBaseFunction* f){
            const auto& r=requests[i];
            return MatchesSignature(f,r.name,isStatic,r.result,r.param);
        },
        [&](size_t i,CBaseFunction* f){return f->shortName==requests[i].name;},
        [](CBaseFunction* a,CBaseFunction* b){return a->fullName==b->fullName;}))
        return result;
    for(size_t i=0;i<N;++i){
        const auto& r=requests[i];
        result[i]=Resolve(*r.slot,cls,r.name,isStatic,r.result,r.param);
    }
    return result;
}

// Actual CET 1.37.1 RTTIHelper::ExecuteFunction uses ParamOp 27,
// ParamEndOp 38, CBaseFunction_InternalExecute, and the existing CET
// dummy caller/context. Reuse those call semantics, not SDK Execute()
// (which selects a different native/script stack path). Our own global
// call already received the real CET dummy caller and static context.
// No new dummy entity, synthetic RTTI function, heap argument vector,
// or bypass of the currently installed CET trampoline.
using InternalCall=bool(*)(CBaseFunction*,IScriptable*,CStackFrame*,void*,void*);
bool Invoke(CBaseFunction* fn,IScriptable* receiver,CBaseFunction* caller,
            rtti::IType* result,void* out,rtti::IType* param=nullptr,void* value=nullptr){
    if(!fn||!receiver||!caller||!result||!out)return false;
    std::array<char,1+2*sizeof(void*)+1> code{};
    if(param){
        if(!value)return false;
        code[0]=27;
        std::memcpy(code.data()+1,&param,sizeof(void*));
        std::memcpy(code.data()+1+sizeof(void*),&value,sizeof(void*));
        code[1+2*sizeof(void*)]=38;
    }else code[0]=38;
    CStackFrame frame(nullptr,code.data());
    frame.func=caller;
    static UniversalRelocFunc<InternalCall> call(Detail::AddressHashes::CBaseFunction_InternalExecute);
    return call(fn,receiver,&frame,out,result);
}
// Decode the admitted fixed layouts without type-punning RTTI-constructed
// byte storage as an SDK C++ object. Preserve Vector4 W and all quaternion
// components; the Euler conversion remains the game's original call.
template<class Value>
bool CopyResult(const void* bytes,Value& result){
    if constexpr(std::is_same_v<Value,Vector4>||std::is_same_v<Value,Quaternion>){
        std::array<float,4> fields{};
        static_assert(sizeof(fields)==sizeof(Value));
        std::memcpy(fields.data(),bytes,sizeof(fields));
        result=Value(fields[0],fields[1],fields[2],fields[3]);
    }else if constexpr(std::is_same_v<Value,EulerAngles>){
        std::array<float,3> fields{};
        static_assert(sizeof(fields)==sizeof(Value));
        std::memcpy(fields.data(),bytes,sizeof(fields));
        result.Roll=fields[0];result.Pitch=fields[1];result.Yaw=fields[2];
    }else if constexpr(std::is_same_v<Value,bool>){
        static_assert(sizeof(bool)==1);
        unsigned char flag=0;
        std::memcpy(&flag,bytes,1);
        if(flag>1)return false;
        result=flag!=0;
    }else{
        static_assert(std::is_same_v<Value,int32_t>);
        std::memcpy(&result,bytes,sizeof(result));
    }
    return true;
}
template<class Value>
bool Read(CBaseFunction* fn,IScriptable* receiver,CBaseFunction* caller,rtti::IType* type,Value& result,
          rtti::IType* argType=nullptr,void* arg=nullptr) {
    if(!fn||!receiver||!caller)return false;
    return ReadTypedResult<sizeof(Value)>(type,
        [&](void* storage){return Invoke(fn,receiver,caller,type,storage,argType,arg);},
        [&](const void* storage){return CopyResult(storage,result);});
}
template<class Value,class Arg>
bool Read(CBaseFunction* fn,IScriptable* receiver,CBaseFunction* caller,rtti::IType* type,Value& result,
          rtti::IType* argType,Arg& value) {
    if(!FitsTypedStorage<sizeof(Arg)>(argType))return false;
    alignas(16) std::array<std::byte,sizeof(Arg)> argument;
    std::memcpy(argument.data(),&value,sizeof(Arg));
    return Read<Value>(fn,receiver,caller,type,result,argType,static_cast<void*>(argument.data()));
}
bool HasBase(CClass* cls,CClass* expected){
    if(!expected)return false;
    for(unsigned depth=0;cls&&depth<32;++depth,cls=cls->parent)
        if(cls==expected)return true;
    return false;
}
bool CETCallShape(IScriptable* context,CBaseFunction* caller,const Bindings& b,Lane lane){
    // Same predicate and short-circuit order; expose the first failing term.
    if(!context){Record(lane,Code::NoContext);return false;}
    if(!caller){Record(lane,Code::NoCaller);return false;}
    if(caller->fullName!=CName("$Lua")){Record(lane,Code::CallerFullName);return false;}
    if(caller->shortName!=CName("$Lua")){Record(lane,Code::CallerShortName);return false;}
    if(caller->params.Size()!=0){Record(lane,Code::CallerParams);return false;}
    if(context->GetType()!=b.entityClass){Record(lane,Code::CallerContextType);return false;}
    return true;
}
template<class T>
void ReadOutput(CStackFrame* frame,T*& value,rtti::IType*& type,Lane lane,size_t slot,const char* expectedName,
                bool* cetFloat4Slot=nullptr){
    // CET 1.37.1 constructs ParamOp 27 + RTTI pointer + storage pointer.
    // For an exceptional float4 output alignment, prove the actual caller
    // placeholder identity, not just the decoded address. The full CET
    // caller/context check still runs before the producer starts.
    const bool detail=gcet::diagnostics::counters.ClaimDetail(lane,slot);
    unsigned opcode=0,consumed=0;
    bool rawAvailable=false;
    void* rawType=nullptr;
    void* rawValue=nullptr;
    const auto* start=frame->code;
    GetParameter(frame,&value);
    type=frame->dataType;
    const bool needsSlotProof=cetFloat4Slot&&value&&
        reinterpret_cast<uintptr_t>(value)%16==8;
    if((detail||needsSlotProof)&&start&&frame->code){
        const auto begin=reinterpret_cast<uintptr_t>(start);
        const auto end=reinterpret_cast<uintptr_t>(frame->code);
        if(end>=begin&&end-begin<=UINT32_MAX)consumed=static_cast<unsigned>(end-begin);
        opcode=static_cast<unsigned char>(*start);
        if(opcode==27&&consumed==1+2*sizeof(void*)&&frame->func&&frame->func->fullName==CName("$Lua")&&
           frame->func->shortName==CName("$Lua")&&frame->func->params.Size()==0){
            std::memcpy(&rawType,start+1,sizeof(rawType));
            std::memcpy(&rawValue,start+1+sizeof(rawType),sizeof(rawValue));
            rawAvailable=true;
        }
    }
    if(cetFloat4Slot)*cetFloat4Slot=needsSlotProof&&rawAvailable&&consumed==1+2*sizeof(void*)&&
        rawType==type&&rawValue==value&&frame->data==value;
    if constexpr(gcet::diagnostics::Enabled) if(detail){
        auto* rtti=CRTTISystem::Get();
        auto* expected=rtti?rtti->GetType(expectedName):nullptr;
        // Never invoke virtual methods on an unrecognized RTTI address.
        const auto size=expected?static_cast<size_t>(expected->GetSize()):0;
        const auto align=expected?static_cast<size_t>(expected->GetAlignment()):0;
        char line[640];
        std::snprintf(line,sizeof(line),
            "G-NativeRuntime DIAG ABI lane=%s slot=%zu expected=%s opcode=%u consumed=%u raw_available=%u raw_type=%p raw_value=%p decoded_type=%p decoded_value=%p frame_data=%p expected_type=%p expected_size=%zu expected_align=%zu cpp_size=%zu raw_mod16=%zu decoded_mod16=%zu actual_layout_known=%u",
            gcet::diagnostics::LaneNames[static_cast<size_t>(lane)],slot,expectedName,opcode,consumed,
            static_cast<unsigned>(rawAvailable),rawType,rawValue,static_cast<void*>(type),static_cast<void*>(value),
            static_cast<void*>(frame->data),static_cast<void*>(expected),size,align,sizeof(T),
            static_cast<size_t>(reinterpret_cast<uintptr_t>(rawValue)%16),
            static_cast<size_t>(reinterpret_cast<uintptr_t>(value)%16),static_cast<unsigned>(type&&type==expected));
        gcet::diagnostics::counters.Detail(line);
    }
}
template<class T>
bool ValidOutput(T* value,rtti::IType* actual,rtti::IType* expected,Lane lane,
                 bool exactCetSlot=false){
    // Only these two named fixed-layout RTTI values use byte publication.
    // Scalar, Euler and every Blackboard slot retain strict validation.
    auto status=OutStorageStatus::Null;
    if constexpr(std::is_same_v<T,Vector4>||std::is_same_v<T,Quaternion>){
        static_assert(sizeof(T)==16);
        status=InspectCetFloat4OutStorage(value,actual,expected,exactCetSlot);
        if(exactCetSlot&&status==OutStorageStatus::Valid)
            Record(lane,Code::CetFloat4ByteSlot);
    }else status=InspectOutStorage(value,actual,expected,sizeof(T));
    switch(status){
    case OutStorageStatus::Valid:return true;
    case OutStorageStatus::Null:Record(lane,Code::OutputNull);break;
    case OutStorageStatus::TypeMissing:Record(lane,Code::OutputTypeMissing);break;
    case OutStorageStatus::TypeMismatch:Record(lane,Code::OutputTypeMismatch);break;
    case OutStorageStatus::SizeMismatch:Record(lane,Code::OutputSizeMismatch);break;
    case OutStorageStatus::AlignmentInvalid:Record(lane,Code::OutputAlignmentInvalid);break;
    case OutStorageStatus::AddressMisaligned:Record(lane,Code::OutputAddressMisaligned);break;
    case OutStorageStatus::AddressOverflow:Record(lane,Code::OutputAddressOverflow);break;
    }
    return false;
}

// The SDK Vector4 wrapper does not itself declare the engine's stronger
// alignment. Keep all actual pose result slots naturally 16-byte aligned.
struct alignas(16) Pose {Vector4 position{};Quaternion orientation{};EulerAngles euler{};};
template<bool ShareSpatial,bool FullEuler=false>
void ReadPose(IScriptable* context,CStackFrame* frame,int32_t* out,int64_t) {
    constexpr Lane lane=FullEuler?Lane::PositionEuler:ShareSpatial?Lane::SharedPose:Lane::Pose;
    Record(lane,Code::Attempt);
    Receiver receiver;
    Vector4* pos=nullptr;Quaternion* orientation=nullptr;float* yaw=nullptr;EulerAngles* angles=nullptr;
    rtti::IType *posType=nullptr,*orientationType=nullptr,*yawType=nullptr,*anglesType=nullptr;
    bool posCetSlot=false,orientationCetSlot=false;
    GetParameter(frame,&receiver);
    ReadOutput(frame,pos,posType,lane,0,"Vector4",&posCetSlot);
    if constexpr(FullEuler)ReadOutput(frame,angles,anglesType,lane,1,"EulerAngles");
    else {ReadOutput(frame,orientation,orientationType,lane,1,"Quaternion",&orientationCetSlot);ReadOutput(frame,yaw,yawType,lane,2,"Float");}
    frame->code++;
    if(!out){Record(lane,Code::NoResult);return;}
    *out=static_cast<int32_t>(Result::Unsupported);
    if(!receiver.instance){Reject(lane,Code::NoReceiver);return;}
    if(!pos){Record(lane,Code::OutputNull);Reject(lane,Code::PositionOutput);return;}
    if(!context){Reject(lane,Code::NoContext);return;}
    if(!frame->func){Reject(lane,Code::NoCaller);return;}
    if constexpr(FullEuler){if(!angles){Record(lane,Code::OutputNull);Reject(lane,Code::EulerOutput);return;}}
    else if(!orientation||!yaw){Record(lane,Code::OutputNull);Reject(lane,!orientation?Code::OrientationOutput:Code::YawOutput);return;}
    auto* b=CurrentBindings();
    auto* cls=receiver.instance->GetType();
    if(!b){Reject(lane,Code::NoBindings);return;}
    if(!cls){Reject(lane,Code::NoClass);return;}
    if(!HasBase(cls,b->entityClass)){Reject(lane,Code::WrongReceiverClass);return;}
    if(!CETCallShape(context,frame->func,*b,lane)){Record(lane,Code::Unsupported);return;}
    if(!FitsTypedStorage<sizeof(Vector4)>(b->vec)){Reject(lane,Code::PositionStorage);return;}
    if(!FitsTypedStorage<sizeof(Quaternion)>(b->quat)){Reject(lane,Code::OrientationStorage);return;}
    if(!FitsTypedStorage<sizeof(EulerAngles)>(b->angles)){Reject(lane,Code::EulerStorage);return;}
    if(!ValidOutput(pos,posType,b->vec,lane,posCetSlot)){Reject(lane,Code::PositionOutput);return;}
    if constexpr(FullEuler){
        if(!ValidOutput(angles,anglesType,b->angles,lane)){Reject(lane,Code::EulerOutput);return;}
        if(!DisjointOut(pos,sizeof(*pos),angles,sizeof(*angles))){Reject(lane,Code::OutputOverlap);return;}
    }else{
        if(!ValidOutput(orientation,orientationType,b->quat,lane,orientationCetSlot)){Reject(lane,Code::OrientationOutput);return;}
        if(!ValidOutput(yaw,yawType,b->floats,lane)){Reject(lane,Code::YawOutput);return;}
        if(!DisjointOut(pos,sizeof(*pos),orientation,sizeof(*orientation))||
           !DisjointOut(pos,sizeof(*pos),yaw,sizeof(*yaw))||
           !DisjointOut(orientation,sizeof(*orientation),yaw,sizeof(*yaw))){Reject(lane,Code::OutputOverlap);return;}
    }
    const auto poseMethods=ResolveSameReceiver(cls,false,std::array<MethodRequest,2>{
        MethodRequest{&b->position,"GetWorldPosition",b->vec},
        MethodRequest{&b->orientation,"GetWorldOrientation",b->quat}});
    auto* posFn=poseMethods[0];
    auto* oriFn=poseMethods[1];
    auto* yawFn=Resolve(b->euler,b->quaternionClass,"ToEulerAngles",true,b->angles,b->quat);
    // Capture the actual entry generation, not a reference to the mutable
    // thread-local lease. A nested producer call may reset/rebind that lease.
    const auto generation=b->generation;
    auto* const registry=b->registry;
    auto current=[&]{
        return g_generation.load(std::memory_order_acquire)==generation&&
               CRTTISystem::Get()==registry&&receiver.instance->GetType()==cls;
    };
    SharedSpatialStamp shared{};
    if constexpr(ShareSpatial){
        // Do not insert any work after a failed original read. Stamp lookup
        // is an optional preflight, never a prerequisite to the exact pose.
        if(posFn&&oriFn&&yawFn)shared=BeginSharedSpatialPose(receiver.instance);
    }
    Pose sample;
    auto checkedCurrent=[&]{const bool ok=current();if(!ok)Record(lane,Code::EpochChanged);return ok;};
    auto result=ReadOrdered(sample,[&]{
        if(!posFn){Record(lane,Code::PositionMethod);return false;}
        if(!oriFn){Record(lane,Code::OrientationMethod);return false;}
        if(!yawFn){Record(lane,Code::EulerMethod);return false;}
        return true;
    },checkedCurrent,
        [&](Pose& p){const bool ok=Read(posFn,receiver.instance,frame->func,b->vec,p.position);
            if(!ok)Record(lane,Code::PositionRead);return ok;},
        [&](Pose& p){
            auto* live=Resolve(b->orientation,cls,"GetWorldOrientation",false,b->quat);
            const bool ok=Read(live,receiver.instance,frame->func,b->quat,p.orientation);
            if(!ok)Record(lane,live?Code::OrientationRead:Code::OrientationMethod);return ok;
        },
        [&](Pose& p){
            auto* live=Resolve(b->euler,b->quaternionClass,"ToEulerAngles",true,b->angles,b->quat);
            const bool ok=Read(live,context,frame->func,b->angles,p.euler,b->quat,p.orientation);
            if(!ok)Record(lane,live?Code::EulerRead:Code::EulerMethod);return ok;
        });
    *out=static_cast<int32_t>(result);
    OrderedOutcome(lane,result);
    if(result==Result::Complete){
        // No engine method, RTTI assignment, or aligned C++ object write
        // receives the caller's possibly 8-byte-aligned float4 buffer.
        PublishFloat4(pos,sample.position.X,sample.position.Y,sample.position.Z,sample.position.W);
        if constexpr(FullEuler)*angles=sample.euler;
        else {PublishFloat4(orientation,sample.orientation.i,sample.orientation.j,
                            sample.orientation.k,sample.orientation.r);*yaw=sample.euler.Yaw;}
        if constexpr(ShareSpatial)
            if(shared.valid)CompleteSharedSpatialPose(shared,{sample.position.X,sample.position.Y,sample.position.Z,sample.position.W});
    }
}

// Four values at most per crossing. CET's actual RTTI marshalling has a
// 264-byte opcode buffer; a single 25-argument PSM call would exceed it.
// Accept the original typed keys by value, not guessed key layout, fixed
// mod names, persistent blackboard handles or a second key cache.
template<bool LastBool>
void ReadBoard(IScriptable* context,CStackFrame* frame,int32_t* out,int64_t) {
    constexpr Lane lane=LastBool?Lane::Board3IntBool:Lane::Board4Int;
    Record(lane,Code::Attempt);
    Receiver receiver;
    alignas(16) std::array<IntKey,4> keys{};
    alignas(16) BoolKey boolKey{};
    std::array<int32_t*,4> values{};
    std::array<rtti::IType*,4> valueTypes{};
    bool* boolValue=nullptr;
    rtti::IType* boolValueType=nullptr;
    GetParameter(frame,&receiver);
    for(size_t i=0;i<(LastBool?3u:4u);++i)GetParameter(frame,&keys[i]);
    if constexpr(LastBool)GetParameter(frame,&boolKey);
    for(size_t i=0;i<(LastBool?3u:4u);++i)ReadOutput(frame,values[i],valueTypes[i],lane,i,"Int32");
    if constexpr(LastBool)ReadOutput(frame,boolValue,boolValueType,lane,3,"Bool");
    frame->code++;
    if(!out){Record(lane,Code::NoResult);return;}
    *out=static_cast<int32_t>(Result::Unsupported);
    if(!receiver.instance){Reject(lane,Code::NoReceiver);return;}
    if(!frame->func){Reject(lane,Code::NoCaller);return;}
    for(size_t i=0;i<(LastBool?3u:4u);++i)if(!values[i]){Record(lane,Code::OutputNull);Reject(lane,Code::IntOutput);return;}
    if constexpr(LastBool)if(!boolValue){Record(lane,Code::OutputNull);Reject(lane,Code::BoolOutput);return;}
    auto* b=CurrentBindings();
    auto* cls=receiver.instance->GetType();
    if(!b){Reject(lane,Code::NoBindings);return;}
    if(!cls){Reject(lane,Code::NoClass);return;}
    if(!HasBase(cls,b->boardClass)){Reject(lane,Code::WrongReceiverClass);return;}
    if(!CETCallShape(context,frame->func,*b,lane)){Record(lane,Code::Unsupported);return;}
    if(!FitsTypedStorage<sizeof(int32_t)>(b->ints)){Reject(lane,Code::IntStorage);return;}
    if(!FitsTypedStorage<sizeof(IntKey)>(b->intKey)){Reject(lane,Code::IntKeyStorage);return;}
    if constexpr(LastBool){
        if(!FitsTypedStorage<sizeof(bool)>(b->bools)){Reject(lane,Code::BoolStorage);return;}
        if(!FitsTypedStorage<sizeof(BoolKey)>(b->boolKey)){Reject(lane,Code::BoolKeyStorage);return;}
        if(!ValidOutput(boolValue,boolValueType,b->bools,lane)){Reject(lane,Code::BoolOutput);return;}
    }
    for(size_t i=0;i<(LastBool?3u:4u);++i){
        if(!ValidOutput(values[i],valueTypes[i],b->ints,lane)){Reject(lane,Code::IntOutput);return;}
        for(size_t j=0;j<i;++j)
            if(!DisjointOut(values[i],sizeof(int32_t),values[j],sizeof(int32_t))){Reject(lane,Code::OutputOverlap);return;}
        if constexpr(LastBool)
            if(!DisjointOut(values[i],sizeof(int32_t),boolValue,sizeof(bool))){Reject(lane,Code::OutputOverlap);return;}
    }
    CBaseFunction* intFn=nullptr;
    CBaseFunction* boolFn=nullptr;
    if constexpr(LastBool){
        const auto methods=ResolveSameReceiver(cls,false,std::array<MethodRequest,2>{
            MethodRequest{&b->readInt,"GetInt",b->ints,b->intKey},
            MethodRequest{&b->readBool,"GetBool",b->bools,b->boolKey}});
        intFn=methods[0];boolFn=methods[1];
    }else intFn=Resolve(b->readInt,cls,"GetInt",false,b->ints,b->intKey);
    const auto generation=b->generation;
    auto* const registry=b->registry;
    auto current=[&]{
        return g_generation.load(std::memory_order_acquire)==generation&&
               CRTTISystem::Get()==registry&&receiver.instance->GetType()==cls;
    };
    struct Values {std::array<int32_t,4> ints{};bool last=false;} sample;
    auto nextInt=[&](Values& v,size_t i){
        auto* live=Resolve(b->readInt,cls,"GetInt",false,b->ints,b->intKey);
        const bool ok=Read(live,receiver.instance,frame->func,b->ints,v.ints[i],b->intKey,keys[i]);
        if(!ok)Record(lane,!live?Code::IntMethod:i==1?Code::IntRead2:i==2?Code::IntRead3:Code::IntRead4);
        return ok;
    };
    auto checkedCurrent=[&]{const bool ok=current();if(!ok)Record(lane,Code::EpochChanged);return ok;};
    auto result=ReadOrdered(sample,[&]{
        if(!intFn){Record(lane,Code::IntMethod);return false;}
        if(LastBool&&!boolFn){Record(lane,Code::BoolMethod);return false;}
        return true;
    },checkedCurrent,
        [&](Values& v){const bool ok=Read(intFn,receiver.instance,frame->func,b->ints,v.ints[0],b->intKey,keys[0]);
            if(!ok)Record(lane,Code::IntRead1);return ok;},
        [&](Values& v){return nextInt(v,1);},
        [&](Values& v){return nextInt(v,2);},
        [&](Values& v){
            if constexpr(LastBool){
                auto* live=Resolve(b->readBool,cls,"GetBool",false,b->bools,b->boolKey);
                const bool ok=Read(live,receiver.instance,frame->func,b->bools,v.last,b->boolKey,boolKey);
                if(!ok)Record(lane,live?Code::BoolRead:Code::BoolMethod);return ok;
            }else return nextInt(v,3);
        });
    *out=static_cast<int32_t>(result);
    OrderedOutcome(lane,result);
    if(result!=Result::Complete)return;
    for(size_t i=0;i<(LastBool?3u:4u);++i)*values[i]=sample.ints[i];
    if constexpr(LastBool)*boolValue=sample.last;
}

// Resolve an existing strong handle descriptor, not a fabricated type.
// The SDK's IBlackboard class name is not necessarily the registry key
// for its handle. At post-register time the engine's own blackboard-system
// getters are the authoritative alternative. Never use an unrelated handle,
// weak reference, alias with a different inner class, or custom registration.
bool ExactBoardHandle(rtti::IType* type,CClass* board){
    return type&&board&&type->GetType()==rtti::ERTTIType::Handle&&
        static_cast<CRTTIHandleType*>(type)->GetInnerType()==board&&
        FitsTypedStorage<sizeof(Receiver),alignof(Receiver)>(type);
}
#if GCET_NATIVE_DIAGNOSTICS
// Failure-only diagnostic. Compare the same live descriptors at startup and
// on an explicit console request. No getter invocation, registration retry,
// retained handle, background work or change to the admission predicate.
void DescribeBoardType(const char* phase,const char* source,rtti::IType* type,CClass* board){
    const bool strong=type&&type->GetType()==rtti::ERTTIType::Handle;
    auto* inner=strong?static_cast<CRTTIHandleType*>(type)->GetInnerType():nullptr;
    char line[640];
    std::snprintf(line,sizeof(line),
        "G-NativeRuntime DIAG Blackboard phase=%s source=%s present=%u type=%p kind=%u strong=%u name_hash=%llx computed_hash=%llx inner=%p inner_hash=%llx board=%p inner_match=%u size=%zu alignment=%zu cpp_size=%zu cpp_alignment=%zu exact=%u",
        phase,source,static_cast<unsigned>(type!=nullptr),static_cast<void*>(type),
        type?static_cast<unsigned>(type->GetType()):0u,static_cast<unsigned>(strong),
        type?static_cast<unsigned long long>(type->GetName().hash):0ull,
        type?static_cast<unsigned long long>(type->GetComputedName().hash):0ull,
        static_cast<void*>(inner),inner?static_cast<unsigned long long>(inner->GetName().hash):0ull,
        static_cast<void*>(board),static_cast<unsigned>(board&&inner==board),
        type?static_cast<size_t>(type->GetSize()):0u,type?static_cast<size_t>(type->GetAlignment()):0u,
        sizeof(Receiver),alignof(Receiver),static_cast<unsigned>(ExactBoardHandle(type,board)));
    gcet::diagnostics::counters.Detail(line);
}
void DescribeBoardRegistry(const char* phase,bool resolved){
    auto* registry=CRTTISystem::Get();
    auto* board=registry?registry->GetClass("gameIBlackboard"):nullptr;
    auto* base=registry?registry->GetClass("gameIBlackboardSystem"):nullptr;
    auto* concrete=registry?registry->GetClass("gameBlackboardSystem"):nullptr;
    char line[384];
    std::snprintf(line,sizeof(line),
        "G-NativeRuntime DIAG Blackboard phase=%s registry=%p board=%p base=%p concrete=%p concrete_is_base=%u resolved=%u",
        phase,static_cast<void*>(registry),static_cast<void*>(board),static_cast<void*>(base),
        static_cast<void*>(concrete),static_cast<unsigned>(HasBase(concrete,base)),static_cast<unsigned>(resolved));
    gcet::diagnostics::counters.Detail(line);
    if(!registry)return;
    DescribeBoardType(phase,"canonical",registry->GetType("handle:gameIBlackboard"),board);
    unsigned emitted=0;
    auto* system=concrete?concrete:base;
    for(unsigned depth=0;system&&depth<32&&emitted<16;++depth,system=system->parent){
        if(system->funcs.Size()>8192)break;
        for(uint32_t i=0;i<system->funcs.Size()&&emitted<16;++i){
            auto* fn=system->funcs[i];
            if(!fn||(fn->shortName!=CName("Get")&&fn->shortName!=CName("GetLocalInstanced")))continue;
            ++emitted;
            const char* name=fn->shortName==CName("Get")?"Get":"GetLocalInstanced";
            std::snprintf(line,sizeof(line),
                "G-NativeRuntime DIAG Blackboard phase=%s getter=%s owner_hash=%llx native=%u static=%u params=%u return_present=%u",
                phase,name,static_cast<unsigned long long>(system->GetName().hash),
                static_cast<unsigned>(fn->flags.isNative),static_cast<unsigned>(fn->flags.isStatic),
                static_cast<unsigned>(fn->params.Size()),
                static_cast<unsigned>(fn->returnType&&fn->returnType->type));
            gcet::diagnostics::counters.Detail(line);
            DescribeBoardType(phase,name,fn->returnType?fn->returnType->type:nullptr,board);
        }
    }
    std::snprintf(line,sizeof(line),"G-NativeRuntime DIAG Blackboard phase=%s getter_descriptors=%u",phase,emitted);
    gcet::diagnostics::counters.Detail(line);
}
void BoardRegistryProbe(IScriptable*,CStackFrame* frame,int32_t* out,int64_t){
    frame->code++;
    if(!out)return;
    Record(Lane::BoardProbe,Code::Attempt);
    const auto resolved=ResolveBoardHandle<CName>(CRTTISystem::Get(),ExactBoardHandle);
    DescribeBoardRegistry("console",resolved.type!=nullptr);
    *out=resolved.type?1:0;
    Record(Lane::BoardProbe,Code::Complete);
}
#endif
struct Arg {
    const char* type;const char* name;bool out=false;
    CName registeredName{};
    rtti::IType* boardDescriptor=nullptr;
    CName TypeName() const {return registeredName.IsNone()?CName(type):registeredName;}
};
template<class T>
void Register(Lane lane,const char* name,T handler,std::initializer_list<Arg> args) {
    auto* rtti=CRTTISystem::Get();
    auto missing=[&](const char* type,const char* param){
        char line[320];
        std::snprintf(line,sizeof(line),"G-NativeRuntime registration lane=%s function=%s missing_type=%s parameter=%s registry=%u",
            gcet::diagnostics::LaneNames[static_cast<size_t>(lane)],name,type,param,static_cast<unsigned>(rtti!=nullptr));
        gcet::diagnostics::counters.Detail(line);
        gcet::diagnostics::Registration(lane,Code::RegisterTypeMissing);
    };
    if(!rtti||!rtti->GetType("Int32")){missing("Int32","return");return;}
    // Observe all missing argument types at registration, without registering
    // a function that the previous first-missing check would have refused.
    bool allTypes=true;
    for(const auto& a:args){
        // Only the already-proven first Blackboard receiver may use a
        // native descriptor directly; every other argument keeps the SDK
        // name lookup. Revalidate the precise handle layout before use.
        const bool valid=a.boardDescriptor
            ? (lane==Lane::Board4Int||lane==Lane::Board3IntBool)&&
                &a==args.begin()&&!a.out&&
                ExactBoardHandle(a.boardDescriptor,rtti->GetClass("gameIBlackboard"))
            : rtti->GetType(a.TypeName())!=nullptr;
        if(!valid){missing(a.type,a.name);allTypes=false;}
    }
    if(!allTypes)return;
    // CET's own 264-byte marshalling buffer fits at most 15 ordinary
    // 17-byte parameters and the ParamEnd opcode.
    if(args.size()>15){gcet::diagnostics::Registration(lane,Code::RegisterParamFailed);return;}
    auto* fn=CGlobalFunction::Create(name,name,handler);
    if(!fn){gcet::diagnostics::Registration(lane,Code::RegisterCreateFailed);return;}
    fn->flags={.isNative=true,.isStatic=true};
    if(!fn->SetReturnType("Int32")){gcet::diagnostics::Registration(lane,Code::RegisterReturnFailed);return;}
    for(const auto& a:args){
        if(a.boardDescriptor){
            // The pinned SDK AddParam resolves a name, calls this exact
            // property factory with these flags/offset, then appends it.
            // Reuse that construction for the engine-owned handle pointer;
            // never register a synthetic RTTI type or mutate an engine method.
            CProperty::Flags flags{};
            auto* param=CProperty::Create(a.boardDescriptor,a.name,nullptr,
                fn->unkAC,nullptr,flags);
            if(!param){gcet::diagnostics::Registration(lane,Code::RegisterParamFailed);return;}
            fn->params.PushBack(param);
        }else if(!fn->AddParam(a.TypeName(),a.name,a.out)){
            gcet::diagnostics::Registration(lane,Code::RegisterParamFailed);return;
        }
    }
    rtti->RegisterFunction(fn);
    gcet::diagnostics::Registration(lane,Code::Registered);
}
}
void ResetProducerReads() noexcept {g_generation.fetch_add(1,std::memory_order_acq_rel);}
void RegisterProducerReads(){
    ResetProducerReads();
    Register(Lane::Pose,"GCETReadPlayerPoseV1",ReadPose<false>,{
        {"handle:entEntity","player"},{"Vector4","position",true},
        {"Quaternion","orientation",true},{"Float","yaw",true}});
    Register(Lane::SharedPose,"GCETReadSharedPlayerPoseV1",ReadPose<true>,{
        {"handle:entEntity","player"},{"Vector4","position",true},
        {"Quaternion","orientation",true},{"Float","yaw",true}});
    // Same ordered producer; do not marshal an unused Quaternion into Lua.
    Register(Lane::PositionEuler,"GCETReadPlayerPositionEulerV1",ReadPose<true,true>,{
        {"handle:entEntity","player"},{"Vector4","position",true},
        {"EulerAngles","angles",true}});
    // Blackboard functions remain deferred until Running entry, after
    // script signature binding. Only diagnostic builds expose the probe.
#if GCET_NATIVE_DIAGNOSTICS
    Register(Lane::BoardProbe,"GCETBlackboardRegistryProbeV1",BoardRegistryProbe,{});
#endif
}
void RegisterBlackboardReads(){
    // RED4ext's Running OnEnter is one-shot on return true. Explicitly
    // guard repeated invocation too; no retry in RunningUpdate or Lua.
    static bool attempted=false;
    if(attempted)return;
    attempted=true;
    auto* registry=CRTTISystem::Get();
    if(!registry){
        gcet::diagnostics::Registration(Lane::Board4Int,Code::RegisterTypeMissing);
        gcet::diagnostics::Registration(Lane::Board3IntBool,Code::RegisterTypeMissing);
        return;
    }
    if(registry->GetFunction("GCETReadBlackboard4IntV1")||
       registry->GetFunction("GCETReadBlackboard3IntBoolV1")){
        gcet::diagnostics::counters.Detail(
            "G-NativeRuntime Blackboard registration refused: existing global name");
        gcet::diagnostics::Registration(Lane::Board4Int,Code::RegisterCreateFailed);
        gcet::diagnostics::Registration(Lane::Board3IntBool,Code::RegisterCreateFailed);
        return;
    }
    const auto boardHandle=ResolveBoardHandle<CName>(registry,ExactBoardHandle);
    // Use the actual canonical registered type proven by #111. Do not
    // publish a late function from an unregistered descriptor.
    if(!boardHandle.type||boardHandle.directDescriptor){
        gcet::diagnostics::counters.Detail(
            "G-NativeRuntime Blackboard: no proven unique native strong handle for gameIBlackboard");
        gcet::diagnostics::Registration(Lane::Board4Int,Code::RegisterTypeMissing);
        gcet::diagnostics::Registration(Lane::Board3IntBool,Code::RegisterTypeMissing);
#if GCET_NATIVE_DIAGNOSTICS
        DescribeBoardRegistry("running_enter",false);
#endif
        return;
    }
#if GCET_NATIVE_DIAGNOSTICS
    {
        char line[192];
        std::snprintf(line,sizeof(line),"G-NativeRuntime DIAG Blackboard phase=running_enter verified engine handle hash=%llx mode=%s",
            static_cast<unsigned long long>(boardHandle.type->GetName().hash),
            boardHandle.directDescriptor?"native_descriptor":"registered_name");
        gcet::diagnostics::counters.Detail(line);
    }
    DescribeBoardRegistry("running_enter",true);
#endif
    // CET's initial bare-global mapping has already run. Its Game
    // accessor resolves the current RTTI global dynamically. Preserve
    // names/argument ABI; no mapper or sandbox mutation.
    Register(Lane::Board4Int,"GCETReadBlackboard4IntV1",ReadBoard<false>,{
        {"handle:gameIBlackboard","board",false,boardHandle.name,
            boardHandle.directDescriptor?boardHandle.type:nullptr},
        {IntKey::NAME,"key1"},{IntKey::NAME,"key2"},{IntKey::NAME,"key3"},{IntKey::NAME,"key4"},
        {"Int32","value1",true},{"Int32","value2",true},{"Int32","value3",true},{"Int32","value4",true}});
    Register(Lane::Board3IntBool,"GCETReadBlackboard3IntBoolV1",ReadBoard<true>,{
        {"handle:gameIBlackboard","board",false,boardHandle.name,
            boardHandle.directDescriptor?boardHandle.type:nullptr},
        {IntKey::NAME,"key1"},{IntKey::NAME,"key2"},{IntKey::NAME,"key3"},{BoolKey::NAME,"key4"},
        {"Int32","value1",true},{"Int32","value2",true},{"Int32","value3",true},{"Bool","value4",true}});
}
}
