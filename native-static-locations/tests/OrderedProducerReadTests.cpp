#include "OrderedProducerRead.hpp"
#include "TypedProducerResult.hpp"
#include "RegisteredBoardHandle.hpp"
#include <string_view>
#include <cstring>
#include <stdexcept>
#include <array>
#include <cstdlib>
#include <iostream>
#include <vector>
using namespace gcet::producer;
static void Require(bool b,const char* why){if(!b){std::cerr<<why<<"\n";std::exit(1);}}
struct FakeType {
    size_t size=16,alignment=16;
    int constructs=0,destructs=0;
    std::vector<int> trace;
    size_t GetSize()const{return size;}
    size_t GetAlignment()const{return alignment;}
    void Construct(void* p){
        Require(reinterpret_cast<uintptr_t>(p)%16==0,"RTTI result alignment");
        ++constructs;trace.push_back(1);
        std::memset(p,0x31,size);
    }
    void Destruct(void*){
        ++destructs;trace.push_back(4);
    }
};
static void CheckTypedResult(){
    FakeType type;
    std::array<uint32_t,4> output{9,9,9,9};
    auto copy=[&](const void* p){
        type.trace.push_back(3);
        std::memcpy(output.data(),p,sizeof(output));return true;
    };
    auto invoke=[&](void* p){
        type.trace.push_back(2);
        Require(*static_cast<unsigned char*>(p)==0x31,"RTTI construct must precede invocation");
        std::array<uint32_t,4> value{1,2,3,0x12345678};
        std::memcpy(p,value.data(),sizeof(value));return true;
    };
    Require(ReadTypedResult<16>(&type,invoke,copy)&&output==std::array<uint32_t,4>{1,2,3,0x12345678},
            "typed result including fourth component");
    Require(type.trace==std::vector<int>{1,2,3,4}&&type.constructs==1&&type.destructs==1,
            "RTTI construction/copy/destruction order");
    type.trace.clear();output={9,9,9,9};
    Require(!ReadTypedResult<16>(&type,[&](void*){type.trace.push_back(2);return false;},copy)&&
            output==std::array<uint32_t,4>{9,9,9,9}&&type.trace==std::vector<int>{1,2,4},
            "failed call must destruct without copying");
    type.trace.clear();
    Require(!ReadTypedResult<16>(&type,invoke,[&](const void*){type.trace.push_back(3);return false;})&&
            type.trace==std::vector<int>{1,2,3,4},"decode failure cleanup");
    type.trace.clear();
    try{
        ReadTypedResult<16>(&type,[&](void*)->bool{type.trace.push_back(2);throw std::runtime_error("callback");},copy);
        Require(false,"expected exception");
    }catch(const std::runtime_error&){}
    Require(type.trace==std::vector<int>{1,2,4}&&type.constructs==type.destructs,"exception cleanup");
    type.trace.clear();type.size=17;
    Require(!ReadTypedResult<16>(&type,invoke,copy)&&type.trace.empty(),"size drift must refuse before construct");
    type.size=16;type.alignment=32;
    Require(!ReadTypedResult<16>(&type,invoke,copy)&&type.trace.empty(),"alignment drift must refuse before construct");
    type.alignment=3;
    Require(!ReadTypedResult<16>(&type,invoke,copy)&&type.trace.empty(),"invalid alignment must refuse");
    type.alignment=16;
    alignas(16) std::array<std::byte,32> storage{};
    FakeType foreign;
    Require(ValidOutStorage(storage.data(),&type,&type,16),"direct valid output");
    Require(!ValidOutStorage(storage.data(),&foreign,&type,16),"foreign same-size output");
    Require(!ValidOutStorage(storage.data()+1,&type,&type,16),"misaligned output");
    Require(!ValidOutStorage(storage.data(),static_cast<FakeType*>(nullptr),&type,16),"missing output type");
    Require(InspectOutStorage(storage.data(),&type,&type,16)==OutStorageStatus::Valid,"valid reason");
    Require(InspectOutStorage(nullptr,&type,&type,16)==OutStorageStatus::Null,"null reason");
    Require(InspectOutStorage(storage.data(),static_cast<FakeType*>(nullptr),&type,16)==OutStorageStatus::TypeMissing,"missing RTTI reason");
    Require(InspectOutStorage(storage.data(),&foreign,&type,16)==OutStorageStatus::TypeMismatch,"foreign RTTI reason");
    Require(InspectOutStorage(storage.data()+8,&type,&type,16)==OutStorageStatus::AddressMisaligned,"8-byte CET slot reason");
    type.size=12;
    Require(InspectOutStorage(storage.data(),&type,&type,16)==OutStorageStatus::SizeMismatch,"size reason");
    type.size=16;type.alignment=3;
    Require(InspectOutStorage(storage.data(),&type,&type,16)==OutStorageStatus::AlignmentInvalid,"alignment metadata reason");
    type.alignment=16;
    Require(InspectOutStorage(reinterpret_cast<void*>(UINTPTR_MAX-15),&type,&type,16)==OutStorageStatus::AddressOverflow,"address range reason");
    // Exact live CET layout: base+8 with four float fields. Preserve all
    // bytes, including W / quaternion r, and guard neighboring storage.
    storage.fill(std::byte{0xA5});
    Require(InspectCetFloat4OutStorage(storage.data()+8,&type,&type,true)==OutStorageStatus::Valid,
            "verified CET 8-byte float4 slot");
    Require(InspectCetFloat4OutStorage(storage.data()+8,&type,&type,false)==OutStorageStatus::AddressMisaligned,
            "unproven CET slot admitted");
    Require(InspectCetFloat4OutStorage(storage.data()+4,&type,&type,true)==OutStorageStatus::AddressMisaligned,
            "unobserved alignment admitted");
    Require(InspectCetFloat4OutStorage(storage.data()+8,&foreign,&type,true)==OutStorageStatus::TypeMismatch,
            "same-size foreign RTTI admitted");
    Require(InspectCetFloat4OutStorage(reinterpret_cast<void*>(UINTPTR_MAX-7),&type,&type,true)==OutStorageStatus::AddressOverflow,
            "misaligned overflowing range admitted");
    PublishFloat4(storage.data()+8,1.25f,-2.5f,3.75f,0.625f);
    std::array<float,4> published{};
    std::memcpy(published.data(),storage.data()+8,16);
    Require(published==std::array<float,4>{1.25f,-2.5f,3.75f,0.625f},"complete float4 publication");
    for(size_t i=0;i<storage.size();++i)
        if(i<8||i>=24)Require(storage[i]==std::byte{0xA5},"float4 write crossed slot boundary");
    Require(DisjointOut(storage.data(),16,storage.data()+16,16),"adjacent output slots");
    Require(!DisjointOut(storage.data(),16,storage.data()+8,16),"overlapping outputs");
    std::cout<<"Typed RTTI result: lifecycle, failure, exception, layout and out-slot validation PASS\n";
}
// Exercise the same registry-name selection used by the actual plugin,
// with engine SDK objects modeled only at the relevant descriptor boundary.
struct Name {
    std::string_view value{};
    constexpr Name()=default;
    constexpr Name(const char* s):value(s){}
    bool IsNone()const{return value.empty();}
    bool operator==(const Name&)const=default;
};
struct BoardType {
    Name name,computed;
    bool exact=false;
    Name GetName()const{return name;}
    Name GetComputedName()const{return computed;}
};
struct Property {BoardType* type;};
struct Function {
    Name shortName;Property* returnType;
    struct {bool isNative=true;bool isStatic=false;} flags;
};
struct Functions {
    std::vector<Function*> values;
    uint32_t Size()const{return static_cast<uint32_t>(values.size());}
    Function* operator[](uint32_t i)const{return values[i];}
};
struct BoardClass {Functions funcs;BoardClass* parent=nullptr;};
struct Registry {
    BoardClass board,system,concrete;
    std::vector<std::pair<Name,BoardType*>> types;
    BoardClass* GetClass(Name n){
        if(n==Name("gameIBlackboard"))return &board;
        if(n==Name("gameIBlackboardSystem"))return &system;
        if(n==Name("gameBlackboardSystem"))return &concrete;
        return nullptr;
    }
    BoardType* GetType(Name n){
        for(auto [key,type]:types)if(key==n)return type;
        return nullptr;
    }
};
static void CheckRegisteredBoardHandle(){
    Registry r;
    BoardType canonical{"handle:gameIBlackboard","canonical",true};
    BoardType actual{"unregistered-name","registered-alias",true};
    BoardType wrong{"wrong","wrong",false};
    BoardType second{"other-handle","other-handle",true};
    Property pActual{&actual},pWrong{&wrong},pSecond{&second};
    Function getter{"Get",&pActual},wrongGetter{"Get",&pWrong},other{"Other",&pSecond},
             secondGetter{"GetLocalInstanced",&pSecond};
    r.concrete.parent=&r.system;
    // Regression from loaded #111: native class/method stubs exist
    // during post-register but signatures and canonical handle do not.
    Function startupGet{"Get",nullptr},startupLocal{"GetLocalInstanced",nullptr};
    r.concrete.funcs.values={&startupGet,&startupLocal};
    auto resolve=[&]{return ResolveBoardHandle<Name>(&r,
        [&](BoardType* type,BoardClass* cls){return type&&type->exact&&cls==&r.board;});};
    Require(!resolve().type,"incomplete post-register signature admitted");
    // Script loading completes the same registry before late registration.
    startupGet.returnType=&pActual;startupLocal.returnType=&pActual;
    r.types={{canonical.name,&canonical}};
    Require(resolve().type==&canonical&&!resolve().directDescriptor,
            "completed registry canonical handle unavailable");
    r.types.clear();
    // Regression: abstract interface has no methods. Both real getters
    // are declared on the concrete class.
    r.concrete.funcs.values={&getter,&wrongGetter,&other};
    auto find=[&]{return ResolveBoardHandle<Name>(&r,
        [&](BoardType* type,BoardClass* cls){return type&&type->exact&&cls==&r.board;});};
    r.types={{canonical.name,&canonical}};
    auto resolved=find();
    Require(resolved.name==canonical.name&&resolved.type==&canonical&&!resolved.directDescriptor,
            "existing exact canonical strong handle");
    r.types={{canonical.name,&wrong},{actual.computed,&actual},{second.name,&second}};
    resolved=find();
    Require(resolved.name==actual.computed&&resolved.type==&actual&&!resolved.directDescriptor,
            "concrete getter alias instead of invalid canonical type");
    r.concrete.funcs.values.push_back(&secondGetter);
    Require(!find().type,"ambiguous registered strong handles");
    r.concrete.funcs.values.pop_back();
    r.types={{canonical.name,&wrong},{actual.computed,&wrong}};
    Require(!find().type,"single getter type does not resolve to identical registered descriptor");
    r.types.clear();
    Require(!find().type,"missing handle must not be fabricated from one getter");
    Function localGetter{"GetLocalInstanced",&pActual};
    r.concrete.funcs.values.push_back(&localGetter);
    resolved=find();
    Require(resolved.type==&actual&&resolved.name.IsNone()&&resolved.directDescriptor,
            "both native getters expose the identical engine-owned handle without a registered name");
    localGetter.flags.isNative=false;
    Require(!find().type,"script-only getter cannot prove unregistered native descriptor");
    localGetter.flags.isNative=true;
    localGetter.flags.isStatic=true;
    Require(!find().type,"static getter cannot prove instance signature");
    localGetter.flags.isStatic=false;
    r.types={{actual.name,&wrong}};
    Require(!find().type,"conflicting native descriptor name");
    r.types.clear();
    r.concrete.parent=nullptr;
    Require(!find().type,"unrelated concrete class must not provide handle");
    r.concrete.parent=&r.system;
    r.concrete.funcs.values={&wrongGetter,&other};
    Require(!find().type,"unrelated return descriptor rejected");
    std::cout<<"Blackboard handle: canonical, concrete getter alias, native descriptor, foreign, ambiguous and missing registration PASS\n";
}
int main(){
    CheckTypedResult();
    CheckRegisteredBoardHandle();
    // Exact same helper invoked by the plugin's actual pose and PSM
    // handlers. Each failure position must stop at that read, never publish
    // partial output or invoke a reader on admission refusal.
    using Values=std::array<int,4>;
    for(int fail=-1;fail<=4;++fail){
        Values value{9,9,9,9};std::vector<int> trace;
        auto read=[&](int i){return [&,i](Values& target){
            trace.push_back(i);target[i]=i+1;return fail!=i;
        };};
        auto r=ReadOrdered(value,[&]{return fail!=-1;},[]{return true;},read(0),read(1),read(2),read(3));
        if(fail==-1){
            Require(r==ReadResult::Unsupported&&trace.empty(),"preflight executed a getter");
        }else if(fail<4){
            Require(r==ReadResult::Failed&&trace.size()==static_cast<size_t>(fail+1),"failed prefix replay or continuation");
        }else{
            Require(r==ReadResult::Complete&&value==Values{1,2,3,4},"complete publication incorrect");
        }
        if(fail<4)Require(value==Values{9,9,9,9},"partial output published");
        for(size_t i=0;i<trace.size();++i)Require(trace[i]==static_cast<int>(i),"read order changed");
    }
    // Model invalidation from a callback inside any native getter,
    // including the final read: never replay or publish an invalid epoch.
    for(int invalidate=-1;invalidate<=4;++invalidate){
        Values value{9,9,9,9};std::vector<int> trace;
        unsigned generation=invalidate==-1?2u:1u;
        auto read=[&](int i){return [&,i](Values& target){
            trace.push_back(i);target[i]=i+1;
            if(invalidate==i)++generation;
            return true;
        };};
        auto r=ReadOrdered(value,[]{return true;},[&]{return generation==1;},
                           read(0),read(1),read(2),read(3));
        if(invalidate==-1)
            Require(r==ReadResult::Unsupported&&trace.empty(),"invalid entry epoch admitted");
        else if(invalidate<4)
            Require(r==ReadResult::Failed&&trace.size()==static_cast<size_t>(invalidate+1),
                    "invocation after reentrant invalidation or replayed prefix");
        else
            Require(r==ReadResult::Complete&&value==Values{1,2,3,4},"valid epoch publication");
        if(invalidate<4)Require(value==Values{9,9,9,9},"invalid epoch output published");
    }
    std::cout<<"Native producer read: preflight, exact order, each failure boundary, reentrant invalidation and atomic publication PASS\n";
}
