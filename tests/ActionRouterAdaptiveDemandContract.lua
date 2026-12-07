-- Execute the actual generated module using the pinned CET LuaJIT.
local route = assert(loadfile(assert(arg[1])))()
local calls, names, kinds, scans, fanouts = {}, 0, 0, 0, 0
local name, kind = "MoveX", "PRESSED"
local action = {
    GetName = function() names=names+1; return {value=name} end,
    GetType = function() kinds=kinds+1; return {value=kind} end
}
-- Count existing type-bucket scans without changing callback semantics.
debug.sethook(function(event)
    if event=="call" then
        local fn=debug.getinfo(2,"n").name
        if fn=="bucketNeedsType" then scans=scans+1 end
        if fn=="invokeBucket" then fanouts=fanouts+1 end
    end
end,"c")
local function emit() route.Dispatch(nil,action,nil) end
local function reset() calls={}; names=0; kinds=0; scans=0; fanouts=0 end
local function note(label) return function(_,a,_,n,k)
    assert(a==action)
    calls[#calls+1]={label,n,k}
end end
local raw=route.Subscribe({actions="*",decodeName=false,decodeType=false},note("raw"),"raw")
local exact=route.Subscribe({actions={"MoveX","MoveY"},active=false,decodeType=false},note("exact"),"exact")
for i=1,10000 do emit() end
assert(#calls==10000 and names==0 and kinds==0 and scans==0,"sleeping exact must not force name/type work")
exact.Resume(); reset(); emit()
assert(names==1 and kinds==0 and scans==0 and #calls==2 and calls[1][1]=="exact" and calls[2][1]=="raw")
exact.Pause(); exact.Pause(); reset(); emit()
assert(names==0 and #calls==1 and scans==0)
-- The first input after author demand resumes must be delivered.
exact.Resume(); reset(); emit(); assert(#calls==2 and names==1)
exact.Cancel(); exact.Cancel(); exact.Resume(); reset(); emit()
assert(#calls==1 and names==0)
-- A raw wildcard can resume an exact subscriber, but exact dispatch has
-- already passed in that invocation. Nested/new invocations see the wake.
local late=route.Subscribe({actions="MoveX",active=false,decodeType=false},note("late"),"late")
local waking=route.Subscribe({actions="*",decodeName=false,decodeType=false},function() late.Resume() end,"wake")
reset();emit();assert(names==0 and #calls==1)
reset();emit();assert(names==1 and #calls==2 and calls[1][1]=="late")
late.Cancel();waking.Cancel()
-- Named wildcard must keep the original same-dispatch wake contract.
local named
local wake=route.Subscribe({actions="*",decodeName=false,decodeType=false},function() named.Resume() end,"wake")
named=route.Subscribe({actions="*",active=false,decodeType=false},note("named"),"named")
reset();emit();assert(names==1 and #calls==2 and calls[2][2]=="MoveX")
named.Cancel();wake.Cancel()
-- Actual active type demand enables original exact/wildcard type filtering.
local typed=route.Subscribe({actions="MoveX",types={"PRESSED"},active=false},note("typed"),"typed")
reset();emit();assert(names==0 and kinds==0 and scans==0)
typed.Resume();reset();emit();assert(names==1 and kinds==1 and #calls==2 and calls[1][3]=="PRESSED")
kind="RELEASED";reset();emit();assert(names==1 and kinds==1 and #calls==1)
typed.Pause();reset();emit();assert(names==0 and kinds==0 and scans==0)
typed.Cancel()
-- Before and After are independent, including type/name demand.
local afterHook
ObserveAfter=function(_,_,fn) afterHook=fn end
local after=route.Subscribe({actions="MoveX",phase="after",active=false},note("after"),"after")
reset();emit();afterHook(nil,action,nil);assert(names==0 and kinds==0 and #calls==1)
after.Resume();reset();emit();afterHook(nil,action,nil)
assert(names==1 and kinds==1 and #calls==2 and calls[2][1]=="after")
after.Cancel();raw.Cancel();reset();emit();afterHook(nil,action,nil)
assert(names==0 and kinds==0 and scans==0 and #calls==0)
-- Retained empty exact buckets and sleeping wildcard/exact subscriptions
-- must not run type scans or fanout bookkeeping on unrelated input.
name="MoveX";kind="PRESSED"
local retained=route.Subscribe({actions={"MoveX","MoveX","MoveY"}},note("retained"),"retained")
local live=route.Subscribe({actions="Other"},note("live"),"live")
local sleeping=route.Subscribe({actions="*",active=false},note("sleeping"),"sleeping")
retained.Pause();retained.Pause()
reset();for i=1,10000 do emit() end
assert(names==10000 and kinds==0 and scans==0 and fanouts==0 and #calls==0,
    "sleeping buckets must return before type scans and fanout")
retained.Resume();retained.Resume();reset();emit()
assert(#calls==1 and calls[1][1]=="retained" and kinds==1 and fanouts==1,
    "duplicate action names and repeated resume must count only once")
retained.Cancel();retained.Cancel();retained.Resume();reset();emit()
assert(#calls==0 and kinds==0 and scans==0 and fanouts==0,
    "retained empty bucket must not enter dispatch")
-- Do not snapshot the wildcard activity before the exact callback runs:
-- an exact callback may wake or cancel a later wildcard in the same event.
local trigger=route.Subscribe({actions="MoveX"},function() sleeping.Resume() end,"trigger")
reset();emit()
assert(#calls==1 and calls[1][1]=="sleeping" and calls[1][2]=="MoveX",
    "same-dispatch wildcard wake lost")
trigger.Cancel();sleeping.Cancel();live.Cancel()
-- Reentrant dispatch, cancellation and nested wake must preserve counts.
local outer,inner
outer=route.Subscribe({actions="MoveX",decodeType=false},function()
    outer.Cancel()
    inner.Resume()
    emit()
end,"outer")
inner=route.Subscribe({actions="MoveX",active=false,decodeType=false},note("inner"),"inner")
reset();emit()
assert(#calls==2 and calls[1][1]=="inner" and calls[2][1]=="inner",
    "nested dispatch and remaining original bucket iteration must both deliver")
outer.Cancel();inner.Cancel()
-- After uses independent counts and retained empty buckets too.
local afterLive=route.Subscribe({actions="Other",phase="after"},note("afterLive"),"afterLive")
local afterPaused=route.Subscribe({actions="MoveX",phase="after",active=false},note("afterPaused"),"afterPaused")
reset();afterHook(nil,action,nil);assert(names==1 and kinds==0 and scans==0 and fanouts==0 and #calls==0)
afterPaused.Resume();reset();afterHook(nil,action,nil);assert(#calls==1 and calls[1][1]=="afterPaused" and fanouts==1)
afterPaused.Cancel();afterLive.Cancel()
reset();emit();afterHook(nil,action,nil);assert(names==0 and kinds==0 and fanouts==0 and #calls==0)
debug.sethook()
print("PASS active buckets: 10000 unrelated events without scans/fanout, duplicate memberships, retained empty bucket, same-event wake, nested dispatch and phase isolation")
print("PASS adaptive demand: 10000 raw events, exact sleep/wake, wildcard wake, types, phase isolation, cancellation")
