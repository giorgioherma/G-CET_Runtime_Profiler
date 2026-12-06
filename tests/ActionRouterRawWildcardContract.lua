-- Actual emitted router, executed with the pinned CET LuaJIT dialect.
local route = assert(loadfile(assert(arg[1])))()
local adaptive = arg[2] == "adaptive"
local calls, names, kinds = {}, 0, 0
local action = {
    GetName = function() names = names + 1; return {value="MoveX"} end,
    GetType = function() kinds = kinds + 1; return {value="PRESSED"} end
}
local function emit() route.Dispatch(nil,action,nil) end
local function reset() calls={}; names=0; kinds=0 end
local raw=route.Subscribe({actions={"*"},decodeName=false,decodeType=false},
    function(_,a,_,name) assert(a==action); calls[#calls+1]={"raw",name} end,"Raw")
for i=1,10000 do emit() end
assert(#calls==10000 and names==0 and kinds==0,
    "raw-only steady dispatch: delivered="..#calls.." nameReads="..names.." typeReads="..kinds)
raw.Pause();reset();emit();assert(#calls==0 and names==0)
raw.Resume()
-- Default named consumers retain prior semantics and exact-before-wildcard order.
local named=route.Subscribe({actions={"MoveX"},decodeType=false},function(_,_,_,name)
    assert(name=="MoveX");calls[#calls+1]={"exact",name}
end,"Exact")
reset();emit();assert(names==1 and #calls==2 and calls[1][1]=="exact" and calls[2][1]=="raw")
named.Pause();reset();emit()
assert(names==(adaptive and 0 or 1) and #calls==1,"sleeping exact demand must match the selected router contract")
named.Cancel();reset();emit();assert(names==0 and #calls==1)
-- A paused wildcard can be resumed during a raw callback. Name must already
-- have been resolved at dispatch entry, as in the previous implementation.
local late
local wake=route.Subscribe({actions="*",decodeName=false,decodeType=false},function() late.Resume() end,"Wake")
late=route.Subscribe({actions="*",active=false,decodeType=false},function(_,_,_,name)
    assert(name=="MoveX"); calls[#calls+1]={"late",name}
end,"Late")
reset();emit();assert(names==1 and #calls==2 and calls[2][1]=="late")
late.Cancel();wake.Cancel()
local afterHook
ObserveAfter=function(_,_,fn) afterHook=fn end
local after=route.Subscribe({actions="*",phase="after",decodeName=false,decodeType=false},function()
    calls[#calls+1]={"after"}
end,"After")
reset();emit();afterHook(nil,action,nil);assert(names==0 and #calls==2 and calls[2][1]=="after")
-- Explicit false is never allowed to bypass an exact route's name match.
local exact=route.Subscribe({actions={"Other"},decodeName=false,decodeType=false},function() error("unrelated") end,"ExactOptOut")
reset();emit();assert(names==1 and #calls==1)
exact.Cancel();raw.Cancel();after.Cancel()
reset();emit();afterHook(nil,action,nil);assert(names==0 and #calls==0)
print("PASS raw wildcard 10000 events, default/exact name, paused wake, cancellation and phase isolation")
