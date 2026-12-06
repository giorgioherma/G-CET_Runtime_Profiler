param(
    [Parameter(Mandatory = $true)]
    [string]$ResolverRoot
)

$ErrorActionPreference = 'Stop'
$ResolverRoot = (Resolve-Path $ResolverRoot).Path
$resolverExe = Join-Path $ResolverRoot 'G-CET-Resolver.exe'
if (!(Test-Path -LiteralPath $resolverExe -PathType Leaf)) {
    throw "G-CET resolver executable not found: $resolverExe"
}

$root = Join-Path $env:RUNNER_TEMP 'gcet-callback-resolver-contract'
if (Test-Path -LiteralPath $root) {
    Remove-Item -LiteralPath $root -Recurse -Force
}

$results = Join-Path $root 'RESULTS'
$capture = Join-Path $results 'CET-20990101-010203_WORLD'
$mods = Join-Path $root 'mods'
New-Item -ItemType Directory -Force $capture,$mods | Out-Null
$zeroDir = Join-Path $mods '0-Engine'
New-Item -ItemType Directory -Force $zeroDir | Out-Null

# The generated pass always ships the fixed 0-Engine runtime. Use the exact
# bundled fixed init as the live fixture so the contract exercises the same
# hash gate as a real generated pass.
$encodedInitPath = Join-Path $ResolverRoot 'runtime\0-Engine\fixed-init.lua.gz.b64'
if (!(Test-Path -LiteralPath $encodedInitPath -PathType Leaf)) {
    throw "Bundled fixed 0-Engine init payload is missing: $encodedInitPath"
}

Add-Type -AssemblyName System.IO.Compression
$encodedInit = (Get-Content -LiteralPath $encodedInitPath -Raw).Trim()
$compressedInit = [Convert]::FromBase64String($encodedInit)
$input = [System.IO.MemoryStream]::new($compressedInit)
$gzip = [System.IO.Compression.GZipStream]::new(
    $input,
    [System.IO.Compression.CompressionMode]::Decompress)
$output = [System.IO.MemoryStream]::new()
try {
    $gzip.CopyTo($output)
    [System.IO.File]::WriteAllBytes(
        (Join-Path $zeroDir 'init.lua'),
        $output.ToArray())
}
finally {
    $output.Dispose()
    $gzip.Dispose()
    $input.Dispose()
}


function Write-Mod([string]$Name, [string]$Source) {
    $dir = Join-Path $mods $Name
    New-Item -ItemType Directory -Force $dir | Out-Null
    $Source | Set-Content -LiteralPath (Join-Path $dir 'init.lua') -Encoding utf8
}

Write-Mod 'FixtureAction' @'
Observe("PlayerPuppet", "OnAction", function(self, action, consumer)
    local actionName = Game.NameToString(action:GetName())
    if actionName == "Jump" or actionName == "Dodge" then
        DoActionWork()
    end
end)
'@

Write-Mod 'FixtureFunctionActionMap' @'
local GAME_ACTIONS = {
    AirBackflip_Backflip = function(down) if down then DoBackflip() end end,
    AirBackflip_SwingOver = function(down) if down then DoSwing() else ReleaseSwing() end end,
}

Observe(
    "PlayerPuppet",
    "OnAction",
    function(_, action)
        local name = Game.NameToString(action:GetName())
        if name == "MoveY" then
            moveY = action:GetValue()
            return
        end
        local fn = GAME_ACTIONS[name]
        if not fn then return end
        fn(true)
    end
)
'@

Write-Mod 'FixtureWrappedAction' @'
local Event = {}
Event.Observe("PlayerPuppet", "OnAction", function(_, action)
    if modulesLoaded then
        game:handleInput(action)
    end
end)
'@

Write-Mod 'FixtureSingleton' @'
Observe("PlayerPuppet", "OnAction", function(_, action)
    local ListenerAction = GetSingleton("gameinputScriptListenerAction")
    local actionName = Game.NameToString(ListenerAction:GetName(action))
    if actionName == "OpenInventoryMenu" then
        DoMenuWork()
    end
end)
'@

Write-Mod 'FixtureCName' @'
local turnX = CName.new("TurnX")
Observe("PlayerPuppet", "OnAction", function(this, action)
    if action == nil or this == nil then return end
    if action:GetName() ~= turnX then return end
    this:SetSteer(action:GetValue())
end)
'@

Write-Mod 'FixtureNamedCName' @'
local n_ToggleSprint = n"ToggleSprint"
Observe("PlayerPuppet", "OnAction", function(this, action)
    if action:IsAction(action, n_ToggleSprint) then
        DoNamedCNameWork()
    end
end)
'@

Write-Mod 'FixtureSelector' @'
local openAction = "OpenHubMenu"
if gameVer < 1.5 then openAction = "context_help" end
Observe("PlayerPuppet", "OnAction", function(this, action, consumer)
    if action:IsAction(action, openAction) then
        DoOpen()
    elseif action:IsAction(action, "UI_Cancel") then
        consumer.Consume(consumer)
    end
end)
'@

Write-Mod 'FixtureConsumer' @'
Observe("PlayerPuppet", "OnAction", function(_, action, consumer)
    local name = Game.NameToString(action:GetName())
    if name == "MeleeAttack" then
        ListenerActionConsumer.Consume(consumer)
        DoMelee()
    end
end)
'@

Write-Mod 'FixturePattern' @'
Observe("PlayerPuppet", "OnAction", function(this, action, consumer)
    if not state.enabled then return end
    local name = action:GetName() and action:GetName().value or "Unknown"
    local value = action:GetValue()
    if name == "CameraMouseX" then
        consumer:ConsumeSingleAction()
        DoCamera(value)
    end
    if name == "VehicleTurnLeft" or string.find(name, "Turn") then
        DoTurn(value)
    end
end)
'@

Write-Mod 'FixtureNeighborOverride' @'
Observe("PlayerPuppet", "OnAction", function(_, action)
    local actionName = Game.NameToString(action:GetName())
    if actionName == "UI_Apply" then
        DoApply()
    end
end)

Override("ArcadeMachine", "SetupMinigame", function(this)
    DoOtherThing()
end)
'@

Write-Mod 'FixtureDynamic' @'
Observe("PlayerPuppet", "OnAction", function(_, action)
    local actionName = Game.NameToString(action:GetName())
    if actionName == "UI_Apply" then
        DoApply()
    end
    game:handleInput(action)
end)
'@

Write-Mod 'FixtureGatedDynamic' @'
Observe("PlayerPuppet", "OnAction", function(_, action)
    local actionName = Game.NameToString(action:GetName(action))
    local actionType = action:GetType(action).value
    if actionName == "UI_Apply" then
        if actionType == "BUTTON_PRESSED" then
            DoApply()
        end
    end
    if state.session then
        if state.session.active then
            game:handleInput(action)
        end
    end
end)
'@

Write-Mod 'FixtureOverrideStructural' @'
Override("PlayerPuppet", "OnAction", function(self, action, consumer, wrappedMethod)
    local playerA = Game.GetPlayer()
    local playerB = Game.GetPlayer()
    local marker = CName.new("FixtureOverrideStructural")
    game:handleInput(action)
    return wrappedMethod(self, action, consumer)
end)
'@

Write-Mod 'FixtureWrappedOverride' @'
local Event = {}
Event.Override("PlayerPuppet", "OnAction", function(self, action, consumer, wrappedMethod)
    local name = Game.NameToString(action:GetName())
    if name == "Jump" then DoWrappedOverrideWork() end
    return wrappedMethod(action, consumer)
end)
'@

Write-Mod 'FixtureOverridePrefilter' @'
local function needModule(path)
    return require(path)
end

local Input = needModule("runtime/input")
local Runtime = { ready = true, session = {}, input = {} }
local HANDLED_ACTIONS = Input.HANDLED_ACTIONS
FixtureOverrideRuntime = Runtime

function Runtime:onAction(action, consumer, wrappedMethod)
    if self.ready and self.session and self.input then
        local named, name = pcall(function() return Game.NameToString(action:GetName()) end)
        if named and self.traceActions then self:traceAction(name) end
        if named and HANDLED_ACTIONS[name] then
            self.input:onAction(name, action:GetType().value, action:GetValue())
        end
    end
    return wrappedMethod(action, consumer)
end

Override("PlayerPuppet", "OnAction", function(_, action, consumer, wrappedMethod)
    local current = FixtureOverrideRuntime
    if current then return current:onAction(action, consumer, wrappedMethod) end
    return wrappedMethod(action, consumer)
end)
'@
$overridePrefilterDir = Join-Path $mods 'FixtureOverridePrefilter'
$overridePrefilterRuntime = Join-Path $overridePrefilterDir 'runtime'
New-Item -ItemType Directory -Force -Path $overridePrefilterRuntime | Out-Null
@'
local Input = {}

Input.HANDLED_ACTIONS = {
    ChoiceScrollUp = true,
    ChoiceScrollDown = true,
    ChoiceApply = true,
}

return Input
'@ | Set-Content -LiteralPath (Join-Path $overridePrefilterRuntime 'input.lua') -Encoding utf8

Write-Mod 'FixtureDownstream' @'
Observe("PlayerPuppet", "OnAction", function(_, action)
    local actionName = Game.NameToString(action:GetName())
    local actionType = action:GetType(action).value
    if state.camera then
        controller:HandleInput(actionName, actionType, action)
    end
    if actionName == "Jump" then
        DoJump()
    end
end)
'@

$downstreamDir = Join-Path $mods 'FixtureDownstream'
@'
function Controller:HandleInput(actionName, actionType, action)
    local relevantInputs = {
        UI_MoveUp = true,
        UI_MoveDown = true,
    }

    if not self.lock then
        if actionName == "MoveX" or actionName == "PhotoMode_CameraMovementX" then
            self.x = action:GetValue(action)
        elseif actionName == "MoveY" then
            self.y = action:GetValue(action)
        end
    end

    if relevantInputs[actionName] then
        self.lastRelevant = true
    end
    self.isMoving = self.x ~= 0 or self.y ~= 0
end
'@ | Set-Content -LiteralPath (Join-Path $downstreamDir 'controller.lua') -Encoding utf8

Write-Mod 'FixtureStructural' @'
registerForEvent("onUpdate", function(delta)
    local playerA = Game.GetPlayer()
    local playerB = Game.GetPlayer()
    local timeSystem = Game.GetTimeSystem()
    local navigationSystem = Game.GetNavigationSystem()
    local allBlackboardDefs = Game.GetAllBlackboardDefs()
    local futureProvider = Game.GetTotallyNewSharedThing()
    local nameA = CName.new("StructuralFixture")
    local nameB = CName.new("StructuralFixture")
    DoStructuralWork(playerA, playerB, timeSystem, navigationSystem, allBlackboardDefs, futureProvider, nameA, nameB, delta)
end)
'@

Write-Mod 'FixtureColdProvider' @'
registerForEvent("onUpdate", function(delta)
    local player = Game.GetPlayer()
    local pos = player:GetWorldPosition()
    DoColdWork(player, pos, delta)
end)
'@

Write-Mod 'FixtureDiscoveryAuthorRate' @'
local active = false
local discoveryTimer = 0
registerHotkey("fixture_discovery_author", "Fixture discovery author", function()
    active = true
end)
registerForEvent("onUpdate", function(delta)
    if not active then
        discoveryTimer = discoveryTimer + delta
        if discoveryTimer >= 1.0 then
            discoveryTimer = 0
            local player = Game.GetPlayer()
            local distance = Vector4.Distance(player:GetWorldPosition(), targetPosition)
            CheckNearbyActivity(distance)
        end
    end
    if active then
        RunActiveActivity(delta)
    end
end)
'@

Write-Mod 'FixtureDormantOnUpdate' @'
local active = false
registerHotkey("fixture_update_dormant", "Fixture update dormant", function()
    active = not active
end)
registerForEvent("onUpdate", function(delta)
    local player = Game.GetPlayer()
    if not active then return end
    DoActiveUpdate(player, delta)
end)
'@

Write-Mod 'FixtureDormantHard' @'
local active = false
registerHotkey("fixture_dormant", "Fixture dormant", function()
    active = not active
end)
Observe("PlayerPuppet", "FixtureTick", function(self)
    if not active then return end
    DoDormantWork(self)
end)
'@

Write-Mod 'FixtureDormantDiscovery' @'
local active = false
registerInput("fixture_discovery", "Fixture discovery", function(pressed)
    if pressed then active = true end
end)
Observe("PlayerPuppet", "FixtureDiscoveryTick", function(self)
    if not active then return end
    local player = Game.GetPlayer()
    local distance = Vector4.Distance(player:GetWorldPosition(), targetPosition)
    DoDiscoveryWork(distance)
end)
'@

Write-Mod 'FixtureDormantNever' @'
Observe("PlayerPuppet", "FixtureCameraTick", function(self)
    local camera = Game.GetCameraSystem():GetActiveCameraData()
    DoCameraWork(camera)
end)
'@

Write-Mod 'FixtureNeverGateUpdate' @'
local active = false
registerHotkey("fixture_never_gate", "Fixture never gate", function()
    active = not active
end)
registerForEvent("onUpdate", function(delta)
    local camera = Game.GetCameraSystem():GetActiveCameraData()
    if not active then return end
    DoCameraUpdate(camera, delta)
end)
'@

Write-Mod 'FixtureDormantBackground' @'
Observe("PlayerPuppet", "FixtureBackgroundTick", function(self)
    processTaskQueue()
end)
'@

Write-Mod 'FixtureOtherStructural' @'
ObserveAfter("PlayerPuppet", "FixtureStructuralObserve", function(self)
    local playerA = Game.GetPlayer()
    local playerB = Game.GetPlayer()
    local movingA = self:IsMovingHorizontally()
    local movingB = self:IsMovingHorizontally()
    local singletonA = GetSingleton("gameTargetingSystem")
    local singletonB = GetSingleton("gameTargetingSystem")
    local staticValues = {
        { 1, 2 },
        { 3, 4 },
    }
    local total = 0
    for _, pair in ipairs(staticValues) do
        total = total + pair[1] + pair[2]
    end
    local actionName = CName.new("FixtureOtherStructural")
    DoOtherStructuralWork(playerA, playerB, movingA, movingB, singletonA, singletonB, total, actionName)
end)
'@

Write-Mod 'FixtureFrame' @'
local registerRuntimeEvent = registerForEvent
registerRuntimeEvent(
    "onUpdate",
    function(delta)
        DoFrameWork(delta)
    end
)
local existingSchedulerJobId = "fixture.frame.scheduled"
'@

Write-Mod 'FixtureZeroMeasuredFrame' @'
registerForEvent("onUpdate", function(delta)
    DoZeroMeasuredFrame(delta)
end)
'@

# Simulate a removed Vortex mod: only its old auxiliary Lua and a Vortex
# backup survive. Old Profiler rows MUST NOT make this mod installed.
$orphan = Join-Path $mods 'FixtureVortexOrphan'
New-Item -ItemType Directory -Force (Join-Path $orphan 'modules') | Out-Null
@'
registerForEvent("onDraw", function()
    local player = Game.GetPlayer()
    LegacyDraw(player)
end)
'@ | Set-Content -LiteralPath (Join-Path $orphan 'modules\leftover.lua') -Encoding utf8
'-- backup of removed Vortex entrypoint' |
    Set-Content -LiteralPath (Join-Path $orphan 'init.lua.vortex_backup') -Encoding utf8
if (Test-Path (Join-Path $orphan 'init.lua')) {
    throw 'Orphan fixture accidentally contains an installed CET entrypoint.'
}

Write-Mod 'FixtureDraw' @'
registerForEvent("onDraw", function()
    DrawFixture()
end)
'@

$limit199 = @(
    1..199 | ForEach-Object { "local gcet_limit_exact_$($_) = $($_)" }
)
$limit199 += @(
    'registerForEvent("onDraw", function()',
    '    DrawLocalLimitExact()',
    'end)'
)
Write-Mod 'FixtureLocalLimitExact' ($limit199 -join [Environment]::NewLine)

$limit200 = @(
    1..200 | ForEach-Object { "local gcet_limit_over_$($_) = $($_)" }
)
$limit200 += @(
    'registerForEvent("onDraw", function()',
    '    DrawLocalLimitOverflow()',
    'end)'
)
Write-Mod 'FixtureLocalLimitOverflow' ($limit200 -join [Environment]::NewLine)

Write-Mod 'FixtureInteractionUi' @'
local ui = { hubShown = false, input = false }

function ui.update()
    local hubs = getDialogChoiceHubs()

    if ui.hubShown and #hubs > 0 then
        DrawInteraction(hubs)
    elseif ui.hubShown then
        DrawEmptyInteraction()
    end

    ui.input = false
end

registerForEvent("onDraw", function()
    ui.update()
end)
'@

Write-Mod 'FixtureInteractionUiUnsafe' @'
local ui = { hubShown = false, input = false }

function ui.update()
    local hubs = getDialogChoiceHubs()
    RefreshUiState()

    if ui.hubShown and #hubs > 0 then
        DrawInteraction(hubs)
    end

    ui.input = false
end

registerForEvent("onDraw", function()
    ui.update()
end)
'@

Write-Mod 'FixtureAlreadyDraw' @'
local registerRuntimeEvent = registerForEvent
do
    local ok, engine = pcall(GetMod, "0-Engine")
    if ok and type(engine) == "table" and type(engine.MakeEventRegistrar) == "function" then
        registerRuntimeEvent = engine.MakeEventRegistrar("FixtureAlreadyDraw", registerForEvent)
    end
end
registerRuntimeEvent("onDraw", function()
    DrawAlreadyIntegratedFixture()
end)
'@

Write-Mod 'FixtureWrappedFrame' @'
local Event = {}
Event.registerForEvent("onUpdate", function(delta)
    DoWrappedFrameWork(delta)
end)
'@

Write-Mod 'FixtureAlreadyFrame' @'
local __gcetRegisterEvent_132 = registerForEvent
do
    local __gcetOk, __gcetEngine = pcall(GetMod, "0-Engine")
    if __gcetOk and type(__gcetEngine) == "table" and type(__gcetEngine.MakeEventRegistrar) == "function" then
        __gcetRegisterEvent_132 = __gcetEngine.MakeEventRegistrar("FixtureAlreadyFrame", registerForEvent)
    end
end
__gcetRegisterEvent_132("onUpdate", function(delta)
    DoAlreadyFrameWork(delta)
end)
'@
Write-Mod 'FixtureOwnerRegistrar' @'
local registerRuntimeEvent = registerForEvent
do
    local ok, engine = pcall(GetMod, "0-Engine")
    if ok and type(engine) == "table" and type(engine.MakeEventRegistrar) == "function" then
        registerRuntimeEvent = engine.MakeEventRegistrar("FixtureOwnerRegistrar", registerForEvent)
    end
end
registerRuntimeEvent("onUpdate", function(delta)
    DoOwnerRegistrarWork(delta)
end)
'@

Write-Mod 'FixtureSchedulerBootstrap' @'
local pass4Attached = false
local function TryAttachFixtureSchedulerBootstrap()
    local jobId = "fixture.bootstrap.scheduled"
    pass4Attached = true
    return jobId
end
registerForEvent("onUpdate", function(delta)
    if pass4Attached then return end
    if TryAttachFixtureSchedulerBootstrap then
        TryAttachFixtureSchedulerBootstrap()
    end
end)
'@

Write-Mod 'FixtureUnknown' @'
Observe("PlayerPuppet", "SomeOtherMethod", function(self)
    DoUnknownWork()
end)
'@

Write-Mod 'FixtureUnknownHot' @'
Observe("PlayerPuppet", "AnotherUnknownMethod", function(self)
    DoExpensiveUnknownWork()
end)
'@

function CallbackRow(
    [int]$Id,
    [string]$Owner,
    [string]$Kind,
    [string]$Target,
    [double]$Calls,
    [double]$Ms,
    [double]$Global,
    [string]$File,
    [int]$LineStart,
    [int]$LineEnd
) {
    @{
        registrationId = $Id
        owner = $Owner
        infrastructure = $false
        kind = $Kind
        target = $Target
        source = @{ file = $File; lineStart = $LineStart; lineEnd = $LineEnd }
        callsPerSecond = $Calls
        exclusiveMsPerSecond = $Ms
        globalWorkSharePct = $Global
        familyWorkSharePct = 10.0
        avgExclusiveUs = 10.0
        maxExclusiveMs = 0.5
        spikeCount = 0
        maxSpikeExclusiveMs = 0
    }
}

$schedulerDir = Join-Path $capture 'Data\Scheduler'
New-Item -ItemType Directory -Force $schedulerDir | Out-Null
@(
    'Owner,JobType,Job,IntervalValue,IntervalUnit,Calls,CallsPerSecond,TotalMs,MsPerSecond,MeasuredOneCorePct,AvgUs,MaxMs,ElapsedSeconds,Interpretation',
    'ManualAlias,timed,fixture.frame.scheduled,0.500000,seconds,20,2.000000,4.000000,0.400000,0.040000,200.000000,0.800000,10.000000,inclusive-inside-0-engine-do-not-add-to-mod-totals',
    'ManualBootstrap,timed,fixture.bootstrap.scheduled,0.500000,seconds,20,2.000000,4.000000,0.400000,0.040000,200.000000,0.800000,10.000000,inclusive-inside-0-engine-do-not-add-to-mod-totals'
) | Set-Content -LiteralPath (Join-Path $schedulerDir 'CET_Runtime_Profile_Scheduler_ByJob.csv') -Encoding utf8

$handoff = @{
    schemaVersion = '1.5'
    callbacks = @(
        # Deliberately use bare init.lua for most rows. The resolver must scope
        # this otherwise-ambiguous source filename to the measured owner first.
        (CallbackRow 101 'FixtureAction' 'observe' 'PlayerPuppet::OnAction' 900 12.0 20.0 'init.lua' 1 6),
        (CallbackRow 144 'FixtureFunctionActionMap' 'observe' 'PlayerPuppet::OnAction' 890 11.8 19.5 'init.lua' 6 19),
        (CallbackRow 134 'FixtureWrappedAction' 'observe' 'PlayerPuppet::OnAction' 880 11.5 19.0 'init.lua' 2 6),
        (CallbackRow 104 'FixtureSingleton' 'observe' 'PlayerPuppet::OnAction' 800 11.0 18.0 'init.lua' 1 7),
        (CallbackRow 105 'FixtureCName' 'observe' 'PlayerPuppet::OnAction' 700 10.0 16.0 'init.lua' 2 6),
        (CallbackRow 139 'FixtureNamedCName' 'observe' 'PlayerPuppet::OnAction' 690 9.5 15.0 'init.lua' 2 6),
        (CallbackRow 106 'FixtureSelector' 'observe' 'PlayerPuppet::OnAction' 650 9.0 14.0 'init.lua' 3 9),
        (CallbackRow 107 'FixtureConsumer' 'observe' 'PlayerPuppet::OnAction' 600 8.0 12.0 'init.lua' 1 7),
        (CallbackRow 110 'FixturePattern' 'observe' 'PlayerPuppet::OnAction' 575 7.5 11.0 'init.lua' 1 12),
        (CallbackRow 108 'FixtureNeighborOverride' 'observe' 'PlayerPuppet::OnAction' 550 7.0 10.0 'init.lua' 1 6),
        (CallbackRow 109 'FixtureDynamic' 'observe' 'PlayerPuppet::OnAction' 500 6.0 8.0 'init.lua' 1 7),
        (CallbackRow 112 'FixtureGatedDynamic' 'observe' 'PlayerPuppet::OnAction' 495 5.9 7.8 'init.lua' 1 14),
        (CallbackRow 130 'FixtureOverrideStructural' 'Override' 'PlayerPuppet::OnAction' 500 16.0 4.0 'init.lua' 1 8),
        (CallbackRow 135 'FixtureWrappedOverride' 'Override' 'PlayerPuppet::OnAction' 500 14.0 3.8 'init.lua' 2 7),
        (CallbackRow 131 'FixtureOverridePrefilter' 'Override' 'PlayerPuppet::OnAction' 1400 15.0 4.4 'init.lua' 21 25),
        (CallbackRow 111 'FixtureDownstream' 'observe' 'PlayerPuppet::OnAction' 490 5.8 7.5 'init.lua' 1 10),
        (CallbackRow 120 'FixtureStructural' 'event' 'onUpdate' 60 9.0 2.0 'init.lua' 1 11),
        (CallbackRow 126 'FixtureDiscoveryAuthorRate' 'event' 'onUpdate' 60 13.0 3.2 'init.lua' 6 18),
        (CallbackRow 125 'FixtureDormantOnUpdate' 'event' 'onUpdate' 60 12.0 3.0 'init.lua' 5 9),
        (CallbackRow 121 'FixtureDormantHard' 'observe' 'PlayerPuppet::FixtureTick' 60 6.0 1.2 'init.lua' 5 8),
        (CallbackRow 122 'FixtureDormantDiscovery' 'observe' 'PlayerPuppet::FixtureDiscoveryTick' 60 6.0 1.2 'init.lua' 5 10),
        (CallbackRow 123 'FixtureDormantNever' 'observe' 'PlayerPuppet::FixtureCameraTick' 60 6.0 1.2 'init.lua' 1 4),
        (CallbackRow 128 'FixtureNeverGateUpdate' 'event' 'onUpdate' 60 18.0 4.0 'init.lua' 5 9),
        (CallbackRow 124 'FixtureDormantBackground' 'observe' 'PlayerPuppet::FixtureBackgroundTick' 60 6.0 1.2 'init.lua' 1 3),
        (CallbackRow 129 'FixtureOtherStructural' 'ObserveAfter' 'PlayerPuppet::FixtureStructuralObserve' 120 12.0 3.0 'init.lua' 1 19),
        (CallbackRow 102 'FixtureFrame' 'event' 'onUpdate' 60 5.0 1.0 'init.lua' 2 7),
        (CallbackRow 147 'FixtureZeroMeasuredFrame' 'event' 'onUpdate' 0 0.0 0.0 'init.lua' 1 3),
        (CallbackRow 148 'FixtureVortexOrphan' 'event' 'onDraw' 400 10.0 2.0 'modules/leftover.lua' 1 4),
        (CallbackRow 140 'FixtureDraw' 'event' 'onDraw' 60 4.8 0.9 'init.lua' 1 3),
        (CallbackRow 145 'FixtureLocalLimitExact' 'event' 'onDraw' 60 4.6 0.85 'init.lua' 200 202),
        (CallbackRow 146 'FixtureLocalLimitOverflow' 'event' 'onDraw' 60 4.5 0.84 'init.lua' 201 203),
        (CallbackRow 142 'FixtureInteractionUi' 'event' 'onDraw' 60 4.0 0.8 'init.lua' 15 17),
        (CallbackRow 143 'FixtureInteractionUiUnsafe' 'event' 'onDraw' 60 4.0 0.8 'init.lua' 14 16),
        (CallbackRow 141 'FixtureAlreadyDraw' 'event' 'onDraw' 60 4.7 0.8 'init.lua' 8 10),
        (CallbackRow 136 'FixtureWrappedFrame' 'event' 'onUpdate' 60 5.2 1.0 'init.lua' 2 4),
        (CallbackRow 132 'FixtureAlreadyFrame' 'event' 'onUpdate' 60 5.5 1.1 'init.lua' 8 10),
        (CallbackRow 137 'FixtureOwnerRegistrar' 'event' 'onUpdate' 60 6.2 1.2 'init.lua' 8 10),
        (CallbackRow 138 'FixtureSchedulerBootstrap' 'event' 'onUpdate' 60 0.05 0.01 'init.lua' 7 12),
        # Deliberately no FixtureAbsentSemantic folder exists under $mods.
        (CallbackRow 133 'FixtureAbsentSemantic' 'event' 'onUpdate' 60 7.7 1.4 'init.lua' 1 4),
        (CallbackRow 127 'FixtureUnknownHot' 'observe' 'PlayerPuppet::AnotherUnknownMethod' 60 20.0 5.0 'init.lua' 1 3),
        (CallbackRow 103 'FixtureUnknown' 'observe' 'PlayerPuppet::SomeOtherMethod' 60 4.0 1.0 'init.lua' 1 3)
    )
    optimizerEvidence = @(
        @{
            registrationId = 120
            owner = 'FixtureStructural'
            kind = 'event'
            target = 'onUpdate'
            deep = @{
                hotCallees = @(
                    @{
                        functionName = 'GetPlayer'
                        sampledCalls = 24
                        repeatedInSampleCount = 8
                        multiCallsiteSampleCount = 8
                    }
                )
                # GetTimeSystem is deliberately absent from hotCallees. It must
                # still reach shared-provider analysis through the untruncated
                # known-provider stream.
                sharedProviderCallees = @(
                    @{
                        functionName = 'GetPlayer'
                        childFunctionKey = 'fixture|GetPlayer|120'
                        sampledCalls = 24
                        repeatedInSampleCount = 8
                        multiCallsiteSampleCount = 8
                    }
                    @{
                        functionName = 'GetTimeSystem'
                        childFunctionKey = 'fixture|GetTimeSystem|120'
                        sampledCalls = 24
                        repeatedInSampleCount = 0
                        multiCallsiteSampleCount = 0
                    }
                    @{
                        functionName = 'GetNavigationSystem'
                        childFunctionKey = 'fixture|GetNavigationSystem|120'
                        sampledCalls = 19
                        repeatedInSampleCount = 3
                        multiCallsiteSampleCount = 2
                    }
                    @{
                        functionName = 'GetAllBlackboardDefs'
                        childFunctionKey = 'fixture|GetAllBlackboardDefs|120'
                        sampledCalls = 13
                        repeatedInSampleCount = 1
                        multiCallsiteSampleCount = 1
                    }
                    @{
                        # Deliberately no matching Game.GetWorkspotSystem() call in
                        # the callback block. This must survive as deep-only
                        # discovery evidence and remain non-generatable.
                        functionName = 'GetWorkspotSystem'
                        childFunctionKey = 'fixture-helper|GetWorkspotSystem|120'
                        sampledCalls = 31
                        repeatedInSampleCount = 7
                        multiCallsiteSampleCount = 4
                    }
                    @{
                        functionName = 'GetTotallyNewSharedThing'
                        childFunctionKey = 'fixture|GetTotallyNewSharedThing|120'
                        sampledCalls = 17
                        repeatedInSampleCount = 2
                        multiCallsiteSampleCount = 1
                    }
                )
            }
        }
        @{
            registrationId = 126
            owner = 'FixtureDiscoveryAuthorRate'
            kind = 'event'
            target = 'onUpdate'
            deep = @{
                hotCallees = @(
                    @{
                        functionName = 'GetPlayer'
                        sampledCalls = 12
                        repeatedInSampleCount = 0
                        multiCallsiteSampleCount = 0
                    }
                    @{
                        functionName = 'GetWorldPosition'
                        sampledCalls = 12
                        repeatedInSampleCount = 0
                        multiCallsiteSampleCount = 0
                    }
                )
            }
        }
    )
    gcTracer = @{
        contractVersion = '1.0'
        evidenceVocabulary = 'MEGAMIND_CET_MULTISIGNAL_V1'
        noAutomaticRewrites = $true
        authorizesAutomaticRewrite = $false
        metricSemantics = @{
            allocationOperations = 'POSITIVE_GROWTH_ALLOCATOR_REQUESTS_NOT_GC_OBJECT_BIRTHS'
            newGCObjects = 'OBSERVED_GC_OBJECT_CREATION_NOT_TOTAL_ALLOCATIONS'
        }
        registrations = @(
            @{
                RegistrationId = 101
                Mod = 'FixtureAction'
                Kind = 'observe'
                Target = 'PlayerPuppet::OnAction'
                AllocatedBytes = 123456
                AllocationOperations = 640
                NewGCObjects = 73
                SampledReclaimedObjects = 4
                Focused = $true
            },
            @{
                RegistrationId = 104
                Mod = 'WrongOwner'
                Kind = 'observe'
                Target = 'PlayerPuppet::OnAction'
                AllocatedBytes = 9999999
                AllocationOperations = 999999
                NewGCObjects = 999999
                SampledReclaimedObjects = 9999
                Focused = $true
            }
        )
    }
} | ConvertTo-Json -Depth 30

$handoff | Set-Content -LiteralPath (Join-Path $capture 'CET_Resolver_Input.json') -Encoding utf8

$semanticLibrary = Join-Path $root 'semantic-library.json'
@{
    schemaVersion = '0.1-test'
    entries = @(
        @{
            id = 'fixture-structural'
            identityHints = @('FixtureStructural')
            policyClass = 'TEST_FAST'
            callbacks = @(
                @{ kind = 'event'; target = 'onUpdate'; role = 'hot-path' }
            )
            sourceProof = @{
                ownerAll = @('DoStructuralWork', 'StructuralFixture')
                satisfiedAll = @('DoStructuralWork', 'StructuralFixture')
                alreadySatisfiedMarker = 'G-CET semantic:fixture-structural'
            }
            behavior = @{ handler = 'SEMANTIC_TEST_FAST' }
            generation = @{
                enabled = $false
                patchStyle = 'source-injection'
                shipReferenceOverride = $false
            }
        },
        @{
            id = 'fixture-absent'
            identityHints = @('FixtureAbsentSemantic')
            policyClass = 'TEST_ABSENT'
            callbacks = @(
                @{ kind = 'event'; target = 'onUpdate'; role = 'hot-path' }
            )
            sourceProof = @{
                ownerAll = @('NeverCreateThisFile')
                alreadySatisfiedMarker = 'G-CET semantic:fixture-absent'
            }
            behavior = @{ handler = 'SEMANTIC_TEST_ABSENT' }
            generation = @{
                enabled = $true
                patchStyle = 'source-injection'
                shipReferenceOverride = $false
            }
        }
    )
} | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $semanticLibrary -Encoding utf8

# Users naturally point the resolver at RESULTS. It must locate the newest
# collected CET-* capture itself.
$resolved = (& $resolverExe --capture $results --mods $mods --semantic-library $semanticLibrary --generate-pass --json | ConvertFrom-Json)
if (!$resolved.ok) { throw 'G-CET callback resolver pass failed.' }

$outPath = Join-Path $capture 'G-CET_Resolver.json'
if (!(Test-Path -LiteralPath $outPath -PathType Leaf)) {
    throw "G-CET callback resolver output is missing: $outPath"
}

$result = Get-Content -LiteralPath $outPath -Raw | ConvertFrom-Json

# Stale capture data cannot resurrect an uninstalled CET mod. This must
# hold for measured generic candidates AND source-first native reads.
$orphanConsumers = @($result.callbackFamilies |
    ForEach-Object { $_.topConsumers } |
    Where-Object { $_.owner -eq 'FixtureVortexOrphan' })
$orphanReads = @($result.nativeReadReuse.files |
    Where-Object { $_.relativeFile -like 'FixtureVortexOrphan/*' })
if ($orphanConsumers.Count -ne 0 -or $orphanReads.Count -ne 0) {
    throw 'Vortex orphan was admitted from stale capture or auxiliary source.'
}
# Receiver ownership tagging is derived offline from existing callback
# metadata and source. Callback class context never proves an inner getter.
$nativeCatalog=$result.nativePlayerAdoptionCatalog
if($null -eq $nativeCatalog -or
   [string]$nativeCatalog.contract -ne 'GCET_NATIVE_PLAYER_ADOPTION_DISCOVERY_V1' -or
   [string]$nativeCatalog.source -ne 'CURRENT_INSTALLED_LUA_NOT_CAPTURE_GATED' -or
   [string]$nativeCatalog.nativeVector4RewriteMode -ne 'GUARDED_STRICT_LIVE_DIRECT_GAME_GETPLAYER_ONLY' -or
   $nativeCatalog.nativeFrameCacheSameFrameRewriteAllowed -or
   [int]$nativeCatalog.safeGenericNativeRewrites -lt 0 -or
   [int]$nativeCatalog.getterCallsites -le 0) {
    throw 'Native player adoption source-only catalog missing, incomplete or falsely rewrite-authorizing.'
}

$ownership=$result.playerOwnershipEvidence
if($null -eq $ownership -or
   [string]$ownership.contract -ne 'GCET_PLAYER_OWNERSHIP_EVIDENCE_V1' -or
   $ownership.nativeProfilerInstrumentationAdded -or
   $ownership.runtimeReceiverComparisonPerformed -or
   $ownership.workloadMetricsAffected -or
   $ownership.classificationIsRewriteAuthorization) {
    throw 'Missing safe offline player ownership evidence contract.'
}
$sourcePlayerSites=@($ownership.callbacks | ForEach-Object { $_.getterCallsites })
if(@($sourcePlayerSites).Count -lt 1) {
    throw 'Player receiver candidate evidence absent from the source fixture.'
}
$badOwnership=@($sourcePlayerSites | Where-Object {
    $_.runtimeObserved -or $_.authorizesRewrite
})
if($badOwnership.Count -gt 0) {
    throw 'Offline receiver evidence incorrectly authorized an automatic rewrite.'
}
if(@($ownership.callbacks | Where-Object {
    $_.callbackContext -eq 'PLAYER_PUPPET_CLASS_CONTEXT'
}).Count -lt 1) {
    throw 'PlayerPuppet observer class context tag is missing.'
}

if (!$result.policy.callbackOriented) { throw 'Resolver is not marked callback-oriented.' }
if (!$result.policy.familyFirst) { throw 'Resolver is not marked callback-family-first.' }
if (!$result.policy.genericPatternsBeforeSemanticLibrary) { throw 'Semantic library is not gated behind generic pattern resolution.' }
if (!$result.policy.exhaustiveMeasuredCallbacks) { throw 'Resolver is not marked exhaustive over measured callbacks.' }
# The old capture can contain owners removed from the user's live CET
# installation. Exhaustiveness applies to measured callbacks of installed
# owners only, as proven by their current root init.lua.
$expectedMeasuredCallbacks = @(($handoff | ConvertFrom-Json).callbacks | Where-Object {
    !$_.infrastructure -and
    [double]$_.exclusiveMsPerSecond -gt 0 -and
    (Test-Path -LiteralPath (Join-Path $mods ([string]$_.owner + '\init.lua')) -PathType Leaf)
}).Count
if ([int]$result.summary.rankedCallbackCount -ne $expectedMeasuredCallbacks) {
    throw "Resolver did not inspect every measured callback: expected $expectedMeasuredCallbacks, got $($result.summary.rankedCallbackCount)."
}

if (!$result.policy.sharedProviderOpportunityAnalysis) {
    throw 'Shared-provider opportunity analysis is not enabled.'
}
if (!$result.policy.sharedProviderGenerationEnabled) {
    throw 'Source-proven shared-provider generation is not enabled.'
}
$expectedSharedProviderFamilies = @(
    'PLAYER',
    'QUESTS_SYSTEM',
    'STATS_SYSTEM',
    'TRANSACTION_SYSTEM',
    'BLACKBOARD_SYSTEM',
    'TARGETING_SYSTEM',
    'CAMERA_SYSTEM',
    'TIME_SYSTEM',
    'PREVENTION_SYSTEM',
    'SCRIPTABLE_SYSTEMS_CONTAINER',
    'ALL_BLACKBOARD_DEFS',
    'WORKSPOT_SYSTEM',
    'GAME_EFFECT_SYSTEM',
    'NAVIGATION_SYSTEM',
    'TELEPORTATION_FACILITY',
    'SYSTEM_REQUESTS_HANDLER',
    'MAPPIN_SYSTEM',
    'VEHICLE_SYSTEM',
    'AUDIO_SYSTEM',
    'UI_SYSTEM',
    'FADE_SYSTEM',
    'DYNAMIC_ENTITY_SYSTEM',
    'STAT_POOLS_SYSTEM',
    'STATUS_EFFECT_SYSTEM',
    'AI_NAVIGATION_SYSTEM',
    'JOURNAL_MANAGER'
)
foreach ($family in $expectedSharedProviderFamilies) {
    if (@($result.policy.sharedProviderGenerationFamilies) -notcontains $family) {
        throw "Stable shared-provider generation family is missing: $family"
    }
}
foreach ($dynamicFamily in @('PLAYER_POSITION','PLAYER_ORIENTATION','PLAYER_COMBAT_STATE')) {
    if (@($result.policy.sharedProviderGenerationFamilies) -contains $dynamicFamily) {
        throw "Dynamic player-derived state was incorrectly enabled for generic generation: $dynamicFamily"
    }
}
if ($result.policy.sharedProviderScope -ne 'MEASURED_CALLBACKS_ONLY') {
    throw "Shared-provider analysis escaped measured callbacks: $($result.policy.sharedProviderScope)"
}

$playerProvider = @($result.sharedProviderOpportunities | Where-Object { $_.provider -eq 'PLAYER' }) |
    Select-Object -First 1
if ($null -eq $playerProvider) {
    throw 'PLAYER shared-provider opportunity was not detected.'
}
if ([int]$playerProvider.sourceOccurrences -lt 5) {
    throw "PLAYER provider did not aggregate repeated measured source reads: $($playerProvider.sourceOccurrences)"
}
if ([int]$playerProvider.callbacksWithRepeatedSourceReads -lt 1) {
    throw 'PLAYER provider did not retain same-callback duplicate-read evidence.'
}
if ([int]$playerProvider.deepObservedCallbackCount -lt 2 -or
    [int]$playerProvider.deepSampledCalls -lt 36 -or
    [int]$playerProvider.deepRepeatedSameInvocationCount -lt 8) {
    throw 'PLAYER provider did not join existing adaptive deep evidence.'
}
if ([double]$playerProvider.affectedCallbackWorkMsPerSecond -le 0) {
    throw 'PLAYER provider lost measured callback workload context.'
}
if (!$playerProvider.generationEnabled -or $playerProvider.generationRecipe -ne 'SHARED_PROVIDER_READ') {
    throw 'PLAYER shared-provider opportunity was not promoted to SHARED_PROVIDER_READ generation.'
}
if (@($playerProvider.callbacks | Where-Object { $_.substitutionEligible }).Count -lt 1) {
    throw 'PLAYER shared-provider opportunity emitted no source-proven substitution candidates.'
}

$eligibleSharedCandidates = @(
    foreach ($provider in @($result.sharedProviderOpportunities | Where-Object { $_.generationEnabled })) {
        foreach ($callback in @($provider.callbacks | Where-Object { $_.substitutionEligible })) {
            [pscustomobject]@{
                provider = [string]$provider.provider
                registrationId = [int64]$callback.registrationId
                reads = [int]$callback.sourceRecognizedOccurrences
                file = [string]$callback.sourceFile
                lineStart = [int]$callback.lineStart
                lineEnd = [int]$callback.lineEnd
            }
        }
    }
)
$expectedReadyCallbacks = @($eligibleSharedCandidates.registrationId | Sort-Object -Unique).Count
$expectedReadyReads = ($eligibleSharedCandidates | Measure-Object -Property reads -Sum).Sum
$expectedReadyFamilies = @($eligibleSharedCandidates.provider | Sort-Object -Unique)
if ([int]$result.summary.sharedProviderReadyCallbacks -ne $expectedReadyCallbacks) {
    throw "Resolver summary lost shared-provider-ready callback count: expected $expectedReadyCallbacks, got $($result.summary.sharedProviderReadyCallbacks)."
}
if ([int]$result.summary.sharedProviderReadyReads -ne [int]$expectedReadyReads) {
    throw "Resolver summary lost shared-provider-ready read count: expected $expectedReadyReads, got $($result.summary.sharedProviderReadyReads)."
}
if (@($result.summary.sharedProviderReadyFamilies).Count -ne $expectedReadyFamilies.Count) {
    throw 'Resolver summary lost shared-provider-ready family count.'
}
foreach ($family in $expectedReadyFamilies) {
    if (@($result.summary.sharedProviderReadyFamilies) -notcontains $family) {
        throw "Resolver summary lost ready shared-provider family: $family"
    }
}
if (@($playerProvider.owners) -contains 'FixtureColdProvider') {
    throw 'Shared-provider analysis scanned an unmeasured/cold mod into the opportunity set.'
}

$timeProvider = @($result.sharedProviderOpportunities | Where-Object { $_.provider -eq 'TIME_SYSTEM' }) |
    Select-Object -First 1
if ($null -eq $timeProvider) {
    throw 'TIME_SYSTEM shared-provider opportunity was not detected.'
}
if ([int]$timeProvider.deepObservedCallbackCount -lt 1 -or
    [int]$timeProvider.deepSampledCalls -lt 24) {
    throw 'Shared-provider deep evidence is still gated by the per-callback hotCallees shortlist.'
}
if (!$timeProvider.generationEnabled -or $timeProvider.generationRecipe -ne 'SHARED_PROVIDER_READ') {
    throw 'TIME_SYSTEM was not promoted to source-proven shared-provider generation.'
}

$navigationProvider = @($result.sharedProviderOpportunities | Where-Object { $_.provider -eq 'NAVIGATION_SYSTEM' }) |
    Select-Object -First 1
if ($null -eq $navigationProvider) {
    throw 'Arbitrary GetNavigationSystem discovery candidate was not surfaced.'
}
if ([int]$navigationProvider.sourceRecognizedOccurrences -ne 1 -or
    [int]$navigationProvider.sourceUnresolvedOccurrences -ne 0 -or
    [int]$navigationProvider.deepSampledCalls -ne 19) {
    throw 'NAVIGATION_SYSTEM did not preserve exact source/deep discovery evidence.'
}
if ($navigationProvider.analysisOnly -or !$navigationProvider.generationEnabled -or
    $navigationProvider.generationRecipe -ne 'SHARED_PROVIDER_READ') {
    throw 'NAVIGATION_SYSTEM was not promoted to source-proven shared-provider generation.'
}
if ($navigationProvider.category -ne 'SYSTEM_HANDLE') {
    throw "Unexpected NAVIGATION_SYSTEM category: $($navigationProvider.category)"
}

$blackboardDefsProvider = @($result.sharedProviderOpportunities | Where-Object { $_.provider -eq 'ALL_BLACKBOARD_DEFS' }) |
    Select-Object -First 1
if ($null -eq $blackboardDefsProvider) {
    throw 'GetAllBlackboardDefs discovery candidate was not surfaced.'
}
if ([int]$blackboardDefsProvider.sourceRecognizedOccurrences -ne 1 -or
    [int]$blackboardDefsProvider.deepSampledCalls -ne 13) {
    throw 'ALL_BLACKBOARD_DEFS did not preserve exact source/deep discovery evidence.'
}
if ($blackboardDefsProvider.analysisOnly -or !$blackboardDefsProvider.generationEnabled -or
    $blackboardDefsProvider.generationRecipe -ne 'SHARED_PROVIDER_READ') {
    throw 'ALL_BLACKBOARD_DEFS was not promoted to source-proven shared-provider generation.'
}
if ($blackboardDefsProvider.category -ne 'SHARED_LOOKUP') {
    throw "Unexpected ALL_BLACKBOARD_DEFS category: $($blackboardDefsProvider.category)"
}

$futureProvider = @($result.sharedProviderOpportunities | Where-Object { $_.provider -eq 'TOTALLY_NEW_SHARED_THING' }) |
    Select-Object -First 1
if ($null -eq $futureProvider) {
    throw 'Arbitrary zero-argument Game.Get...() provider was hidden by a discovery shortlist.'
}
if ([int]$futureProvider.sourceRecognizedOccurrences -ne 1 -or
    [int]$futureProvider.sourceUnresolvedOccurrences -ne 0 -or
    [int]$futureProvider.deepSampledCalls -ne 17) {
    throw 'Arbitrary getter did not preserve exact source/deep evidence.'
}
if (!$futureProvider.analysisOnly -or $futureProvider.generationEnabled) {
    throw 'Unknown arbitrary getter was incorrectly promoted to generation.'
}
if ($futureProvider.category -ne 'GAME_GETTER_CANDIDATE') {
    throw "Unexpected arbitrary getter category: $($futureProvider.category)"
}

$workspotProvider = @($result.sharedProviderOpportunities | Where-Object { $_.provider -eq 'WORKSPOT_SYSTEM' }) |
    Select-Object -First 1
if ($null -eq $workspotProvider) {
    throw 'Deep-only GetWorkspotSystem discovery evidence was dropped.'
}
if ([int]$workspotProvider.sourceOccurrences -ne 0 -or
    [int]$workspotProvider.deepSampledCalls -ne 31 -or
    [int]$workspotProvider.deepObservedCallbackCount -ne 1) {
    throw 'WORKSPOT_SYSTEM deep-only evidence was not preserved correctly.'
}
if (!$workspotProvider.analysisOnly -or $workspotProvider.generationEnabled) {
    throw 'Deep-only WORKSPOT_SYSTEM was incorrectly marked generatable.'
}
$workspotCallback = @($workspotProvider.callbacks) | Select-Object -First 1
if ($null -eq $workspotCallback -or !$workspotCallback.deepOnly -or $workspotCallback.substitutionEligible) {
    throw 'WORKSPOT_SYSTEM callback did not expose deepOnly/non-eligible state.'
}

$positionProvider = @($result.sharedProviderOpportunities | Where-Object { $_.provider -eq 'PLAYER_POSITION' }) |
    Select-Object -First 1
if ($null -eq $positionProvider) {
    throw 'PLAYER_POSITION shared-provider opportunity was not detected.'
}
if ([int]$positionProvider.sourceRecognizedOccurrences -lt 1) {
    throw 'PLAYER_POSITION did not prove a local receiver sourced from Game.GetPlayer().'
}
if ([int]$positionProvider.deepObservedCallbackCount -lt 1) {
    throw 'PLAYER_POSITION did not join its existing deep call evidence.'
}

$onActionFamilies = @($result.callbackFamilies | Where-Object { $_.resolverFamily -eq 'ONACTION' })
if ($onActionFamilies.Count -eq 0) { throw 'OnAction callback family was not resolved.' }

function Action-For([string]$Owner) {
    foreach ($family in $onActionFamilies) {
        $row = @($family.topConsumers | Where-Object { $_.owner -eq $Owner }) | Select-Object -First 1
        if ($null -ne $row) { return $row }
    }
    throw "OnAction fixture was not ranked: $Owner"
}

if (!$result.policy.megaMindEvidenceIntegration -or
    $result.policy.megaMindMayAuthorizeTransform -or
    !$result.policy.megaMindOnlyCorrelatesExactRegistrationAndOwner -or
    $result.megaMind.gcEvidenceStatus -ne 'READY' -or
    $result.megaMind.changesAutomationDecisions) {
    throw 'MEGAMIND observational-only contract was not honored.'
}
$megaAction = Action-For 'FixtureAction'
if ($result.megaMind.name -ne 'G-CET Resolver') {
    throw 'Internal codename leaked into the Resolver display name.'
}
if ($megaAction.runtime.megaMind.status -ne 'MATCHED_REGISTRATION' -or
    [long]$megaAction.runtime.megaMind.positiveAllocationOperations -ne 640 -or
    [long]$megaAction.runtime.megaMind.newGCObjects -ne 73 -or
    $megaAction.runtime.megaMind.influencesGenericOrSemanticAdmission -or
    $megaAction.runtime.megaMind.authorizesRewrite) {
    throw 'MEGAMIND exact callback evidence join or policy failed.'
}
$wrongOwner = Action-For 'FixtureSingleton'
if ($wrongOwner.runtime.megaMind.status -ne 'OWNER_ID_MISMATCH_REVIEW_ONLY' -or
    [long]$wrongOwner.runtime.megaMind.positiveAllocatedBytes -ne 0) {
    throw 'MEGAMIND must not assign another owner allocation evidence.'
}

$action = Action-For 'FixtureAction'
if (!$action.generic.Automatable) { throw 'Finite exact OnAction filter was not marked automatable.' }
if ($action.generic.Pattern -ne 'ACTION_ROUTING_EXACT_SET') {
    throw "Unexpected basic OnAction pattern: $($action.generic.Pattern)"
}
if ($action.source.MatchMode -ne 'profiler-owner-relative') {
    throw "Bare init.lua was not resolved owner-relative: $($action.source.MatchMode)"
}
if (@($action.generic.Facts.actions).Count -ne 2) {
    throw 'Concrete action facts were not emitted for the generator handoff.'
}

$singleton = Action-For 'FixtureSingleton'
if (!$singleton.generic.Automatable) {
    throw 'Singleton/wrapper GetName action decoding was not resolved generically.'
}
if (@($singleton.generic.Facts.actions) -notcontains 'OpenInventoryMenu') {
    throw 'Singleton action name was not extracted.'
}

$cname = Action-For 'FixtureCName'
if (!$cname.generic.Automatable) {
    throw 'CName alias + inverse early-return action filter was not resolved.'
}
if (@($cname.generic.Facts.actions) -notcontains 'TurnX') {
    throw 'CName alias action was not emitted.'
}

$namedCName = Action-For 'FixtureNamedCName'
if (!$namedCName.generic.Automatable) {
    throw 'n"ActionName" CName literal selector was not resolved.'
}
if (@($namedCName.generic.Facts.actions) -notcontains 'ToggleSprint') {
    throw 'n"ActionName" literal was not emitted as a finite action.'
}

$selector = Action-For 'FixtureSelector'
if (!$selector.generic.Automatable) {
    throw 'Finite variable IsAction selector was not resolved.'
}
foreach ($expected in @('OpenHubMenu','context_help','UI_Cancel')) {
    if (@($selector.generic.Facts.actions) -notcontains $expected) {
        throw "Finite IsAction selector lost expected action: $expected"
    }
}

$consumer = Action-For 'FixtureConsumer'
if (!$consumer.generic.Automatable) {
    throw 'Consumer mutation behind a proven exact action filter was incorrectly rejected.'
}
if (!$consumer.generic.Facts.consumerMutation) {
    throw 'Consumer mutation fact was not preserved for the future generator.'
}

$neighbor = Action-For 'FixtureNeighborOverride'
if (!$neighbor.generic.Automatable) {
    throw 'Neighboring unrelated Override incorrectly poisoned an Observe callback.'
}

$pattern = Action-For 'FixturePattern'
if (!$pattern.generic.Automatable) {
    throw 'Exact + action-name pattern routing with an early state gate was not resolved.'
}
if ($pattern.generic.Pattern -ne 'ACTION_ROUTING_STATE_GATED_EXACT_SET_WITH_PATTERN') {
    throw "Unexpected exact+pattern recipe: $($pattern.generic.Pattern)"
}
if (@($pattern.generic.Facts.actions) -notcontains 'CameraMouseX' -or
    @($pattern.generic.Facts.actions) -notcontains 'VehicleTurnLeft') {
    throw 'Exact actions were lost from the mixed exact+pattern recipe.'
}
if (@($pattern.generic.Facts.actionPatterns) -notcontains 'Turn') {
    throw 'Action-name pattern was not emitted for the generator handoff.'
}

$dynamic = Action-For 'FixtureDynamic'
if ($dynamic.generic.Automatable) {
    throw 'Raw downstream action forwarding was incorrectly reduced to a finite exact set.'
}
if ($dynamic.generic.Pattern -ne 'ACTION_ROUTING_DYNAMIC_DOWNSTREAM') {
    throw "Unexpected dynamic downstream pattern: $($dynamic.generic.Pattern)"
}
if (!$dynamic.generic.Facts.dynamicActionForward) {
    throw 'Dynamic downstream action-forward fact was not emitted.'
}

$gated = Action-For 'FixtureGatedDynamic'
if (!$gated.generic.Automatable) {
    throw 'Simple state-gated full-stream callback was not resolved.'
}
if ($gated.generic.Pattern -ne 'ACTION_ROUTING_GATED_WILDCARD') {
    throw "Unexpected gated wildcard recipe: $($gated.generic.Pattern)"
}
if (!$gated.generic.Facts.gatedWildcardResolved) {
    throw 'Gated wildcard fact was not emitted.'
}
if ($gated.generic.Facts.dynamicGateExpression -ne '(state.session and state.session.active)') {
    throw "Unexpected gated wildcard expression: $($gated.generic.Facts.dynamicGateExpression)"
}
if (@($gated.generic.Facts.actions) -notcontains 'UI_Apply') {
    throw 'Gated wildcard lost independently routed exact action.'
}

$functionMap = Action-For 'FixtureFunctionActionMap'
if (!$functionMap.generic.Automatable) {
    $functionMapDebug = $functionMap.generic | ConvertTo-Json -Depth 10 -Compress
    throw "Literal function-valued action map was not reduced to a finite action set. Resolver: $functionMapDebug"
}
if ($functionMap.generic.Pattern -ne 'ACTION_ROUTING_STATE_GATED_STATIC_SET') {
    throw "Unexpected function-map routing recipe: $($functionMap.generic.Pattern)"
}
foreach ($expected in @('MoveY','AirBackflip_Backflip','AirBackflip_SwingOver')) {
    if (@($functionMap.generic.Facts.actions) -notcontains $expected) {
        throw "Function-valued action table lost expected literal key: $expected"
    }
}

$wrappedAction = Action-For 'FixtureWrappedAction'
if ($wrappedAction.generic.Automatable) {
    throw 'Member-wrapped Event.Observe was incorrectly authorized for generic action routing.'
}
if ((@($wrappedAction.generic.Blockers) -join ' ') -notmatch 'wrapper/alias') {
    throw 'Wrapped Observe rejection did not explain the wrapper/alias safety boundary.'
}

$overrideStructural = Action-For 'FixtureOverrideStructural'
if ($overrideStructural.generic.Automatable) {
    throw 'Structural fallback must not authorize generic AUTO for an Override.'
}
if ($overrideStructural.generic.Pattern -ne 'STRUCTURAL_HOTPATH_EVIDENCE') {
    throw "Override structural evidence exposed the wrong pattern: $($overrideStructural.generic.Pattern)"
}
if (@($overrideStructural.generic.RecipeFamilies).Count -ne 0) {
    throw 'Analysis-only Override structural evidence leaked an automatic recipe.'
}
if (!$overrideStructural.generic.Facts.structuralHotpath) {
    throw 'Override structural opportunity was not retained as analysis evidence.'
}
$overrideBlockers = (@($overrideStructural.generic.Blockers) -join ' ')
if ($overrideBlockers -notmatch 'Override semantics' -or $overrideBlockers -notmatch 'analysis-only') {
    throw 'Override structural blockers no longer explain routing and semantic-rule requirements.'
}

$overridePrefilter = Action-For 'FixtureOverridePrefilter'
if (!$overridePrefilter.generic.Automatable) {
    $overrideDebug = $overridePrefilter.generic | ConvertTo-Json -Depth 10 -Compress
    throw "Transparent finite OnAction Override was not made auto-patchable. Resolver: $overrideDebug"
}
if ($overridePrefilter.generic.Pattern -ne 'ACTION_OVERRIDE_EXACT_PREFILTER') {
    throw "Unexpected Override prefilter recipe: $($overridePrefilter.generic.Pattern)"
}
if (!$overridePrefilter.generic.Facts.overridePrefilterProven) {
    throw 'Transparent Override proof fact was not emitted.'
}
if ($overridePrefilter.generic.Facts.overridePrefilterGateReceiver -ne 'current' -or
    $overridePrefilter.generic.Facts.overridePrefilterGateMember -ne 'traceActions') {
    throw "Override trace gate was not preserved: $($overridePrefilter.generic.Facts.overridePrefilterGateReceiver).$($overridePrefilter.generic.Facts.overridePrefilterGateMember)"
}
foreach ($expected in @('ChoiceScrollUp','ChoiceScrollDown','ChoiceApply')) {
    if (@($overridePrefilter.generic.Facts.actions) -notcontains $expected) {
        throw "Override downstream expansion lost expected action: $expected"
    }
}

$wrappedOverride = Action-For 'FixtureWrappedOverride'
if ($wrappedOverride.generic.Automatable) {
    throw 'Member-wrapped Event.Override was incorrectly authorized for generic Override rewriting.'
}
if ((@($wrappedOverride.generic.Blockers) -join ' ') -notmatch 'wrapper/alias') {
    throw 'Wrapped Override rejection did not explain the wrapper/alias safety boundary.'
}

$downstream = Action-For 'FixtureDownstream'
if (!$downstream.generic.Automatable) {
    throw 'Finite owner-local downstream action handler was not resolved generically.'
}
if ($downstream.generic.Pattern -ne 'ACTION_ROUTING_DOWNSTREAM_STATIC_SET') {
    throw "Unexpected downstream expansion recipe: $($downstream.generic.Pattern)"
}
if (!$downstream.generic.Facts.downstreamExpanded) {
    throw 'Downstream expansion fact was not emitted.'
}
foreach ($expected in @('Jump','MoveX','MoveY','PhotoMode_CameraMovementX','UI_MoveUp','UI_MoveDown')) {
    if (@($downstream.generic.Facts.actions) -notcontains $expected) {
        throw "Downstream action expansion lost expected action: $expected"
    }
}
if (@($downstream.generic.Facts.downstreamMethods) -notcontains 'HandleInput') {
    throw 'Downstream method provenance was not emitted.'
}

$onDraw = @($result.callbackFamilies | Where-Object { $_.resolverFamily -eq 'ONDRAW' }) | Select-Object -First 1
if ($null -eq $onDraw) { throw 'onDraw callback family was not resolved.' }
$draw = @($onDraw.topConsumers | Where-Object { $_.owner -eq 'FixtureDraw' }) | Select-Object -First 1
if ($null -eq $draw) { throw 'FixtureDraw was not ranked inside onDraw.' }
if (!$draw.generic.Automatable -or
    @($draw.generic.RecipeFamilies) -notcontains 'FRAME_DISPATCH_CONSOLIDATION') {
    throw 'Raw onDraw registration was not authorized for frame dispatch consolidation.'
}

$localLimitExact = @($onDraw.topConsumers | Where-Object { $_.owner -eq 'FixtureLocalLimitExact' }) | Select-Object -First 1
if ($null -eq $localLimitExact -or !$localLimitExact.generic.Automatable) {
    throw '199-local boundary fixture was not authorized before PASS local-budget validation.'
}
$localLimitOverflow = @($onDraw.topConsumers | Where-Object { $_.owner -eq 'FixtureLocalLimitOverflow' }) | Select-Object -First 1
if ($null -eq $localLimitOverflow -or !$localLimitOverflow.generic.Automatable) {
    throw '200-local overflow fixture was not authorized before PASS local-budget validation.'
}

$interactionDraw = @($onDraw.topConsumers | Where-Object { $_.owner -eq 'FixtureInteractionUi' }) | Select-Object -First 1
if ($null -eq $interactionDraw) { throw 'FixtureInteractionUi was not ranked inside onDraw.' }
if (!$interactionDraw.generic.Automatable -or
    @($interactionDraw.generic.RecipeFamilies) -notcontains 'FRAME_DISPATCH_CONSOLIDATION' -or
    @($interactionDraw.generic.RecipeFamilies) -notcontains 'INTERACTION_UI_IDLE_GUARD') {
    throw 'Safe interaction UI shape did not compose frame consolidation with the generic idle guard.'
}
if ($interactionDraw.generic.Facts.interactionUiFunction -ne 'ui.update' -or
    $interactionDraw.generic.Facts.interactionUiGate -ne 'ui.hubShown' -or
    $interactionDraw.generic.Facts.interactionUiIdleReset -ne 'ui.input = false' -or
    $interactionDraw.generic.Facts.interactionUiHubVariable -ne 'hubs') {
    throw 'Interaction UI proof facts were not emitted exactly.'
}

$interactionUnsafe = @($onDraw.topConsumers | Where-Object { $_.owner -eq 'FixtureInteractionUiUnsafe' }) | Select-Object -First 1
if ($null -eq $interactionUnsafe) { throw 'FixtureInteractionUiUnsafe was not ranked inside onDraw.' }
if (@($interactionUnsafe.generic.RecipeFamilies) -contains 'INTERACTION_UI_IDLE_GUARD') {
    throw 'Interaction UI idle guard ignored unconditional work outside the hubShown branch.'
}
$alreadyDraw = @($onDraw.topConsumers | Where-Object { $_.owner -eq 'FixtureAlreadyDraw' }) | Select-Object -First 1
if ($null -eq $alreadyDraw) { throw 'FixtureAlreadyDraw was not ranked inside onDraw.' }
if ($alreadyDraw.generic.Automatable -or $alreadyDraw.generic.Status -ne 'ALREADY_SATISFIED') {
    throw 'Existing owner-specific onDraw MakeEventRegistrar integration was not recognized.'
}

$onUpdate = @($result.callbackFamilies | Where-Object { $_.resolverFamily -eq 'ONUPDATE' }) | Select-Object -First 1
if ($null -eq $onUpdate) { throw 'onUpdate callback family was not resolved.' }
$frame = @($onUpdate.topConsumers | Where-Object { $_.owner -eq 'FixtureFrame' }) | Select-Object -First 1
if ($null -eq $frame) { throw 'FixtureFrame was not ranked inside onUpdate.' }
if (!$frame.generic.Automatable) { throw 'Direct onUpdate registration was not marked automatable.' }
if (@($frame.generic.RecipeFamilies) -notcontains 'FRAME_DISPATCH_CONSOLIDATION') {
    throw 'Frame dispatch consolidation recipe was not exposed.'
}
if ($frame.generic.optimizationScope -ne 'REGISTRATION_DISPATCH_ONLY' -or
    !$frame.generic.materialBodyResidualAfterFrameDispatch) {
    throw 'Frame-only AUTO did not report its material callback-body residual.'
}
if ([int]$result.summary.frameDispatchOnlyMaterialResidual -lt 1 -or
    [double]$result.summary.frameDispatchOnlyMaterialResidualMsPerSecond -lt 5.0) {
    throw 'Resolver summary hid material work behind frame-dispatch-only AUTO.'
}
# Captured coordinates exist but zero exclusive CPU suppresses the measured
# generic decision. Source-first must still admit the same current bare
# callback on this FIRST generation, with no duplicate measured transform.
$zeroMeasured = @($onUpdate.topConsumers | Where-Object {
    $_.owner -eq 'FixtureZeroMeasuredFrame'
}) | Select-Object -First 1
if ($null -ne $zeroMeasured) {
    throw 'Zero-call callback was improperly promoted into measured workload.'
}
$zeroSourceFirst = @($result.callbackFamilies |
    Where-Object { $_.resolverFamily -eq 'ONUPDATE' -and $_.sourceFirst } |
    ForEach-Object { $_.topConsumers } |
    Where-Object { $_.owner -eq 'FixtureZeroMeasuredFrame' })
if ($zeroSourceFirst.Count -ne 1 -or
    !$zeroSourceFirst[0].generic.Automatable -or
    @($zeroSourceFirst[0].generic.RecipeFamilies) -notcontains 'FRAME_DISPATCH_CONSOLIDATION') {
    throw 'First-pass source-first admission wrongly suppressed a structurally proven bare frame.'
}
$duplicateMeasuredFrame = @($result.callbackFamilies |
    Where-Object { $_.resolverFamily -eq 'ONUPDATE' -and $_.sourceFirst } |
    ForEach-Object { $_.topConsumers } |
    Where-Object { $_.owner -eq 'FixtureFrame' })
if ($duplicateMeasuredFrame.Count -ne 0) {
    throw 'Already-admitted measured frame was redundantly admitted source-first.'
}
if ($frame.source.MatchMode -ne 'profiler-owner-relative') {
    throw 'onUpdate bare init.lua did not use owner-relative source mapping.'
}

if (!$frame.existingOptimization.zeroEngineSchedulerDetected -or
    !$frame.existingOptimization.sourceProven) {
    throw 'Captured 0-Engine Scheduler work present in live source was not recognized.'
}
if (!$frame.existingOptimization.residualNativeOnUpdate) {
    throw 'Scheduler-integrated raw onUpdate was not identified as a residual native callback.'
}
if (@($frame.existingOptimization.jobs | Where-Object { $_.job -eq 'fixture.frame.scheduled' }).Count -ne 1) {
    throw 'Resolver lost the source-proven Scheduler job identity.'
}
if (@($frame.existingOptimization.capturedSchedulerOwners) -notcontains 'ManualAlias') {
    throw 'Resolver incorrectly required Scheduler owner text to equal the CET mod folder.'
}

$wrappedFrame = @($onUpdate.topConsumers | Where-Object { $_.owner -eq 'FixtureWrappedFrame' }) | Select-Object -First 1
if ($null -eq $wrappedFrame) { throw 'FixtureWrappedFrame was not ranked inside onUpdate.' }
if ($wrappedFrame.generic.Automatable) {
    throw 'Member-wrapped Event.registerForEvent was incorrectly authorized for frame consolidation.'
}
if (@($wrappedFrame.generic.RecipeFamilies) -contains 'FRAME_DISPATCH_CONSOLIDATION') {
    throw 'Wrapped frame registrar leaked FRAME_DISPATCH_CONSOLIDATION.'
}

$alreadyFrame = @($onUpdate.topConsumers | Where-Object { $_.owner -eq 'FixtureAlreadyFrame' }) | Select-Object -First 1
if ($null -eq $alreadyFrame) { throw 'FixtureAlreadyFrame was not ranked inside onUpdate.' }
if ($alreadyFrame.generic.Automatable) { throw 'Already-consolidated frame callback was incorrectly re-authorized.' }
if ($alreadyFrame.generic.Status -ne 'ALREADY_SATISFIED') {
    throw "Already-consolidated frame state was not recognized: $($alreadyFrame.generic.Status)"
}
if ($alreadyFrame.disposition -ne 'ALREADY_SATISFIED') {
    throw "Already-consolidated callback received wrong disposition: $($alreadyFrame.disposition)"
}
if (@($alreadyFrame.generic.RecipeFamilies) -contains 'FRAME_DISPATCH_CONSOLIDATION') {
    throw 'Already-consolidated callback exposed another frame transform.'
}

$ownerRegistrar = @($onUpdate.topConsumers | Where-Object { $_.owner -eq 'FixtureOwnerRegistrar' }) | Select-Object -First 1
if ($null -eq $ownerRegistrar) { throw 'FixtureOwnerRegistrar was not ranked inside onUpdate.' }
if ($ownerRegistrar.generic.Automatable -or $ownerRegistrar.generic.Status -ne 'ALREADY_SATISFIED') {
    throw 'Owner-specific MakeEventRegistrar integration was not recognized as already satisfied.'
}
if ((@($ownerRegistrar.generic.Evidence) -join ' ') -notmatch 'MakeEventRegistrar') {
    throw 'Owner-specific registrar recognition did not expose its source evidence.'
}

$schedulerBootstrap = @($onUpdate.topConsumers | Where-Object { $_.owner -eq 'FixtureSchedulerBootstrap' }) | Select-Object -First 1
if ($null -eq $schedulerBootstrap) { throw 'FixtureSchedulerBootstrap was not ranked inside onUpdate.' }
if (!$schedulerBootstrap.existingOptimization.zeroEngineSchedulerDetected -or
    !$schedulerBootstrap.existingOptimization.sourceProven) {
    throw 'Scheduler bootstrap fixture did not prove its existing Scheduler ownership.'
}
if ($schedulerBootstrap.generic.Automatable -or $schedulerBootstrap.generic.Status -ne 'ALREADY_SATISFIED') {
    throw 'Residual Scheduler bootstrap was incorrectly re-authorized for frame consolidation.'
}
if ((@($schedulerBootstrap.generic.Evidence) -join ' ') -notmatch 'residual bootstrap') {
    throw 'Residual Scheduler bootstrap recognition did not expose its source evidence.'
}

$structural = @($onUpdate.topConsumers | Where-Object { $_.owner -eq 'FixtureStructural' }) | Select-Object -First 1
if ($null -eq $structural) { throw 'FixtureStructural was not ranked inside onUpdate.' }
if (!$structural.generic.Automatable) { throw 'Raw structural onUpdate should still receive safe frame consolidation.' }
if (@($structural.generic.RecipeFamilies) -notcontains 'FRAME_DISPATCH_CONSOLIDATION') {
    throw 'Safe frame consolidation disappeared from the structural fixture.'
}
if (@($structural.generic.RecipeFamilies) -contains 'STRUCTURAL_HOTPATH_REWRITE') {
    throw 'Structural hotpath rewrite leaked back into generic AUTO.'
}
if (!$structural.generic.Facts.structuralHotpath -or
    @($structural.generic.Facts.identicalExpressions).Count -lt 1 -or
    @($structural.generic.Facts.literalConstructors).Count -lt 1) {
    throw 'Structural opportunity was not retained as analysis evidence.'
}

if (!$result.semanticLibrary.loaded -or [int]$result.semanticLibrary.entryCount -ne 2) {
    throw 'Semantic library fixtures were not loaded.'
}
if (!$structural.semantic.Matched) {
    throw 'Measured FixtureStructural callback did not match its semantic rule.'
}
if (!$structural.semantic.SourceProofSatisfied) {
    $semanticDebug = $structural.semantic | ConvertTo-Json -Depth 10 -Compress
    throw "Semantic source graph did not prove FixtureStructural: $semanticDebug"
}
if ($structural.semantic.RuleId -ne 'fixture-structural') {
    throw "Wrong semantic rule selected: $($structural.semantic.RuleId)"
}
if ($structural.semantic.GenerationEnabled) {
    throw 'Analysis-only semantic fixture unexpectedly authorized generation.'
}
if ($structural.semantic.PatchStyle -ne 'source-injection' -or $structural.semantic.ShipReferenceOverride) {
    throw 'Semantic fixture violated source-injection/no-override policy.'
}
if ([int]$structural.semantic.Graph.luaFileCount -lt 1) {
    throw 'Semantic mod graph did not enumerate the live owner folder.'
}

if (!$structural.semantic.AlreadySatisfied -or
    !$structural.semantic.SatisfiedBySourcePostcondition -or
    $structural.semantic.AlreadySatisfiedMode -ne 'SOURCE_POSTCONDITION') {
    $semanticDebug = $structural.semantic | ConvertTo-Json -Depth 10 -Compress
    throw "Equivalent manual semantic result was not recognized from source postconditions: $semanticDebug"
}

# A capture row for an owner removed from the live CET tree must NOT
# appear as an admitted generic/semantic candidate. Source proof is not a
# substitute for installed ownership, even when the catalog matches.
$absentSemantic = @($onUpdate.topConsumers | Where-Object { $_.owner -eq 'FixtureAbsentSemantic' })
if ($absentSemantic.Count -ne 0) {
    throw 'Historical absent mod was ranked despite missing live CET entrypoint.'
}

$discoveryAuthor = @($onUpdate.topConsumers | Where-Object { $_.owner -eq 'FixtureDiscoveryAuthorRate' }) | Select-Object -First 1
if ($null -eq $discoveryAuthor) { throw 'FixtureDiscoveryAuthorRate was not ranked inside onUpdate.' }
if ($discoveryAuthor.dormancy.Class -ne 'DISCOVERY_DORMANT') {
    throw "Expected DISCOVERY_DORMANT author-rate classification, got $($discoveryAuthor.dormancy.Class)"
}
if (!$discoveryAuthor.dormancy.AuthorDiscoveryCadenceProven) {
    throw "Author-paced discovery cadence was not proven. Blocker=$($discoveryAuthor.dormancy.AuthorDiscoveryBlocker)"
}
if ([math]::Abs([double]$discoveryAuthor.dormancy.AuthorDiscoveryIntervalSeconds - 1.0) -gt 0.0001) {
    throw "Unexpected discovery interval: $($discoveryAuthor.dormancy.AuthorDiscoveryIntervalSeconds)"
}
if ($discoveryAuthor.dormancy.AuthorDiscoveryAccumulator -ne 'discoveryTimer') {
    throw "Unexpected discovery accumulator: $($discoveryAuthor.dormancy.AuthorDiscoveryAccumulator)"
}
if ($discoveryAuthor.dormancy.AuthorDiscoveryGate -ne 'active') {
    throw "Unexpected discovery active gate: $($discoveryAuthor.dormancy.AuthorDiscoveryGate)"
}
if (!$discoveryAuthor.dormancy.DiscoveryRegionSelfContained) {
    throw 'Self-contained author discovery region was not recognized.'
}
if (!$discoveryAuthor.dormancy.EvidenceOnly) {
    throw 'Dormancy classification evidence should remain visible even when a finite generic recipe is available.'
}
if (!$discoveryAuthor.generic.Automatable -or
    @($discoveryAuthor.generic.RecipeFamilies) -notcontains 'FRAME_DISPATCH_CONSOLIDATION') {
    throw 'Discovery fixture lost the safe frame-dispatch transform.'
}
if (@($discoveryAuthor.generic.RecipeFamilies) -contains 'AUTHOR_DISCOVERY_DORMANT_SCHEDULE') {
    throw 'Discovery dormancy leaked into generic AUTO.'
}
$discoveryBlockers = (@($discoveryAuthor.generic.Blockers) -join ' ')
if ($discoveryBlockers -notmatch 'analysis-only') {
    throw 'Discovery semantic opportunity is missing the analysis-only blocker.'
}

$neverUpdate = @($onUpdate.topConsumers | Where-Object { $_.owner -eq 'FixtureNeverGateUpdate' }) | Select-Object -First 1
if ($null -eq $neverUpdate) { throw 'FixtureNeverGateUpdate was not ranked inside onUpdate.' }
if ($neverUpdate.dormancy.Class -ne 'NEVER_GATE') {
    throw "Sensitive onUpdate was not classified NEVER_GATE: $($neverUpdate.dormancy.Class)"
}
if (@($neverUpdate.generic.RecipeFamilies) -contains 'HARD_DORMANT_GUARD_HOIST') {
    throw 'Sensitive camera onUpdate incorrectly received HARD_DORMANT_GUARD_HOIST.'
}

$hardUpdate = @($onUpdate.topConsumers | Where-Object { $_.owner -eq 'FixtureDormantOnUpdate' }) | Select-Object -First 1
if ($null -eq $hardUpdate) { throw 'FixtureDormantOnUpdate was not ranked inside onUpdate.' }
if (!$hardUpdate.generic.Automatable) { throw 'Dormant onUpdate should still receive safe frame consolidation.' }
if (@($hardUpdate.generic.RecipeFamilies) -notcontains 'FRAME_DISPATCH_CONSOLIDATION') {
    throw 'Dormant fixture lost the safe frame-dispatch transform.'
}
if (@($hardUpdate.generic.RecipeFamilies) -notcontains 'HARD_DORMANT_GUARD_HOIST') {
    throw 'Source-proven hard dormant guard-hoist was not admitted to generic AUTO.'
}
if ($hardUpdate.generic.Facts.hardDormantGateExpression -ne 'active') {
    throw "Unexpected hard dormant gate: $($hardUpdate.generic.Facts.hardDormantGateExpression)"
}
if ([int]$hardUpdate.generic.Facts.hardDormantPreGuardReadCount -lt 1) {
    throw 'Hard dormant proof did not record pre-guard read/setup work.'
}

function Dormancy-For([string]$Owner) {
    foreach ($family in @($result.callbackFamilies)) {
        $row = @($family.topConsumers | Where-Object { $_.owner -eq $Owner }) | Select-Object -First 1
        if ($null -ne $row) { return $row.dormancy }
    }
    throw "Dormancy fixture was not ranked: $Owner"
}

$hardDormancy = Dormancy-For 'FixtureDormantHard'
if ($hardDormancy.Class -ne 'HARD_DORMANT' -or !$hardDormancy.EvidenceOnly) {
    throw "Expected evidence-only HARD_DORMANT, got $($hardDormancy.Class)"
}
if (!$hardDormancy.CompleteWakePathProven -or @($hardDormancy.StateWriterSignals).Count -lt 1) {
    throw 'HARD_DORMANT fixture did not preserve its external gate-writer/wake proof.'
}

$discoveryDormancy = Dormancy-For 'FixtureDormantDiscovery'
if ($discoveryDormancy.Class -ne 'DISCOVERY_DORMANT' -or !$discoveryDormancy.EvidenceOnly) {
    throw "Expected evidence-only DISCOVERY_DORMANT, got $($discoveryDormancy.Class)"
}
if ($discoveryDormancy.CompleteWakePathProven) {
    throw 'DISCOVERY_DORMANT must not be considered a complete hard-dormant wake path.'
}

$neverDormancy = Dormancy-For 'FixtureDormantNever'
if ($neverDormancy.Class -ne 'NEVER_GATE' -or !$neverDormancy.EvidenceOnly) {
    throw "Expected evidence-only NEVER_GATE, got $($neverDormancy.Class)"
}

$backgroundDormancy = Dormancy-For 'FixtureDormantBackground'
if ($backgroundDormancy.Class -ne 'BACKGROUND' -or !$backgroundDormancy.EvidenceOnly) {
    throw "Expected evidence-only BACKGROUND, got $($backgroundDormancy.Class)"
}

$otherStructural = $null
foreach ($family in @($result.callbackFamilies)) {
    $candidateOther = @($family.topConsumers | Where-Object { $_.owner -eq 'FixtureOtherStructural' }) | Select-Object -First 1
    if ($null -ne $candidateOther) { $otherStructural = $candidateOther; break }
}
if ($null -eq $otherStructural) { throw 'FixtureOtherStructural was not ranked.' }
if ($otherStructural.generic.Automatable) {
    throw 'Hot non-onUpdate structural callback must remain analysis-only.'
}
if ($otherStructural.generic.Pattern -ne 'STRUCTURAL_HOTPATH_EVIDENCE') {
    throw "Unexpected structural evidence pattern: $($otherStructural.generic.Pattern)"
}
if (@($otherStructural.generic.RecipeFamilies).Count -ne 0) {
    throw 'Non-onUpdate structural evidence leaked an automatic recipe.'
}
if (@($otherStructural.generic.Facts.identicalExpressions).Count -lt 1 -or
    @($otherStructural.generic.Facts.literalConstructors).Count -lt 1 -or
    @($otherStructural.generic.Facts.staticLiteralTables).Count -lt 1) {
    throw 'Non-onUpdate structural analysis facts were lost.'
}

$unknown = $null
foreach ($otherFamily in @($result.callbackFamilies | Where-Object { $_.resolverFamily -eq 'OTHER' })) {
    $candidateUnknown = @($otherFamily.topConsumers | Where-Object { $_.owner -eq 'FixtureUnknown' }) | Select-Object -First 1
    if ($null -ne $candidateUnknown) {
        $unknown = $candidateUnknown
        break
    }
}
if ($null -eq $unknown) { throw 'FixtureUnknown was not ranked.' }
if ($unknown.generic.Automatable) { throw 'Unsupported callback family was incorrectly marked automatable.' }

$unknownHot = $null
foreach ($otherFamily in @($result.callbackFamilies | Where-Object { $_.resolverFamily -eq 'OTHER' })) {
    $candidateHot = @($otherFamily.topConsumers | Where-Object { $_.owner -eq 'FixtureUnknownHot' }) | Select-Object -First 1
    if ($null -ne $candidateHot) { $unknownHot = $candidateHot; break }
}
if ($null -eq $unknownHot) { throw 'FixtureUnknownHot was not ranked.' }
if ($unknownHot.generic.Automatable) {
    throw 'High-cost unknown callback was incorrectly promoted to generic AUTO.'
}

if ($null -eq $resolved.pass) {
    throw 'CLI --generate-pass did not return a pass result.'
}
$expectedGenericTransforms = 0
foreach ($family in @($result.callbackFamilies)) {
    foreach ($consumer in @($family.topConsumers | Where-Object { $_.generic.Automatable })) {
        $expectedGenericTransforms += @($consumer.generic.RecipeFamilies).Count
    }
}
$expectedSharedTransforms = @(
    $eligibleSharedCandidates |
        ForEach-Object {
            "$($_.provider)|$($_.file)|$($_.lineStart)|$($_.lineEnd)"
        } |
        Sort-Object -Unique
).Count
# Source-first reads are independent of callback CPU thresholds. They add
# narrowly recorded transforms only if the generator revalidated the current
# Lua source shape and the exact authorized Game.Get...() operation.
$generatedManifest = Get-Content -LiteralPath $resolved.pass.ManifestPath -Raw | ConvertFrom-Json
$orphanChanges = @($generatedManifest.transforms | Where-Object {
    $_.owner -eq 'FixtureVortexOrphan' -or
    [string]$_.file -like 'FixtureVortexOrphan/*' -or
    @($_.files | Where-Object { $_ -like 'FixtureVortexOrphan/*' }).Count -gt 0
})
if ($orphanChanges.Count -ne 0) {
    throw 'Removed Vortex mod still generated source changes from old capture.'
}
$zeroFirstPassStage = @($generatedManifest.transforms | Where-Object {
    $_.type -eq 'FRAME_DISPATCH_CONSOLIDATION' -and
    $_.owner -eq 'FixtureZeroMeasuredFrame'
})
if ($zeroFirstPassStage.Count -ne 1) {
    throw 'Zero-cost measured callback was left for an unnecessary later generic pass.'
}
$nativeReadReuseTransforms = @($generatedManifest.transforms | Where-Object {
    $_.type -eq 'NATIVE_READ_REUSE'
})
foreach ($entry in $nativeReadReuseTransforms) {
    if ([string]$entry.contract -ne 'GCET_NATIVE_READ_REUSE_V1' -or
        [int]$entry.replacedOccurrences -le 0 -or
        [string]::IsNullOrWhiteSpace([string]$entry.file)) {
        throw 'Native read reuse manifest entry lacks source-owned operation proof.'
    }
    $matchingFile = @($result.nativeReadReuse.files | Where-Object {
        $_.relativeFile -eq $entry.file
    })
    $matchingOperation = @($matchingFile | ForEach-Object { $_.operations } |
        Where-Object { $_.getter -eq $entry.operation -and $_.provider -eq $entry.provider })
    if ($matchingOperation.Count -ne 1 -or [string]$entry.providerOwner -ne '0-Engine') {
        throw 'Native read reuse generated an operation not backed by the source-first Resolver plan.'
    }
}
# A source-owned read coordinator is an additional valid transform when
# projected native-read provider locals would exceed the 200-local ceiling.
# Count it independently, and require the exact two-file worker contract.
$readCoordinatorTransforms = @($generatedManifest.transforms | Where-Object {
    $_.type -eq 'GENERIC_READ_COORDINATOR'
})
foreach ($entry in $readCoordinatorTransforms) {
    if ([string]$entry.contract -ne 'GCET_GENERIC_READ_COORDINATOR_V1' -or
        [string]::IsNullOrWhiteSpace([string]$entry.file) -or
        [string]::IsNullOrWhiteSpace([string]$entry.worker) -or
        [int]$entry.adoptedOccurrences -le 0 -or
        [string]$entry.providerOwner -ne '0-Engine' -or
        !$entry.originalGameGetterFallbackPreserved) {
        throw 'Generated read coordinator has incomplete ownership/fallback proof.'
    }
}
# All counted source-proven callback, shared-provider and native-read
# transformations are independent here. The old minus-one overlap no longer
# exists and undercounted the verified 25 + 11 + 1 result.
# The fixed host pose reader is a separately admitted infrastructure
# transformation, not a callback recipe or shared-provider candidate.
# Require the concrete generated code and unchanged pose failure barrier.
$poseReaderTransforms = @($generatedManifest.transforms | Where-Object {
    $_.type -eq 'FRAMEWORK_POSE_READER'
})
if ($poseReaderTransforms.Count -ne 1) {
    throw 'Expected exactly one source-proven pose reader on the stock host fixture.'
}
$poseEntry = $poseReaderTransforms[0]
if ([string]$poseEntry.contract -ne 'GCET_FRAMEWORK_POSE_READER_V1' -or
    [string]$poseEntry.file -ne '0-Engine/init.lua' -or
    !$poseEntry.sourceProof -or $poseEntry.nativeReadCountChanged -or
    $poseEntry.callbackOrCadenceChanged) {
    throw 'Pose reader manifest misstates ownership or native behavior.'
}
$poseArchive = [IO.Compression.ZipFile]::OpenRead($resolved.pass.ZipPath)
try {
    $poseHostEntry = $poseArchive.GetEntry('bin/x64/plugins/cyber_engine_tweaks/mods/0-Engine/init.lua')
    if ($null -eq $poseHostEntry) { throw 'Generated pose host missing.' }
    $poseReader = [IO.StreamReader]::new($poseHostEntry.Open())
    try { $poseHost = $poseReader.ReadToEnd() } finally { $poseReader.Dispose() }
    if ([regex]::Matches($poseHost, 'local function __gcetReadPlayerPose\(').Count -ne 1 -or
        [regex]::Matches($poseHost, 'pcall\(__gcetReadPlayerPose,\s*player\)').Count -ne 1 -or
        $poseHost -notmatch 'if not posOriOk then return end') {
        throw 'Packaged pose helper or original failure barrier missing.'
    }
} finally { $poseArchive.Dispose() }
$frameDemandTransforms = @($generatedManifest.transforms | Where-Object {
    $_.type -eq 'FRAMEWORK_FRAME_DEMAND'
})
if ($frameDemandTransforms.Count -ne 1) {
    throw 'Expected exactly one source-proven frame emitter demand transform on the stock host fixture.'
}
$frameDemandEntry = $frameDemandTransforms[0]
if ([string]$frameDemandEntry.contract -ne 'GCET_FRAMEWORK_FRAME_DEMAND_V1' -or
    [string]$frameDemandEntry.file -ne '0-Engine/init.lua' -or
    !$frameDemandEntry.sourceProof -or $frameDemandEntry.callbackOrCadenceChanged -or
    $poseHost -notmatch 'TrackFrame\("FrameEmitters", interval\)' -or
    $poseHost -notmatch 'IsDue\("FrameEmitters", currentFrame\)' -or
    $poseHost -notmatch 'demandHandle.Cancel\(\)') {
    throw 'Packaged frame emitter demand lost registry ownership or original cadence.'
}
$providerLifetimeTransforms = @($generatedManifest.transforms | Where-Object {
    $_.type -eq 'FRAMEWORK_SHARED_PROVIDER_SESSION_LIFETIME'
})
if ($providerLifetimeTransforms.Count -ne 1) {
    throw 'Expected exactly one source-proven shared provider lifetime transform.'
}
$providerLifetimeEntry = $providerLifetimeTransforms[0]
if ([string]$providerLifetimeEntry.contract -ne 'GCET_SHARED_PROVIDER_SESSION_LIFETIME_V1' -or
    [string]$providerLifetimeEntry.file -ne '0-Engine/init.lua' -or
    !$providerLifetimeEntry.sourceProof -or $providerLifetimeEntry.extraNativeReads -or
    $providerLifetimeEntry.extraCallbacks -or $providerLifetimeEntry.callbackOrCadenceChanged -or
    [regex]::Matches($poseHost, '-- G-CET shared provider session lifetime v1').Count -ne 1 -or
    [regex]::Matches($poseHost, 'function Engine\.__gcetResetSharedProviderCaches\(').Count -ne 1 -or
    $poseHost -notmatch 'values == __gcetSharedProviderValues' -or
    $poseHost -notmatch 'Engine\.__gcetObserveProviderSession\(loaded\)' -or
    $poseHost -notmatch 'Engine\.__gcetObserveProviderSession\(sessionState\.isLoaded\)' -or
    $poseHost -notmatch 'DerivedState\.Reset\(\)\s+Engine\.__gcetResetSharedProviderCaches\(\)') {
    throw 'Packaged provider lifetime transform lost session ownership, reentrant fill safety or original callbacks.'
}
# The existing native host's failed-registration cleanup is independently
# generated and must release only an unowned canonical Scheduler job.
$locationDemandTransforms = @($generatedManifest.transforms | Where-Object {
    $_.type -eq 'FRAMEWORK_NATIVE_LOCATION_REGISTRATION_DEMAND'
})
if ($locationDemandTransforms.Count -ne 1) {
    throw 'Expected one native-location registration demand cleanup transform.'
}
$locationDemandEntry = $locationDemandTransforms[0]
if (!$locationDemandEntry.sourceProof -or $locationDemandEntry.addsRecurringProducer -or
    $locationDemandEntry.callbackOrCadenceChanged -or
    [string]$locationDemandEntry.file -ne '0-Engine/modules/GCETNativeLocationHost.lua' -or
    [string]$locationDemandEntry.policy -ne 'RELEASE_UNOWNED_EXISTING_SCHEDULER_JOB') {
    throw 'Native location registration demand manifest misstates ownership or cadence.'
}
$locationArchive = [IO.Compression.ZipFile]::OpenRead($resolved.pass.ZipPath)
try {
    $locationEntry = $locationArchive.GetEntry('bin/x64/plugins/cyber_engine_tweaks/mods/0-Engine/modules/GCETNativeLocationHost.lua')
    if ($null -eq $locationEntry) { throw 'Generated native location host missing.' }
    $locationReader = [IO.StreamReader]::new($locationEntry.Open())
    try { $locationHost = $locationReader.ReadToEnd() } finally { $locationReader.Dispose() }
    if ([regex]::Matches($locationHost,'__gcetCancelEmptyLocationJob\(self\)').Count -ne 3 -or
        [regex]::Matches($locationHost,'__gcetFinishLocationAttach\(self\)').Count -ne 7 -or
        $locationHost -notmatch 'self\.__gcetLocationAttachDepth~=0' -or
        $locationHost -notmatch 'if next\(self\.owners\)~=nil or not self\.job then return end' -or
        $locationHost -notmatch 'pcall\(job\.Cancel\)' -or
        [regex]::Matches($locationHost,'Schedule\.Every\(0\.10,').Count -ne 1) {
        throw 'Generated native host failed-registration cancellation or shared job cadence missing.'
    }
} finally { $locationArchive.Dispose() }
# The After router uses the existing lazy native registration, independent
# of the host's Before transport. Its new framework transform is generic.
$afterDemandTransforms = @($generatedManifest.transforms | Where-Object {
    $_.type -eq 'FRAMEWORK_NATIVE_AFTER_OBSERVER_DEMAND'
})
if ($afterDemandTransforms.Count -ne 1) {
    throw 'Expected one independent canonical After observer demand transform.'
}
$afterDemand = $afterDemandTransforms[0]
if ([string]$afterDemand.contract -ne 'GCET_FRAMEWORK_NATIVE_AFTER_OBSERVER_DEMAND_V1' -or
    [string]$afterDemand.phase -ne 'after' -or !$afterDemand.sourceProof -or
    $afterDemand.extraCallbacks -or $afterDemand.callbackOrCadenceChanged -or
    [string]$afterDemand.file -ne '0-Engine/modules/G-CET/ActionRouter.lua' -or
    [string]$afterDemand.scheduler -ne '0-Engine/modules/G-CET/Scheduler.lua' -or
    [string]$afterDemand.nativeCapability -ne 'OPTIONAL_EXPLICIT_AFTER_TICKET_ABI') {
    throw 'After observer demand manifest misstates source ownership, phase, or fallback.'
}
$afterArchive = [IO.Compression.ZipFile]::OpenRead($resolved.pass.ZipPath)
try {
    $afterRouterEntry = $afterArchive.GetEntry('bin/x64/plugins/cyber_engine_tweaks/mods/0-Engine/modules/G-CET/ActionRouter.lua')
    $afterSchedulerEntry = $afterArchive.GetEntry('bin/x64/plugins/cyber_engine_tweaks/mods/0-Engine/modules/G-CET/Scheduler.lua')
    if ($null -eq $afterRouterEntry -or $null -eq $afterSchedulerEntry) { throw 'After router dependency missing.' }
    $reader = [IO.StreamReader]::new($afterRouterEntry.Open())
    try { $afterRouter = $reader.ReadToEnd() } finally { $reader.Dispose() }
    $reader = [IO.StreamReader]::new($afterSchedulerEntry.Open())
    try { $afterScheduler = $reader.ReadToEnd() } finally { $reader.Dispose() }
    if ([regex]::Matches($afterRouter,'pcall\(ObserveAfter, "PlayerPuppet", "OnAction",').Count -ne 1 -or
        [regex]::Matches($afterRouter,'if phase == "after" then __gcetAfterChanged\(\) end').Count -ne 3 -or
        [regex]::Matches($afterRouter,'if __gcetAfterEntry then __gcetAfterEntry\(\) end').Count -ne 1 -or
        $afterRouter -notmatch 'demand\.ObserverPhaseAware ~= true' -or
        $afterRouter -notmatch '__gcetAfterLane\.SetActive\(afterActive > 0\)' -or
        $afterScheduler -notmatch 'demand\.ObserverPhaseAware = true' -or
        $afterScheduler -notmatch 'Game\.GCETObserverPrepareAfterLane') {
        throw 'Packaged After router lost phase ownership, original registration, demand hooks, or fallback.'
    }
} finally { $afterArchive.Dispose() }
$lazyDemandTransforms = @($generatedManifest.transforms | Where-Object {
    $_.type -eq 'FRAMEWORK_NATIVE_LAZY_BEFORE_OBSERVER_DEMAND'
})
# Only hosts actually owning the canonical lazy compatibility bridge
# receive this transform; the stock direct-router path stays independent.
$hasLazyOwner = $poseHost -match 'local function __gcetEnsureActionRouter\(phase\)'
if ($hasLazyOwner -and $lazyDemandTransforms.Count -ne 1) {
    throw 'Canonical lazy Before router ownership was not integrated.'
}
if (!$hasLazyOwner -and $lazyDemandTransforms.Count -ne 0) {
    throw 'Unexpected lazy Before integration on a different host.'
}
foreach ($lazyDemand in $lazyDemandTransforms) {
    if ([string]$lazyDemand.contract -ne 'GCET_FRAMEWORK_NATIVE_LAZY_BEFORE_OBSERVER_DEMAND_V1' -or
        [string]$lazyDemand.phase -ne 'before' -or !$lazyDemand.sourceProof -or
        $lazyDemand.extraCallbacks -or $lazyDemand.callbackOrCadenceChanged -or
        $lazyDemand.foreignObserverOwnershipChanged -or
        [regex]::Matches($poseHost,'if type\(__gcetActionRouter\.__gcetObserverEnter\) == "function" then __gcetActionRouter\.__gcetObserverEnter\(\) end').Count -ne 1 -or
        [regex]::Matches($poseHost,'if type\(__gcetActionRouter\.__gcetOwnBeforeObserver\) == "function" then __gcetActionRouter\.__gcetOwnBeforeObserver\(\) end').Count -ne 1) {
        throw 'Packaged lazy Before router lost exact entry or registration ownership.'
    }
}
$observerScheduleTransforms = @($generatedManifest.transforms | Where-Object {
    $_.type -eq 'FRAMEWORK_NATIVE_OBSERVER_SCHEDULE_ACTIVATION'
})
$hasCompatibilitySchedule = $poseHost -match 'local function __activate\(\)' -and
    $poseHost -match '__host\.Schedule = __schedule'
if ($hasCompatibilitySchedule -and $observerScheduleTransforms.Count -ne 1) {
    throw 'Existing compatibility Scheduler must activate the observer one-shot.'
}
if (!$hasCompatibilitySchedule -and $observerScheduleTransforms.Count -ne 0) {
    throw 'Unexpected observer activation adapter on a different Scheduler owner.'
}
foreach ($scheduleDemand in $observerScheduleTransforms) {
    if ([string]$scheduleDemand.contract -ne 'GCET_FRAMEWORK_NATIVE_OBSERVER_SCHEDULE_ACTIVATION_V1' -or
        !$scheduleDemand.sourceProof -or !$scheduleDemand.usesExistingActivation -or
        $scheduleDemand.extraCallbacks -or $scheduleDemand.callbackOrCadenceChanged -or
        [regex]::Matches($poseHost,'__scheduler\.Demand\.SetObserverSchedule\(function\(\.\.\.\)').Count -ne 1 -or
        $poseHost -notmatch '__activate\(\)\s+return __scheduler\.NextTick\(\.\.\.\)' -or
        $afterScheduler -notmatch 'schedule = schedule or __gcetObserverSchedule or Scheduler\.NextTick') {
        throw 'Observer preparation lost canonical activation ownership.'
    }
}
$scalarDemandTransforms = @($generatedManifest.transforms | Where-Object {
    $_.type -eq 'NATIVE_SCALAR_OBSERVER_DEMAND'
})
foreach ($scalarDemand in $scalarDemandTransforms) {
    if ([string]$scalarDemand.contract -ne 'GCET_NATIVE_SCALAR_OBSERVER_DEMAND_V1' -or
        !$scalarDemand.sourceProof -or $scalarDemand.extraObserverRegistrations -or
        $scalarDemand.callbackOrCadenceChanged -or [int]$scalarDemand.activationGroups -lt 1 -or
        [int]$scalarDemand.observerLanes -lt 1 -or [int]$scalarDemand.writerEdges -lt 2 -or
        [string]$scalarDemand.nativeCapability -ne 'OPTIONAL_EXACT_TICKET_ABI') {
        throw 'Scalar observer demand manifest lost exact source ownership.'
    }
    $scalarArchive=[IO.Compression.ZipFile]::OpenRead($resolved.pass.ZipPath)
    try {
        $scalarEntry=$scalarArchive.GetEntry('bin/x64/plugins/cyber_engine_tweaks/mods/'+[string]$scalarDemand.file)
        if ($null -eq $scalarEntry) { throw 'Scalar observer source missing from generated pass.' }
        $reader=[IO.StreamReader]::new($scalarEntry.Open())
        try { $scalarText=$reader.ReadToEnd() } finally { $reader.Dispose() }
        if ([regex]::Matches($scalarText,'__gcetScalarGuards\.Register\(\d+,').Count -ne [int]$scalarDemand.observerLanes -or
            [regex]::Matches($scalarText,'__gcetScalarGuards\[\d+\]\.Sleep\(').Count -ne [int]$scalarDemand.observerLanes -or
            [regex]::Matches($scalarText,'__gcetScalarGuards\.Sync\("').Count -ne [int]$scalarDemand.writerEdges) {
            throw 'Scalar observer packaged writer/registration coverage mismatch.'
        }
    } finally { $scalarArchive.Dispose() }
}
$jobDemandTransforms = @($generatedManifest.transforms | Where-Object {
    $_.type -eq 'FRAMEWORK_SCHEDULER_JOB_DEMAND'
})
if ($jobDemandTransforms.Count -ne 1 -or
    $jobDemandTransforms[0].file -ne '0-Engine/modules/G-CET/Scheduler.lua' -or
    !$jobDemandTransforms[0].sourceProof -or
    $jobDemandTransforms[0].policy -ne 'EXISTING_JOB_OWNERSHIP' -or
    $jobDemandTransforms[0].callbackOrCadenceChanged -or
    $jobDemandTransforms[0].addsRecurringProducer) {
    throw 'Host-independent scheduler ownership missing or duplicated.'
}
$jobArchive=[IO.Compression.ZipFile]::OpenRead($resolved.pass.ZipPath)
try {
    $jobEntry=$jobArchive.GetEntry('bin/x64/plugins/cyber_engine_tweaks/mods/0-Engine/modules/G-CET/Scheduler.lua')
    if ($null -eq $jobEntry) { throw 'Scheduler ownership output missing.' }
    $reader=[IO.StreamReader]::new($jobEntry.Open())
    try { $jobText=$reader.ReadToEnd() } finally { $reader.Dispose() }
    if ([regex]::Matches($jobText,'function handle\.OwnDemand\(lane\)').Count -ne 1 -or
        [regex]::Matches($jobText,'local function publishJobDemand\(job\)').Count -ne 1) {
        throw 'Scheduler ownership output missing or duplicated helper.'
    }
} finally { $jobArchive.Dispose() }
$expectedPassTransforms = $expectedGenericTransforms + $expectedSharedTransforms +
    $nativeReadReuseTransforms.Count + $readCoordinatorTransforms.Count + $poseReaderTransforms.Count +
    $frameDemandTransforms.Count + $providerLifetimeTransforms.Count + $locationDemandTransforms.Count + $afterDemandTransforms.Count + $lazyDemandTransforms.Count + $observerScheduleTransforms.Count + $scalarDemandTransforms.Count + $jobDemandTransforms.Count
if ([int]$resolved.pass.TransformCount -ne $expectedPassTransforms) {
    if (Test-Path -LiteralPath $resolved.pass.ManifestPath -PathType Leaf) {
        $failedManifest = Get-Content -LiteralPath $resolved.pass.ManifestPath -Raw | ConvertFrom-Json
        Write-Host "PASS DEBUG transforms=$($failedManifest.summary.transforms) skipped=$($failedManifest.summary.skipped)"
        $failedManifest.transforms | Group-Object type | Sort-Object Name | ForEach-Object {
            Write-Host "PASS DEBUG TRANSFORM_TYPE $($_.Name) count=$($_.Count)"
        }
        foreach ($skip in @($failedManifest.skipped)) {
            Write-Host ("PASS DEBUG SKIP owner={0} type={1} file={2} reason={3}" -f $skip.owner,$skip.type,$skip.file,$skip.reason)
        }
    }
    throw "Expected $expectedPassTransforms generated transforms ($expectedGenericTransforms generic callbacks + $expectedSharedTransforms shared-provider candidates), got $($resolved.pass.TransformCount)."
}
if ([int]$resolved.pass.FileCount -lt 5) {
    throw "Generated replacement file count is implausibly small: $($resolved.pass.FileCount)."
}
if (!(Test-Path -LiteralPath $resolved.pass.ZipPath -PathType Leaf)) {
    throw "Generated pass ZIP is missing: $($resolved.pass.ZipPath)"
}
if (!(Test-Path -LiteralPath $resolved.pass.ManifestPath -PathType Leaf)) {
    throw "Generated pass manifest is missing beside ZIP: $($resolved.pass.ManifestPath)"
}
if ([System.IO.Path]::GetDirectoryName([string]$resolved.pass.ManifestPath) -ne
    [System.IO.Path]::GetDirectoryName([string]$resolved.pass.ZipPath)) {
    throw 'Generated pass manifest is not beside the ZIP.'
}
if ([System.IO.Path]::GetFileNameWithoutExtension([string]$resolved.pass.ManifestPath) -ne
    [System.IO.Path]::GetFileNameWithoutExtension([string]$resolved.pass.ZipPath)) {
    throw 'Generated pass manifest does not share the ZIP basename.'
}

Add-Type -AssemblyName System.IO.Compression.FileSystem
$zip = [System.IO.Compression.ZipFile]::OpenRead([string]$resolved.pass.ZipPath)
try {
    $names = @($zip.Entries | ForEach-Object FullName)

    foreach ($requiredEntry in @(
        'bin/x64/plugins/cyber_engine_tweaks/mods/FixtureAction/init.lua',
        'bin/x64/plugins/cyber_engine_tweaks/mods/FixtureFrame/init.lua',
        'bin/x64/plugins/cyber_engine_tweaks/mods/FixtureLocalLimitExact/init.lua',
        'bin/x64/plugins/cyber_engine_tweaks/mods/FixtureLocalLimitOverflow/init.lua',
        'bin/x64/plugins/cyber_engine_tweaks/mods/FixtureStructural/init.lua',
        'bin/x64/plugins/cyber_engine_tweaks/mods/FixtureDiscoveryAuthorRate/init.lua',
        'bin/x64/plugins/cyber_engine_tweaks/mods/FixtureDormantOnUpdate/init.lua',
        'bin/x64/plugins/cyber_engine_tweaks/mods/FixtureDormantDiscovery/init.lua',
        'bin/x64/plugins/cyber_engine_tweaks/mods/FixtureOtherStructural/init.lua',
        'bin/x64/plugins/cyber_engine_tweaks/mods/FixtureOverrideStructural/init.lua',
        'bin/x64/plugins/cyber_engine_tweaks/mods/FixtureOverridePrefilter/init.lua',
        'bin/x64/plugins/cyber_engine_tweaks/mods/FixturePattern/init.lua',
        'bin/x64/plugins/cyber_engine_tweaks/mods/FixtureDownstream/init.lua',
        'bin/x64/plugins/cyber_engine_tweaks/mods/FixtureGatedDynamic/init.lua',
        'bin/x64/plugins/cyber_engine_tweaks/mods/0-Engine/init.lua',
        'bin/x64/plugins/cyber_engine_tweaks/mods/0-Engine/modules/G-CET/ActionRouter.lua',
        'bin/x64/plugins/cyber_engine_tweaks/mods/0-Engine/modules/Health.lua',
        'bin/x64/plugins/cyber_engine_tweaks/mods/0-Engine/modules/G-CET/Scheduler.lua'
    )) {
        if ($requiredEntry -notin $names) {
            throw "Generated pass ZIP is missing expected entry: $requiredEntry"
        }
    }

    $rootAction = 'bin/x64/plugins/cyber_engine_tweaks/mods/0-Engine/modules/ActionRouter.lua'
    if ($rootAction -in $names) {
        throw "Resolver generated an unwanted upstream-named ActionRouter: $rootAction"
    }
    # The requested root Scheduler is a permanent single-module compatibility
    # alias; it must never contain another dispatcher or duplicate implementation.
    $rootSchedulerEntry = $zip.GetEntry(
        'bin/x64/plugins/cyber_engine_tweaks/mods/0-Engine/modules/Scheduler.lua')
    if (!$rootSchedulerEntry) {
        throw 'Generated pass is missing persistent root Scheduler alias'
    }
    $rootReader = [IO.StreamReader]::new($rootSchedulerEntry.Open())
    try { $rootSource = $rootReader.ReadToEnd().Trim() }
    finally { $rootReader.Dispose() }
    if (!$rootSource.EndsWith("return require('modules/G-CET/Scheduler')") -or
        $rootSource.Contains('function Scheduler.Update') -or
        $rootSource.Contains('registerForEvent')) {
        throw 'Root Scheduler is not an exact single-instance namespaced alias'
    }
    if ('G-CET_Pass_Manifest.json' -in $names) {
        throw 'Documentation manifest leaked into the deployable ZIP.'
    }
    # The former 201-local overflow is now solved by an inline, one-time
    # frame registrar. It must not add a permanent main-chunk local.
    $limitEntry=$zip.GetEntry('bin/x64/plugins/cyber_engine_tweaks/mods/FixtureLocalLimitOverflow/init.lua')
    if(!$limitEntry){throw 'Source-proven 200-local fixture was not recovered'}
    $limitReader=[IO.StreamReader]::new($limitEntry.Open())
    try { $limitText=$limitReader.ReadToEnd() }
    finally { $limitReader.Dispose() }
    if(!$limitText.Contains('local gcet_limit_over_1 = 1') -or
       !$limitText.Contains('local gcet_limit_over_200 = 200') -or
       !$limitText.Contains('MakeEventRegistrar("FixtureLocalLimitOverflow"') -or
       !$limitText.Contains('return __gcetRegister end)())') -or
       !$limitText.Contains('DrawLocalLimitOverflow()') -or
       $limitText.Contains('local __gcetRegisterEvent_146 = registerForEvent')) {
       throw 'Saturated main chunk did not retain all author locals and original onDraw through a scoped one-time registrar'
    }
    if ('bin/x64/plugins/cyber_engine_tweaks/mods/FixtureDynamic/init.lua' -in $names) {
        throw 'Blocked dynamic OnAction callback leaked into the generated pass.'
    }
    if ('bin/x64/plugins/cyber_engine_tweaks/mods/FixtureAbsentSemantic/init.lua' -in $names) {
        throw 'Semantic catalog created a file for a mod that is not installed.'
    }
    # The measured callback-only SHARED_PROVIDER_READ family must remain
    # confined to measured callbacks. The NEW source-first native read lane
    # intentionally adopts the unmeasured cold getter independently.
    $coldEntry = 'bin/x64/plugins/cyber_engine_tweaks/mods/FixtureColdProvider/init.lua'
    $coldPlans = @($result.nativeReadReuse.files | Where-Object {
        $_.relativeFile -eq 'FixtureColdProvider/init.lua'
    })
    $coldGenerated = @($generatedManifest.transforms | Where-Object {
        $_.type -eq 'NATIVE_READ_REUSE' -and
        $_.file -eq 'FixtureColdProvider/init.lua' -and
        $_.operation -eq 'GetPlayer'
    })
    if ($coldEntry -notin $names -or $coldPlans.Count -ne 1 -or
        $coldGenerated.Count -ne 1) {
        throw 'Unmeasured cold source read was not adopted by the separate source-first lane.'
    }
    foreach ($parkedEntry in @(
        'bin/x64/plugins/cyber_engine_tweaks/mods/FixtureAlreadyFrame/init.lua',
        'bin/x64/plugins/cyber_engine_tweaks/mods/FixtureWrappedAction/init.lua',
        'bin/x64/plugins/cyber_engine_tweaks/mods/FixtureWrappedOverride/init.lua',
        'bin/x64/plugins/cyber_engine_tweaks/mods/FixtureWrappedFrame/init.lua'
    )) {
        if ($parkedEntry -in $names) {
            throw "Analysis-only/already-satisfied callback leaked into generated pass: $parkedEntry"
        }
    }

    function Read-ZipText([string]$EntryName) {
        $entry = $zip.GetEntry($EntryName)
        if ($null -eq $entry) { throw "ZIP entry not found: $EntryName" }
        $reader = [System.IO.StreamReader]::new($entry.Open())
        try { return $reader.ReadToEnd() } finally { $reader.Dispose() }
    }

    function Count-SharedPlayerReads([string]$Text) {
        $allCalls = [regex]::Matches($Text, [regex]::Escape('__gcetGetPlayer()')).Count
        $helperDeclarations = [regex]::Matches(
            $Text,
            [regex]::Escape('local function __gcetGetPlayer()')).Count
        return $allCalls - $helperDeclarations
    }

    $actionText = Read-ZipText 'bin/x64/plugins/cyber_engine_tweaks/mods/FixtureAction/init.lua'
    if ($actionText -notmatch 'SubscribeAction') {
        throw 'Generated OnAction replacement does not use the action router.'
    }
    if ($actionText -notmatch 'Jump' -or $actionText -notmatch 'Dodge') {
        throw 'Generated OnAction replacement lost resolver-emitted action facts.'
    }
    if ($actionText -notmatch 'decodeType\s*=\s*false') {
        throw 'Generated exact action route is missing decodeType=false.'
    }
    if ($actionText -notmatch '__gcetRoutedName' -or
        $actionText -notmatch '__gcetRoutedName\s+or') {
        throw 'Generated exact action route did not reuse the router-decoded action name.'
    }
    # 0-Engine invokes subscribers as (this, action, consumer, name, kind).
    # The third argument of an author's two-argument callback MUST be reserved
    # for consumer, or movement handlers see consumer instead of action name.
    if ($actionText -notmatch 'local function __gcetOnAction_101\(self,\s*action,\s*consumer,\s*__gcetRoutedName\)') {
        throw 'Three-argument OnAction handler lost the original consumer position.'
    }
    $functionMapText = Read-ZipText 'bin/x64/plugins/cyber_engine_tweaks/mods/FixtureFunctionActionMap/init.lua'
    foreach ($expectedFunctionMapAction in @('MoveY','AirBackflip_Backflip','AirBackflip_SwingOver')) {
        if ($functionMapText -notmatch [regex]::Escape($expectedFunctionMapAction)) {
            throw "Generated function-map routing lost action: $expectedFunctionMapAction"
        }
    }
    if ($functionMapText -notmatch 'SubscribeAction') {
        throw 'Function-valued action-map fixture was not emitted through generic action routing.'
    }
    if ($functionMapText -notmatch 'local function __gcetOnAction_144\(_,\s*action,\s*__gcetRoutedConsumer,\s*__gcetRoutedName\)') {
        throw 'Two-argument OnAction handler misbound consumer to the routed action name.'
    }

    $frameText = Read-ZipText 'bin/x64/plugins/cyber_engine_tweaks/mods/FixtureFrame/init.lua'
    if ($frameText -notmatch 'MakeEventRegistrar' -or
        $frameText -notmatch '__gcetRegisterEvent_102\s*\(\s*"onUpdate"') {
        throw 'Generated frame-dispatch replacement is incomplete.'
    }
    if ($frameText -match '(?m)^\s*registerRuntimeEvent\s*\(\s*"onUpdate"') {
        throw 'Generated frame-dispatch replacement left the original runtime registrar call active.'
    }

    $interactionText = Read-ZipText 'bin/x64/plugins/cyber_engine_tweaks/mods/FixtureInteractionUi/init.lua'
    foreach ($requiredInteractionText in @(
        'G-CET interaction UI idle guard',
        'if not ui.hubShown then',
        'ui.input = false',
        'return',
        'local hubs = getDialogChoiceHubs()',
        '__gcetRegisterEvent_142("onDraw"'
    )) {
        if ($interactionText -notmatch [regex]::Escape($requiredInteractionText)) {
            throw "Generated interaction UI generic guard is missing: $requiredInteractionText"
        }
    }
    if ($interactionText.IndexOf('if not ui.hubShown then') -gt $interactionText.IndexOf('local hubs = getDialogChoiceHubs()')) {
        throw 'Interaction UI idle guard was inserted after the expensive hub read.'
    }
    if ([regex]::Matches($interactionText, [regex]::Escape('getDialogChoiceHubs()')).Count -ne 1) {
        throw 'Interaction UI idle guard duplicated or removed the original hub read.'
    }

    $interactionUnsafeText = Read-ZipText 'bin/x64/plugins/cyber_engine_tweaks/mods/FixtureInteractionUiUnsafe/init.lua'
    if ($interactionUnsafeText -match 'G-CET interaction UI idle guard') {
        throw 'Unsafe interaction UI shape received the generic hidden-state rewrite.'
    }

    $structuralText = Read-ZipText 'bin/x64/plugins/cyber_engine_tweaks/mods/FixtureStructural/init.lua'
    if ($structuralText -notmatch '__gcetRegisterEvent_120\s*\(\s*"onUpdate"') {
        throw 'Structural fixture lost safe frame-dispatch consolidation.'
    }
    if ($structuralText -match '__gcetReuse_120_' -or $structuralText -match '__gcetStatic_120_') {
        throw 'Structural hotpath rewrite leaked into the safe generic pass.'
    }
    $playerMarkerOk = $structuralText -match [regex]::Escape('-- G-CET shared provider: PLAYER')
    $playerApiOk = $structuralText -match [regex]::Escape('__gcetApi.GetPlayer')
    $playerFallbackOk = $structuralText -match [regex]::Escape('return Game.GetPlayer()')
    $playerReadCount = Count-SharedPlayerReads $structuralText
    $structuralCNameCount = [regex]::Matches($structuralText, [regex]::Escape('CName.new("StructuralFixture")')).Count
    if (!$playerMarkerOk -or !$playerApiOk -or !$playerFallbackOk -or
        $playerReadCount -ne 2 -or $structuralCNameCount -ne 2) {
        throw "PLAYER shared-provider substitution/fallback/isolation incomplete: marker=$playerMarkerOk api=$playerApiOk fallback=$playerFallbackOk reads=$playerReadCount cnames=$structuralCNameCount"
    }

    foreach ($sharedProviderCheck in @(
        @{ marker = '-- G-CET shared provider: NAVIGATION_SYSTEM'; helper = '__gcetGetNavigationSystem()'; fallback = 'return Game.GetNavigationSystem()' },
        @{ marker = '-- G-CET shared provider: ALL_BLACKBOARD_DEFS'; helper = '__gcetGetAllBlackboardDefs()'; fallback = 'return Game.GetAllBlackboardDefs()' }
    )) {
        if ($structuralText -notmatch [regex]::Escape($sharedProviderCheck.marker) -or
            $structuralText -notmatch [regex]::Escape($sharedProviderCheck.helper) -or
            $structuralText -notmatch [regex]::Escape($sharedProviderCheck.fallback)) {
            throw "Expanded shared-provider substitution is incomplete: $($sharedProviderCheck.marker)"
        }
    }
    if ($structuralText -notmatch [regex]::Escape('Game.GetTotallyNewSharedThing()')) {
        throw 'Unknown arbitrary getter was incorrectly rewritten.'
    }

    $discoveryText = Read-ZipText 'bin/x64/plugins/cyber_engine_tweaks/mods/FixtureDiscoveryAuthorRate/init.lua'
    if ($discoveryText -notmatch '__gcetRegisterEvent_126\s*\(\s*"onUpdate"') {
        throw 'Discovery fixture lost safe frame-dispatch consolidation.'
    }
    if ($discoveryText -match 'Schedule\.Every' -or $discoveryText -match '__gcetDiscovery_126') {
        throw 'Discovery dormancy rewrite leaked into generic AUTO.'
    }
    if ([regex]::Matches($discoveryText, [regex]::Escape('CheckNearbyActivity(distance)')).Count -ne 1) {
        throw 'Generic AUTO changed the author discovery body.'
    }

    $hardUpdateText = Read-ZipText 'bin/x64/plugins/cyber_engine_tweaks/mods/FixtureDormantOnUpdate/init.lua'
    if ($hardUpdateText -notmatch '__gcetRegisterEvent_125\s*\(\s*"onUpdate"') {
        throw 'Dormant fixture lost safe frame-dispatch consolidation.'
    }
    $originalGetterIndex = $hardUpdateText.IndexOf('local player = __gcetGetPlayer()')
    $originalGuardIndex = $hardUpdateText.IndexOf('if not active then return end')
    if ($originalGetterIndex -lt 0 -or $originalGuardIndex -lt 0 -or $originalGuardIndex -gt $originalGetterIndex) {
        throw 'Hard dormant guard was not hoisted ahead of the read-only provider setup.'
    }

    $dormantDiscoveryText = Read-ZipText 'bin/x64/plugins/cyber_engine_tweaks/mods/FixtureDormantDiscovery/init.lua'
    if ((Count-SharedPlayerReads $dormantDiscoveryText) -ne 1 -or
        $dormantDiscoveryText -match 'G-CET dormant guard hoist' -or
        $dormantDiscoveryText -match 'Schedule\.Every') {
        throw 'PLAYER provider-only pass changed discovery/dormancy semantics.'
    }

    $otherStructuralText = Read-ZipText 'bin/x64/plugins/cyber_engine_tweaks/mods/FixtureOtherStructural/init.lua'
    if ((Count-SharedPlayerReads $otherStructuralText) -ne 2 -or
        $otherStructuralText -match '__gcetReuse_129_' -or
        $otherStructuralText -match '__gcetStatic_129_') {
        throw 'PLAYER provider-only pass leaked structural rewrites into FixtureOtherStructural.'
    }

    $overrideStructuralText = Read-ZipText 'bin/x64/plugins/cyber_engine_tweaks/mods/FixtureOverrideStructural/init.lua'
    if ((Count-SharedPlayerReads $overrideStructuralText) -ne 2 -or
        $overrideStructuralText -match 'SubscribeAction' -or
        $overrideStructuralText -match '__gcetOverrideActions_130') {
        throw 'PLAYER provider-only pass changed Override semantics.'
    }

    $overridePrefilterText = Read-ZipText 'bin/x64/plugins/cyber_engine_tweaks/mods/FixtureOverridePrefilter/init.lua'
    foreach ($requiredOverrideText in @(
        'Override("PlayerPuppet", "OnAction"',
        '__gcetOverrideActions_131',
        'ChoiceScrollUp',
        'ChoiceScrollDown',
        'ChoiceApply',
        'pcall(function() return Game.NameToString(action:GetName()) end)',
        'not current.traceActions',
        'wrappedMethod(action, consumer)',
        'G-CET finite Override prefilter'
    )) {
        if ($overridePrefilterText -notmatch [regex]::Escape($requiredOverrideText)) {
            throw "Generated Override prefilter is missing: $requiredOverrideText"
        }
    }
    if ($overridePrefilterText -match 'SubscribeAction') {
        throw 'Override prefilter incorrectly converted the Override to ActionRouter routing.'
    }

    $patternText = Read-ZipText 'bin/x64/plugins/cyber_engine_tweaks/mods/FixturePattern/init.lua'
    if ($patternText -notmatch 'actions = "\*"' -or
        $patternText -notmatch 'string\.find\(routedName, "Turn", 1, true\)') {
        throw 'Generated mixed exact+pattern router did not preserve the resolver pattern.'
    }
    if ($patternText -notmatch '__gcetOnAction_110\(this, action, consumer, routedName\)') {
        throw 'Pattern router did not pass its already-decoded action name into the original callback.'
    }

    $downstreamText = Read-ZipText 'bin/x64/plugins/cyber_engine_tweaks/mods/FixtureDownstream/init.lua'
    foreach ($expectedAction in @('Jump','MoveX','MoveY','PhotoMode_CameraMovementX','UI_MoveUp','UI_MoveDown')) {
        if ($downstreamText -notmatch [regex]::Escape($expectedAction)) {
            throw "Generated downstream router lost expected action: $expectedAction"
        }
    }

    $gatedText = Read-ZipText 'bin/x64/plugins/cyber_engine_tweaks/mods/FixtureGatedDynamic/init.lua'
    foreach ($requiredGatedText in @('actions = "*"','UI_Apply','state.session and state.session.active','GatedWildcard','__gcetOnAction_112(this, action, consumer, routedName)')) {
        if ($gatedText -notmatch [regex]::Escape($requiredGatedText)) {
            throw "Generated gated wildcard router is missing: $requiredGatedText"
        }
    }

    $manifest = (Get-Content -LiteralPath $resolved.pass.ManifestPath -Raw) | ConvertFrom-Json
    if ($manifest.policy.selection -ne 'MEASURED_GENERIC_PLUS_SOURCE_PROVEN_SEMANTIC_CANDIDATES_FROM_G-CET_Resolver.json') {
        throw 'Generated pass manifest is not using the combined generic + semantic resolver selection model.'
    }
    if ($manifest.policy.nativeReadReuseContract -ne 'GCET_NATIVE_READ_REUSE_V1' -or
        !$manifest.policy.nativeReadReuseBypassesCallbackCpuGate -or
        $manifest.policy.nativePlayerVectorRewrite) {
        throw 'Native source-first read reuse lost its additive manifest policy contract.'
    }
    if ($manifest.policy.modNameRules) {
        throw 'Generated pass manifest unexpectedly allows mod-name rules.'
    }
    if (!$manifest.policy.cadenceTransforms) {
        throw 'Generated pass manifest did not advertise semantic cadence/source-injection support.'
    }
    foreach ($family in $expectedSharedProviderFamilies) {
        if (@($manifest.policy.sharedProviderFamilies) -notcontains $family) {
            throw "Generated pass manifest does not advertise stable shared-provider generation: $family"
        }
    }
    if (@($manifest.policy.supportedPasses) -notcontains 'SHARED_PROVIDER_READ') {
        throw 'Generated pass manifest does not advertise SHARED_PROVIDER_READ generation.'
    }
    if (@($manifest.policy.supportedPasses) -notcontains 'INTERACTION_UI_IDLE_GUARD') {
        throw 'Generated pass manifest does not advertise INTERACTION_UI_IDLE_GUARD generation.'
    }
    if (@($manifest.policy.supportedPasses) -notcontains 'HARD_DORMANT_GUARD_HOIST') {
        throw 'Generated pass manifest does not advertise source-proven HARD_DORMANT_GUARD_HOIST generation.'
    }
    if ([double]$manifest.policy.semanticDefaultRuntimeThresholdMsPerSecond -ne 3.0) {
        throw 'Default semantic runtime admission threshold changed unexpectedly.'
    }
    if (!$manifest.policy.semanticRuleLocalRuntimeThresholds) {
        throw 'Manifest does not advertise explicit rule-local semantic thresholds.'
    }
    if (!$manifest.policy.semanticCurrentSourceProofRequired) {
        throw 'Semantic generation no longer requires current-source proof.'
    }
    if (!$manifest.policy.semanticExistingLiveFilesOnly -or $manifest.policy.semanticCreatesNewModFiles) {
        throw 'Semantic pass policy no longer guarantees existing-live-file-only output.'
    }
    if ($manifest.policy.semanticReferenceOverridesShipped) {
        throw 'Semantic development reference overrides leaked into the deployable pass policy.'
    }
    if ([int]$manifest.policy.luaLocalVariableLimit -ne 200) {
        throw "Generated pass no longer advertises Lua's exact 200-local compiler ceiling."
    }
    if ([string]$manifest.policy.luaLocalBudgetPolicy -notmatch 'ALLOW_UP_TO_200_ACTIVE_LOCALS_PER_FUNCTION') {
        throw 'Generated pass no longer advertises exact-boundary Lua local-budget refusal.'
    }

    # The 200-local main chunk remains valid by placing all new G-CET
    # registrar locals inside their own registration-time function scope.
    if(@($manifest.skipped | Where-Object {
        $_.type -eq 'LUA_LOCAL_LIMIT' -and
        $_.file -eq 'FixtureLocalLimitOverflow/init.lua'
    }).Count -ne 0) {
        throw 'Recovered 200-local frame registration was still reported as skipped.'
    }
    if(@($manifest.transforms | Where-Object {
        $_.type -eq 'FRAME_DISPATCH_CONSOLIDATION' -and
        $_.file -eq 'FixtureLocalLimitOverflow/init.lua'
    }).Count -ne 1) {
        throw 'Recovered 200-local frame callback is missing a source-owned transform.'
    }
    foreach ($forbiddenType in @(
        'STRUCTURAL_HOTPATH_REWRITE',
        'AUTHOR_DISCOVERY_DORMANT_SCHEDULE',
        'AUTHOR_CADENCE_WHOLE_CALLBACK'
    )) {
        if (@($manifest.transforms | Where-Object { $_.type -eq $forbiddenType }).Count -ne 0) {
            throw "Parked semantic transform leaked into the manifest: $forbiddenType"
        }
    }
    if ([int]$manifest.summary.transforms -ne $expectedPassTransforms) {
        throw 'Generated pass manifest transform count is wrong.'
    }
    if ([int]$manifest.summary.genericTransforms -ne $expectedPassTransforms -or [int]$manifest.summary.semanticTransforms -ne 0) {
        throw 'Shared-provider transforms were not composed into generic transform accounting.'
    }
    if ([int]$manifest.summary.callbackFiles -ne (
        [int]$resolved.pass.FileCount -
        [int]$manifest.summary.fixedRuntimeFiles -
        [int]$manifest.summary.nativeRuntimeFiles)) {
        throw 'Generated pass callback-file accounting is inconsistent.'
    }
    if ([int]$manifest.summary.nativeRuntimeFiles -ne 2 -or
        !$manifest.nativeRuntime.included -or
        !$manifest.policy.compiledSourceOwnedNativeLocations) {
        throw 'Bundled RED4ext native DLL plus compiled GCAS manifest are missing.'
    }
    if ($null -eq $zip.GetEntry('red4ext/plugins/G-CET-StaticLocations/GCETStaticLocations.dll')) {
        throw 'Generated pass ZIP lacks the required game-root RED4ext native service.'
    }
    $locationsEntry=$zip.GetEntry('red4ext/plugins/G-CET-StaticLocations/G-CET.locations')
    if ($null -eq $locationsEntry) {
        throw 'Generated pass ZIP lacks the compiled native G-CET.locations file.'
    }
    $manifestStream=$locationsEntry.Open()
    $manifestHeader=New-Object byte[] 16
    try {
        if($manifestStream.Read($manifestHeader,0,16) -ne 16) {
            throw 'Compiled native GCAS header truncated.'
        }
        if([Text.Encoding]::ASCII.GetString($manifestHeader,0,4) -ne 'GCAS' -or
            [BitConverter]::ToUInt32($manifestHeader,4) -ne 1) {
            throw 'Compiled native GCAS v1 header invalid.'
        }
    } finally {$manifestStream.Dispose()}
    if ([int]$manifest.summary.fixedRuntimeFiles -ne 11) {
        throw "Expected 11 fixed 0-Engine runtime files including persistent root scheduler alias, got $($manifest.summary.fixedRuntimeFiles)."
    }
    if (!$manifest.fixedRuntime.included -or !$manifest.fixedRuntime.exception) {
        throw 'Generated pass did not mark 0-Engine as the fixed runtime exception.'
    }
    if ($manifest.fixedRuntime.FixedVersion -ne '0.18.14-ADDITIVE-WORKLOAD-SERVICES') {
        throw "Unexpected fixed 0-Engine version: $($manifest.fixedRuntime.FixedVersion)"
    }

    foreach ($service in @('GCETWorkQueue','GCETPhasePlanner','GCETFrameListeners','GCETStateSignals','GCETWorkloadProbe','GCETNativeLocationHost')) {
        if ($null -eq $zip.GetEntry('bin/x64/plugins/cyber_engine_tweaks/mods/0-Engine/modules/' + $service + '.lua')) {
            throw "Fixed runtime pass missing service: $service"
        }
    }
    $zeroText = Read-ZipText 'bin/x64/plugins/cyber_engine_tweaks/mods/0-Engine/init.lua'
    foreach ($requiredRuntimeSymbol in @(
        'function Engine.MakeEventRegistrar',
        'function Engine.SubscribeAction',
        'function Engine.GetPlayer',
        'function Engine.GetBlackboardSystem',
        'function Engine.GetTimeSystem',
        'function Engine.GetStatsSystem',
        'function Engine.GetQuestsSystem',
        'function Engine.GetTargetingSystem',
        'function Engine.GetTransactionSystem',
        'function Engine.GetScriptableSystemsContainer',
        'function Engine.GetAllBlackboardDefs',
        'function Engine.GetWorkspotSystem',
        'function Engine.GetNavigationSystem',
        'function Engine.GetTeleportationFacility',
        'function Engine.GetSystemRequestsHandler',
        'function Engine.GetVehicleSystem',
        'function Engine.GetAudioSystem',
        'function Engine.GetUISystem',
        'function Engine.GetStatPoolsSystem',
        'function Engine.GetJournalManager',
        '-- G-CET shared providers v2',
        '-- G-CET additive 0-Engine workload services v1',
        "installIfAvailable('WorkQueue', 'modules/GCETWorkQueue')",
        "installIfAvailable('PhasePlanner', 'modules/GCETPhasePlanner')",
        "installIfAvailable('FrameListeners', 'modules/GCETFrameListeners')",
        "installIfAvailable('StateSignals', 'modules/GCETStateSignals')",
        'ActionRouter.Dispatch'
    )) {
        if ($zeroText -notmatch [regex]::Escape($requiredRuntimeSymbol)) {
            throw "Generated fixed 0-Engine init is missing runtime symbol: $requiredRuntimeSymbol"
        }
    }
}
finally {
    $zip.Dispose()
}


# Verify an earlier G-CET-owned WorkQueue module can be upgraded by a
# NORMAL optimization pass. This does not create a framework-only path.
$legacyWorkQueueFixture = Join-Path $PSScriptRoot 'fixtures\0Engine-legacy-GCETWorkQueue.lua'
$legacyWorkQueuePath = Join-Path $mods '0-Engine\modules\GCETWorkQueue.lua'
New-Item -ItemType Directory -Force (Split-Path $legacyWorkQueuePath) | Out-Null
# The older module is intentionally customized: admission is based on API
# structure, not a released-file SHA. Preserve modifications during the
# source-proven instrumentation upgrade.
$legacySource = [IO.File]::ReadAllText($legacyWorkQueueFixture).Replace("`r`n", "`n")
$legacySource += "`n-- user-defined WorkQueue extension (preserve verbatim)`n"
$legacyBytes = [Text.UTF8Encoding]::new($false).GetBytes($legacySource)
[IO.File]::WriteAllBytes($legacyWorkQueuePath, $legacyBytes)

$upgradeZip = Join-Path $root 'legacy-workqueue-normal-pass.zip'
$legacyUpgrade = (& $resolverExe --capture $capture --mods $mods --semantic-library $semanticLibrary --generate-pass --pass-output $upgradeZip --json | ConvertFrom-Json)
if (!$legacyUpgrade.ok -or $null -eq $legacyUpgrade.pass -or !(Test-Path $upgradeZip)) {
    throw 'Ordinary resolver pass rejected exact known old G-CET WorkQueue module.'
}
$upgrade = [System.IO.Compression.ZipFile]::OpenRead($upgradeZip)
try {
    $entry = $upgrade.GetEntry('bin/x64/plugins/cyber_engine_tweaks/mods/0-Engine/modules/GCETWorkQueue.lua')
    if ($null -eq $entry) { throw 'Normal optimization pass omitted compatible 0-Engine WorkQueue.' }
    $reader=[IO.StreamReader]::new($entry.Open())
    try {$workText=$reader.ReadToEnd()} finally {$reader.Dispose()}
    foreach ($fragment in @('user-defined WorkQueue extension (preserve verbatim)',
        'local Probe = require("modules/GCETWorkloadProbe")',
        'Probe.Begin(', 'Probe.End(')) {
        if (!$workText.Contains($fragment)) {
            throw "Version-fluid WorkQueue rewrite lost source or probe: $fragment"
        }
    }
} finally { $upgrade.Dispose() }

# A version-fluid custom WorkQueue that does not expose the known API is
# never overwritten, does not block other safe pass rules, and must not
# receive a blind instrumentation rewrite.
$foreignQueueText = '-- author-owned alternative WorkQueue without New API'
[IO.File]::WriteAllText($legacyWorkQueuePath, $foreignQueueText, [Text.UTF8Encoding]::new($false))
$foreignQueueZip = Join-Path $root 'foreign-workqueue-preserved.zip'
$foreignQueuePass = (& $resolverExe --capture $capture --mods $mods --semantic-library $semanticLibrary --generate-pass --pass-output $foreignQueueZip --json | ConvertFrom-Json)
if (!$foreignQueuePass.ok) {
    throw 'Resolver blocked all pass generation due to an unrelated custom WorkQueue.'
}
$foreignQueueArchive = [IO.Compression.ZipFile]::OpenRead($foreignQueueZip)
try {
    $foreignQueueEntry=$foreignQueueArchive.GetEntry('bin/x64/plugins/cyber_engine_tweaks/mods/0-Engine/modules/GCETWorkQueue.lua')
    if ($null -eq $foreignQueueEntry) { throw 'Pass omitted version-fluid WorkQueue.' }
    $foreignQueueReader=[IO.StreamReader]::new($foreignQueueEntry.Open())
    try {$foreignQueueOutput=$foreignQueueReader.ReadToEnd()} finally {$foreignQueueReader.Dispose()}
    if ($foreignQueueOutput -cne $foreignQueueText) {
        throw 'Pass overwritten or instrumented an unproven WorkQueue.'
    }
} finally {
    $foreignQueueArchive.Dispose()
    Remove-Item -LiteralPath $legacyWorkQueuePath -Force
}
Write-Host 'Version-fluid WorkQueue preservation and source-proven instrumentation passed.'

# Structurally compatible foreign 0-Engine contract.
# Unknown versions keep their own runtime and receive only the additive
# Engine.GCET bridge + private G-CET ActionRouter support module.
$foreignRoot = Join-Path $root 'foreign-game'
$foreignPlugins = Join-Path $foreignRoot 'bin\x64\plugins'
$foreignMods = Join-Path $foreignPlugins 'cyber_engine_tweaks\mods'
New-Item -ItemType Directory -Force $foreignMods | Out-Null
Copy-Item -Path (Join-Path $mods '*') -Destination $foreignMods -Recurse -Force

$foreignInit = Join-Path $foreignMods '0-Engine\init.lua'
@'
local engineVersion = "99.4-custom"
local Engine = {}

function Engine.GetVersion()
    return engineVersion
end

function Engine.Register(name)
    return { name = name }
end

function Engine.RegisterZone(config)
    return "foreign-zone-api"
end

function Engine.RegisterSpatialSet(config)
    return "foreign-spatial-api"
end

function Engine.SetTimeout(seconds, fn)
    return "foreign-timeout-api"
end

return Engine
'@ | Set-Content -LiteralPath $foreignInit -Encoding utf8

$foreignResolved = (& $resolverExe --capture $capture --mods $foreignMods --generate-pass --json | ConvertFrom-Json)
if (!$foreignResolved.ok -or $null -eq $foreignResolved.pass) {
    throw 'Resolver rejected a structurally compatible foreign 0-Engine.'
}

$foreignManifest = Get-Content -LiteralPath $foreignResolved.pass.ManifestPath -Raw | ConvertFrom-Json
if ([string]$foreignManifest.fixedRuntime.LiveState -ne 'STRUCTURAL_COMPAT') {
    throw "Foreign 0-Engine was not admitted through STRUCTURAL_COMPAT: $($foreignManifest.fixedRuntime.LiveState)"
}
if ([string]$foreignManifest.fixedRuntime.FixedVersion -ne 'HOST-COMPAT-v1') {
    throw "Foreign 0-Engine did not use the host-preserving compatibility runtime: $($foreignManifest.fixedRuntime.FixedVersion)"
}
if ([string]$foreignManifest.fixedRuntime.mode -ne 'HOST_PRESERVING_ADAPTER' -or !$foreignManifest.fixedRuntime.hostPreserving) {
    throw 'Foreign 0-Engine manifest did not report host-preserving adapter mode.'
}
if ([int]$foreignManifest.summary.fixedRuntimeFiles -ne 9) {
    throw "Foreign 0-Engine compatibility must preserve unknown root modules; expected init, private ActionRouter, namespaced Scheduler and 6 additive services, got $($foreignManifest.summary.fixedRuntimeFiles)."
}

$foreignZip = [System.IO.Compression.ZipFile]::OpenRead([string]$foreignResolved.pass.ZipPath)
try {
    function Read-ForeignZipText([string]$EntryName) {
        $entry = $foreignZip.GetEntry($EntryName)
        if ($null -eq $entry) { throw "Foreign ZIP entry not found: $EntryName" }
        $reader = [System.IO.StreamReader]::new($entry.Open())
        try { return $reader.ReadToEnd() } finally { $reader.Dispose() }
    }

    $base = 'bin/x64/plugins/cyber_engine_tweaks/mods/'
    $foreignZeroText = Read-ForeignZipText ($base + '0-Engine/init.lua')
    foreach ($required in @(
        '99.4-custom',
        'function Engine.RegisterZone',
        'foreign-zone-api',
        'function Engine.RegisterSpatialSet',
        'foreign-spatial-api',
        'function Engine.SetTimeout',
        'foreign-timeout-api',
        '-- G-CET host compatibility bridge v1',
        '__gcetHost.GCET',
        'function __gcetApi.MakeEventRegistrar',
        'function __gcetApi.SubscribeAction',
        'local __gcetHostMakeEventRegistrar = __gcetHost.MakeEventRegistrar',
        'local __gcetHostSubscribeAction = __gcetHost.SubscribeAction',
        'pcall(__gcetHostMakeEventRegistrar, modName, fallbackRegister)',
        'pcall(__gcetHostSubscribeAction, config, fn, source)',
        'modules/G-CET/ActionRouter',
        '-- G-CET additive 0-Engine workload services v1',
        '-- G-CET namespaced scheduler compatibility v1',
        'modules/G-CET/Scheduler',
        '__host.Schedule = __schedule',
        '__scheduler.Update',
        'modules/GCETWorkQueue',
        'modules/GCETPhasePlanner',
        'modules/GCETFrameListeners',
        'modules/GCETStateSignals'
    )) {
        if ($foreignZeroText -notmatch [regex]::Escape($required)) {
            throw "Host-preserving 0-Engine adapter lost required source/API: $required"
        }
    }

    foreach ($service in @('GCETWorkQueue','GCETPhasePlanner','GCETFrameListeners','GCETStateSignals','GCETWorkloadProbe','GCETNativeLocationHost')) {
        if ($null -eq $foreignZip.GetEntry($base + '0-Engine/modules/' + $service + '.lua')) {
            throw "Host-preserving pass missing new service module: $service"
        }
    }
    if ($null -eq $foreignZip.GetEntry($base + '0-Engine/modules/G-CET/ActionRouter.lua')) {
        throw 'Host-preserving 0-Engine adapter did not ship its private ActionRouter.'
    }
    $namespacedScheduler = Read-ForeignZipText ($base + '0-Engine/modules/G-CET/Scheduler.lua')
    foreach ($required in @('function Scheduler.Init(', 'function Scheduler.Update(',
                           'function Scheduler.Every(', 'function Scheduler.EveryFrame(')) {
        if (!$namespacedScheduler.Contains($required)) {
            throw "Namespaced Scheduler is missing the required API: $required"
        }
    }
    foreach ($forbidden in @(
        '0-Engine/modules/ActionRouter.lua',
        '0-Engine/modules/Health.lua',
        '0-Engine/modules/Scheduler.lua'
    )) {
        if ($null -ne $foreignZip.GetEntry($base + $forbidden)) {
            throw "Host-preserving compatibility incorrectly overwrote host module: $forbidden"
        }
    }

    $hostFrameCapture=$foreignZeroText.IndexOf('local __gcetHostMakeEventRegistrar = __gcetHost.MakeEventRegistrar')
    $hostFrameCall=$foreignZeroText.IndexOf('pcall(__gcetHostMakeEventRegistrar, modName, fallbackRegister)')
    $localFrameFallback=$foreignZeroText.IndexOf('return __gcetLocalMakeEventRegistrar(modName, fallbackRegister)')
    if($hostFrameCapture -lt 0 -or $hostFrameCall -lt $hostFrameCapture -or $localFrameFallback -lt $hostFrameCall) {
        throw 'Host compatibility bridge no longer prefers an existing host MakeEventRegistrar before its local fallback.'
    }

    $hostActionCapture=$foreignZeroText.IndexOf('local __gcetHostSubscribeAction = __gcetHost.SubscribeAction')
    $hostActionCall=$foreignZeroText.IndexOf('pcall(__gcetHostSubscribeAction, config, fn, source)')
    $localActionFallback=$foreignZeroText.IndexOf('if not __gcetEnsureActionRouter(phase) then')
    $hostBeforeOnly=$foreignZeroText.IndexOf('phase ~= "after" and type(__gcetHostSubscribeAction)')
    if($hostBeforeOnly -lt $hostActionCapture -or $hostBeforeOnly -gt $hostActionCall) {
        throw 'Host compatibility phase guard missing: before-action host may silently accept an after-phase subscription.'
    }
    if($hostActionCapture -lt 0 -or $hostActionCall -lt $hostActionCapture -or $localActionFallback -lt $hostActionCall) {
        throw 'Host compatibility bridge no longer prefers an existing host SubscribeAction before its private ActionRouter fallback.'
    }

    $foreignActionText = Read-ForeignZipText ($base + 'FixtureAction/init.lua')
    if ($foreignActionText -notmatch '\.GCET' -or
        $foreignActionText -notmatch '__gcetApi_\d+\.SubscribeAction') {
        throw 'Generated action routing does not prefer the namespaced Engine.GCET API.'
    }

    $foreignFrameText = Read-ForeignZipText ($base + 'FixtureStructural/init.lua')
    if ($foreignFrameText -notmatch 'type\(__gcetEngine\.GCET\) == "table"' -or
        $foreignFrameText -notmatch '__gcetApi\.MakeEventRegistrar') {
        throw 'Generated frame routing does not prefer the namespaced Engine.GCET API.'
    }
}
finally {
    $foreignZip.Dispose()
}


# Source-compatible locally edited ActionRouter must retain every author
# byte outside the approved raw/adaptive routing and native demand changes.
# Generate the canonical routing-only reference via the existing focused
# contract (which independently verifies behavior-shape, partial and custom
# admission). Compare every remaining byte after removing native fragments.
# An incompatible ActionRouter must still remain byte-for-byte unchanged.
$customRouterPath=Join-Path $foreignMods '0-Engine\modules\G-CET\ActionRouter.lua'
New-Item -ItemType Directory -Force (Split-Path $customRouterPath) | Out-Null
$routerEncoded=Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\resolver-runtime\0-Engine\modules\ActionRouter.lua.b64') -Raw
$routerText=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($routerEncoded.Trim()))
$routerExtension="`n-- project-owned ActionRouter extension; retain exact source`n"
$routerText += $routerExtension
$expectedRouterPath=Join-Path $root 'expected-adaptive-router.lua'
$routerContract=Join-Path $PSScriptRoot 'AdaptiveProfilerUpdateContract/AdaptiveProfilerUpdateContract.csproj'
$routerTemplate=Join-Path $PSScriptRoot '../resolver-runtime/0-Engine/modules/ActionRouter.lua.b64'
& dotnet run --project $routerContract -c Release -- --adaptive-action-demand $routerTemplate $expectedRouterPath
if ($LASTEXITCODE -ne 0 -or !(Test-Path -LiteralPath $expectedRouterPath -PathType Leaf)) {
    throw 'Canonical adaptive routing contract failed.'
}
$expectedRouterText=[IO.File]::ReadAllText($expectedRouterPath) + $routerExtension
[IO.File]::WriteAllText($customRouterPath,$routerText,[Text.UTF8Encoding]::new($false))
$customRouterZip=Join-Path $root 'foreign-custom-router-source.zip'
$customRouterPass=(& $resolverExe --capture $capture --mods $foreignMods --generate-pass --pass-output $customRouterZip --json | ConvertFrom-Json)
if (!$customRouterPass.ok) {
    throw 'Version-fluid private ActionRouter with a proven API was rejected.'
}
$routerArchive=[IO.Compression.ZipFile]::OpenRead($customRouterZip)
try {
    $routeEntry=$routerArchive.GetEntry('bin/x64/plugins/cyber_engine_tweaks/mods/0-Engine/modules/G-CET/ActionRouter.lua')
    if ($null -eq $routeEntry) { throw 'Version-fluid pass omitted existing ActionRouter.' }
    $routeReader=[IO.StreamReader]::new($routeEntry.Open())
    try {$generatedRouterText=$routeReader.ReadToEnd()} finally {$routeReader.Dispose()}
    # Reverse only the exact generator-owned helper bodies and the seven
    # exact known hook lines. This is a test of additive preservation, not
    # a generator repair pass. Unknown edits, deleted author lines, changes
    # to custom extensions or duplicate fragments must fail byte equality.
    $transportSource=Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\src\G.CETProfiler.Core\Services\ZeroEngineObserverDemandSource.cs') -Raw
    $restoredRouter=$generatedRouterText
    $ownedHooks=@(
        @{ name='RouterHelper'; hook='if phase == "before" then __gcetObserverChanged() end'; count=3 },
        @{ name='AfterRouterHelper'; hook='if phase == "after" then __gcetAfterChanged() end'; count=3; entry='if __gcetAfterEntry then __gcetAfterEntry() end' }
    )
    foreach ($owned in $ownedHooks) {
        $shape=[regex]::Match($transportSource, ('private const string '+$owned.name+' = """\r?\n(?<body>[\s\S]*?)\r?\n""";'))
        if (!$shape.Success) { throw "Authoritative router helper missing: $($owned.name)" }
        $body=$shape.Groups['body'].Value.Replace("`r`n","`n")+"`n"
        $count=[regex]::Matches($restoredRouter,[regex]::Escape($body)).Count
        $hookPattern='(?m)^[ \t]*'+[regex]::Escape($owned.hook)+'\r?\n'
        $hookCount=[regex]::Matches($restoredRouter,$hookPattern).Count
        if ($count -gt 1 -or $hookCount -ne ($owned.count*$count)) {
            throw "Duplicate or incomplete additive router fragment: $($owned.name)"
        }
        if ($owned.ContainsKey('entry')) {
            $entryPattern='(?m)^[ \t]*'+[regex]::Escape($owned.entry)+'\r?\n'
            if ([regex]::Matches($restoredRouter,$entryPattern).Count -ne $count) {
                throw 'After router entry hook does not match its exact owner.'
            }
            $restoredRouter=[regex]::Replace($restoredRouter,$entryPattern,'')
        }
        $restoredRouter=[regex]::Replace($restoredRouter,$hookPattern,'')
        $restoredRouter=$restoredRouter.Replace($body,'')
    }
    if ($restoredRouter -cne $expectedRouterText) {
        throw 'The generated ActionRouter differs from the verified adaptive router plus exact author extension after removing native fragments.'
    }
} finally {$routerArchive.Dispose()}

# A user-provided ActionRouter without the reference API is source-preserved.
# Runtime action routing stays guarded by the existing bridge's optional
# Subscribe/Dispatch check; an incompatible router is never overwritten.
$customRouterText='-- custom ActionRouter; different implementation interface'
[IO.File]::WriteAllText($customRouterPath,$customRouterText,[Text.UTF8Encoding]::new($false))
$customRouterUnknownZip=Join-Path $root 'foreign-unknown-router-preserved.zip'
$customRouterUnknownPass=(& $resolverExe --capture $capture --mods $foreignMods --generate-pass --pass-output $customRouterUnknownZip --json | ConvertFrom-Json)
if (!$customRouterUnknownPass.ok) {
    throw 'An unrelated installed ActionRouter blocked all pass generation.'
}
$unknownArchive=[IO.Compression.ZipFile]::OpenRead($customRouterUnknownZip)
try {
    $unknownEntry=$unknownArchive.GetEntry('bin/x64/plugins/cyber_engine_tweaks/mods/0-Engine/modules/G-CET/ActionRouter.lua')
    if ($null -eq $unknownEntry) { throw 'Pass omitted existing version-fluid ActionRouter.' }
    $unknownReader=[IO.StreamReader]::new($unknownEntry.Open())
    try {$unknownText=$unknownReader.ReadToEnd()} finally {$unknownReader.Dispose()}
    if ($unknownText -cne $customRouterText) {
        throw 'Pass overwrote version-fluid ActionRouter with the bundled copy.'
    }
} finally {
    $unknownArchive.Dispose()
    Remove-Item -LiteralPath $customRouterPath -Force
}
Write-Host 'Version-fluid ActionRouter source preservation passed.'

Write-Host 'Foreign 0-Engine structural compatibility contract passed.'

# Profiler-managed foreign 0-Engine contract.
# Resolver must analyze the exact pre-profiler backup, not the temporary live
# bridge, and still use the structural compatibility path.
$profiledRoot = Join-Path $root 'profiled-game'
$profiledPlugins = Join-Path $profiledRoot 'bin\x64\plugins'
$profiledMods = Join-Path $profiledPlugins 'cyber_engine_tweaks\mods'
$profiledState = Join-Path $profiledPlugins '.cet_runtime_profiler'
New-Item -ItemType Directory -Force $profiledMods,$profiledState | Out-Null
Copy-Item -Path (Join-Path $foreignMods '*') -Destination $profiledMods -Recurse -Force

$copiedInit = Join-Path $profiledMods '0-Engine\init.lua'
$originalInit = [System.IO.File]::ReadAllBytes($copiedInit)
[System.IO.File]::WriteAllBytes(
    (Join-Path $profiledState '0-Engine.init.ORIGINAL.lua'),
    $originalInit)

$bridgeText = [System.Text.Encoding]::UTF8.GetString($originalInit)
$bridgeText += [Environment]::NewLine + '-- CET_RUNTIME_PROFILER_ADAPTIVE_SCHEDULER_BEGIN v2' + [Environment]::NewLine
$bridgeText += '-- test-only profiler bridge shell' + [Environment]::NewLine
$bridgeText += '-- CET_RUNTIME_PROFILER_ADAPTIVE_SCHEDULER_END v2' + [Environment]::NewLine
[System.IO.File]::WriteAllText(
    $copiedInit,
    $bridgeText,
    [System.Text.UTF8Encoding]::new($false))

$profiledResolved = (& $resolverExe --capture $capture --mods $profiledMods --generate-pass --json | ConvertFrom-Json)
if (!$profiledResolved.ok -or $null -eq $profiledResolved.pass) {
    throw 'Resolver rejected a profiler-managed foreign 0-Engine even though its original backup is structurally compatible.'
}

$profiledManifest = Get-Content -LiteralPath $profiledResolved.pass.ManifestPath -Raw | ConvertFrom-Json
if ([string]$profiledManifest.fixedRuntime.LiveState -ne 'PROFILER_MANAGED_STRUCTURAL_COMPAT') {
    throw "Profiler-managed foreign 0-Engine did not use its backed-up structural source: $($profiledManifest.fixedRuntime.LiveState)"
}

# A profiler marker is not enough: an original that cannot prove a simple
# exported runtime table must still be rejected.
[System.IO.File]::WriteAllText(
    (Join-Path $profiledState '0-Engine.init.ORIGINAL.lua'),
    ('local internal = {}' + [Environment]::NewLine + 'return function() return internal end' + [Environment]::NewLine),
    [System.Text.UTF8Encoding]::new($false))

$unsupportedAccepted = $false
try {
    $unsupportedResult = (& $resolverExe --capture $capture --mods $profiledMods --generate-pass --json 2>$null | ConvertFrom-Json)
    if ($LASTEXITCODE -eq 0 -and $unsupportedResult.ok) { $unsupportedAccepted = $true }
} catch {
    $unsupportedAccepted = $false
}
if ($unsupportedAccepted) {
    throw 'Profiler bridge marker incorrectly authorized a non-structural 0-Engine backup.'
}
$global:LASTEXITCODE = 0

Write-Host 'Profiler-managed foreign 0-Engine contract passed.'


# One physical bare frame callback can be admitted by source-first proof
# and measured evidence with different captured line spans. Coalesce only
# the exact same current registrar, not a neighboring callback.
$assembly=[Reflection.Assembly]::LoadFrom((Join-Path $ResolverRoot 'G.CETProfiler.Core.dll'))
$passType=$assembly.GetType('GCETRuntimeProfiler.Core.Services.PassGeneratorService',$true)
$privateStatic=[Reflection.BindingFlags]'NonPublic,Static'
$kindType=$passType.GetNestedType('CandidateKind',[Reflection.BindingFlags]'NonPublic')
$candidateType=$passType.GetNestedType('PassCandidate',[Reflection.BindingFlags]'NonPublic')
$coalesce=$passType.GetMethod('CoalesceCurrentFrameSites',$privateStatic)
if(!$candidateType -or !$coalesce -or !$kindType) {
 throw 'Source-site frame coalescing in authoritative pass generator is missing'
}
$listType=[Collections.Generic.List[int]].GetGenericTypeDefinition().MakeGenericType($candidateType)
$frameKind=[Enum]::Parse($kindType,'Frame')
function New-FrameProof([long]$id,[bool]$first,[int]$start,[int]$end) {
 $item=[Activator]::CreateInstance($candidateType,$true)
 foreach($pair in @(
   @('Kind',$frameKind),
   @('RegistrationId',$id),
   @('SourceFirst',$first),
   @('Owner','FixtureFrameSite'),
   @('RelativeFile','FixtureFrameSite/init.lua'),
   @('LineStart',$start),
   @('LineEnd',$end),
   @('FrameEvent','onDraw'),
   @('ApplyFrameDispatch',$true))) {
   $candidateType.GetProperty([string]$pair[0]).SetValue($item,$pair[1])
 }
 return $item
}
$sourceLines=New-Object string[] 45
$sourceLines[14]='--[['
$sourceLines[16]='registerForEvent("onDraw", function() -- inert block comment'
$sourceLines[18]=']]'
$sourceLines[20]='registerForEvent("onDraw", function()'
$sourceLines[21]='    drawFirst()'
$sourceLines[22]='end)'
$sourceLines[25]='registerForEvent("onDraw", function()'
$sourceLines[26]='    drawSecond()'
$sourceLines[27]='end)'
$sourceText=$sourceLines -join [Environment]::NewLine
function Run-FrameCoalescing($items) {
 $list=[Activator]::CreateInstance($listType)
 $append=$listType.GetMethod('Add')
 foreach($item in $items) { [void]$append.Invoke($list,[object[]]@($item)) }
 return @($coalesce.Invoke($null,[object[]]@($sourceText,$list)))
}
# Current source: 21..23, captured: 10..22. Both contain the same
# registrar at line 21. A second independent callback at 26 must survive.
$first=New-FrameProof 1500000111 $true 21 23
$stale=New-FrameProof 822 $false 10 22
$second=New-FrameProof 999 $false 26 28
$reconciled=Run-FrameCoalescing @($stale,$second,$first)
$ids=@($reconciled|ForEach-Object {$_.RegistrationId})
if($reconciled.Count -ne 2 -or
   1500000111 -notin $ids -or 999 -notin $ids -or 822 -in $ids) {
 throw 'Stale captured duplicate was not coalesced by exact current onDraw site'
}
# A capture covering two actual registrars is ambiguous. Do not hide it by
# nearest range, line overlap, event, owner, or an old callback ID.
$ambiguous=New-FrameProof 823 $false 10 27
$unresolved=Run-FrameCoalescing @($first,$ambiguous,$second)
if(@($unresolved).Count -ne 3) {
 throw 'Frame source-site coalescing suppressed an ambiguous second callback'
}
Write-Host 'Current-source frame sites: stale source-first/capture duplicate removed; separate and ambiguous callbacks preserved: PASS'

Write-Host 'Callback-first resolver + V1 pass generator contract passed.'
