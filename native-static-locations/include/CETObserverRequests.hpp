#pragma once
#include <array>
#include <cstddef>
#include <cstdint>
#include <limits>

namespace gcet::cet_dispatch {
// Cold request ownership, serialized by the existing Session requestsLock.
// Never accessed by the ordinary native dispatch gate. Tickets are not
// demand handles; neither can be reused across an epoch reset.
template<size_t Capacity=64>
class ObserverRequests {
public:
    struct Request {
        uintptr_t parent=0;
        uint64_t name=0;
        int32_t handle=0,ticket=0;
        uintptr_t chain=0,context=0;
        bool poisoned=false,after=false;
        bool Pending()const noexcept{return parent&&!handle&&!poisoned;}
    };
private:
    std::array<Request,Capacity> entries_{};
    int32_t next_=0;
public:
    auto begin()noexcept{return entries_.begin();}
    auto end()noexcept{return entries_.end();}
    auto begin()const noexcept{return entries_.begin();}
    auto end()const noexcept{return entries_.end();}
    Request* Legacy(uintptr_t parent,uint64_t name)noexcept{
        for(auto& r:entries_)if(r.parent==parent&&r.name==name&&!r.ticket&&!r.poisoned)return &r;
        return nullptr;
    }
    Request* Ticket(int32_t ticket)noexcept{
        if(ticket<=0)return nullptr;
        for(auto& r:entries_)if(r.ticket==ticket&&!r.poisoned)return &r;
        return nullptr;
    }
    Request* Add(uintptr_t parent,uint64_t name,bool ticketed,bool after=false)noexcept{
        if(!parent||!name||(!ticketed&&(after||Legacy(parent,name))))return nullptr;
        if(ticketed&&next_==std::numeric_limits<int32_t>::max())return nullptr;
        for(auto& r:entries_)if(!r.parent){
            r={parent,name,0,ticketed?++next_:0};r.after=after;return &r;
        }
        return nullptr;
    }
    bool PendingTarget(uintptr_t parent,uint64_t name)const noexcept{
        for(const auto& r:entries_)if(r.Pending()&&r.parent==parent&&r.name==name)return true;
        return false;
    }
    Request* Claimed(uintptr_t chain,uintptr_t context)noexcept{
        if(!chain||!context)return nullptr;
        for(auto& r:entries_)if(r.chain==chain&&r.context==context)return &r;
        return nullptr;
    }
    // A conflicting owner of the exact same callback cannot safely share
    // demand. Caller revokes its handle first. Retain identity until Clear,
    // so a later third request cannot reauthorize the conflicted context.
    void Poison(Request& r)noexcept{r.handle=0;r.poisoned=true;}
    void ResetAfterLockedClear()noexcept{entries_={};}
};
}
