local root, generated = arg[1], arg[2]
local function simulate(schedulerPath, hostPath)
    local counts, trace = {}, {}
    local wall = 0
    local oldClock = os.clock
    os.clock = function() return wall end
    function count(name) counts[name]=(counts[name] or 0)+1 end
    CETProfilerIsRunning = function() return true end
    CETProfilerSchedulerRegisterJob = function() count("register"); return counts.register end
    CETProfilerSchedulerFrameBegin = function(frame) count("begin") end
    CETProfilerSchedulerFrameEnd = function(frame) count("end") end
    CETProfilerSchedulerJobBegin = function(handle) count("jobBegin"); return handle end
    CETProfilerSchedulerJobEnd = function() count("jobEnd") end
    local S = assert(loadfile(schedulerPath))()
    package.loaded["modules/G-CET/Scheduler"] = S
    local E = assert(loadfile(hostPath))()
    local function tick(n)
        for _=1,n do wall=wall+0.125; E.Tick(0.125) end
    end
    local function callback(label)
        return function(ctx)
            assert(ctx.player=="player" and type(ctx.state)=="table", "active job context changed")
            trace[#trace+1]=string.format("%s/%d/%.6f/%.6f/%.6f",label,ctx.frame,ctx.elapsed,ctx.now,ctx.realDt)
        end
    end
    tick(8)
    local noJobContexts=counts.player or 0
    local a=S.EveryFrames(3,{spread=false},callback("frame"))
    local b=S.Every(0.5,{clock="real",owner="test",id="phase"},callback("real"))
    local c=S.After(0.25,{},callback("once"))
    tick(7)
    a.Pause(); a.Pause(); b.SetActive(false); c.Cancel()
    tick(2) -- complete any actual pending cleanup
    local before=counts.player or 0
    tick(9)
    local pausedContexts=(counts.player or 0)-before
    a.Resume(); a.Resume(); b.SetActive(true)
    tick(11)
    a.Cancel(); b.Cancel(); a.Cancel()
    tick(2)
    before=counts.player or 0
    tick(8)
    local cancelledContexts=(counts.player or 0)-before
    local d=S.EveryFrames(2,{spread=false,generationScoped=true},callback("generation"))
    S.SetGeneration(2)
    tick(2)
    assert(not d.IsActive())
    local e
    e=S.NextTick(function(ctx) callback("self-cancel")(ctx); e.Cancel() end)
    tick(3)
    local beforeFinal=counts.player or 0
    tick(5)
    local finalContexts=(counts.player or 0)-beforeFinal
    local f=S.EveryFrames(2,{spread=false,active=false},callback("resume-new"))
    tick(3)
    f.Resume()
    tick(4)
    f.Cancel()
    tick(2)
    assert(counts.begin==counts["end"],"unbalanced profiler scopes")
    assert(counts.jobBegin==counts.jobEnd,"unbalanced job scopes")
    assert(S.GetInfo().activeJobs==0,"active count wrong")
    os.clock=oldClock
    return table.concat(trace,"\n"),counts,{noJobContexts,pausedContexts,cancelledContexts,finalContexts}
end
local old,oldCounts,oldIdle=simulate(root.."/idle-original.lua",root.."/idle-host-original.lua")
local new,newCounts,newIdle=simulate(generated,root.."/idle-host-generated.lua")
assert(old==new,"job timing/elapsed/phase/context changed:\n"..old.."\n---\n"..new)
assert(oldCounts.begin==newCounts.begin and oldCounts.jobBegin==newCounts.jobBegin and oldCounts.register==newCounts.register,
    "measurement telemetry lost")
assert(newCounts.player==newCounts.state,"context acquisition mismatch")
for i,v in ipairs(newIdle) do assert(v==0,"idle context was acquired in scenario "..i..": "..v) end
for i,v in ipairs(oldIdle) do assert(v>0,"stock context count missing") end
-- Old controller under new host, and new controller under old host.
local mixed,mixedCounts=simulate(root.."/idle-original.lua",root.."/idle-host-generated.lua")
assert(mixed==old and mixedCounts.player==oldCounts.player,"older controller fallback changed")
local mixed2,mixed2Counts=simulate(generated,root.."/idle-host-original.lua")
assert(mixed2==old and mixed2Counts.player==oldCounts.player,"older host fallback changed")
print("Canonical scheduler idle context PASS; original contexts "..oldCounts.player..", generated "..newCounts.player.."; matched all timing and profiler scopes")

-- Test actual emitted job lifecycle; the native lane uses the existing
-- SetActive/Cancel contract, not a per-tick publisher.
local S=assert(loadfile(generated))()
local log={}
local function lane(name)
    return {
        SetActive=function(value)log[#log+1]=name..":"..tostring(value) end,
        Cancel=function()log[#log+1]=name..":cancel" end
    }
end
local a,b=S.EveryFrames(3,{active=false,spread=false},function()end),
    S.Every(0.25,{clock="real",spread=false},function()end)
local A,B=lane("A"),lane("B")
assert(a.OwnDemand(A) and a.OwnDemand(A) and not b.OwnDemand(A))
assert(b.OwnDemand(B))
assert(table.concat(log,",")=="A:false,B:true")
a.Resume();a.Resume();b.Pause();b.Pause()
local before=#log
for i=1,8 do S.Update({frame=i,dt=.125,realDt=.125,playing=true,generation=0}) end
assert(#log==before,"native demand must not publish per job tick")
a.Cancel();a.Cancel();b.Resume();b.Cancel()
assert(table.concat(log,",")=="A:false,B:true,A:true,B:false,A:cancel,B:true,B:cancel")
local c=S.EveryFrames(1,{generationScoped=true},function()error("stale job executed")end)
assert(c.OwnDemand(lane("C")))
S.SetGeneration(1)
assert(log[#log]=="C:false","stale generation native demand must sleep immediately")
S.Update({frame=9,dt=.125,playing=true,generation=1})
assert(log[#log]=="C:cancel")
local once=S.NextTick(function()end)
assert(once.OwnDemand(lane("once")))
S.Update({frame=10,dt=.125,playing=true,generation=1})
assert(log[#log]=="once:cancel","one-shot completion releases owner")
local keep=S.EveryFrame(function()end)
assert(keep.OwnDemand({Cancel=function()log[#log+1]="history:cancel"end}))
keep.Pause();keep.Resume();assert(log[#log]=="once:cancel")
keep.Cancel();assert(log[#log]=="history:cancel","continuous demand lifetime only")
local failed=S.EveryFrame(function()end)
assert(not failed.OwnDemand({SetActive=function()return false end,Cancel=function()log[#log+1]="failed:cancel"end}))
assert(failed.IsActive() and log[#log]=="failed:cancel","native failure must retain Lua job")
failed.Cancel()
print("Canonical job-owned demand PASS: activation, cancellation, generation, one-shot and lifetime-only ownership")

-- Actual emitted native location host + actual emitted Scheduler. Its
-- native subscription lifetime follows the job, while the transition
-- producer stays armed during a drain pause (history/wake obligation).
do
    local S=assert(loadfile(generated))()
    local Host=assert(dofile(arg[3]))
    local armed, removed, fallback, calls={},0,0,0
    local host
    local cancelDuringArm=false
    Game={
        GCETStaticReady=function()return true end,
        GCETStaticOwnerCount=function(id)return 2 end,
        GCETStaticOwnerAnchor=function(id,i)return id*10+i end,
        GCETStaticArm=function(id,active)
            calls=calls+1
            armed[id]=active or nil
            if active and cancelDuringArm then
                cancelDuringArm=false
                host.job.Cancel()
            end
            return true
        end,
        GCETStaticUnsubscribe=function()return true end,
        GCETStaticRemoveAnchor=function()removed=removed+1;return true end
    }
    host=Host.new({Register=function()return {Schedule=S} end})
    local cb=function()return true end
    local fb=function()fallback=fallback+1;return true end
    assert(host:attachCompiled(11,2,cb,cb,fb))
    assert(armed[110] and armed[111] and S.GetInfo().activeJobs==1)
    local job=host.job
    local before=calls
    job.Pause()
    assert(armed[110] and armed[111] and calls==before)
    job.Resume()
    assert(calls==before,"drain resume must not rearm continuous producer")
    job.Cancel()
    assert(host.job==nil and next(host.owners)==nil and not next(armed) and removed==0)
    assert(S.GetInfo().activeJobs==0)
    job.Cancel()
    assert(calls==before+2,"terminal release must be idempotent")
    assert(host:attachCompiled(12,2,cb,cb,fb))
    host:shutdown()
    assert(not next(armed) and host.job==nil and S.GetInfo().activeJobs==0)
    cancelDuringArm=true
    assert(not host:attachCompiled(13,2,cb,cb,fb))
    assert(not next(armed) and host.job==nil and next(host.owners)==nil and S.GetInfo().activeJobs==0,
        "reentrant cancellation during native registration must rollback")
    assert(host:attachCompiled(14,2,cb,cb,fb))
    host:shutdown()
    assert(not next(armed) and host.job==nil and S.GetInfo().activeJobs==0 and removed==0)
end
print("Actual native location host follows Scheduler ownership: preserved history, release, reentrant rollback and reattach PASS")
