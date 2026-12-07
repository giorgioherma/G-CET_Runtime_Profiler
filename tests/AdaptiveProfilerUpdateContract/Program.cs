using System.Diagnostics;
using System.Text;
using GCETRuntimeProfiler.Core.Models;
using GCETRuntimeProfiler.Core.Services;

static void Check(bool condition, string reason)
{
    if (!condition) throw new InvalidOperationException(reason);
}

if (args.Length == 2 && args[0] == "--adaptive-action-composed")
{
    var source = File.ReadAllText(args[1]);
    Check(FixedZeroEngineRuntime.TryRelaxActionRouterDemand(source, out var repeated) &&
          repeated == source, "Native Before/After composition must preserve adaptive demand proof");
    Console.WriteLine("PASS adaptive demand repeat after native Before/After composition");
    return;
}

if (args.Length == 3 && args[0] == "--adaptive-action-demand")
{
    var template = Encoding.UTF8.GetString(Convert.FromBase64String(File.ReadAllText(args[1])));
    Check(FixedZeroEngineRuntime.TryRelaxActionRouterDemand(template, out var complete) &&
          complete != template, "Stock adaptive action demand missing");
    Check(FixedZeroEngineRuntime.TryEnableRawWildcardRouting(template, out var raw) &&
          FixedZeroEngineRuntime.TryRelaxActionRouterDemand(raw, out var upgraded) &&
          upgraded == complete, "Existing raw router did not converge");
    Check(FixedZeroEngineRuntime.TryRelaxActionRouterDemand(complete, out var repeat) &&
          repeat == complete, "Completed adaptive router is not idempotent");
    var rawNameInit = "local __gcetNameSubscribers = { before = 0, after = 0 }";
    var rawNameNeed = "    local __gcetNeedsName = config.decodeName ~= false or #actions ~= 1 or actions[1] ~= \"*\"";
    var subscribeOld = "    if __gcetNeedsName then __gcetNameSubscribers[phase] = __gcetNameSubscribers[phase] + 1 end";
    var cancelOld = "        if __gcetNeedsName then __gcetNameSubscribers[phase] = __gcetNameSubscribers[phase] - 1 end";
    var changeOld = "        local change = active and 1 or -1";
    var partialStages = new (string Old,string New)[] {
        (rawNameInit, rawNameInit + "\nlocal __gcetTypeSubscribers = { before = 0, after = 0 }"),
        (rawNameNeed, rawNameNeed + "\n    local __gcetNameFollowsActivity = __gcetNeedsName\n" +
            "    for _, value in ipairs(actions) do\n" +
            "        if type(value) ~= \"string\" or value == \"*\" then __gcetNameFollowsActivity = false; break end\n" +
            "    end"),
        (subscribeOld, "    if __gcetNeedsName and (not __gcetNameFollowsActivity or entry.active) then __gcetNameSubscribers[phase] = __gcetNameSubscribers[phase] + 1 end\n" +
            "    if entry.active and entry.needsType then __gcetTypeSubscribers[phase] = __gcetTypeSubscribers[phase] + 1 end"),
        (cancelOld, "        if __gcetNeedsName and (not __gcetNameFollowsActivity or entry.active) then __gcetNameSubscribers[phase] = __gcetNameSubscribers[phase] - 1 end\n" +
            "        if entry.active and entry.needsType then __gcetTypeSubscribers[phase] = __gcetTypeSubscribers[phase] - 1 end"),
        (changeOld, "        if __gcetNameFollowsActivity then __gcetNameSubscribers[phase] = __gcetNameSubscribers[phase] + (active and 1 or -1) end\n" +
            "        if entry.needsType then __gcetTypeSubscribers[phase] = __gcetTypeSubscribers[phase] + (active and 1 or -1) end\n" + changeOld)
    };
    foreach (var (old,next) in partialStages)
    {
        Check(complete.Contains(next, StringComparison.Ordinal), "Missing canonical demand stage");
        var partial = complete.Replace(next, old, StringComparison.Ordinal);
        Check(partial != complete && FixedZeroEngineRuntime.TryRelaxActionRouterDemand(partial, out var repaired) &&
              repaired == complete, "Missing demand stage did not converge");
    }
    foreach (var phase in new[] {"before", "after"})
    {
        var prefix = "__gcetTypeSubscribers." + phase + " > 0 and (";
        var bucket = phase == "before" ? "wildcard" : "afterWildcard";
        var old = "if bucketNeedsType(exactBucket) or bucketNeedsType(" + bucket + ") then";
        var next = "if " + prefix + "bucketNeedsType(exactBucket) or bucketNeedsType(" + bucket + ")) then";
        var partial = complete.Replace(next, old, StringComparison.Ordinal);
        Check(partial != complete && FixedZeroEngineRuntime.TryRelaxActionRouterDemand(partial, out var repaired) &&
              repaired == complete, "Partial demand branch did not converge");
    }
    var bucketStages = new (string Old,string New)[] {
        ("local wildcard = {}",
         "local wildcard = { __gcetBucketActive = 0 }"),
        ("local afterWildcard = {}",
         "local afterWildcard = { __gcetBucketActive = 0 }"),
        ("if not bucket then bucket = {}; exactRoute[name] = bucket end",
         "if not bucket then bucket = { __gcetBucketActive = 0 }; exactRoute[name] = bucket end"),
        ("            bucket[#bucket + 1] = entry",
         "            bucket[#bucket + 1] = entry\n            if entry.active then bucket.__gcetBucketActive = bucket.__gcetBucketActive + 1 end"),
        ("        if entry.active then\n            if phase == \"after\" then afterActive = afterActive - 1",
         "        if entry.active then\n            for _, bucket in ipairs(buckets) do bucket.__gcetBucketActive = bucket.__gcetBucketActive - 1 end\n        end\n        if entry.active then\n            if phase == \"after\" then afterActive = afterActive - 1"),
        ("        entry.active = active",
         "        entry.active = active\n        for _, bucket in ipairs(buckets) do bucket.__gcetBucketActive = bucket.__gcetBucketActive + (active and 1 or -1) end"),
        ("    if exactBucket == nil and #wildcard == 0 then return end",
         "    if (not exactBucket or exactBucket.__gcetBucketActive == 0) and wildcard.__gcetBucketActive == 0 then return end"),
        ("    if exactBucket == nil and #afterWildcard == 0 then return end",
         "    if (not exactBucket or exactBucket.__gcetBucketActive == 0) and afterWildcard.__gcetBucketActive == 0 then return end"),
        ("    invokeBucket(exactBucket, this, action, consumer, name, kind)\n    invokeBucket(wildcard, this, action, consumer, name, kind)",
         "    if exactBucket and exactBucket.__gcetBucketActive > 0 then invokeBucket(exactBucket, this, action, consumer, name, kind) end\n    if wildcard.__gcetBucketActive > 0 then invokeBucket(wildcard, this, action, consumer, name, kind) end"),
        ("    invokeBucket(exactBucket, this, action, consumer, name, kind)\n    invokeBucket(afterWildcard, this, action, consumer, name, kind)",
         "    if exactBucket and exactBucket.__gcetBucketActive > 0 then invokeBucket(exactBucket, this, action, consumer, name, kind) end\n    if afterWildcard.__gcetBucketActive > 0 then invokeBucket(afterWildcard, this, action, consumer, name, kind) end")
    };
    var previousAdaptive = complete;
    foreach (var (old,next) in bucketStages)
    {
        Check(complete.Contains(next, StringComparison.Ordinal), "Missing active-bucket specialization stage");
        var partial = complete.Replace(next, old, StringComparison.Ordinal);
        Check(partial != complete && FixedZeroEngineRuntime.TryRelaxActionRouterDemand(partial, out var repaired) &&
              repaired == complete, "Missing active-bucket stage did not converge");
        previousAdaptive = previousAdaptive.Replace(next, old, StringComparison.Ordinal);
    }
    Check(previousAdaptive != complete &&
          FixedZeroEngineRuntime.TryRelaxActionRouterDemand(previousAdaptive, out var completedBuckets) &&
          completedBuckets == complete, "Previous adaptive router did not upgrade in one generation");
    // A changed private bucket registry must still receive the compatible
    // old adaptive stages, without adding unproven bucket bookkeeping.
    var customRegistry = template.Replace("local seen = {}", "local seen = {}\n    local customRegistry = exact");
    Check(FixedZeroEngineRuntime.TryRelaxActionRouterDemand(customRegistry, out var scoped) &&
          scoped.Contains("__gcetTypeSubscribers", StringComparison.Ordinal) &&
          !scoped.Contains("__gcetBucketActive", StringComparison.Ordinal) &&
          scoped.Contains("local customRegistry = exact", StringComparison.Ordinal),
          "Registry drift must refuse only the bucket optimization");
    var incompatiblePartial = complete.Replace("local seen = {}", "local seen = {}\n    local customRegistry = exact");
    Check(!FixedZeroEngineRuntime.TryRelaxActionRouterDemand(incompatiblePartial, out var kept) &&
          kept == incompatiblePartial, "Existing specialized custom registry must not be stripped");
    var comment = "-- independently customized owner comment\n";
    var customized = template.Replace("local Logger = nil", comment + "local Logger = nil").Replace("\n", "\r\n");
    Check(FixedZeroEngineRuntime.TryRelaxActionRouterDemand(customized, out var custom) &&
          custom == complete.Replace("local Logger = nil", comment + "local Logger = nil").Replace("\n", "\r\n"),
          "Compatible CRLF customization not preserved");
    foreach (var drift in new[] {
        template.Replace("entry.active = active", "entry.active = active\n        entry.active = true"),
        template.Replace("invokeBucket(exactBucket, this, action, consumer, name, kind)\n    invokeBucket(wildcard, this, action, consumer, name, kind)",
                         "invokeBucket(wildcard, this, action, consumer, name, kind)\n    invokeBucket(exactBucket, this, action, consumer, name, kind)"),
        template.Replace("entry.cancelled = true", "entry.cancelled = true\n        entry.needsType = true")
    })
        Check(drift != template && !FixedZeroEngineRuntime.TryRelaxActionRouterDemand(drift, out var refused) &&
              refused == drift, "Incompatible demand writer/order rewritten");
    var files = new Dictionary<string, byte[]> {
        ["0-Engine/modules/G-CET/ActionRouter.lua"] = Encoding.UTF8.GetBytes(raw)
    };
    var adaptiveRoot = Path.Combine(Path.GetTempPath(), "gcet-adaptive-action-" + Guid.NewGuid().ToString("N"));
    var live = Path.Combine(adaptiveRoot, "0-Engine/modules/G-CET/ActionRouter.lua");
    try {
        Directory.CreateDirectory(Path.GetDirectoryName(live)!);
        File.WriteAllText(live, raw);
        var projected = new FixedZeroEngineBuild(files, "test", "", "", "");
        var manifest = new List<object>();
        Check(FixedZeroEngineRuntime.TryStageRelaxedActionRouterDemand(adaptiveRoot, ref projected, manifest) == 1 &&
              manifest.Count == 1 && File.ReadAllText(live) == raw &&
              Encoding.UTF8.GetString(projected.Files["0-Engine/modules/G-CET/ActionRouter.lua"]) == complete,
              "Installed router did not stage exactly one read-only upgrade");
        Check(FixedZeroEngineRuntime.TryStageRelaxedActionRouterDemand(adaptiveRoot, ref projected, manifest) == 0,
              "Repeated projected generation changed completed router");
        File.Delete(live);
        projected = new FixedZeroEngineBuild(files, "test", "", "", "");
        Check(FixedZeroEngineRuntime.TryStageRelaxedActionRouterDemand(adaptiveRoot, ref projected, manifest) == 0 &&
              Encoding.UTF8.GetString(projected.Files["0-Engine/modules/G-CET/ActionRouter.lua"]) == complete,
              "Absent dependency must not advertise standalone work");
    } finally { Directory.Delete(adaptiveRoot, true); }
    File.WriteAllText(args[2], complete, new UTF8Encoding(false));
    Console.WriteLine("PASS adaptive action generator stock/raw, partial branches, custom, incompatible, staging and idempotence");
    return;
}

if (args.Length == 2 && args[0] == "--router-name-demand")
{
    var template = Encoding.UTF8.GetString(Convert.FromBase64String(File.ReadAllText(args[1])));
    Check(FixedZeroEngineRuntime.TryEnableRawWildcardRouting(template, out var complete) &&
          complete != template, "Stock router did not gain raw wildcard capability");
    Check(FixedZeroEngineRuntime.TryEnableRawWildcardRouting(complete, out var repeated) &&
          repeated == complete, "Completed raw router is not idempotent");
    string[] fragments =
    [
        "local __gcetNameSubscribers = { before = 0, after = 0 }\n",
        "    local __gcetNeedsName = config.decodeName ~= false or #actions ~= 1 or actions[1] ~= \"*\"\n",
        "    if __gcetNeedsName then __gcetNameSubscribers[phase] = __gcetNameSubscribers[phase] + 1 end\n",
        "        if __gcetNeedsName then __gcetNameSubscribers[phase] = __gcetNameSubscribers[phase] - 1 end\n"
    ];
    foreach (var fragment in fragments)
    {
        Check(complete.Contains(fragment, StringComparison.Ordinal), "Missing canonical router stage");
        var partial = complete.Replace(fragment, "", StringComparison.Ordinal);
        Check(FixedZeroEngineRuntime.TryEnableRawWildcardRouting(partial, out var repaired) &&
            repaired == complete, "Recognized partial router did not converge");
    }
    foreach (var phase in new[] {"before", "after"})
    {
        var next = "    local name = nil\n    if __gcetNameSubscribers." + phase + " > 0 then\n" +
            "        name = actionName(action)\n        if not name then return end\n    elseif not action then return end";
        var old = "    local name = actionName(action)\n    if not name then return end";
        Check(complete.Contains(next, StringComparison.Ordinal), "Missing phase name gate");
        var partial = complete.Replace(next, old, StringComparison.Ordinal);
        Check(FixedZeroEngineRuntime.TryEnableRawWildcardRouting(partial, out var repaired) &&
            repaired == complete, "Partial phase name gate did not converge");
    }
    var comment = "-- user-owned independent router annotation\n";
    var customized = template.Replace("local Logger = nil", comment + "local Logger = nil",
        StringComparison.Ordinal).Replace("\n", "\r\n", StringComparison.Ordinal);
    var expected = complete.Replace("local Logger = nil", comment + "local Logger = nil",
        StringComparison.Ordinal).Replace("\n", "\r\n", StringComparison.Ordinal);
    Check(FixedZeroEngineRuntime.TryEnableRawWildcardRouting(customized, out var customResult) &&
        customResult == expected, "Compatible custom router/CRLF not preserved");
    foreach (var drift in new[]
    {
        template.Replace("local exactBucket = exact[name]", "local exactBucket = customMatch(name)", StringComparison.Ordinal),
        template.Replace("local n = #bucket\n    for i = 1, n do",
            "local n = #bucket + 1\n    for i = 1, n do", StringComparison.Ordinal),
        template.Replace("local exactBucket = exact[name]", "CustomObserve(name)\n    local exactBucket = exact[name]", StringComparison.Ordinal),
        template.Replace("entry.cancelled = true", "entry.cancelled = true\n        entry.cancelled = true", StringComparison.Ordinal),
        template.Replace("return entry.active and not entry.cancelled", "return entry", StringComparison.Ordinal)
    })
    {
        Check(drift != template &&
            !FixedZeroEngineRuntime.TryEnableRawWildcardRouting(drift, out var refused) &&
            refused == drift, "Unproven custom router was rewritten");
    }
    Console.WriteLine("PASS raw wildcard generator stock, six partial stages, repeat, custom CRLF and incompatible source refusal");
    return;
}

var root = Path.Combine(Path.GetTempPath(), "gcet-adaptive-update-" + Guid.NewGuid().ToString("N"));
Directory.CreateDirectory(root);
try
{
    var manager = new ZeroEngineService(new PackageManifest
    {
        ZeroEngine = new ZeroEngineManifest
        {
            ProfilerBridgeMarker = "CET_RUNTIME_PROFILER_ADAPTIVE_SCHEDULER_BEGIN v2"
        }
    });
    var paths = ProfilerPaths.FromGameRoot(root);
    Directory.CreateDirectory(paths.ZeroRoot);
    // The private-source lane uses the actual current stock host, never
    // publishes it and does not need a game or Lua mock for structural proof.
    if (args.Length == 2 && args[0] == "--stock")
    {
        var authorPath = Path.GetFullPath(args[1]);
        var author = File.ReadAllBytes(authorPath);
        File.WriteAllBytes(paths.ZeroInit, author);
        Check(manager.GetInitState(paths).Kind == "adaptive",
            "Private untouched 0-Engine is not admitted to adaptive composition; inspect current source.");
        manager.AddAdaptiveProfilerSchedulerBridge(paths.ZeroInit);
        var generated = File.ReadAllText(paths.ZeroInit);
        var original = File.ReadAllText(authorPath);
        NativeLocationShutdownContract.CheckStock(author);
        var bridgeStart = generated.IndexOf("-- CET_RUNTIME_PROFILER_ADAPTIVE_SCHEDULER_BEGIN v2",
            StringComparison.Ordinal);
        var bridgeEnd = generated.IndexOf("-- CET_RUNTIME_PROFILER_ADAPTIVE_SCHEDULER_END v2",
            StringComparison.Ordinal);
        var firstOriginalLine = original.Split('\n')[0].TrimEnd('\r');
        var originalStart = generated.IndexOf(firstOriginalLine, StringComparison.Ordinal);
        Check(originalStart > 0 && bridgeStart > originalStart && bridgeEnd > bridgeStart,
            "Private original host composition markers missing.");
        // Independently reconstruct the original source around the single
        // temporary bridge and compare every original character. The only
        // replaced token is the original onUpdate registration callee.
        const string endMarker = "-- CET_RUNTIME_PROFILER_ADAPTIVE_SCHEDULER_END v2";
        var beforeBridge = generated[originalStart..bridgeStart]
            .Replace("__CETRP_RegisterAdaptiveUpdate", "registerForEvent", StringComparison.Ordinal);
        var tail = generated[(bridgeEnd + endMarker.Length)..].TrimStart('\r', '\n');
        Check(beforeBridge + tail == original, "Original host source changed outside update callee/temporary bridge.");
        Check(generated.Contains("__CETRP_RegisterAdaptiveUpdate(", StringComparison.Ordinal),
            "Original host has no composed update registration.");
        Check(!generated.Contains("registerForEvent(\"onUpdate\", __CETRP_RunAdaptiveFrame)", StringComparison.Ordinal),
            "Existing host gained an independent update registration.");
        manager.AddAdaptiveProfilerSchedulerBridge(paths.ZeroInit);
        Check(File.ReadAllText(paths.ZeroInit) == generated, "Private source composition not idempotent.");
        Check(author.SequenceEqual(File.ReadAllBytes(authorPath)), "Private original source was modified.");
        Console.WriteLine("Private untouched 0-Engine: original source preserved, composed update and idempotence PASS");
        return;
    }
    NativeLocationShutdownContract.Run(root);
    var harness = Path.GetFullPath("tests/AdaptiveProfilerUpdateContract/Execute.lua");
    var stock = """
local Engine = {}
local state = 0
local Cron = { Update = function(dt) record("cron", dt) end }
function Engine.Register(name) return {name=name} end
function Engine.GetState() return {count=state} end
local function UpdateFrame(dt)
    state = state + 1
    record("state", dt)
end
-- registerForEvent("onUpdate", function() error("comment") end)
local ignored = [=[registerForEvent("onUpdate", function() end)]=]
registerForEvent("onInit", function() record("init") end)
registerForEvent("onUpdate", function(delta)
    Cron.Update(delta)
    if delta == 0 then return end
    if delta < 0 then error("host failure") end
    UpdateFrame(delta)
end)
registerForEvent("onShutdown", function() record("shutdown") end)
return Engine
""";

    void Execute(string label, string source, string scenario)
    {
        File.WriteAllText(paths.ZeroInit, source, new UTF8Encoding(false));
        Check(manager.GetInitState(paths).Kind == "adaptive", label + ": compatible host not admitted");
        manager.AddAdaptiveProfilerSchedulerBridge(paths.ZeroInit);
        var generated = File.ReadAllBytes(paths.ZeroInit);
        manager.AddAdaptiveProfilerSchedulerBridge(paths.ZeroInit);
        Check(generated.SequenceEqual(File.ReadAllBytes(paths.ZeroInit)), label + ": repeat mutation changed output");
        var processInfo = new ProcessStartInfo("lua5.4") { UseShellExecute = false };
        processInfo.ArgumentList.Add(harness);
        processInfo.ArgumentList.Add(paths.ZeroInit);
        processInfo.ArgumentList.Add(scenario);
        using var proc = Process.Start(processInfo)!;
        proc.WaitForExit();
        Check(proc.ExitCode == 0, label + ": generated Lua execution failed");
    }
    Execute("original closure", stock, "stock");
    Execute("custom last effective registration", stock.Replace(
        "return Engine", "registerForEvent('onUpdate', function(dt) record('last', dt) end)\nreturn Engine"),
        "last");
    Execute("no original update", "local Engine = {}\nreturn Engine\n", "empty");
    Execute("named callback and custom formatting", """
local Engine = {}
local function tick(delta) record("last", delta) end
registerForEvent -- comment between tokens
    ( 'onUpdate', tick )
return Engine
""", "named");

    // Preserve the existing handoff/ownership contract for a marker-only
    // host and a legacy bridge that has no original callback to replace.
    foreach (var existing in new[]
    {
        "local Engine={}\n-- CET_RUNTIME_PROFILER_ADAPTIVE_SCHEDULER_BEGIN v2\nreturn Engine",
        "local Engine={}\n-- CET_RUNTIME_PROFILER_ADAPTIVE_SCHEDULER_BEGIN v2\nregisterForEvent('onUpdate', function() end)\nreturn Engine"
    })
    {
        File.WriteAllText(paths.ZeroInit, existing);
        var before = File.ReadAllBytes(paths.ZeroInit);
        Check(manager.GetInitState(paths).Kind == "profiler-bridge", "safe preexisting handoff rejected");
        manager.AddAdaptiveProfilerSchedulerBridge(paths.ZeroInit);
        Check(before.SequenceEqual(File.ReadAllBytes(paths.ZeroInit)), "preexisting handoff was rewritten");
    }

    foreach (var source in new[]
    {
        "local Engine={}\nlocal register = registerForEvent\nregister('onUpdate', function() end)\nreturn Engine",
        "local Engine={}\nregisterForEvent(eventName, function() end)\nreturn Engine",
        "local Engine={}\nrequire('unknown')\nreturn Engine",
        "local Engine={}\nregisterForEvent('onUpdate', function() record('original') end)\n-- CET_RUNTIME_PROFILER_ADAPTIVE_SCHEDULER_BEGIN v2\nregisterForEvent('onUpdate', function() record('profiler') end)\nreturn Engine",
        "local Engine={}\nrequire('unknown')\n-- CET_RUNTIME_PROFILER_ADAPTIVE_SCHEDULER_BEGIN v2\nregisterForEvent('onUpdate', function() end)\nreturn Engine",
        "local Engine={}\nreturn Engine\n-- no actual exported table after a dynamic wrapper\n"
            + "other()"
    })
    {
        File.WriteAllText(paths.ZeroInit, source);
        var before = File.ReadAllBytes(paths.ZeroInit);
        Check(manager.GetInitState(paths).Kind == "unsafe", "ambiguous or old bridge incorrectly admitted");
        try
        {
            manager.AddAdaptiveProfilerSchedulerBridge(paths.ZeroInit);
            throw new Exception("Unsafe bridge unexpectedly installed");
        }
        catch (InvalidOperationException) { }
        Check(before.SequenceEqual(File.ReadAllBytes(paths.ZeroInit)), "refusal changed source bytes");
    }
    Console.WriteLine("Adaptive profiler update: original execution, scheduler, early-return/error, lifecycle, last-slot semantics, idempotence and narrow refusal PASS");
}
finally
{
    Directory.Delete(root, true);
}
