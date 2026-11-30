local root = assert(arg[1])
package.path = root .. "/?.lua;" .. package.path
local counts, hits = {}, {}
function count(key) counts[key] = (counts[key] or 0) + 1 end
local tick = assert(loadfile(root .. "/init.lua"))()
local P = require("modules/Proximity")
local S = require("modules/SpatialHash")
local scheduler = require("modules/G-CET/Scheduler")
local frame = 0
local function advance(n)
    for _=1,n do frame=frame+1; tick(1/60) end
end
local function hit(key)
    return function(f) hits[key] = hits[key] or {}; table.insert(hits[key], f) end
end
if arg[2] ~= "complete" then
    local a = P.RegisterZone({throttle=5, callback=hit("fallback")})
    advance(10)
    assert(table.concat(hits.fallback,",")=="5,10", "partial overlay lost callbacks")
    assert(counts["proximity-pass"]==10, "partial overlay must keep stock cadence")
    a.unregister()
    print("Partial overlay fallback PASS: " .. arg[2])
    return
end
advance(10)
assert(next(counts)==nil, "zero registrations must execute no producer scans")
local a = P.RegisterZone({throttle=5, callback=hit("five")})
local b = P.RegisterZone({throttle=7, callback=hit("seven")})
local q = S.RegisterSpatialSet("query", {}, {pollThrottle=1})
local c = S.RegisterSpatialSet("poll", {}, {pollRadiusSq=100, pollThrottle=7, callback=hit("spatial")})
advance(25)
assert(table.concat(hits.five,",")=="15,20,25,30,35")
assert(table.concat(hits.seven,",")=="14,21,28,35")
assert(table.concat(hits.spatial,",")=="14,21,28,35")
assert(counts["proximity-pass"]==8 and counts["spatial-pass"]==4, "union of due frames; no double scan")
a.unregister(); a.unregister()
advance(14)
assert(counts["proximity-pass"]==10 and counts["spatial-pass"]==6, "slower remaining consumer cadence")
b.unregister(); c.unregister()
advance(30)
assert(counts["proximity-pass"]==10 and counts["spatial-pass"]==6, "last removal and query-only set dormant")
q.unregister()
local d=P.RegisterZone({throttle=3,callback=hit("three")})
advance(5)
assert(table.concat(hits.three,",")=="81,84", "registration after dormancy resumes original phase")
d.unregister()
-- Period 1 dominates integer frame deadlines. Count actual registry passes.
local D=scheduler.Demand
local every=D.TrackFrame("test-fast",1)
local five=D.TrackFrame("test-fast",5)
local seven=D.TrackFrame("test-fast",7)
local originalPairs=pairs
local scans=0
pairs=function(t) scans=scans+1; return originalPairs(t) end
for f=1,70 do assert(D.IsDue("test-fast",f)) end
assert(scans==0,"period-1 demand still traversed registry: "..scans)
every.Cancel()
for f=71,105 do
    assert(D.IsDue("test-fast",f)==(f%5==0 or f%7==0),"deadline changed after fastest cancellation")
end
assert(scans>0,"slower union not recomputed")
local again=D.TrackFrame("test-fast",1)
local before=scans
for f=106,175 do assert(D.IsDue("test-fast",f)) end
assert(scans==before,"reactivation still traverses registry")
assert(not D.IsDue("test-fast",175.5),"fractional frame semantics changed")
again.Cancel(); five.Cancel(); seven.Cancel()
assert(not D.IsDue("test-fast",176),"last consumer removal")
pairs=originalPairs
print("Canonical demand: period-1 registry passes 70 -> 0, cancellation/reactivation and slower union PASS")
-- Existing scheduler job timing is independent; demand checks do not advance clocks.
local calls=0
scheduler.Init(nil,nil)
scheduler.EveryFrames(2,{spread=false},function() calls=calls+1 end)
for i=1,6 do
    scheduler.Update({frame=i,dt=1/60,playing=true})
end
assert(calls==3,"existing scheduler frame jobs changed")
print("Generated scheduler demand: zero, 5/7 union, removal, reactivation, query-only and original scheduler timing PASS")

-- The actual generated controller retains all consumer phases, eliminates
-- congruent dominated deadlines and adapts on active membership changes.
local active={}
local function register(interval,phase)
    local record={interval=interval,phase=phase,active=true}
    record.handle=D.TrackFrame("phase-union",interval,phase)
    active[#active+1]=record
    return record
end
local function set(record,value)
    record.handle.SetActive(value);record.active=value
end
local function remove(record)
    record.handle.Cancel();record.active=false
end
local a=register(4,1)
local b=register(8,5) -- contained by 4/1
local c=register(6,2) -- nonaligned
local d=register(4,2) -- same period, different phase
local e=register(12,-3) -- normalized phase 9, contained by 4/1
local duplicate=register(4,1)
local other=D.TrackFrame("separate-service",3,0)
local lanes
for i=1,20 do
    local key,value=debug.getupvalue(D.IsDue,i)
    if key=="lanes" then lanes=value;break end
end
assert(lanes,"existing controller registry")
local reads, independent=0,0
local function frameAt(f)
    local due=false
    for _,r in ipairs(active) do
        if r.active and f%r.interval==r.phase%r.interval then
            due=true;independent=independent+1
        end
    end
    local actual=D.IsDue("phase-union",f)
    assert(actual==due,"phase union mismatch at "..f)
    assert(D.IsDue("phase-union",f)==due,"same frame repeat")
    assert(D.IsDue("separate-service",f)==(f%3==0),"independent producer")
    if actual then reads=reads+1 end
end
for f=0,23 do frameAt(f) end
assert(#lanes["phase-union"].plan==3,"only non-dominated classes in plan")
local plan=lanes["phase-union"].plan
set(a,false);frameAt(24)
assert(lanes["phase-union"].plan==plan,"duplicate active class does not invalidate plan")
remove(duplicate);frameAt(25)
assert(#lanes["phase-union"].plan==4,"formerly covered classes restored")
for f=26,53 do frameAt(f) end
set(a,true);frameAt(54)
assert(#lanes["phase-union"].plan==3,"reactivation restores minimal plan")
for f=55,83 do frameAt(f) end
local unknown=D.TrackFrame("phase-union",0)
assert(D.IsDue("phase-union",84),"unknown cadence keeps stock eligibility")
unknown.Cancel()
for f=84,110 do frameAt(f) end
frameAt(21) -- backwards clock: no stale future deadline
for _,r in ipairs(active) do remove(r);r.handle.SetActive(true) end
assert(lanes["phase-union"]==nil and not D.IsDue("phase-union",111),"last removal and no cancelled resurrection")
other.Cancel()
assert(reads<independent,"shared producer deadline count")
print("Canonical phase union: "..independent.." independent deadlines -> "..reads.." producer deadlines; no consumer shift PASS")

-- Real emitted Proximity registration and original delivery remain in
-- their existing modulo phases, including dominated intervals.
local beforePass=counts["proximity-pass"]
local start=frame
local pa=P.RegisterZone({throttle=4,callback=hit("four")})
local pb=P.RegisterZone({throttle=8,callback=hit("eight")})
local pc=P.RegisterZone({throttle=6,callback=hit("six")})
advance(24)
local expected=0
for f=start+1,start+24 do if f%4==0 or f%6==0 then expected=expected+1 end end
assert(counts["proximity-pass"]-beforePass==expected,"actual producer union")
for _,key in ipairs({"four","eight","six"}) do
    local interval=({four=4,eight=8,six=6})[key]
    local due={}
    for f=start+1,start+24 do if f%interval==0 then due[#due+1]=f end end
    assert(table.concat(hits[key],",")==table.concat(due,","),"original consumer delivery "..key)
end
pa.unregister();pb.unregister();pc.unregister()
assert(not D.IsDue("Proximity",frame+1),"actual last unregister")
print("Real generated proximity: dominated cadence union and unchanged delivery PASS")
