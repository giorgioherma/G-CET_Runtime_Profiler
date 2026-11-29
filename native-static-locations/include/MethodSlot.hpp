#pragma once
#include <array>
#include <cstddef>
#include <cstdint>

namespace gcet::producer {
// A bounded metadata lease, not a game-object handle or a sample cache.
// Every hit checks the live owner lineage and the exact currently occupied
// method slot before allowing a descriptor dereference. Session/RTTI reset
// destroys the lease; an incompatible shape is resolved again or refused.
template<class Class,class Method,class Adapter,size_t MaxDepth=32>
class MethodSlot final {
    struct Level {Class* cls=nullptr;const void* storage=nullptr;uint32_t size=0;};
public:
    void Reset(){count_=0;method_=nullptr;owner_=0;slot_=0;}
    template<class Check,class Matches,class SameName>
    Method* Get(Class* root,bool isStatic,Check&& check,Matches&& matches,SameName&& sameName) const {
        std::array<Method*,1> out{};
        const std::array<const MethodSlot*,1> leases{this};
        return GetGroup(leases,root,isStatic,out,
            [&](size_t,Method* m){return check(m);},
            [&](size_t,Method* m){return matches(m);},sameName)?out[0]:nullptr;
    }
    // Same receiver, same static/instance family, same metadata phase.
    // Scan every live matching-name set once together, not once per lease.
    // Never carry this result across an engine invocation: subsequent reads
    // still perform their original independent revalidation.
    template<size_t N,class Check,class Matches,class SameName>
    static bool GetGroup(const std::array<const MethodSlot*,N>& leases,Class* root,bool isStatic,
                         std::array<Method*,N>& out,Check&& check,Matches&& matches,SameName&& sameName){
        static_assert(N>0);
        out.fill(nullptr);
        if(!root||!leases[0])return false;
        const auto count=leases[0]->count_;
        for(auto* lease:leases)
            if(!lease||!lease->method_||lease->count_!=count||isStatic!=lease->static_)
                return false;
        auto* cur=root;
        std::array<Method*,N> first{};
        for(size_t i=0;i<count;++i){
            if(!cur)return false;
            for(auto* lease:leases)
                if(cur!=lease->levels_[i].cls)return false;
            const auto size=Adapter::Size(cur,isStatic);
            for(auto* lease:leases)
                if(size!=lease->levels_[i].size)return false;
            const auto storage=Adapter::Storage(cur,isStatic);
            for(auto* lease:leases)
                if(storage!=lease->levels_[i].storage)return false;
            // Full name-set validation is still mandatory: an in-place
            // mutation or a same-size replacement can shadow a cached slot.
            for(uint32_t j=0;j<size;++j){
                auto* candidate=Adapter::At(cur,isStatic,j);
                if(!candidate)continue;
                for(size_t k=0;k<N;++k){
                    if(!matches(k,candidate))continue;
                    if(!first[k])first[k]=candidate;
                    const auto* lease=leases[k];
                    if(first[k]!=lease->method_||!sameName(lease->method_,candidate))
                        return false;
                }
            }
            cur=Adapter::Parent(cur);
        }
        if(cur)return false;
        for(size_t k=0;k<N;++k){
            const auto* lease=leases[k];
            if(lease->owner_>=count||first[k]!=lease->method_)return false;
            const auto& owner=lease->levels_[lease->owner_];
            if(lease->slot_>=owner.size||Adapter::At(owner.cls,isStatic,lease->slot_)!=lease->method_||
               !check(k,lease->method_))return false;
        }
        out=first;
        return true;
    }
    bool Bind(Class* root,bool isStatic,Class* owner,uint32_t slot,Method* method){
        Reset();
        if(!root||!owner||!method)return false;
        for(auto* cur=root;cur;cur=Adapter::Parent(cur)){
            if(count_==MaxDepth){Reset();return false;}
            const auto size=Adapter::Size(cur,isStatic);
            if(size>8192){Reset();return false;}
            if(cur==owner){
                if(slot>=size||Adapter::At(cur,isStatic,slot)!=method){Reset();return false;}
                owner_=count_;slot_=slot;method_=method;
            }
            levels_[count_++]={cur,Adapter::Storage(cur,isStatic),size};
        }
        if(!method_){Reset();return false;}
        static_=isStatic;return true;
    }
private:
    std::array<Level,MaxDepth> levels_{};
    size_t count_=0,owner_=0;
    uint32_t slot_=0;
    Method* method_=nullptr;
    bool static_=false;
};
}
