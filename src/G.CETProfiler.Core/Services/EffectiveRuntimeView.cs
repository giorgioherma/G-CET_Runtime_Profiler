using System.Text;

namespace GCETRuntimeProfiler.Core.Services;

/// <summary>
/// Read-only projection of the runtime that the generated optimization ZIP
/// will contain. Author mods and profiler measurements ALWAYS come from the
/// live installation; these projected files are dependency capabilities, never
/// evidence that a mod was already optimized or a callback already executed.
/// </summary>
internal sealed class EffectiveRuntimeView
{
    internal FixedZeroEngineBuild? Framework { get; }
    internal NativeRuntimeBundle? Native { get; }
    internal string? FrameworkError { get; }
    internal bool HasFramework => Framework is not null;
    internal bool HasNative => Native is not null;
    internal bool HasSharedProviderLifetime { get; }

    private EffectiveRuntimeView(
        FixedZeroEngineBuild? framework,
        NativeRuntimeBundle? native,
        string? frameworkError)
    {
        // A prepared projection that failed verification is not an admitted framework.
        Framework = frameworkError is null ? framework : null;
        Native = native;
        FrameworkError = frameworkError;
        HasSharedProviderLifetime = frameworkError is null &&
            ZeroEngineDemandSource.CanStageSharedProviderLifecycle(framework);
    }

    internal static EffectiveRuntimeView Build(string modsRoot)
    {
        // No writes, extracts, or temporary changes to the user's game.
        // This is the SAME framework composition that generation uses.
        FixedZeroEngineBuild? framework = null;
        string? frameworkError = null;
        try
        {
            framework = FixedZeroEngineRuntime.Prepare(modsRoot);
            VerifyFramework(framework);
        }
        catch (InvalidOperationException ex)
        {
            frameworkError = ex.Message;
        }

        // Native runtime always comes from the independently compiled and
        // packaged artifact, never from the player's installed RED4ext tree.
        // Missing optional native payload is reported, not falsely assumed.
        var native = NativeRuntimeBundle.TryLoad(required: false);
        return new EffectiveRuntimeView(framework, native, frameworkError);
    }

    internal FixedZeroEngineBuild RequireFramework() =>
        Framework ?? throw new InvalidOperationException(
            "The effective 0-Engine runtime cannot be safely composed: " +
            (FrameworkError ?? "unknown runtime source or missing dependency") +
            ". No incomplete optimization ZIP was generated.");

    internal NativeRuntimeBundle? NativeForGeneration(bool required)
    {
        if (required && Native is null)
            return NativeRuntimeBundle.TryLoad(required: true);
        return Native;
    }

    internal object Describe() => new
    {
        mode = "READ_ONLY_PROJECTED_FRAMEWORK",
        liveModFilesAreAuthoritative = true,
        projectedFrameworkCountsAsAlreadyOptimized = false,
        profilerInstallOrRestoreModified = false,
        frameworkReady = HasFramework,
        sharedProviderLifetimeProven = HasSharedProviderLifetime,
        frameworkMode = Framework?.LiveState,
        frameworkError = FrameworkError,
        projectedFrameworkFiles = Framework?.Files.Keys
            .OrderBy(x => x, StringComparer.OrdinalIgnoreCase).ToArray()
            ?? Array.Empty<string>(),
        nativeReady = HasNative,
        nativeArtifactSource = "PACKAGED_CI_BINARY",
        nativeDeploymentPath = Native?.DeploymentPath,
        requiresExplicitOverlayDeployment = true
    };

    private static void VerifyFramework(FixedZeroEngineBuild framework)
    {
        if (!framework.Files.TryGetValue("0-Engine/init.lua", out var init))
            throw new InvalidOperationException("Projected framework has no init.lua.");
        var text = Encoding.UTF8.GetString(init);
        // Check active integration, not presence of unused support files.
        foreach (var api in new[] {
            "MakeEventRegistrar", "SubscribeAction", "Schedule",
            "GCETNativeLocationHost", "GCETWorkQueue"
        })
            if (!text.Contains(api, StringComparison.Ordinal))
                throw new InvalidOperationException(
                    "Projected 0-Engine init.lua does not wire " + api + ".");

        if (!framework.Files.ContainsKey("0-Engine/modules/G-CET/ActionRouter.lua"))
            throw new InvalidOperationException(
                "Projected 0-Engine has no namespaced G-CET ActionRouter.");

        if (!framework.Files.ContainsKey(
                "0-Engine/modules/GCETNativeLocationHost.lua"))
            throw new InvalidOperationException(
                "Projected native location host dependency is absent.");

        if (!framework.Files.ContainsKey("0-Engine/modules/G-CET/Scheduler.lua"))
            throw new InvalidOperationException(
                "Projected namespaced G-CET Scheduler dependency is absent.");

        // The source-proven fixed runtime deliberately publishes the one
        // canonical root alias. Structural/foreign hosts keep their author
        // modules. Never admit a different root Scheduler or ActionRouter.
        const string rootScheduler = "0-Engine/modules/Scheduler.lua";
        if (framework.Files.TryGetValue(rootScheduler, out var alias) &&
            (!(framework.LiveState is "SOURCE_PROVEN_GCET_RUNTIME" or
                "PROFILER_MANAGED_SOURCE_PROVEN_GCET_RUNTIME") ||
             !alias.AsSpan().SequenceEqual(Encoding.UTF8.GetBytes(FixedZeroEngineRuntime.CanonicalSchedulerAlias))))
            throw new InvalidOperationException(
                "Resolver must not deploy upstream-named module: " + rootScheduler);
        const string rootRouter = "0-Engine/modules/ActionRouter.lua";
        if (framework.Files.ContainsKey(rootRouter))
            throw new InvalidOperationException(
                "Resolver must not deploy upstream-named module: " + rootRouter);
    }
}
