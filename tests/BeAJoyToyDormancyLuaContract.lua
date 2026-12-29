-- Execute the actual managed injector's guard strings, not hand-copied guards.
local function read(path)
    local f=assert(io.open(path)); local s=f:read("*a"); f:close(); return s
end
local E=setmetatable({}, {__index=_G})
E.Shift={on=false}; E.Shift.Active=function() return E.Shift.on end
E.Client={list={},loot={}}; E.Debt={}; E.Play={}; E.Play.Active=function() return E.Play.run~=nil end
E.Talk={}; E.Approach={}; E.Approach.Note=function() return E.Approach.note end
E.Feed={items={}}; E.Data={s={}}; E.Hud={info={marks=5}}
E.Black={cover=false}; E.Black.Covering=function() return E.Black.cover end
E.Ent={}; E.player=0; E.Ent.PlayerPos=function() E.player=E.player+1; return true end
E.open=false; E.cetOpen=function() return E.open end
E.T={}; E.anim=0; E.T.anim=function(id,target,speed)
    assert(id=="menuA" and target==0 and speed==10)
    E.anim=E.anim+1; return 0
end
E.draw=0
local go=assert(load([[
return function()
    if Data.s.hudOn == false then return end
    if Black.Covering() then return end
]]..read(arg[1])..[[

    if not Ent.PlayerPos() then return end
    draw=draw+1
end
]],"hud","t",E))()
for i=1,1000 do go() end
assert(E.draw==0 and E.player==0 and E.anim==1000 and E.Hud.info.marks==0)
local lanes={
    {E.Shift,"on",true,false},{E,"open",true,false},
    {E.Client,"list",{{}},{}},{E.Client,"loot",{{}},{}},
    {E.Debt,"R",{},nil},{E.Play,"run",{},nil},{E.Talk,"cur",{},nil},
    {E.Approach,"aim",{},nil},{E.Approach,"flash",{},nil},{E.Approach,"note","message",nil},
    {E.Feed,"items",{{}},{}},{E.Client,"list",false,{}}
}
for i, lane in ipairs(lanes) do
    local before=E.draw
    lane[1][lane[2]]=lane[3];go()
    assert(E.draw==before+1 and E.player==E.draw,"wake lane "..i)
    lane[1][lane[2]]=lane[4];go();assert(E.draw==before+1,"return to sleep "..i)
end
E.Shift.on=true;E.Data.s.hudOn=false;local before=E.draw;go();assert(E.draw==before)
E.Data.s.hudOn=true;E.Black.cover=true;go();assert(E.draw==before)
E.Black.cover=false;E.Shift.on=false;E.Data.s.markClients=false;E.Hud.info.marks=4;go()
assert(E.Hud.info.marks==4)
E.Input={menu=false,pump=false,jtSeen=false}
E.convert=0; E.active=0; E.JT={JT_Select=true}
E.Game={NameToString=function(n)E.convert=E.convert+1;return n end}
E.onAction=function() E.active=E.active+1 end
local input=assert(load([[
return function(action, consumer)
    if not (Input.menu or Input.pump) then
]]..read(arg[2])..[[

        local ok2, name = pcall(function() return Game.NameToString(action:GetName(action)) end)
        if ok2 and JT[name] then Input.jtSeen = true end
        return
    end
    pcall(onAction, action, consumer)
end
]],"input","t",E))()
local function action(n)return {GetName=function()return n end}end
input(action("Jump")); assert(E.convert==1 and not E.Input.jtSeen)
input(action("JT_Select"));assert(E.convert==2 and E.Input.jtSeen)
for i=1,1000 do input(action("Jump")) end
assert(E.convert==2 and E.active==0)
E.Input.menu=true;input(action("JT_Select"));assert(E.active==1)
E.Input.menu=false;E.Input.pump=true;input(action("JT_Select"));assert(E.active==2)
E.Input.pump=false;input(action("Jump"));assert(E.convert==2 and E.active==2)
print("BeAJoyToy: idle HUD/action bypass, 12 immediate wake conditions, menu/pump and display controls passed.")
