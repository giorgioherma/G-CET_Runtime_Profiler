namespace GCETRuntimeProfiler.Core.Services;

internal sealed record SharedProviderAuthorization(
    string Provider,
    string Getter,
    string Category);

internal static class SharedProviderCatalog
{
    internal static readonly SharedProviderAuthorization[] Authorized =
    [
        new("PLAYER", "GetPlayer", "ENTITY_REFERENCE"),
        new("QUESTS_SYSTEM", "GetQuestsSystem", "SYSTEM_HANDLE"),
        new("STATS_SYSTEM", "GetStatsSystem", "SYSTEM_HANDLE"),
        new("TRANSACTION_SYSTEM", "GetTransactionSystem", "SYSTEM_HANDLE"),
        new("BLACKBOARD_SYSTEM", "GetBlackboardSystem", "SYSTEM_HANDLE"),
        new("TARGETING_SYSTEM", "GetTargetingSystem", "SYSTEM_HANDLE"),
        new("CAMERA_SYSTEM", "GetCameraSystem", "SYSTEM_HANDLE"),
        new("TIME_SYSTEM", "GetTimeSystem", "SYSTEM_HANDLE"),
        new("PREVENTION_SYSTEM", "GetPreventionSystem", "SYSTEM_HANDLE"),
        new("SCRIPTABLE_SYSTEMS_CONTAINER", "GetScriptableSystemsContainer", "SYSTEM_HANDLE"),

        // Additional stable providers proven by the broad discovery pass.
        new("ALL_BLACKBOARD_DEFS", "GetAllBlackboardDefs", "SHARED_LOOKUP"),
        new("WORKSPOT_SYSTEM", "GetWorkspotSystem", "SYSTEM_HANDLE"),
        new("GAME_EFFECT_SYSTEM", "GetGameEffectSystem", "SYSTEM_HANDLE"),
        new("NAVIGATION_SYSTEM", "GetNavigationSystem", "SYSTEM_HANDLE"),
        new("TELEPORTATION_FACILITY", "GetTeleportationFacility", "SYSTEM_HANDLE"),
        new("SYSTEM_REQUESTS_HANDLER", "GetSystemRequestsHandler", "VOLATILE_SYSTEM_HANDLE"),
        new("MAPPIN_SYSTEM", "GetMappinSystem", "SYSTEM_HANDLE"),
        new("VEHICLE_SYSTEM", "GetVehicleSystem", "SYSTEM_HANDLE"),
        new("AUDIO_SYSTEM", "GetAudioSystem", "SYSTEM_HANDLE"),
        new("UI_SYSTEM", "GetUISystem", "SYSTEM_HANDLE"),
        new("FADE_SYSTEM", "GetFadeSystem", "SYSTEM_HANDLE"),
        new("DYNAMIC_ENTITY_SYSTEM", "GetDynamicEntitySystem", "SYSTEM_HANDLE"),
        new("STAT_POOLS_SYSTEM", "GetStatPoolsSystem", "SYSTEM_HANDLE"),
        new("STATUS_EFFECT_SYSTEM", "GetStatusEffectSystem", "SYSTEM_HANDLE"),
        new("AI_NAVIGATION_SYSTEM", "GetAINavigationSystem", "SYSTEM_HANDLE"),
        new("JOURNAL_MANAGER", "GetJournalManager", "SYSTEM_HANDLE")
    ];

    internal static readonly IReadOnlyDictionary<string, SharedProviderAuthorization> ByProvider =
        Authorized.ToDictionary(x => x.Provider, StringComparer.OrdinalIgnoreCase);

    internal static readonly IReadOnlyDictionary<string, SharedProviderAuthorization> ByGetter =
        Authorized.ToDictionary(x => x.Getter, StringComparer.OrdinalIgnoreCase);

    internal static readonly HashSet<string> GenerationFamilies = new(
        Authorized.Select(x => x.Provider),
        StringComparer.OrdinalIgnoreCase);

    // Game/menu request handlers are not player-epoch stable. They may change
    // while the player instance is unchanged. Keep this family authorized for
    // existing source-generated helpers, but NEVER memoize its native result.
    internal static bool MustReadLive(SharedProviderAuthorization provider) =>
        provider.Category.Equals("VOLATILE_SYSTEM_HANDLE", StringComparison.Ordinal);

    // Only memoized system/definition providers require the shared cache
    // lifecycle proof. Player observation and the live request-handler path
    // have independent ownership and must not be disabled by this gate.
    internal static bool CanAdopt(string provider, bool lifetimeProven) =>
        ByProvider.TryGetValue(provider, out var authorization) &&
        (lifetimeProven || authorization.Provider == "PLAYER" || MustReadLive(authorization));

    internal static HashSet<string> AdmittedGetters(bool lifetimeProven) =>
        Authorized.Where(x => CanAdopt(x.Provider, lifetimeProven))
            .Select(x => x.Getter).ToHashSet(StringComparer.Ordinal);

    internal static IEnumerable<SharedProviderAuthorization> RuntimeProviders =>
        Authorized.Where(x => !x.Provider.Equals("PLAYER", StringComparison.OrdinalIgnoreCase));
}
