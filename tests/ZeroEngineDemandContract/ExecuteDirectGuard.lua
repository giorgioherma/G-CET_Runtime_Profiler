-- Actual emitted mod source, compatibility host, and canonical Scheduler.
local root, scenario=assert(arg[1]),assert(arg[2])
package.path=root.."/?.lua;"..package.path
local init,shutdown,observers={},{},{}
local update
local asleep,prepared,bound=false,false,false
local transitions,hits,foreign,entries=0,0,0,0
function registerForEvent(kind,fn)
    if kind=="onInit" then init[#init+1]=fn
    elseif kind=="onShutdown" then shutdown[#shutdown+1]=fn
    elseif kind=="onUpdate" then assert(not update,"duplicate scheduler");update=fn
    else error(kind) end
end
function Observe(klass,method,fn)
    assert(klass=="ArbitraryClass" and method=="Event")
    observers[#observers+1]=fn
end
function hit() hits=hits+1 end
CName={new=function(x)return x end}
Game={
    GetPlayer=function()return {} end,
    GCETObserverPrepare=function()error("legacy prepare")end,
    GCETObserverBind=function()error("legacy bind")end,
    GCETObserverPrepareLane=function(c,m)
        assert(c=="ArbitraryClass" and m=="Event");prepared=true;return scenario=="prepare-refused" and 0 or 13
    end,
    GCETObserverBindLane=function(t)assert(t==13);bound=true;return 17 end,
    GCETObserverCancelLane=function()return true end,
    GCETObserverSetDemand=function(h,active)
        assert(h==17);asleep=not active;transitions=transitions+1;return true
    end,
    GCETObserverRelease=function()asleep=false;return true end,
    GCETObserverRetire=function()error("unexpected global retirement")end
}
if scenario=="missing-native" then Game.GCETObserverPrepareLane=nil end
local host=assert(dofile(root.."/init.lua"))
function GetMod(name) assert(name=="0-Engine");return host end
local mod=assert(dofile(root.."/Direct.lua"))
for _,fn in ipairs(init) do fn() end
local function fire()
    foreign=foreign+1
    for i,fn in ipairs(observers) do
        if i~=1 or not asleep then entries=entries+1;fn() end
    end
end
fire();assert(hits==1 and entries==1 and not update,"initial UNKNOWN active")
mod.setFar(false);fire()
assert(hits==1,"existing FAR guard")
if scenario=="missing-native" then
    assert(not update and not prepared and not asleep,"older ABI untouched")
    mod.setFar(true);fire();assert(hits==2)
    print("Generated direct guard missing-native fallback PASS");return
end
assert(update and not prepared,"one cold scheduler activation")
update(1/60);assert(prepared)
if scenario=="prepare-refused" then
    fire();assert(not bound and not asleep and hits==1 and transitions==0)
    mod.setFar(true);fire();assert(hits==2 and not asleep,"original wake and callback preserved")
    mod.setFar(false);fire();assert(hits==2 and not asleep,"original guard still applies")
    mod.setFar(true);fire();assert(hits==3 and not asleep)
    for i=1,10 do update(1/60) end
    for _,fn in ipairs(shutdown) do fn() end
    assert(not bound and transitions==0,"refused lane never binds or suppresses dispatch")
    print("Generated direct guard explicit prepare refusal PASS");return
end
fire();assert(bound and asleep and hits==1 and transitions==1,"original callback binds and sleeps")
local last=entries
for i=1,5 do fire() end
assert(entries==last and foreign==8,"foreign observer unaffected")
if scenario=="repeat-registration" then
    for _,fn in ipairs(init) do fn() end
    assert(not asleep and #observers==2,"duplicate lifetime fails open")
    mod.setFar(true);fire();assert(hits==3)
    print("Generated direct guard duplicate registration PASS");return
end
mod.setBusy();assert(not asleep,"busy write wakes before mutation")
fire();assert(hits==2)
mod.clearBusy();fire();assert(asleep and hits==2)
local before=transitions
if scenario=="mutation-error" then
    local ok=pcall(mod.add,function()fire();error("author error")end)
    assert(not ok and not asleep and transitions==before+1,"failed mutation remains awake")
    fire();assert(not asleep and hits==2,"no stale sleep after failed mutation")
    print("Generated direct guard mutation-error fail-open PASS");return
end
mod.add(function()
    assert(not asleep,"wake before mutating argument evaluation")
    fire();assert(not asleep and hits==2,"reentrant guard cannot re-sleep during mutation")
    return 1
end)
fire();assert(hits==3 and not asleep,"changed region count wakes")
mod.remove();fire();assert(asleep and hits==3)
mod.edit();fire();assert(hits==4 and not asleep,"custom edit remains active")
mod.setFar(true);fire();assert(hits==5)
for _,fn in ipairs(shutdown) do fn() end
assert(not asleep,"shutdown releases")
print("Generated direct guard complete lifecycle, reentrant mutation and foreign delivery PASS")
