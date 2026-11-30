local root,scenario=assert(arg[1]),assert(arg[2])
package.path=root.."/?.lua;"..package.path
local before={}
local foreign,delivered,prepares,binds,sets=0,0,0,0,0
local current,asleep
function foreignDelivery()foreign=foreign+1 end
function Observe(klass,method,fn)
    assert(klass=="PlayerPuppet" and method=="OnAction")
    before[#before+1]=fn
end
CName={new=function(v)return v end}
Game={}
if scenario=="complete" then
    Game.GCETObserverPrepare=function()error("legacy prepare")end
    Game.GCETObserverBind=function()error("legacy bind")end
    Game.GCETObserverPrepareLane=function(klass,method)
        assert(klass=="PlayerPuppet" and method=="OnAction")
        prepares=prepares+1;return 11
    end
    Game.GCETObserverBindLane=function(ticket)
        assert(ticket==11 and current==2,"binding must use original managed callback entry")
        binds=binds+1;return 22
    end
    Game.GCETObserverCancelLane=function(ticket)assert(ticket==11);return true end
    Game.GCETObserverSetDemand=function(handle,active)
        assert(handle==22);sets=sets+1;asleep=not active;return true
    end
    Game.GCETObserverRelease=function(handle)assert(handle==22);asleep=false;return true end
    Game.GCETObserverRetire=function()error("global retire")end
end
local engine=assert(dofile(root.."/init.lua"))
local scheduler=require("modules/G-CET/Scheduler")
local frame=0
local function tick()
    frame=frame+1
    scheduler.Update({frame=frame,now=frame/60,dt=1/60,realDt=1/60,
        playing=true,generation=0,inMenu=false})
end
local action={GetName=function()return {value="MoveX"} end}
local function fire()
    for i,fn in ipairs(before) do
        current=i
        if i~=2 or not asleep then fn(nil,action,nil) end
    end
    current=nil
end
tick();fire()
assert(#before==1 and foreign==1 and prepares==0,"lazy original foreign callback")
local a=engine.SubscribeAction({actions={"MoveX"},decodeType=false},function()delivered=delivered+1 end)
tick();fire()
assert(#before==2 and foreign==2 and delivered==1 and prepares==0,"one lazy managed registration")
a.Pause();tick();fire()
assert(foreign==3 and delivered==1,"foreign callback continues")
if scenario=="complete" then assert(prepares==1 and binds==1 and sets==1 and asleep)
else assert(prepares==0 and not asleep)end
a.Resume();fire()
assert(foreign==4 and delivered==2 and not asleep,"immediate wake")
local b=engine.SubscribeAction({actions={"MoveX"},decodeType=false},function()delivered=delivered+10 end)
a.Cancel();fire()
assert(#before==2 and foreign==5 and delivered==12,"other subscriber stays active")
b.Cancel();fire()
assert(foreign==6 and delivered==12)
if scenario=="complete" then assert(sets==3 and asleep)end
print("Generated lazy Before router "..scenario.." PASS")
