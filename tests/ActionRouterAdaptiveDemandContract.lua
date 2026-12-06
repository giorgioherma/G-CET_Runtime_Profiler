-- Execute the actual generated module using the pinned CET LuaJIT.
local route = assert(loadfile(assert(arg[1])))()
local calls, names, kinds, scans = {}, 0, 0, 0
local name, kind = "MoveX", "PRESSED"
local action = {
    GetName = function() names=names+1; return {value=name} end,
    GetType = function() kinds=kinds+1; return {value=kind} end
}
-- Count existing type-bucket scans without changing callback semantics.
debug.sethook(function(event)
    if event=="call" and debug.getinfo(2,"n").name=="bucketNeedsType" then scans=scans+1 end
end,"c")
local function emit() route.Dispatch(nil,action,nil) end
local function reset() calls={}; names=0; kinds=0; scans=0 end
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
debug.sethook()
print("PASS adaptive demand: 10000 raw events, exact sleep/wake, wildcard wake, types, phase isolation, cancellation")
