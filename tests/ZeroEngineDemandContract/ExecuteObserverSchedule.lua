-- Real generated lazy compatibility host and actual emitted Scheduler.
local root=assert(arg[1])
package.path=root.."/?.lua;"..package.path
local update,registered,entry= nil,0,nil
local prepares,binds,sets=0,0,0
function registerForEvent(kind,fn)
    assert(kind=="onUpdate" and not update,"single existing activation driver")
    update=fn;registered=registered+1
end
CName={new=function(v)return v end}
Game={
    GetPlayer=function()return {} end,
    GCETObserverPrepare=function()error("legacy prepare")end,
    GCETObserverBind=function()error("legacy bind")end,
    GCETObserverPrepareLane=function(klass,method)
        assert(klass=="ArbitraryClass" and method=="Event")
        prepares=prepares+1;return 13
    end,
    GCETObserverBindLane=function(ticket)
        assert(ticket==13);binds=binds+1;return 17
    end,
    GCETObserverCancelLane=function()return true end,
    GCETObserverSetDemand=function(handle,active)
        assert(handle==17);sets=sets+1;return true
    end,
    GCETObserverRelease=function()return true end,
    GCETObserverRetire=function()error("unexpected retirement")end
}
local host=assert(dofile(root.."/init.lua"))
local scheduler=require("modules/G-CET/Scheduler")
assert(not update,"load alone must not start the host")
local lane=scheduler.Demand.OwnObserver("ArbitraryClass","Event",function(fn)entry=fn end)
assert(not update and prepares==0,"active lane does not activate the Scheduler")
lane.SetActive(false)
assert(registered==1 and type(update)=="function","first dormant preparation uses existing host activation")
assert(prepares==0,"no early attachment")
update(1/60)
assert(prepares==1 and type(entry)=="function","existing driver executes one-shot")
entry()
assert(entry==nil and binds==1 and sets==1,"exact dormant bind")
for i=1,10 do update(1/60)end
assert(prepares==1 and binds==1 and sets==1 and registered==1,"no repeated polling or driver")
lane.SetActive(true);lane.SetActive(false)
assert(sets==3 and registered==1,"only actual transitions")
local ordinary=0
host.Schedule.NextTick(function()ordinary=ordinary+1 end)
update(1/60)
assert(ordinary==1 and registered==1,"ordinary host jobs share same driver")
print("Existing compatibility Scheduler first-use native preparation PASS")
