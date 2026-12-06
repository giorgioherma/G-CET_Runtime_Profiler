-- Exercise the actual emitted router/host/scheduler, not a second router.
local root,scenario=assert(arg[1]),assert(arg[2])
package.path=root.."/?.lua;"..package.path
local before,after,phase
local registrations,prepares,binds,sets=0,0,0,0
local asleep={}
function Observe(klass,method,fn)
    assert(klass=="PlayerPuppet" and method=="OnAction" and not before)
    before=fn
end
function ObserveAfter(klass,method,fn)
    assert(klass=="PlayerPuppet" and method=="OnAction" and not after)
    after=fn;registrations=registrations+1
end
CName={new=function(v)return v end}
Game={
    GCETObserverPrepare=function() error("legacy prepare must not run") end,
    GCETObserverBind=function() error("legacy bind must not run") end,
    GCETObserverPrepareLane=function() error("Before preparation unexpected") end,
    GCETObserverBindLane=function(ticket)
        assert(ticket==17 and phase=="after")
        binds=binds+1;return 27
    end,
    GCETObserverCancelLane=function(ticket) assert(ticket==17);return true end,
    GCETObserverSetDemand=function(handle,active)
        assert(handle==27);sets=sets+1;asleep.after=not active;return true
    end,
    GCETObserverRelease=function(handle) assert(handle==27);asleep.after=false;return true end,
    GCETObserverRetire=function() error("unexpected global retirement") end
}
if scenario~="missing-after" then
    Game.GCETObserverPrepareAfterLane=function(klass,method)
        assert(klass=="PlayerPuppet" and method=="OnAction")
        prepares=prepares+1;return scenario=="prepare-refused" and 0 or 17
    end
end
local router=assert(dofile(root.."/init.lua"))
local scheduler=require("modules/G-CET/Scheduler")
local frame=0
local function tick()
    frame=frame+1
    scheduler.Update({frame=frame,now=frame/60,dt=1/60,realDt=1/60,
        playing=true,generation=0,inMenu=false})
end
local b,a=0,0
local action={GetName=function()return {value="MoveX"} end}
local wake
local bh=router.Subscribe({actions={"MoveX"},decodeType=false},function()
    b=b+1
    if wake then wake();wake=nil end
end)
local function fire()
    phase="before";before(nil,action,nil)
    phase="original"
    phase="after";if after and not asleep.after then after(nil,action,nil) end
    phase=nil
end
tick();fire()
assert(not after and b==1 and registrations==0 and prepares==0,"After registration remains lazy")
local ah=router.Subscribe({phase="after",actions={"MoveX"},decodeType=false},function()a=a+1 end)
tick();fire()
assert(a==1 and b==2 and registrations==1 and prepares==0,"active After delivery")
ah.Pause();tick();fire()
assert(a==1 and b==3,"Before remains active while After dormant")
if scenario=="complete" then
    assert(prepares==1 and binds==1 and sets==1 and asleep.after,"After exact bind/sleep")
elseif scenario=="prepare-refused" then
    assert(prepares==1 and binds==0 and sets==0 and not asleep.after,"native After refusal keeps CET stock")
else
    assert(prepares==0 and binds==0 and sets==0 and not asleep.after,"older ABI remains stock")
end
-- A Before subscriber can wake After in the same engine invocation.
wake=function()ah.Resume()end;fire()
assert(a==2 and b==4 and not asleep.after,"same-dispatch After wake")
local extra=router.Subscribe({phase="after",actions={"MoveX"},decodeType=false},function()a=a+10 end)
ah.Pause();fire();assert(a==12 and b==5 and not asleep.after,"another active After subscriber")
extra.Cancel();fire();assert(a==12 and b==6,"last After subscriber sleeps")
ah.Resume();fire();assert(a==13 and b==7,"After wake")
assert(registrations==1,"no duplicate CET registration")
if scenario=="complete" then assert(prepares==1 and binds==1 and sets==4,"only demand transitions cross") end
if scenario=="prepare-refused" then
    tick();assert(prepares==1 and binds==0 and sets==0,"refused After lane never retries or claims a ticket")
end
print("Generated After router "..scenario.." PASS")
