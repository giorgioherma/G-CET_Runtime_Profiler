#pragma once
#include <cstdint>
#include <type_traits>

namespace gcet::producer {
// The actual Get/GetLocalInstanced methods belong to gameBlackboardSystem,
// not its abstract interface. Use live native signatures, never a guessed
// handle type. The name lookup is an SDK convenience, not the identity of
// the engine-owned RTTI descriptor in CProperty.
template<class Name,class Type>
struct BoardHandleResolution {
    Name name{};
    Type* type=nullptr;
    bool directDescriptor=false;
};
template<class Name,class Registry,class ExactHandle>
auto ResolveBoardHandle(Registry* registry,ExactHandle exact){
    using Type=std::remove_pointer_t<decltype(registry->GetType(Name{}))>;
    using Resolution=BoardHandleResolution<Name,Type>;
    if(!registry)return Resolution{};
    auto* board=registry->GetClass("gameIBlackboard");
    if(!board)return Resolution{};
    constexpr Name expected("handle:gameIBlackboard");
    if(auto* canonical=registry->GetType(expected);exact(canonical,board))
        return Resolution{expected,canonical,false};

    auto* base=registry->GetClass("gameIBlackboardSystem");
    auto* concrete=registry->GetClass("gameBlackboardSystem");
    if(!base)return Resolution{};
    // Establish the actual concrete class relation before inspecting methods.
    if(concrete){
        auto* parent=concrete;
        for(unsigned depth=0;parent&&parent!=base&&depth<32;++depth)parent=parent->parent;
        if(parent!=base)return Resolution{};
    }
    Type* selected=nullptr;
    Name registeredName{};
    unsigned nativeProof=0;
    auto consider=[&](auto* fn,unsigned proof){
        if(!fn||!fn->returnType||!fn->flags.isNative)return true;
        auto* candidate=fn->returnType->type;
        if(!exact(candidate,board))return true;
        if(selected&&selected!=candidate)return false;
        selected=candidate;
        nativeProof|=proof;
        auto name=candidate->GetName();
        auto computed=candidate->GetComputedName();
        auto* named=name.IsNone()?nullptr:registry->GetType(name);
        auto* calculated=computed.IsNone()?nullptr:registry->GetType(computed);
        if(named==candidate)registeredName=name;
        else if(calculated==candidate)registeredName=computed;
        // A conflicting native name is not permission to use a different
        // descriptor. The computed name can be an alias of the inner class;
        // only an exact handle pointer qualifies as a registered name.
        else if(named&&named!=candidate)return false;
        return true;
    };
    auto* system=concrete?concrete:base;
    for(unsigned depth=0;system&&depth<32;++depth,system=system->parent){
        if(system->funcs.Size()>8192)return Resolution{};
        for(uint32_t i=0;i<system->funcs.Size();++i){
            auto* fn=system->funcs[i];
            if(!fn||fn->flags.isStatic)continue;
            if(fn->shortName==Name("Get")){
                if(!consider(fn,1))return Resolution{};
            }else if(fn->shortName==Name("GetLocalInstanced")){
                if(!consider(fn,2))return Resolution{};
            }
        }
    }
    if(system)return Resolution{};
    // A native name is preferable, as before. If the engine exposes the
    // same strong handle through BOTH distinct native getter signatures,
    // its existing descriptor can be used with SDK CProperty::Create
    // even if the convenience name lookup cannot find it.
    if(selected&&!registeredName.IsNone())
        return Resolution{registeredName,selected,false};
    if(selected&&nativeProof==3)
        return Resolution{Name{},selected,true};
    return Resolution{};
}
}
