param(
    [Parameter(Mandatory = $true)]
    [string]$ResolverRoot
)

$ErrorActionPreference = 'Stop'
$ResolverRoot = (Resolve-Path $ResolverRoot).Path
$resolverExe = Join-Path $ResolverRoot 'G-CET-Resolver.exe'
if (!(Test-Path -LiteralPath $resolverExe -PathType Leaf)) { throw "Resolver missing: $resolverExe" }

$root = Join-Path $env:RUNNER_TEMP 'gcet-residual-dormancy-semantic'
if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
$capture = Join-Path $root 'CET-20990101-090909_RESIDUAL_DORMANCY'
$mods = Join-Path $root 'mods'
New-Item -ItemType Directory -Force $capture,$mods | Out-Null

$zeroDir = Join-Path $mods '0-Engine'
New-Item -ItemType Directory -Force $zeroDir | Out-Null
$encodedInit = (Get-Content -LiteralPath (Join-Path $ResolverRoot 'runtime\0-Engine\fixed-init.lua.gz.b64') -Raw).Trim()
$compressed = [Convert]::FromBase64String($encodedInit)
$input = [System.IO.MemoryStream]::new($compressed)
$gzip = [System.IO.Compression.GZipStream]::new($input,[System.IO.Compression.CompressionMode]::Decompress)
$output = [System.IO.MemoryStream]::new()
try { $gzip.CopyTo($output); [System.IO.File]::WriteAllBytes((Join-Path $zeroDir 'init.lua'),$output.ToArray()) }
finally { $output.Dispose(); $gzip.Dispose(); $input.Dispose() }

function Write-ModFile([string]$Mod,[string]$Relative,[string]$Source) {
    $path = Join-Path (Join-Path $mods $Mod) $Relative
    New-Item -ItemType Directory -Force (Split-Path $path -Parent) | Out-Null
    $Source | Set-Content -LiteralPath $path -Encoding utf8
}
function Find-Line([string]$Path,[string]$Pattern) {
    $lines=@(Get-Content -LiteralPath $Path)
    for($i=0;$i -lt $lines.Count;$i++) { if($lines[$i] -match $Pattern) { return $i+1 } }
    throw "Pattern not found: $Pattern in $Path"
}
function CallbackRow([int]$Id,[string]$Owner,[string]$Target,[string]$File,[int]$Line,[double]$Ms) {
    @{
        registrationId=$Id; owner=$Owner; infrastructure=$false; kind='event'; target=$Target
        source=@{file=$File;lineStart=$Line;lineEnd=$Line+120}
        callsPerSecond=60; exclusiveMsPerSecond=$Ms; globalWorkSharePct=2.5; familyWorkSharePct=100
        avgExclusiveUs=100; maxExclusiveMs=1; spikeCount=0; maxSpikeExclusiveMs=0
    }
}

Write-ModFile 'Dedrajudygoonadate' 'init.lua' @'
local ui = require("modules/interactionUI")
local JudyDateSMS = {}
function JudyDateSMS:onInit() end
local function registerJudyDebugHotkeys(self) end
registerJudyDebugHotkeys(JudyDateSMS)
registerForEvent("onInit", function() JudyDateSMS:onInit() end)
registerForEvent("onDraw", function()
  if ui and ui.update then ui.update() end
end)
'@
Write-ModFile 'Dedrajudygoonadate' 'modules/interactionUI.lua' @'
local ui = { hubShown=false, customHubSelected=false, input=false, hub={id=1}, selectedIndex=0 }
local function getDialogChoiceHubs() return {} end
local function getActiveChoiceHubID() return 0 end
local function updateSelectedHub(_) end
local function updateSelectedIndex(_) end
function ui.showHub() ui.hubShown = true end
function ui.hideHub() ui.hubShown = false end
function ui.update()
  local hubs = getDialogChoiceHubs()
  if ui.hubShown and ui.customHubSelected and #hubs == 0 then
    updateSelectedHub(ui.hub.id)
    updateSelectedIndex(ui.selectedIndex)
  elseif ui.hubShown then
    ui.customHubSelected = getActiveChoiceHubID() == ui.hub.id
  end
  ui.input = false
end
return ui
'@

# FPVDrone's measured submodule belongs to an installed CET owner in this
# contract. A leftover fpv/bindings.lua without the entrypoint would be an
# uninstalled mod and must be excluded by Resolver's live-inventory gate.
Write-ModFile 'FPVDrone' 'init.lua' @'
-- Installed FPVDrone CET entrypoint; module callbacks are loaded by the mod
require("fpv/bindings")
'@
Write-ModFile 'FPVDrone' 'fpv/bindings.lua' @'
registerForEvent("onUpdate", function(deltaTime)
    updateFPVController(deltaTime)
    if updateFPVDroneDeathTransitionGuard() then
        updateIncrementalGarbageCollection(deltaTime)
        return
    end
    updatePendingDroneDespawn(deltaTime)
    updatePlayerStreamingProtectionRelease(deltaTime)
    if not droneEnabled and not droneViewActive and playerProtection.active and playerProtectionReleaseTimer <= 0.0 then
        schedulePlayerStreamingProtectionRelease(true)
    end
    maintainDroneCameraAcrossMenus()
    if droneEnabled then updateDrone(deltaTime) end
    FPVDroneAutoSaveGuard.Update(deltaTime)
    updatePlayerCameraRestore(deltaTime)
    FPVDroneFlightTimer.Update(deltaTime)
    updateDroneHUD(deltaTime, false)
    updateDroneAudio(deltaTime)
    updateIncrementalGarbageCollection(deltaTime)
end)
'@
Write-ModFile 'FPVDrone' 'fpv/state.lua' @'
droneEnabled=false
droneViewActive=false
pendingDroneViewEntry=false
pendingDroneDespawnID=nil
playerProtection={active=false}
playerProtectionReleaseTimer=0.0
playerCameraRestoreTimer=0.0
droneViewSaveLockActive=false
droneAudioStarted=false
FPVDroneAutoSaveGuard={desiredLocked=false,previousValueCaptured=false,Update=function() end}
FPVDroneSignalNoiseState={visualResetPending=false}
FPVDroneFlightTimer={Update=function() end}
'@
Write-ModFile 'FPVDrone' 'fpv/lifecycle.lua' @'
function toggleDrone()
  droneEnabled = not droneEnabled
end
'@

Write-ModFile 'AerialRace' 'init.lua' @'
local Cron={Update=function() end}
local settings={usePlatforms=false}
local checkpointsSpawned=false
local startTime=0
local nc1=require("nc1")
local function updatePlatforms() end
registerForEvent("onUpdate", function(dt)
    Cron.Update(dt)

    if settings.usePlatforms then
        updatePlatforms()
    end

    if checkpointsSpawned == false and Game.GetSimTime():ToFloat()-startTime > 90 then
        local player = Game.GetPlayer()
        if player then
            checkpointsSpawned = true
            nc1.SpawnCheckpoints()
        end
    end

    if checkpointsSpawned == true then
        nc1.Update()
    end
end)
'@
Write-ModFile 'AerialRace' 'nc1.lua' @'
local nc1={raceActive=false,resetTimeTarget=nil}
function nc1.Update() end
function nc1.SpawnCheckpoints() end
function nc1.ResetRace()
  nc1.raceActive=false
  nc1.resetTimeTarget=nil
end
return nc1
'@

# BeAJoyToy: minimal source-shaped owner, not a shipped mod or reference patch.
Write-ModFile 'BeAJoyToy' 'init.lua' @'
local Hud = require("UI/hud.lua")
registerForEvent("onDraw", function() Hud.Draw() end)
'@
Write-ModFile 'BeAJoyToy' 'UI/hud.lua' @'
local Hud = {info={marks=0}}
local function cetOpen()
    local ok, W = pcall(require, "UI/window.lua")
    return ok and type(W) == "table" and W.open == true
end
local function drawWorldMarks(dl, cam)
    if Data.s.markZones ~= false and mode and cetOpen() then end
    local z, c = Shift.WaitingAtZone()
end
local function drawMarks(dl, cam)
    for _, m in ipairs(Client.Marks()) do end
    Hud.info.marks = n
end
local function drawDebts(dl, cam)
    local marks = Debt.Marks()
    for _, m in ipairs(Client.LootMarks()) do end
end
local function drawAim(dl)
    local st = Approach.Ring()
    local msg = Approach.Note()
end
local function drawScene(dl)
    local st = Play.Status()
    if not st or not st.playing then return end
end
local function drawFeed(dl)
    for _, it in ipairs(Feed.items) do end
end
local function drawMenu(dl)
    local v = Talk.View()
    if not v then Hud.menuA = T.anim("menuA", 0.0, 10.0) return end
end
local function body()
    local dl = ImGui.GetWindowDrawList()
    local cam = Proj.Read()
    if cam then
        Proj.Ensure(cam)
        safe(drawWorldMarks, dl, cam)
        safe(drawMarks, dl, cam)
        safe(drawDebts, dl, cam)
    end
    safe(drawAim, dl)
    safe(drawScene, dl)
    safe(drawFeed, dl)
    safe(drawMenu, dl)
end
function Hud.Draw()
    if Data.s.hudOn == false then return end
    if Black.Covering() then return end
    if not Ent.PlayerPos() then return end
    safe(body)
end
return Hud
'@
Write-ModFile 'BeAJoyToy' 'Core/shift.lua' @'
function Shift.Active() return Shift.on end
function Shift.WaitingAtZone()
    for _, c in ipairs(Client.list) do
        if c.state == "atzone" and c.zone then return c.zone, c end
    end
end
'@
Write-ModFile 'BeAJoyToy' 'Core/client.lua' @'
Client.list = {}
Client.loot = {}
function Client.Marks()
    for _, c in ipairs(Client.list) do end
    return {}
end
function Client.LootMarks()
    for _, l in ipairs(Client.loot) do end
    return {}
end
'@
Write-ModFile 'BeAJoyToy' 'Core/debt.lua' @'
function Debt.Marks()
    local R = Debt.R
    if not R or not R.h then return {} end
end
'@
Write-ModFile 'BeAJoyToy' 'Core/play.lua' @'
function Play.Active() return Play.run ~= nil end
function Play.Status()
    local r = Play.run
    if not r or not r.bar then return nil end
end
'@
Write-ModFile 'BeAJoyToy' 'Core/talk.lua' @'
function Talk.View()
    local cur = Talk.cur
    if not cur then return nil end
end
'@
Write-ModFile 'BeAJoyToy' 'Core/approach.lua' @'
function Approach.Ring()
    local a = Approach.aim
    local f = Approach.flash
    if age > 1.0 then Approach.flash = nil return nil end
end
function Approach.Note()
    local n = Approach.note
    if n and U.clock - n.t0 < 1.0 then return n.text end
end
'@
Write-ModFile 'BeAJoyToy' 'Core/feed.lua' @'
Feed.items = {}
function Feed.Update() end
'@
Write-ModFile 'BeAJoyToy' 'UI/theme.lua' @'
function T.anim(id, target, speed)
    anims[id] = a
    return a
end
'@
Write-ModFile 'BeAJoyToy' 'Core/input.lua' @'
local Input = {}
Input.jtSeen = false
function Input.Install()
    local ok = pcall(function()
        Observe("PlayerPuppet", "OnAction", function(_self, action, consumer)
            if not (Input.menu or Input.pump) then
                local ok2, name = pcall(function() return Game.NameToString(action:GetName(action)) end)
                if ok2 and JT[name] then Input.jtSeen = true end
                return
            end
            pcall(onAction, action, consumer)
        end)
    end)
end
return Input
'@
$joyDrawLine=Find-Line (Join-Path $mods 'BeAJoyToy\init.lua') 'registerForEvent\("onDraw"'
$joyInputLine=Find-Line (Join-Path $mods 'BeAJoyToy\Core\input.lua') 'Observe\("PlayerPuppet"'
$joyInput=CallbackRow 9105 'BeAJoyToy' 'PlayerPuppet::OnAction' 'Core/input.lua' $joyInputLine 3.2
$joyInput.kind='Observe'

$dedraLine=Find-Line (Join-Path $mods 'Dedrajudygoonadate\init.lua') 'registerForEvent\("onDraw"'
$fpvLine=Find-Line (Join-Path $mods 'FPVDrone\fpv\bindings.lua') 'registerForEvent\("onUpdate"'
$aerialLine=Find-Line (Join-Path $mods 'AerialRace\init.lua') 'registerForEvent\("onUpdate"'

$handoff=@{
  schemaVersion='1.8'
  callbacks=@(
    (CallbackRow 9101 'Dedrajudygoonadate' 'onDraw' 'init.lua' $dedraLine 5.0),
    (CallbackRow 9102 'FPVDrone' 'onUpdate' 'fpv/bindings.lua' $fpvLine 4.0),
    (CallbackRow 9103 'AerialRace' 'onUpdate' 'init.lua' $aerialLine 4.0),
    (CallbackRow 9104 'BeAJoyToy' 'onDraw' 'init.lua' $joyDrawLine 23.5),
    $joyInput
  )
  optimizerEvidence=@()
} | ConvertTo-Json -Depth 30
$handoff | Set-Content -LiteralPath (Join-Path $capture 'CET_Resolver_Input.json') -Encoding utf8

$resolved = (& $resolverExe --capture $capture --mods $mods --generate-pass --json | ConvertFrom-Json)
if (!$resolved.ok -or $null -eq $resolved.pass) { throw 'Residual dormancy semantic pass generation failed.' }

$resolver = Get-Content -LiteralPath (Join-Path $capture 'G-CET_Resolver.json') -Raw | ConvertFrom-Json
$expected=@('aerial-race-active-idle-split','beajoytoy-hud-idle','beajoytoy-input-diagnostic-idle')
foreach($rule in $expected) {
  $hit=@($resolver.callbackFamilies | ForEach-Object {$_.topConsumers} | Where-Object {$_.semantic.RuleId -eq $rule})[0]
  if($null -eq $hit -or -not $hit.semantic.generationReady) { throw "Semantic rule not generation-ready: $rule" }
}

$fpv=@($resolver.callbackFamilies |
  ForEach-Object {$_.topConsumers} |
  Where-Object {$_.owner -eq 'FPVDrone' -and $_.target -eq 'onUpdate'})[0]
if($null -eq $fpv) { throw 'FPVDrone measured callback missing from resolver contract.' }
if($fpv.semantic.Matched -or $fpv.semantic.generationReady -or
   [string]$fpv.semantic.RuleId -eq 'fpv-drone-idle-dormancy') {
  throw 'FPVDrone unsafe idle-dormancy semantic leaked back into AUTO.'
}

$dedra=@($resolver.callbackFamilies |
  ForEach-Object {$_.topConsumers} |
  Where-Object {$_.owner -eq 'Dedrajudygoonadate' -and $_.target -eq 'onDraw'})[0]
if($null -eq $dedra -or
   @($dedra.generic.RecipeFamilies | Where-Object {$_ -eq 'CROSS_FILE_INTERACTION_UI_IDLE_CALL_GUARD'}).Count -ne 1) {
  throw 'Dedra UI helper was not promoted to cross-file generic AUTO.'
}
if($dedra.semantic.Matched) {
  throw 'Dedra still matched a semantic rule after generic promotion.'
}

$manifest = Get-Content -LiteralPath $resolved.pass.ManifestPath -Raw | ConvertFrom-Json
foreach($rule in $expected) {
  if(@($manifest.transforms | Where-Object {$_.type -eq 'SEMANTIC_RULE' -and $_.RuleId -eq $rule}).Count -ne 1) {
      $related=@($manifest.skipped | Where-Object {$_.RuleId -eq $rule} | ConvertTo-Json -Depth 10 -Compress)
    throw "Generated pass missing semantic rule: $rule; skips: $related"
  }
}
if(@($manifest.transforms | Where-Object {
  $_.type -eq 'SEMANTIC_RULE' -and ($_.RuleId -eq 'fpv-drone-idle-dormancy' -or $_.owner -eq 'FPVDrone')
}).Count -ne 0) {
  throw 'Generated pass contains a forbidden FPVDrone semantic transform.'
}
if(@($manifest.transforms | Where-Object {
  $_.type -eq 'CROSS_FILE_INTERACTION_UI_IDLE_CALL_GUARD' -and $_.owner -eq 'Dedrajudygoonadate'
}).Count -ne 1) {
  throw 'Generated pass missing promoted Dedra cross-file generic guard.'
}

Add-Type -AssemblyName System.IO.Compression.FileSystem
$zip=[System.IO.Compression.ZipFile]::OpenRead([string]$resolved.pass.ZipPath)
try {
  function Read-ZipText([string]$Name) {
    $e=$zip.GetEntry($Name); if($null -eq $e){throw "ZIP entry missing: $Name"}
    $r=[System.IO.StreamReader]::new($e.Open()); try{return $r.ReadToEnd()} finally{$r.Dispose()}
  }
  $base='bin/x64/plugins/cyber_engine_tweaks/mods/'
  $dedra=Read-ZipText ($base+'Dedrajudygoonadate/init.lua')
  if($dedra -notmatch 'ui\.hubShown or ui\.input') { throw 'Dedra hidden UI gate missing.' }

  $fpvEntry=$zip.GetEntry($base+'FPVDrone/fpv/bindings.lua')
  if($null -ne $fpvEntry) {
    $fpvReader=[System.IO.StreamReader]::new($fpvEntry.Open())
    try{$fpv=$fpvReader.ReadToEnd()} finally{$fpvReader.Dispose()}
    if($fpv -match '__gcetFpvIdleElapsed' -or
       $fpv -match 'G-CET semantic:fpv-drone-idle-dormancy') {
      throw 'Generated FPVDrone source contains the retired idle-dormancy semantic.'
    }
  }

  $joyHud=Read-ZipText ($base+'BeAJoyToy/UI/hud.lua')
  $joyInputSource=Read-ZipText ($base+'BeAJoyToy/Core/input.lua')
  if($joyHud -notmatch 'G-CET semantic:beajoytoy-hud-idle' -or
     $joyHud.IndexOf('and type(Feed.items)') -lt 0 -or
     $joyHud.IndexOf('and type(Feed.items)') -gt $joyHud.IndexOf('if not Ent.PlayerPos()')) {
    throw 'BeAJoyToy HUD lane guard missing or after native work.'
  }
  if($joyInputSource -notmatch 'G-CET semantic:beajoytoy-input-diagnostic-idle' -or
     $joyInputSource -notmatch 'if Input.jtSeen == true then return end') {
    throw 'BeAJoyToy input guard missing.'
  }
  $aerial=Read-ZipText ($base+'AerialRace/init.lua')
  if($aerial -notmatch '__gcetAerialIdleElapsed' -or $aerial -notmatch '< 0\.20') { throw 'Aerial idle discovery split incomplete.' }
  $aerialCron=$aerial.IndexOf('Cron.Update(dt)')
  $aerialPlatforms=$aerial.IndexOf('updatePlatforms()',$aerialCron)
  $aerialGate=$aerial.IndexOf('__gcetAerialBusy',$aerialCron)
  $aerialDiscovery=$aerial.IndexOf('if checkpointsSpawned == false',$aerialCron)
  if($aerialCron -lt 0 -or $aerialPlatforms -lt 0 -or $aerialGate -lt 0 -or $aerialDiscovery -lt 0 -or
     $aerialCron -gt $aerialPlatforms -or $aerialPlatforms -gt $aerialGate -or $aerialGate -gt $aerialDiscovery) {
    throw 'Aerial lane ordering is wrong: Cron/platforms must stay realtime before the idle race-discovery gate.'
  }
}
finally { $zip.Dispose() }

Write-Host 'Residual dormancy contract passed: Dedra generic AUTO + Aerial semantic; FPVDrone semantic retired.'
