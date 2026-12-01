-- GGC_RUNTIME_V1_RESOLVER_OWNED
-- Single Resolver-generated G-GC runtime. No Profiler DLL required.
-- Manual incremental GC requests; OFF is an interval, NOT a step size.
-- A 0 KiB step still advances LuaJIT's GC. Requested KiB is not reclaimed memory.
local config = require("threshold")
if type(config) ~= "table" or config.schema ~= 4
    or type(config.hitchToleranceMs) ~= "number" then
  print("[G-GC] Invalid Resolver calibration; assistance disabled.")
  return
end

local function clamp(x, lo, hi)
  return math.max(lo, math.min(hi, x))
end

local stepSizes = {0, 1, 10, 50, 200}
local stepLabels = {"0 KiB (triggers GC step)", "1 KiB", "10 KiB", "50 KiB", "200 KiB"}
local intervals = {0, 30000, 20000, 10000, 5000, 3000, 2000, 1000, 500, 300, 200}
local function choiceIndex(values, value)
  for i = 1, #values do
    if values[i] == value then return i end
  end
  return nil
end

local function safeMigratedSize(value)
  if choiceIndex(stepSizes, value) then return value end
  for _, size in ipairs(stepSizes) do
    if size >= value then return size end
  end
  return stepSizes[#stepSizes]
end

local function safeMigratedInterval(value)
  if value == 0 then return 0 end
  -- Round old unsupported intervals upward (never more frequent) where
  -- possible. Removed 50ms/100ms preferences round to 200ms.
  for i = #intervals, 2, -1 do
    if intervals[i] >= value then return intervals[i] end
  end
  return intervals[2]
end

local manualKiB, manualIntervalMs = 0, 10000
local settingsStatus = "defaults"
local function savePreferences()
  local ok = pcall(function()
    local file = assert(io.open("user_settings.txt", "w"))
    file:write(string.format("v3 %d %d\n", manualKiB, manualIntervalMs))
    file:close()
  end)
  settingsStatus = ok and "saved" or "not saved (CET file I/O unavailable)"
end
local function loadPreferences()
  local ok, data = pcall(function()
    local file = io.open("user_settings.txt", "r")
    if not file then return nil end
    local value = file:read("*a")
    file:close()
    return value
  end)
  if not ok or type(data) ~= "string" then return end
  local size, interval = data:match("^v3%s+(%d+)%s+(%d+)%s*$")
  size, interval = tonumber(size), tonumber(interval)
  if choiceIndex(stepSizes, size) and choiceIndex(intervals, interval) then
    manualKiB, manualIntervalMs = size, interval
    settingsStatus = "restored"
    return
  end
  -- Keep valid V3 size choices when migrating removed high-frequency intervals.
  if choiceIndex(stepSizes, size) and (interval == 50 or interval == 100) then
    manualKiB, manualIntervalMs = size, safeMigratedInterval(interval)
    savePreferences()
    settingsStatus = "v3 interval migrated"
    return
  end
  -- V2 had a third automatic-protection flag. Ignore it completely:
  -- workload-based inhibition is not part of G-GC any more.
  local oldSize, oldInterval = data:match("^v2%s+(%d+)%s+(%d+)%s+[01]%s*$")
  oldSize, oldInterval = tonumber(oldSize), tonumber(oldInterval)
  if oldSize and oldInterval and oldSize >= 50 and oldSize <= 8192
      and oldInterval >= 0 and oldInterval <= 30000 then
    manualKiB = safeMigratedSize(oldSize)
    manualIntervalMs = safeMigratedInterval(oldInterval)
    savePreferences()
    settingsStatus = "v2 preferences migrated"
    return
  end
  -- Pre-V2 sensitivity/enable setting: preserve the explicit OFF choice.
  local percent, enabled = data:match("^(%d+)%s+([01])%s*$")
  percent = tonumber(percent)
  if percent and percent >= 0 and percent <= 100 then
    manualIntervalMs = enabled == "1" and 10000 or 0
    savePreferences()
    settingsStatus = "legacy preferences migrated"
  end
end
loadPreferences()

local overlayOpen = false
local heapSampleAge, sinceStep, sinceActualStep = 0, 0, 0
local haveCompletedStep = false
local heapMiB, previousHeap, growthMiBps = 0, nil, 0
local sampledLowMiB, sampledHighMiB = nil, nil
local activeWorld = false
local stepCount, helperCompletedCycles, rejectedSteps = 0, 0, 0
local lastStepKiB = 0
local lastCpuMs, previousCpuMs, maximumCpuMs, totalCpuMs = 0, 0, 0, 0
local lastIntervalMs, previousIntervalMs = 0, 0
local enabledGameplaySeconds = 0
local lastBlock = "awaiting heap sample"

local function observe(seconds)
  local ok, kib = pcall(collectgarbage, "count")
  if not ok or type(kib) ~= "number" or kib ~= kib or kib < 0 then
    activeWorld = false
    return
  end
  heapMiB = kib / 1024
  sampledLowMiB = sampledLowMiB and math.min(sampledLowMiB, heapMiB) or heapMiB
  sampledHighMiB = sampledHighMiB and math.max(sampledHighMiB, heapMiB) or heapMiB
  if previousHeap then
    local slope = (heapMiB - previousHeap) / seconds
    if slope > -4096 and slope < 4096 then
      growthMiBps = growthMiBps * 0.70 + slope * 0.30
    end
  end
  previousHeap = heapMiB
  activeWorld = false
  if Game ~= nil and type(Game.GetPlayer) == "function" then
    local okPlayer, player = pcall(Game.GetPlayer)
    activeWorld = okPlayer and player ~= nil
  end
end

local function tick(dt)
  if type(dt) ~= "number" or dt ~= dt or dt <= 0 or dt > 0.50 then
    lastBlock = "invalid update"
    return
  end
  heapSampleAge = heapSampleAge + dt
  sinceActualStep = sinceActualStep + dt
  if heapSampleAge >= 0.75 then
    local seconds = heapSampleAge
    heapSampleAge = 0
    observe(seconds)
  end
  if previousHeap == nil then
    sinceStep = 0
    lastBlock = "awaiting heap sample"
    return
  end
  if not activeWorld then
    sinceStep = 0
    lastBlock = "outside gameplay"
    return
  end
  if manualIntervalMs == 0 then
    sinceStep = 0
    lastBlock = "OFF (no GC calls)"
    return
  end
  -- Valid gameplay only; no frame-rate workload classification, automatic
  -- HEAVY suspension, costly-step backoff, or catch-up bursts.
  sinceStep = sinceStep + dt
  enabledGameplaySeconds = enabledGameplaySeconds + dt
  if sinceStep * 1000 < manualIntervalMs then
    lastBlock = "waiting for selected interval"
    return
  end

  sinceStep = 0
  local t0 = os.clock()
  local ok, finished = pcall(collectgarbage, "step", manualKiB)
  local cpuMs = math.max(0, (os.clock() - t0) * 1000)
  previousCpuMs, lastCpuMs = lastCpuMs, cpuMs
  maximumCpuMs = math.max(maximumCpuMs, cpuMs)
  if not ok then
    rejectedSteps = rejectedSteps + 1
    manualIntervalMs = 0
    savePreferences()
    lastBlock = "GC error / disabled"
    return
  end

  previousIntervalMs = lastIntervalMs
  lastIntervalMs = haveCompletedStep and sinceActualStep * 1000 or 0
  sinceActualStep, haveCompletedStep = 0, true
  lastStepKiB = manualKiB
  stepCount = stepCount + 1
  totalCpuMs = totalCpuMs + cpuMs
  -- A true return means THIS helper call completed a cycle. Natural
  -- LuaJIT cycles are unobserved here, so zero is not zero overall.
  if finished == true then helperCompletedCycles = helperCompletedCycles + 1 end
  lastBlock = "running"
end

registerForEvent("onUpdate", tick)
registerForEvent("onOverlayOpen", function() overlayOpen = true end)
registerForEvent("onOverlayClose", function() overlayOpen = false end)
registerForEvent("onShutdown", function()
  activeWorld = false
  previousHeap = nil
  heapSampleAge, sinceStep, sinceActualStep = 0, 0, 0
  haveCompletedStep = false
end)

registerForEvent("onDraw", function()
  if not overlayOpen then return end
  local shown = ImGui.Begin("G-GC")
  if shown then
    ImGui.Text(string.format("Sampled Lua heap: %.1f MiB | net trend %+.2f MiB/s",
      heapMiB, growthMiBps))
    if sampledLowMiB ~= nil then
      ImGui.Text(string.format("Sampled heap low / high: %.1f / %.1f MiB",
        sampledLowMiB, sampledHighMiB))
    end
    ImGui.Text(string.format("Requested GC step argument: %d KiB", manualKiB))
    for i, size in ipairs(stepSizes) do
      if i > 1 then ImGui.SameLine() end
      if ImGui.Button(stepLabels[i]) and manualKiB ~= size then
        manualKiB, sinceStep, sinceActualStep = size, 0, 0
        haveCompletedStep = false
        savePreferences()
      end
    end
    local intervalIndex = choiceIndex(intervals, manualIntervalMs) or 1
    local intervalLabel = manualIntervalMs == 0 and "OFF" or
      string.format("%d ms", manualIntervalMs)
    ImGui.Text("Collection interval: " .. intervalLabel)
    local nextIndex = ImGui.SliderInt("##Collection interval", intervalIndex, 1, #intervals)
    if type(nextIndex) == "number" and nextIndex ~= intervalIndex then
      manualIntervalMs = intervals[clamp(math.floor(nextIndex), 1, #intervals)]
      sinceStep, sinceActualStep, haveCompletedStep = 0, 0, false
      savePreferences()
    end
    ImGui.Text("OFF disables calls. 0 KiB STILL requests a LuaJIT GC step.")
    ImGui.Text("Selected cadence is not modified by FPS or workload.")
    ImGui.Text(string.format("Successful helper calls: %d | rejected: %d",
      stepCount, rejectedSteps))
    ImGui.Text(string.format("Cycles completed BY helper calls: %d",
      helperCompletedCycles))
    ImGui.Text("Natural LuaJIT cycles: NOT MEASURED by helper")
    ImGui.Text(string.format("Last GC request: %d KiB (not bytes reclaimed)",
      lastStepKiB))
    ImGui.Text(string.format("Approx step CPU current / previous: %.3f / %.3f ms",
      lastCpuMs, previousCpuMs))
    ImGui.Text(string.format("Approx step CPU peak / sum: %.3f / %.3f ms",
      maximumCpuMs, totalCpuMs))
    ImGui.Text(string.format("Observed step spacing last / previous: %.0f / %.0f ms",
      lastIntervalMs, previousIntervalMs))
    local delivered = enabledGameplaySeconds > 0 and
      stepCount * 60 / enabledGameplaySeconds or 0
    ImGui.Text(string.format("Helper calls / min of enabled gameplay: %.1f", delivered))
    ImGui.Text("Step CPU excludes callback overhead; heap changes include natural GC.")
    ImGui.Text("Preferences: " .. settingsStatus)
    if lastBlock ~= "running" then ImGui.Text("Status: " .. lastBlock) end
  end
  ImGui.End()
end)
