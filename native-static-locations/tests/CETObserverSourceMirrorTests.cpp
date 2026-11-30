#include "CETObserverSourceMirror.hpp"
#include <array>
#include <cstdlib>
#include <iostream>
using namespace gcet::cet_dispatch;
static void Check(bool pass,const char* why){if(!pass){std::cerr<<why<<'\n';std::abort();}}
int main(){
    constexpr uint64_t owner=17,other=18;
    constexpr uintptr_t chain=0x1000,parent=0x2000;
    constexpr uint64_t name=33;
    SourceObserverMirror m(owner);
    auto bind=[&](uintptr_t context,uint32_t phase=SourceBefore){
        Check(m.Prepare(owner,parent,name),"prepare");
        auto h=m.Bind(owner,{chain,context,parent,name,phase,0});
        Check(h>0,"exact source context bind");return h;
    };
    Check(!m.Prepare(other,parent,name),"foreign prepare");
    Check(m.Prepare(owner,parent,name),"first preparation");
    Check(!m.Prepare(owner,parent,name),"pending identity cannot be overwritten");
    Check(!m.Bind(owner,{chain,0x3000,parent,name+1,SourceBefore,0}),"different callback target refused");
    auto a=bind(0x3000),b=bind(0x3010),after=bind(0x3020,SourceAfter);
    Check(m.Set(owner,a,false)&&m.Set(owner,b,false)&&m.Set(owner,after,false),"mirror sleep");
    Check(m.CanSkip(owner,chain,0x3000,SourceBefore),"individual dormant");
    Check(!m.CanSkip(other,chain,0x3000,SourceBefore),"foreign dispatch stock");
    Check(!m.CanSkip(owner,chain,0x3000,SourceAfter),"phase identity");
    Check(m.CanBypass(owner,chain,2,0,0,false),"all proven before asleep");
    Check(!m.CanBypass(owner,chain,3,0,0,false),"append/unmanaged context retains marshalling");
    Check(!m.CanBypass(owner,chain,2,1,0,false),"After may wake during original");
    Check(!m.CanBypass(owner,chain,2,0,1,false),"Override untouched");
    Check(!m.CanBypass(owner,chain,2,0,0,true),"GC obligation untouched");
    Check(!m.CanBypass(other,chain,2,0,0,false),"foreign thread stock");
    Check(m.Set(owner,a,true),"wake first before");
    Check(!m.CanBypass(owner,chain,2,0,0,false),"wake revokes complete bypass");
    std::array<int,3> trace{};int count=0;
    if(!m.CanSkip(owner,chain,0x3000,SourceBefore)){trace[count++]=1;Check(m.Set(owner,b,true),"wake next");}
    if(!m.CanSkip(owner,chain,0x3010,SourceBefore))trace[count++]=2;
    Check(m.Set(owner,after,true),"original wakes after");
    if(!m.CanSkip(owner,chain,0x3020,SourceAfter))trace[count++]=3;
    Check(count==3&&trace==std::array<int,3>{1,2,3},"same dispatch wake/order");
    Check(m.Set(owner,a,false)&&m.Set(owner,b,false),"sleep again");
    Check(m.Release(owner,b),"release removes sleep coverage");
    Check(!m.CanBypass(owner,chain,2,0,0,false)&&!m.CanSkip(owner,chain,0x3010,SourceBefore),"release retains stock");
    Check(m.Prepare(owner,parent,name),"pending before Clear");
    m.Invalidate();
    Check(!m.CanSkip(owner,chain,0x3000,SourceBefore),"Clear fail open");
    Check(!m.Bind(owner,{chain,0x3010,parent,name,SourceBefore,0}),"old prepared identity not rebound");
    auto fresh=bind(0x3000);
    Check(fresh!=a&&!m.CanSkip(owner,chain,0x3000,SourceBefore),"address reuse begins active");
    Check(m.Set(owner,fresh,false),"fresh sleep");
    Check(!m.Set(other,fresh,true)&&!m.CanSkip(owner,chain,0x3000,SourceBefore),"failed wake revokes sleep");
    auto last=bind(0x3000);
    Check(m.Set(owner,last,false),"sleep after actual fresh bind");
    m.Retire();
    Check(!m.CanBypass(owner,chain,1,0,0,false)&&!m.CanSkip(owner,chain,0x3000,SourceBefore)&&
          !m.Prepare(owner,parent,name),"retirement stock");
    DispatchEpoch e;IndividualObserverBindings<8> table(e,owner);
    auto t1=table.Bind(owner,e.Current(),{0x1000,0x4000,ObserverPhase::Before});
    auto t2=table.Bind(owner,e.Current(),{0x1080,0x4010,ObserverPhase::Before});
    Check(t1&&t2&&table.SetDemand(owner,t1,false)&&table.SetDemand(owner,t2,false),"aggregate collision fixture");
    Check(table.CanBypassBefore(owner,0x1000,1,0,0,false)&&
          !table.CanBypassBefore(owner,0x1080,1,0,0,false)&&
          table.CanSkip(owner,{0x1080,0x4010,ObserverPhase::Before}),"collision only refuses whole chain");
    Check(table.Release(owner,t1)&&!table.CanBypassBefore(owner,0x1080,1,0,0,false),"no aggregate slot recycling");
    std::cout<<"PASS source-owned demand mirror: identity, O(1) whole-Before coverage, mixed context, wake order, Clear, collision, retirement\n";
}
