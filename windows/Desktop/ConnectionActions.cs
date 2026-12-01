using System.Linq;

namespace CodexPacer.Windows;

internal sealed record RemoteSetupRetry(string SourceID, string Context);
internal sealed record SourceQuotaRead(string Provider, string SourceID);

internal static class ConnectionActions
{
    // Reuse the connection's setup context so a click already in the pipe
    // cannot move to a new route before the engine processes its activity ID.
    internal static string? StopSourceContext(string activityID, EngineSnapshot? rendered, EngineSnapshot? current)
    {
        int end = activityID.LastIndexOf(':');
        if (end <= 0) return null;
        string source = activityID[..end];
        var bound = rendered?.ClaudeRemoteSetups?.FirstOrDefault(row => row.SourceID == source);
        return bound != null && current?.ClaudeRemoteSetups?.Any(row => row.SourceID == source && row.Context == bound.Context) == true ? bound.Context : null;
    }

    internal static RemoteSetupRetry? SetupRetry(EngineSnapshot? snapshot, ConnectionModule module, string context)
    {
        if (!module.RetrySetup || module.Provider != "claude" || snapshot?.Connections == null) return null;
        bool visible = snapshot.Connections.Hosts.SelectMany(host => host.Modules).Any(current => current.Id == module.Id && current.RetrySetup);
        var setup = snapshot.ClaudeRemoteSetups?.FirstOrDefault(row => row.SourceID == module.Key);
        return visible && setup is { CanRetry: true, InFlight: false } && setup.Context == context ? new(module.Key, context) : null;
    }
    internal static SourceQuotaRead? ReadQuota(EngineSnapshot? snapshot, ConnectionModule module)
        => module.ReadsQuota && snapshot?.Connections?.Hosts.SelectMany(host => host.Modules)
            .Any(current => current.Id == module.Id && current.ReadsQuota) == true ? new(module.Provider, module.Key) : null;
}
