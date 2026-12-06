using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace GCETRuntimeProfiler.Core.Services;

public sealed record ResolverBuildResult(
    string ResolverPath,
    int FamilyCount,
    int RankedCallbackCount,
    int GenericResolvedCount,
    int NonFrameOnlyAutoCount,
    int FrameOnlyAutoCount,
    int MaterialRemainingCount,
    int BelowThresholdCount,
    int SemanticReadyRuleCount,
    int SharedProviderReadyCallbackCount,
    int SharedProviderReadyReadCount,
    string[] SharedProviderReadyFamilies,
    int AlreadySatisfiedCount,
    int UnresolvedCount,
    ResolverOptimizationCoverage OptimizationCoverage,
    string[] BlacklistedMods,
    bool GgcControllerReady,
    int SourceGenericReadyFileCount);

/// <summary>
/// Top-level G-CET resolver. Callback families are the primary unit of work.
/// Behavior-changing cadence decisions live exclusively in source-proven semantic
/// rules. The resolver reads the deployed CET stack and capture data but never mutates a mod.
/// </summary>
public static class ResolverService
{
    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        WriteIndented = true
    };

    public static ResolverBuildResult Resolve(
        string captureRoot,
        string modsRoot,
        string? semanticLibraryPath = null)
    {
        if (string.IsNullOrWhiteSpace(captureRoot))
            throw new ArgumentException("Capture folder is empty.", nameof(captureRoot));
        if (string.IsNullOrWhiteSpace(modsRoot))
            throw new ArgumentException("CET mods folder is empty.", nameof(modsRoot));

        captureRoot = ResolveCaptureRoot(Path.GetFullPath(captureRoot));
        modsRoot = Path.GetFullPath(modsRoot);

        var handoff = Path.Combine(captureRoot, ResultReportService.ResolverInputFileName);
        if (!Directory.Exists(modsRoot))
            throw new DirectoryNotFoundException($"CET mods folder was not found: {modsRoot}");

        semanticLibraryPath ??= Path.Combine(
            AppContext.BaseDirectory,
            "knowledge",
            "semantic-library.json");

        // Compose deployment dependencies virtually. This must not change
        // observed/live source evidence or mutate the installed game.
        var effectiveRuntime = EffectiveRuntimeView.Build(modsRoot);
        var result = CallbackResolverService.Build(
            handoff,
            modsRoot,
            semanticLibraryPath,
            effectiveRuntime);

        // Extract distinct owner/class counts from the same complete rows that
        // feed the report. Persist them under an explicit unit-bearing key.
        var report = JsonSerializer.SerializeToElement(result.Document);
        var augmented = JsonNode.Parse(report.GetRawText())!;
        // Only future ZIP capabilities: never count as ALREADY_SATISFIED.
        augmented["effectiveRuntime"] =
            JsonSerializer.SerializeToNode(effectiveRuntime.Describe());
        var blacklistedMods = ModOptimizationBlacklist.FindInstalledOwners(modsRoot);
        ModOptimizationBlacklist.ApplyToResolver(augmented, blacklistedMods);
        var coverage = OptimizationClassCountService.Analyze(
            JsonSerializer.SerializeToElement(augmented));
        augmented["optimizationClassCoverage"] = JsonSerializer.SerializeToNode(coverage);
        // Reuse the already-established source-proven optimization detector:
        // measured captured CET is optimized runtime, not a hypothetical
        // pre-optimization figure, when completed stages dominate.
        // Captures do not embed full live-source hashes; expose that caveat.
        var optimizedCapture = GgcCaptureCalibrationService
            .RecognizesPredominantlyOptimizedStack(
                JsonSerializer.SerializeToElement(augmented));
        augmented["captureRuntimeInterpretation"] = new JsonObject
        {
            ["mode"] = optimizedCapture
                ? "DIRECT_MEASURED_OPTIMIZED_STACK"
                : "CAPTURE_MEASURED_BASELINE_WITH_NEW_RULE_PROJECTION",
            ["source"] = "EXISTING_SOURCE_PROVEN_OPTIMIZATION_COVERAGE",
            ["captureMatchesLiveSourceVerified"] = false,
            ["note"] = optimizedCapture
                ? "Selected capture is treated as the current optimized runtime. " +
                  "Do not use an older unoptimized capture for this live stack."
                : "Measured selected capture; post-generation savings apply only " +
                  "to actually new source-proven transforms."
        };
        // G-GC evidence is always derived anew from THIS selected capture.
        // Its result authorizes capture-calibrated experimental generation;
        // production safety and gameplay acceptance still require runtime tests.
        using (var selectedHandoff = JsonDocument.Parse(File.ReadAllText(handoff)))
        {
            augmented["gGcCaptureCalibration"] = GgcCaptureCalibrationService.Build(
                selectedHandoff.RootElement, new DirectoryInfo(captureRoot).Name);
            augmented["gGcCaptureCalibration"]!["measuredRuntimeMode"] =
                optimizedCapture ? "DIRECT_MEASURED_OPTIMIZED_STACK" :
                    "CAPTURE_MEASURED_BASELINE";
            augmented["gGcCaptureCalibration"]!["measuredCetMsPerSecond"] =
                augmented["gGcCaptureCalibration"]!["assistance"]?
                    ["measuredOriginalCetMsPerSecond"]?.DeepClone();
        }

        // A blacklisted mod is still profiled, but must not inflate the
        // displayed Ready/Generate button counts. Retain other owners' counts.
        var genericReady = result.GenericResolvedCount;
        var nonFrameReady = result.NonFrameOnlyAutoCount;
        var frameReady = result.FrameOnlyAutoCount;
        var providerReady = result.SharedProviderReadyCallbackCount;
        var providerReads = result.SharedProviderReadyReadCount;
        var providerFamilies = result.SharedProviderReadyFamilies;
        if (blacklistedMods.Length > 0)
        {
            static bool Bool(JsonElement row, string name) =>
                row.ValueKind == JsonValueKind.Object &&
                row.TryGetProperty(name, out var value) &&
                value.ValueKind == JsonValueKind.True;
            static string Str(JsonElement row, string name) =>
                row.ValueKind == JsonValueKind.Object &&
                row.TryGetProperty(name, out var value) &&
                value.ValueKind == JsonValueKind.String
                    ? value.GetString() ?? "" : "";
            static long Id(JsonElement row, string name) =>
                row.ValueKind == JsonValueKind.Object &&
                row.TryGetProperty(name, out var value) &&
                value.ValueKind == JsonValueKind.Number &&
                value.TryGetInt64(out var n) ? n : 0;

            if (report.TryGetProperty("callbackFamilies", out var families) &&
                families.ValueKind == JsonValueKind.Array)
                foreach (var family in families.EnumerateArray())
                {
                    if (!family.TryGetProperty("topConsumers", out var consumers) ||
                        consumers.ValueKind != JsonValueKind.Array) continue;
                    var kind = Str(family, "resolverFamily");
                    foreach (var row in consumers.EnumerateArray())
                    {
                        if (!ModOptimizationBlacklist.IsBlacklistedOwner(Str(row, "owner")) ||
                            !row.TryGetProperty("generic", out var generic) ||
                            !Bool(generic, "Automatable")) continue;
                        genericReady = Math.Max(0, genericReady - 1);
                        if (kind is "ONUPDATE" or "ONDRAW")
                            frameReady = Math.Max(0, frameReady - 1);
                        else nonFrameReady = Math.Max(0, nonFrameReady - 1);
                    }
                }

            var blockedIds = new HashSet<long>();
            var blockedReads = 0;
            var retainedFamilies = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            if (report.TryGetProperty("sharedProviderOpportunities", out var providers) &&
                providers.ValueKind == JsonValueKind.Array)
                foreach (var family in providers.EnumerateArray())
                {
                    if (!family.TryGetProperty("callbacks", out var callbacks) ||
                        callbacks.ValueKind != JsonValueKind.Array) continue;
                    var familyName = Str(family, "provider");
                    foreach (var row in callbacks.EnumerateArray())
                    {
                        if (!Bool(row, "substitutionEligible")) continue;
                        if (ModOptimizationBlacklist.IsBlacklistedOwner(Str(row, "owner")))
                        {
                            var id = Id(row, "registrationId");
                            if (id > 0) blockedIds.Add(id);
                            blockedReads += (int)Id(row, "sourceRecognizedOccurrences");
                        }
                        else retainedFamilies.Add(familyName);
                    }
                }
            providerReady = Math.Max(0, providerReady - blockedIds.Count);
            providerReads = Math.Max(0, providerReads - blockedReads);
            providerFamilies = providerFamilies.Where(retainedFamilies.Contains).ToArray();
        }

        // Native source-first optimizations do not require a measured callback.
        // A newly installed untouched CET mod can still receive these even
        // when the selected capture has no entry for that owner.
        var scalarReadyFiles=PassGeneratorService.AnalyzeScalarObserverDemand(modsRoot,effectiveRuntime,
            out var scalarCandidates);
        var readReadyFiles=PassGeneratorService.AnalyzeNativeReadReuseWithAdmission(modsRoot,effectiveRuntime.HasSharedProviderLifetime);
        string[] relaxedActionReadyFiles = [];
        if (effectiveRuntime.Framework is { } projectedFramework &&
            FixedZeroEngineRuntime.TryStageRelaxedActionRouterDemand(modsRoot,
                ref projectedFramework, new List<object>()) != 0)
            relaxedActionReadyFiles = ["0-Engine/modules/G-CET/ActionRouter.lua"];
        var sourceGenericReady = readReadyFiles.Concat(relaxedActionReadyFiles)
            .Concat(scalarReadyFiles).Distinct(StringComparer.OrdinalIgnoreCase).Count();
        augmented["sourceAdaptiveActionReadyFiles"] = JsonSerializer.SerializeToNode(relaxedActionReadyFiles);
        augmented["sourceNativeReadReadyFiles"]=JsonSerializer.SerializeToNode(readReadyFiles);
        augmented["nativeScalarObserverDemand"] = JsonSerializer.SerializeToNode(new {
            contract="GCET_NATIVE_SCALAR_OBSERVER_DEMAND_V1",
            source="CURRENT_INSTALLED_LUA_NOT_CAPTURE_GATED",
            sourceReadyFileCount=scalarReadyFiles.Length,
            candidates=scalarCandidates,
            runtimePerformance="NOT_MEASURED"
        });
        augmented["sourceGenericReadyFileCount"]=sourceGenericReady;

        var resolverPath = Path.Combine(captureRoot, ResultReportService.ResolverResolutionFileName);
        File.WriteAllText(
            resolverPath,
            augmented.ToJsonString(JsonOptions) + Environment.NewLine,
            new UTF8Encoding(false));

        return new ResolverBuildResult(
            resolverPath,
            result.FamilyCount,
            result.RankedCallbackCount,
            genericReady,
            nonFrameReady,
            frameReady,
            result.MaterialRemainingCount,
            result.BelowThresholdCount,
            blacklistedMods.Length > 0 ? coverage.ReadyRuleCount : result.SemanticReadyRuleCount,
            providerReady,
            providerReads,
            providerFamilies,
            result.AlreadySatisfiedCount,
            result.UnresolvedCount,
            coverage,
            blacklistedMods,
            augmented["gGcCaptureCalibration"]?["generator"]?["installAuthorized"]?.GetValue<bool>() == true &&
                !GgcControllerSource.IsCurrentCaptureInstalled(
                    JsonSerializer.SerializeToElement(augmented), modsRoot),
            sourceGenericReady);
    }
    public static PassBuildResult GeneratePass(
        string captureRoot,
        string modsRoot,
        string? outputZipPath = null,
        bool hotscenesEnglishOnly = false)
    {
        if (string.IsNullOrWhiteSpace(captureRoot))
            throw new ArgumentException("Capture folder is empty.", nameof(captureRoot));
        if (string.IsNullOrWhiteSpace(modsRoot))
            throw new ArgumentException("CET mods folder is empty.", nameof(modsRoot));

        captureRoot = ResolveCaptureRoot(Path.GetFullPath(captureRoot));
        modsRoot = Path.GetFullPath(modsRoot);

        return PassGeneratorService.Generate(captureRoot, modsRoot, outputZipPath,
            hotscenesEnglishOnly);
    }

    internal static string ResolveCaptureRoot(string selectedPath)
    {
        if (!Directory.Exists(selectedPath))
            throw new DirectoryNotFoundException($"Capture/results folder was not found: {selectedPath}");

        var direct = Path.Combine(selectedPath, ResultReportService.ResolverInputFileName);
        if (File.Exists(direct))
            return selectedPath;

        // Dummy-proof path: users naturally select the package RESULTS folder,
        // not the timestamped capture inside it. Accept that and use the newest
        // collected capture that actually contains the resolver handoff.
        var candidates = Directory
            .EnumerateDirectories(selectedPath)
            .Select(path => new
            {
                Path = path,
                Handoff = Path.Combine(path, ResultReportService.ResolverInputFileName)
            })
            .Where(x => File.Exists(x.Handoff))
            .Select(x => new
            {
                x.Path,
                LastWriteUtc = File.GetLastWriteTimeUtc(x.Handoff)
            })
            .OrderByDescending(x => x.LastWriteUtc)
            .ToList();

        if (candidates.Count > 0)
            return candidates[0].Path;

        throw new InvalidOperationException(
            $"No collected G-CET capture was found in:\n{selectedPath}\n\n" +
            $"Select either the RESULTS folder or a timestamped CET-* capture folder containing {ResultReportService.ResolverInputFileName}.");
    }

}
