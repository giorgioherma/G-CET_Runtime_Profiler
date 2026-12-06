-- Test the emitted private scalar groups through the canonical host/Scheduler.
local root,scenario=assert(arg[1]),assert(arg[2])
package.path=root.."/?.lua;"..package.path
local init,shutdown,observers={},{},{}
local update,current
local tickets,handles={},{}
local nextTicket,nextHandle=0,0
local prepares,binds,transitions,foreign=0,0,0,0
local hits={before=0,after=0,inverse=0}
function registerForEvent(kind,fn)
    if kind=="onInit" then init[#init+1]=fn
    elseif kind=="onShutdown" then shutdown[#shutdown+1]=fn
    elseif kind=="onUpdate" then assert(not update,"duplicate scheduler");update=fn
    else error(kind) end
end
local function register(phase,klass,method,fn)
    observers[#observers+1]={phase=phase,klass=klass,method=method,fn=fn,entries=0}
end
function Observe(klass,method,fn)register("before",klass,method,fn)end
function ObserveAfter(klass,method,fn)register("after",klass,method,fn)end
function hit(name)hits[name]=hits[name]+1 end
CName={new=function(x)return x end}
local function prepare(phase,klass,method)
    prepares=prepares+1
    if scenario=="prepare-refused" then return 0 end
    nextTicket=nextTicket+1
    tickets[nextTicket]={phase=phase,klass=klass,method=method}
    return nextTicket
end
Game={
    GetPlayer=function()return {} end,
    GCETObserverPrepare=function()error("legacy prepare")end,
    GCETObserverBind=function()error("legacy bind")end,
    GCETObserverPrepareLane=function(c,m)return prepare("before",c,m)end,
    GCETObserverPrepareAfterLane=function(c,m)return prepare("after",c,m)end,
    GCETObserverBindLane=function(t)
        local ticket=assert(tickets[t]);assert(current)
        assert(ticket.phase==current.phase and ticket.klass==current.klass and ticket.method==current.method,"wrong observer context")
        tickets[t]=nil;nextHandle=nextHandle+1;binds=binds+1
        handles[nextHandle]=current
        return nextHandle
    end,
    GCETObserverCancelLane=function(t)tickets[t]=nil;return true end,
    GCETObserverSetDemand=function(h,active)
        local lane=assert(handles[h]);lane.asleep=not active;transitions=transitions+1;return true
    end,
    GCETObserverRelease=function(h)
        local lane=assert(handles[h]);lane.asleep=false;handles[h]=nil;return true
    end,
    GCETObserverRetire=function()error("unexpected global retirement")end
}
if scenario=="missing-native" then Game.GCETObserverPrepareLane=nil end
if scenario=="missing-after" then Game.GCETObserverPrepareAfterLane=nil end
local host=assert(dofile(root.."/init.lua"))
function GetMod(name)assert(name=="0-Engine");return host end
if scenario=="library-no-registrar" then
    registerForEvent=nil
    local library=assert(dofile(root.."/Scalar.lua"))
    library.init()
    assert(#observers==4,"original registrations survive library loading")
    observers[1].fn();observers[2].fn();observers[3].fn()
    assert(hits.before==0 and hits.after==0 and hits.inverse==1)
    observers[4].fn(true)
    observers[1].fn();observers[2].fn();observers[3].fn()
    assert(hits.before==1 and hits.after==1 and hits.inverse==1)
    assert(prepares==0 and binds==0 and next(handles)==nil,"unowned library must not acquire native lanes")
    print("Library load without registerForEvent and author observer delivery PASS");return
end
assert(dofile(root.."/Scalar.lua"))
for _,fn in ipairs(init)do fn()end
assert(#observers==4,"exact original registrations")
local function fire(index,...)
    local lane=observers[index]
    if not lane.asleep then current=lane;lane.entries=lane.entries+1;lane.fn(...);current=nil end
end
local function pair()foreign=foreign+1;fire(1);fire(2);fire(3)end
pair();assert(hits.before==0 and hits.after==0 and hits.inverse==1)
if scenario=="missing-native" then
    assert(not update and prepares==0,"old ABI must not activate native")
    fire(4,true);pair()
    assert(hits.before==1 and hits.after==1 and hits.inverse==1)
    print("Scalar groups missing native fallback PASS");return
end
assert(update and prepares==0)
update(1/60);pair()
if scenario=="prepare-refused" then
    assert(prepares==2 and binds==0 and transitions==0 and next(tickets)==nil and next(handles)==nil,
        "both initially dormant phases explicitly refused")
    assert(not observers[1].asleep and not observers[2].asleep and hits.before==0 and hits.after==0)
    fire(4,true);pair()
    assert(hits.before==1 and hits.after==1 and hits.inverse==2,"original writer and both callback phases preserved")
    update(1/60);pair()
    assert(prepares==3 and binds==0 and hits.before==2 and hits.after==2,"inverse lane refusal")
    fire(4,false);pair()
    assert(hits.before==2 and hits.after==2 and hits.inverse==3,"opposite condition still delivers")
    fire(4,true);pair()
    assert(hits.before==3 and hits.after==3)
    for i=1,10 do update(1/60);pair() end
    assert(prepares==3 and binds==0 and transitions==0 and foreign==16,
        "refused lanes never retry or skip foreign delivery")
    for _,fn in ipairs(shutdown)do fn()end
    assert(next(handles)==nil and not observers[1].asleep and not observers[2].asleep and not observers[3].asleep)
    print("Generated scalar Before/After exact native refusal PASS");return
end
assert(observers[1].asleep,"Before should bind and sleep")
assert((not not observers[2].asleep)==(scenario~="missing-after"),"independent After capability")
assert(binds==(scenario=="missing-after" and 1 or 2),"exact initial bindings")
if scenario=="leading-disjunction" then
    fire(4,true,false)
    assert(not observers[1].asleep and not observers[2].asleep,"literal parallel writer must wake")
    pair()
    assert(not observers[1].asleep and not observers[2].asleep and hits.before==0 and hits.after==0,
        "unproven tail condition must never authorize sleep")
    fire(4,true,true);pair()
    assert(hits.before==1 and hits.after==1,"tail setting change must preserve delivery")
    fire(4,false,true);pair()
    assert(observers[1].asleep and observers[2].asleep,"proven leading condition sleeps")
    for _,fn in ipairs(shutdown)do fn()end
    assert(next(handles)==nil,"shutdown releases all handles")
    print("Leading private disjunction with independent mutable tail PASS");return
end
if scenario=="dependencies" then
    -- Changing a dependency invalidates the original sleep decision even
    -- if the new expression still returns early. No predicate is evaluated
    -- by the bridge. Independent single-input lane remains precise.
    fire(4,false,true)
    assert(not observers[1].asleep and not observers[2].asleep)
    pair()
    assert(observers[1].asleep and observers[2].asleep and hits.before==0 and hits.after==0)
    local old=transitions
    local entries=observers[1].entries
    fire(4,false,true);pair()
    assert(transitions==old and observers[1].entries==entries,"unchanged dependencies remain asleep")
    fire(4,true,true)
    assert(not observers[1].asleep and not observers[2].asleep)
    pair()
    assert(observers[1].asleep and observers[2].asleep and hits.before==0 and hits.after==0)
    update(1/60);pair()
    assert(observers[3].asleep,"independent inverse lane sleeps")
    fire(4,true,false)
    assert(not observers[1].asleep and not observers[2].asleep and observers[3].asleep)
    pair()
    assert(hits.before==1 and hits.after==1 and observers[3].asleep)
    fire(4,false,false);pair()
    assert(observers[1].asleep and observers[2].asleep and not observers[3].asleep)
    for _,fn in ipairs(shutdown)do fn()end
    assert(next(handles)==nil and not observers[1].asleep and not observers[2].asleep,"dependency shutdown")
    print("Dependency invalidation without mirrored predicate PASS");return
end
local beforeEntries=observers[1].entries
local afterEntries=observers[2].entries
local previous=transitions
for _=1,5 do fire(4,false);pair() end
assert(transitions==previous and observers[1].entries==beforeEntries,"no-op flag writes must not cross native")
if scenario~="missing-after" then assert(observers[2].entries==afterEntries)end
assert(foreign==7 and hits.inverse==7,"foreign and active inverse delivery")
if scenario=="repeat-registration" then
    for _,fn in ipairs(init)do fn()end
    assert(#observers==8 and not observers[1].asleep and not observers[2].asleep,"repeat registration must retire exact lanes")
    fire(4,true);pair()
    assert(hits.before==1 and hits.after==1)
    print("Scalar groups duplicate registration PASS");return
end
fire(4,true)
assert(not observers[1].asleep and not observers[2].asleep,"wake callback preserved")
pair();assert(hits.before==1 and hits.after==1 and hits.inverse==7)
update(1/60);pair()
if scenario~="missing-after" then assert(observers[3].asleep,"inverse phase independent sleep") end
previous=transitions
fire(4,true);pair();assert(transitions==previous,"same state does not re-publish")
fire(4,false)
assert(not observers[3].asleep,"opposite polarity wakes")
pair()
assert(observers[1].asleep and hits.inverse==8)
if scenario~="missing-after" then assert(observers[2].asleep)end
for _,fn in ipairs(shutdown)do fn()end
assert(next(handles)==nil and not observers[1].asleep and not observers[2].asleep and not observers[3].asleep,"shutdown releases every lane")
print("Scalar groups "..scenario.." PASS")
