#pragma once
#include <cstdint>

namespace gcet::producer {
// Use only registered, exact strong-handle descriptors exposed by the
// engine's own blackboard-system getters. The SDK-facing predicate checks
// class, handle kind, size and alignment before this lookup admits a type.
template<class Name,class Registry,class ExactHandle>
Name RegisteredBoardHandleName(Registry* registry,ExactHandle exact){
    if(!registry)return {};
    auto* board=registry->GetClass("gameIBlackboard");
    if(!board)return {};
    constexpr Name expected("handle:gameIBlackboard");
    if(exact(registry->GetType(expected),board))return expected;
    auto* system=registry->GetClass("gameIBlackboardSystem");
    decltype(registry->GetType(Name{})) selected=nullptr;
    Name name{};
    for(unsigned depth=0;system&&depth<32;++depth,system=system->parent){
        if(system->funcs.Size()>8192)return {};
        for(uint32_t i=0;i<system->funcs.Size();++i){
            auto* fn=system->funcs[i];
            if(!fn||!fn->returnType||
               (fn->shortName!=Name("Get")&&fn->shortName!=Name("GetLocalInstanced")))continue;
            auto* candidate=fn->returnType->type;
            if(!exact(candidate,board))continue;
            auto registered=candidate->GetName();
            if(registered.IsNone()||registry->GetType(registered)!=candidate)
                registered=candidate->GetComputedName();
            if(registered.IsNone()||registry->GetType(registered)!=candidate)continue;
            if(selected&&selected!=candidate)return {};
            selected=candidate;name=registered;
        }
    }
    if(system)return {}; // bounded traversal did not complete
    return name;
}
}
