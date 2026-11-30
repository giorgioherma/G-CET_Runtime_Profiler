#include "CETObserverBinding.hpp"
#include <array>
#include <cstdlib>
#include <iostream>
using namespace gcet::cet_dispatch;
static void Check(bool pass,const char* why){if(!pass){std::cerr<<why<<'\n';std::abort();}}
int main(){
    DispatchEpoch epoch;
    constexpr uint64_t owner=17,foreign=18;
    constexpr uintptr_t chain=0x1000;
    IndividualObserverBindings<256> m(epoch,owner);
    IndividualIdentity a{chain,0x3000,ObserverPhase::Before},
        b{chain,0x3010,ObserverPhase::Before}, after{chain,0x3020,ObserverPhase::After},
        unknown{chain,0x3030,ObserverPhase::Before};
    auto ha=m.Bind(owner,epoch.Current(),a),hb=m.Bind(owner,epoch.Current(),b),
        hc=m.Bind(owner,epoch.Current(),after);
    Check(ha&&hb&&hc,"proven independent contexts");
    // Lua's already-computed demand, never native decision making.
    Check(m.SetDemand(owner,ha,false)&&m.SetDemand(owner,hb,false)&&m.SetDemand(owner,hc,false),"sleep");
    Check(m.CanBypassBefore(owner,chain,2,0,0,false),"all Before asleep");
    Check(!m.CanBypassBefore(owner,chain,3,0,0,false)&&!m.CanSkip(owner,unknown),"foreign append");
    Check(!m.CanBypassBefore(owner,chain,2,1,0,false),"After can wake in original");
    Check(!m.CanBypassBefore(owner,chain,2,0,1,false),"Override retained");
    Check(!m.CanBypassBefore(owner,chain,2,0,0,true),"GC retained");
    Check(!m.CanSkip(foreign,a)&&!m.CanBypassBefore(foreign,chain,2,0,0,false),"foreign thread stock");
    Check(m.SetDemand(owner,ha,true)&&!m.CanBypassBefore(owner,chain,2,0,0,false),"wake revokes bypass");
    std::array<int,3> trace{};size_t n=0;
    if(!m.CanSkip(owner,a)){trace[n++]=1;Check(m.SetDemand(owner,hb,true),"same dispatch wake");}
    if(!m.CanSkip(owner,b))trace[n++]=2;
    Check(m.SetDemand(owner,hc,true),"original wakes After");
    if(!m.CanSkip(owner,after))trace[n++]=3;
    Check(n==3&&trace==std::array<int,3>{1,2,3},"preserve original order");
    Check(m.SetDemand(owner,ha,false)&&m.SetDemand(owner,hb,false),"sleep again");
    Check(m.Release(owner,hb)&&!m.CanBypassBefore(owner,chain,2,0,0,false),"release stock");
    const auto old=epoch.Current();
    epoch.Disable();
    Check(!m.CanSkip(owner,a)&&!m.SetDemand(owner,ha,false),"Clear invalidates before destruction");
    Check(epoch.CompleteLockedClear(),"verified new locked callback");
    Check(!m.Bind(owner,old,a),"stale bind refused");
    auto fresh=m.Bind(owner,epoch.Current(),a);
    Check(fresh&&fresh!=ha&&!m.CanSkip(owner,a),"pointer reuse active");
    Check(m.SetDemand(owner,fresh,false)&&m.CanBypassBefore(owner,chain,1,0,0,false),"new epoch count");
    DispatchEpoch e;IndividualObserverBindings<8> table(e,owner);
    auto t1=table.Bind(owner,e.Current(),{0x1000,0x4000,ObserverPhase::Before});
    auto t2=table.Bind(owner,e.Current(),{0x1080,0x4010,ObserverPhase::Before});
    Check(t1&&t2&&table.SetDemand(owner,t1,false)&&table.SetDemand(owner,t2,false),"aggregate collision");
    Check(table.CanBypassBefore(owner,0x1000,1,0,0,false)&&
          !table.CanBypassBefore(owner,0x1080,1,0,0,false)&&
          table.CanSkip(owner,{0x1080,0x4010,ObserverPhase::Before}),"only affected chain refuses bypass");
    Check(table.Release(owner,t1)&&!table.CanBypassBefore(owner,0x1080,1,0,0,false),"no unsafe slot recycling");
    std::cout<<"PASS native-only demand table, append, phase ordering, Clear, aggregate collision\n";
}
