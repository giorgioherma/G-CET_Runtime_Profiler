"""Execute the current native timing classes with a deterministic test clock.

These are deliberately artificial bookkeeping costs, not game timings.
The actual Scope and DeepTraceScope bodies are extracted, never reimplemented.
The patcher must place the same envelope at all four protected call sites.
"""
from pathlib import Path
import re
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
native = root / "native-profiler-build/v2.11.0"
header = (native / "CETRuntimeProfiler.h").read_text(encoding="utf-8-sig")
start = header.index("    class Scope\n")
end = header.index("    static CETRuntimeProfiler& Get()", start)
scope = header[start:end]
patch = (native / "Patch-CET-v1.37.1.ps1").read_text(encoding="utf-8-sig")
sites = re.findall(
    r"CETRuntimeProfiler::Scope::NestedEnvelope nestedEnvelope;\s*"
    r"(?:auto\* profilerCounter = ResolveProfilerCounter\([^\n]+\);\s*)?"
    r"CETRuntimeProfiler::DeepTraceScope deepTrace\([^;]+;\s*"
    r"CETRuntimeProfiler::Scope profileScope\((?:aCounter|profilerCounter), &nestedEnvelope\);",
    patch,
)
if len(sites) != 4 or patch.count("CETRuntimeProfiler::DeepTraceScope deepTrace(") != 4:
    raise RuntimeError("Protected event/Before/After/Override envelope wiring changed")

source = r'''
#include <atomic>
#include <chrono>
#include <cstdint>
#include <algorithm>
#include <cassert>
#include <iostream>
#include <stdexcept>
struct lua_State {};
static uint64_t tick=0, bytes=0, reg=0, clocks=0;
static uint64_t gcet_gc_alloc_bytes(){tick+=3;return bytes;}
static uint64_t gcet_gc_scope_set(uint64_t id){tick+=5;auto old=reg;reg=id;return old;}
struct FakeClock {
    using time_point=std::chrono::time_point<std::chrono::steady_clock,std::chrono::nanoseconds>;
    static time_point now(){++clocks;return time_point(std::chrono::nanoseconds(tick));}
};
class CETRuntimeProfiler {
public:
    using Clock=FakeClock;
    struct Counter {uint64_t RegistrationId{},inclusive{},exclusive{},calls{};std::atomic<uint64_t> GrossAllocatedBytes{0};};
    bool active=true, sample=false;
    static CETRuntimeProfiler& Get(){static CETRuntimeProfiler p;return p;}
    bool IsCapturing(){return active;}
    static void Record(Counter* c,uint64_t i,uint64_t e){tick+=7;c->inclusive+=i;c->exclusive+=e;++c->calls;}
    void RecordFrameMultiplicity(Counter*){tick+=11;}
    uint64_t RecordTimeline(Counter*,Clock::time_point,uint64_t,uint64_t){tick+=17;return 13;}
    bool ShouldRecordSpike(uint64_t){tick+=2;return false;}
    void RecordSpike(Counter*,Clock::time_point,uint64_t,uint64_t,uint64_t){}
    bool EnterDeepRegistrationBoundary(Counter*,lua_State*){return false;}
    void ExitDeepRegistrationBoundary(lua_State*){}
    void MaybeRebalanceDeepHotset(){}
    void MaybeRebalanceGcTracer(){}
    bool BeginDeepSample(Counter*,lua_State*){if(sample)tick+=30;return sample;}
    void EndDeepSample(lua_State*){tick+=40;}
#include "scope.inc"
};
int main(){
 using P=CETRuntimeProfiler;using C=P::Counter;auto &p=P::Get();lua_State L;
 auto run=[&](bool nested,bool deep,bool throws){
   C a{1},b{2};tick=bytes=reg=0;p.sample=deep;
   auto child=[&](){
     P::Scope::NestedEnvelope envelope;
     tick+=10;
     P::DeepTraceScope d(&b,&L);P::Scope s(&b,&envelope);
     tick+=50;bytes+=12;
     if(throws)throw std::runtime_error("controlled callback error");
   };
   auto invoke=[&](){try{child();assert(!throws);}catch(const std::runtime_error&){assert(throws);}};
   if(nested){{P::Scope s(&a);tick+=100;bytes+=8;invoke();tick+=100;bytes+=8;}}
   else {{P::Scope s(&a);tick+=200;bytes+=16;}invoke();}
   assert(a.calls==1&&b.calls==1);
   assert(a.exclusive==200&&b.exclusive==50);
   assert(a.GrossAllocatedBytes==16&&b.GrossAllocatedBytes==12);
   assert(reg==0);
   std::cout << (nested?"nested":"flat") << " deep=" << deep << " error=" << throws
      << " parent=" << a.exclusive << " child=" << b.exclusive << " combined=" << a.exclusive+b.exclusive << "\n";
 };
 run(false,false,false);run(true,false,false);run(true,true,false);run(true,true,true);
 // More than one nested depth; explicit direct hook exclusion on each
 // owner must not be added again when the outer envelope closes.
 p.sample=true;C a{1},b{2},c{3};tick=bytes=reg=0;
 {
   P::Scope s(&a);tick+=100;tick+=9;P::Scope::ExcludeProfilerOverhead(9);bytes+=1;
   {
     P::Scope::NestedEnvelope env;tick+=10;P::DeepTraceScope d(&b,&L);P::Scope child(&b,&env);
     tick+=50;bytes+=2;
     {
       P::Scope::NestedEnvelope inner;tick+=10;P::DeepTraceScope dd(&c,&L);P::Scope grand(&c,&inner);
       tick+=25;bytes+=3;tick+=8;P::Scope::ExcludeProfilerOverhead(8);
     }
     tick+=50;bytes+=2;
   }
   tick+=100;bytes+=1;
 }
 assert(a.exclusive==200&&b.exclusive==100&&c.exclusive==25);
 assert(a.GrossAllocatedBytes==2&&b.GrossAllocatedBytes==4&&c.GrossAllocatedBytes==3);
 assert(a.calls==1&&b.calls==1&&c.calls==1&&reg==0);
 // If capture stops before a nested Scope starts, no unmeasured child is
 // silently deducted by the new boundary. Existing off-state semantics win.
 p.sample=false;C stopped{1},off{2};tick=bytes=reg=0;
 {
   P::Scope s(&stopped);tick+=100;
   {P::Scope::NestedEnvelope env;p.active=false;P::Scope inactive(&off,&env);tick+=50;}
   tick+=100;
 }
 assert(stopped.exclusive==250&&off.calls==0&&reg==0);
 auto n=clocks;
 {P::Scope::NestedEnvelope env;P::Scope inactive(&off,&env);tick+=100;}
 assert(clocks==n&&off.calls==0);
 p.active=true;n=clocks;{P::Scope::NestedEnvelope env;}assert(clocks==n);
 std::cout<<"PASS nested timing, three depths, hook exclusion, exception, capture transition, allocations and zero top-level envelope clocks\n";
}
'''
with tempfile.TemporaryDirectory(prefix="gcet-profiler-timing-") as temp:
    tmp = Path(temp)
    (tmp / "scope.inc").write_text(scope, encoding="utf-8")
    (tmp / "contract.cpp").write_text(source, encoding="utf-8")
    subprocess.run(["c++", "-std=c++20", "-Wall", "-Wextra", "-Werror", "-O2",
                    str(tmp / "contract.cpp"), "-o", str(tmp / "contract")], check=True)
    subprocess.run([str(tmp / "contract")], check=True)
