using System;
using System.IO;
using System.Linq;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Threading.Tasks;

namespace CodexPacer.Windows;

// This query confirms the complete edit without restarting any collector.
internal static class PreferencesAcknowledgement
{
    private sealed record Reply(string Digest, string ConfigurationJSON, string[] Warnings);
    /// The engine rejects a payload with more keys (EngineShellProjection.maximumPreferenceKeys).
    internal const int KeyLimit = 128;

    internal static JsonObject Payload(DesktopPreferences value)
    {
        // The protocol bounds the number of keys. Keep desktop navigation and island-only choices local.
        var preferences = JsonSerializer.SerializeToNode(value, PreferencesCodec.Json)!.AsObject();
        foreach (string key in new[] { "settingsLayoutTab", "islandHideMode", "islandAlertPopups", "taskAlertSoundName",
            "taskbarMode", "taskbarConfiguration" }) preferences.Remove(key);
        // The compact request carries the configuration itself. Bind its digest to the acknowledgement
        // without sending a second escaped copy through the command pipe.
        if (value.CompactBarConfiguration is { } configuration)
            preferences["compactBarConfiguration"] = Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(configuration)));
        return preferences;
    }

    internal static async Task<DesktopPreferences> ValidateAsync(EngineClient engine, DesktopPreferences value, TimeSpan? timeout = null)
    {
        string json = Payload(value).ToJsonString(PreferencesCodec.Json);
        var snapshot = engine.LatestSnapshot;
        var reply = await engine.QueryAsync<Reply>("validatePreferences", new { shell = new
        {
            preferences = json,
            compact = CompactBarSettings.Request(value, "en", ModuleIds.EnabledBalanceProviders(snapshot),
                value.CompactBarConfiguration == null ? snapshot?.CompactContext : null)
        } }, timeout ?? TimeSpan.FromSeconds(3));
        string expected = Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(json)));
        if (reply.Digest != expected || reply.ConfigurationJSON == null || reply.Warnings == null
            || !reply.Warnings.Order().SequenceEqual(value.WarningKinds.Order())) throw new IOException("Incompatible preference acknowledgement.");
        if (value.CompactBarConfiguration == null && (snapshot == null || !CompactBarSettings.HasLegacy(value))) return value;
        return value.CompactBarConfiguration == reply.ConfigurationJSON ? value :
            value with { CompactBarConfiguration = reply.ConfigurationJSON, WarningKinds = reply.Warnings };
    }
}
