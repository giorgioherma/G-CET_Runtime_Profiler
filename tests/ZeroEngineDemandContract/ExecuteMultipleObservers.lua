-- Actual generated canonical Scheduler; only native ABI is modeled.
-- No mod/gameplay predicate is invented here. Independent boolean demand
-- transitions exercise the same OwnObserver contract on arbitrary targets.
local root=assert(arg[1])
package.path=root.."/?.lua;"..package.path
local S=require("modules/G-CET/Scheduler")
CName={new=function(v)return v end}
local pending,handles,byTarget={}, {}, {}
local count={prepare=0,bind=0,set=0,release=0,cancel=0,retire=0}
local nextHandle=0
local function key(c,m)return c.."::"..m end
Game={}
Game.GCETObserverPrepare=function(c,m)
    local k=key(c,m)
    count.prepare=count.prepare+1
    if pending[k] or byTarget[k] then return false end
    pending[k]=true;return true
end
Game.GCETObserverBind=function()error("legacy bind used for scoped lane")end
Game.GCETObserverBindTarget=function(c,m)
    local k=key(c,m);count.bind=count.bind+1
    assert(pending[k],"binding a nonpending target")
    if m=="Refuse" then return 0 end
    pending[k]=nil;nextHandle=nextHandle+1
    handles[nextHandle]={key=k,active=true};byTarget[k]=nextHandle
    return nextHandle
end
Game.GCETObserverCancelTarget=function(c,m)
    local k=key(c,m);count.cancel=count.cancel+1
    if not pending[k] then return false end
    pending[k]=nil;return true
end
Game.GCETObserverSetDemand=function(h,active)
    count.set=count.set+1
    local e=handles[h];if not e then return false end
    if e.key=="Example::First" and active and _G.refuseWake then return false end
    e.active=active;return true
end
Game.GCETObserverRelease=function(h)
    count.release=count.release+1
    local e=handles[h];if not e then return false end
    byTarget[e.key]=nil;handles[h]=nil;return true
end
Game.GCETObserverRetire=function()count.retire=count.retire+1;pending={};handles={};byTarget={} end
local scheduled={}
local function schedule(options,fn)
    assert(not scheduled[options.id],"duplicate lane job label")
    scheduled[options.id]=true
    return S.NextTick(options,fn)
end
local frame=0
local function tick(n)
    for _=1,n or 1 do
        frame=frame+1
        S.Update({frame=frame,now=frame/60,dt=1/60,realDt=1/60,playing=true,generation=0,inMenu=false})
    end
end
local function lane(c,m,phase)
    local entry
    local l=S.Demand.OwnObserver(c,m,function(fn)entry=fn end,schedule,phase)
    return l,function()if entry then entry() end end,function()return entry~=nil end
end
local a,fireA,entryA=lane("Example","First")
local b,fireB,entryB=lane("Other","Second")
a.SetActive(false);b.SetActive(false);tick()
assert(count.prepare==2 and entryA() and entryB(),"independent preparation")
fireB();fireA()
local ha,hb=assert(byTarget["Example::First"]),assert(byTarget["Other::Second"])
assert(ha~=hb and not handles[ha].active and not handles[hb].active,"independent exact bind/sleep")
a.SetActive(true)
assert(handles[ha].active and not handles[hb].active,"wake only first target")
a.SetActive(false)
local c,fireC=lane("Example","Refuse")
c.SetActive(false);tick();fireC()
assert(count.cancel==1 and count.retire==0 and not pending["Example::Refuse"] and not handles[hb].active,
    "refused bind must not retire another lane")
local d,fireD,entryD=lane("Example","Pending")
d.SetActive(false);tick();assert(entryD())
d.Cancel();assert(not entryD() and not pending["Example::Pending"] and count.cancel==2)
fireD()
local e=lane("Example","BeforePrepare")
e.SetActive(false);e.Cancel();tick()
assert(not pending["Example::BeforePrepare"],"cancelled one-shot never prepares")
local duplicate,_,duplicateEntry=lane("Other","Second")
duplicate.SetActive(false);tick()
assert(not duplicateEntry() and handles[hb] and not handles[hb].active,"duplicate target owner refused")
_G.refuseWake=true
a.SetActive(true)
assert(not handles[ha] and handles[hb] and not handles[hb].active and count.retire==0,
    "failed wake releases only its own binding")
local before=count.set
tick(60);assert(count.set==before,"no native polling while idle")
b.SetActive(true);assert(handles[hb].active,"unaffected target still wakes")
b.Cancel();assert(not handles[hb] and count.retire==0,"independent explicit release")
print("Generated independent observer prepare/bind/wake/sleep/cancel/fallback PASS")

-- Same generated helper, newest ABI. Ticket identity belongs to the actual
-- callback entry, not the RTTI target or the order requests were prepared.
local tickets, delivered={},{}
local sequence=0
Game.GCETObserverPrepare=function()error("old prepare used with ticket API")end
Game.GCETObserverBindTarget=function()error("old bind used with ticket API")end
Game.GCETObserverCancelTarget=function()error("old cancel used with ticket API")end
Game.GCETObserverPrepareLane=function(c,m)
    sequence=sequence+1;tickets[sequence]={key=key(c,m)}
    return sequence
end
Game.GCETObserverBindLane=function(ticket)
    local e=assert(tickets[ticket],"stale or foreign ticket")
    assert(not e.handle,"ticket already bound")
    nextHandle=nextHandle+1;e.handle=nextHandle
    handles[nextHandle]={key=e.key,active=true}
    delivered[#delivered+1]=ticket
    return nextHandle
end
Game.GCETObserverCancelLane=function(ticket)
    local e=tickets[ticket]
    if not e or e.handle then return false end
    tickets[ticket]=nil;return true
end
local x,fireX,entryX=lane("Shared","Same")
local y,fireY,entryY=lane("Shared","Same")
local z,fireZ,entryZ=lane("Shared","Same")
x.SetActive(false);y.SetActive(false);z.SetActive(false);tick()
assert(sequence==3 and entryX() and entryY() and entryZ(),"same-target lanes prepared independently")
z.Cancel();fireZ()
assert(not tickets[3] and not entryZ(),"cancel exactly one pending same-target lane")
fireY();fireX()
assert(delivered[1]==2 and delivered[2]==1,"out-of-order callbacks bind own ticket")
local hx,hy=tickets[1].handle,tickets[2].handle
assert(hx~=hy and not handles[hx].active and not handles[hy].active,"same-target sleep")
x.SetActive(true);assert(handles[hx].active and not handles[hy].active,"same-target isolated wake")
x.Cancel();assert(not handles[hx] and not handles[hy].active,"same-target isolated release")
y.SetActive(true);assert(handles[hy].active,"remaining lane still wakes")
y.Cancel();assert(not handles[hy] and count.retire==0,"no global retire")
Game.GCETObserverCancelLane=nil
local partial,_,partialEntry=lane("Shared","Partial")
partial.SetActive(false);tick()
assert(not partialEntry() and sequence==3,"partial ticket ABI refuses safely")
print("Generated same-target ticket prepare/bind/wake/sleep/cancel and partial ABI PASS")

-- An After lane cannot be silently transported as a Before lane on #127.
local afterOld,_,afterOldEntry=lane("Shared","Same","after")
afterOld.SetActive(false);tick()
assert(not afterOldEntry() and sequence==3,"old ABI keeps After stock")
Game.GCETObserverCancelLane=function(ticket)
    local e=tickets[ticket]
    if not e or e.handle then return false end
    tickets[ticket]=nil;return true
end
Game.GCETObserverPrepareAfterLane=function(c,m)
    sequence=sequence+1;tickets[sequence]={key=key(c,m),phase="after"}
    return sequence
end
local beforeLane,fireBefore,entryBefore=lane("Shared","Phases")
local afterLane,fireAfter,entryAfter=lane("Shared","Phases","after")
beforeLane.SetActive(false);afterLane.SetActive(false);tick()
assert(sequence==5 and entryBefore() and entryAfter() and not tickets[4].phase and tickets[5].phase=="after",
    "same-target Before and After prepared with distinct phase API")
fireBefore();fireAfter()
local hbefore,hafter=tickets[4].handle,tickets[5].handle
assert(hbefore~=hafter and not handles[hbefore].active and not handles[hafter].active,"both phases asleep")
local function originalFunction() afterLane.SetActive(true) end
originalFunction()
assert(not handles[hbefore].active and handles[hafter].active,"original function wakes After only")
afterLane.SetActive(false);assert(not handles[hafter].active,"After sleeps again")
beforeLane.Cancel();assert(not handles[hbefore] and handles[hafter],"Before release independent")
afterLane.Cancel();assert(not handles[hafter] and count.retire==0,"After release independent")
assert(S.Demand.OwnObserver("Shared","Phases",function() error("unknown phase admitted") end,schedule,"override")==nil,
    "unsupported phase remains stock")
print("Generated phase-aware After transport and original-function wake PASS")
