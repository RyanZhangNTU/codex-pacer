using System;
using System.Collections.Generic;
using System.Linq;
using System.Text.Json.Nodes;

namespace CodexPacer.Windows;

internal enum TaskbarFaceKind { Logo, Activity, Quota }
internal sealed record TaskbarIcon(uint Uid, TaskbarFaceKind Face, string? ComponentId, bool WarningDot = false);

internal static class TaskbarLayout
{
    internal const uint PrimaryUid = 1;
    internal static bool Allowed(string id) => id is "activity" or "warnings" || QuotaId(id, out _);
    private static bool QuotaId(string id, out Guid uuid) =>
        Guid.TryParseExact(id.StartsWith("quota:", StringComparison.Ordinal) ? id.AsSpan(6) : default, "D", out uuid);

    internal static TaskbarIcon[] Icons(CompactBarSettings? settings, bool showsActivity = false, bool hasWarning = false)
    {
        string[] ids = settings == null ? [] : settings.Leading.Concat(settings.Trailing).ToArray();
        var quotas = ids.Where(id => QuotaId(id, out _) && settings!.Quotas.ContainsKey(id)).Distinct(StringComparer.OrdinalIgnoreCase).ToArray();
        bool activity = showsActivity && ids.Contains("activity");
        var first = new TaskbarIcon(PrimaryUid, activity ? TaskbarFaceKind.Activity : quotas.Length > 0 ? TaskbarFaceKind.Quota : TaskbarFaceKind.Logo,
            activity ? "activity" : quotas.FirstOrDefault(), hasWarning && ids.Contains("warnings"));
        var used = new HashSet<uint> { 0, PrimaryUid };
        var assigned = new Dictionary<string, uint>(StringComparer.OrdinalIgnoreCase);
        // Version 4 callbacks carry only 16 bits of the ID. Resolve collisions in UUID order.
        foreach (string id in quotas.Skip(1).OrderBy(id => id, StringComparer.OrdinalIgnoreCase))
        {
            QuotaId(id, out var uuid);
            uint hash = 2166136261;
            foreach (char digit in uuid.ToString("D")) hash = unchecked((hash ^ digit) * 16777619);
            uint uid = hash & 0xffff;
            while (!used.Add(uid)) uid = (uid + 1) & 0xffff;
            assigned.Add(id, uid);
        }
        return [first, .. quotas.Skip(1).Select(id => new TaskbarIcon(assigned[id], TaskbarFaceKind.Quota, id))];
    }

    internal static TaskbarIcon[] Icons(CompactBarSettings? settings, EngineHeader? header, bool hasWarning) =>
        Icons(settings, header is { ActiveCount: > 0 } or { Attention: not null } or { Ending: not null }, hasWarning);

    /// A saved taskbar layout keeps only what a tray icon can draw. The default comes from Core's
    /// menu bar default (`NativeCompactBar` asks the engine with the taskbar flag).
    internal static string FilterConfiguration(string json)
    {
        var root = JsonNode.Parse(json)!.AsObject();
        var quotas = root["quotas"]!.AsObject();
        var kept = new HashSet<string>(StringComparer.Ordinal);
        bool changed = false;
        foreach (string lane in new[] { "leading", "trailing" })
        {
            var items = root[lane]!.AsArray();
            for (int index = 0; index < items.Count;)
            {
                string id = items[index]!.GetValue<string>();
                if (Allowed(id) && (!QuotaId(id, out _) || quotas.ContainsKey(id) && kept.Add(id)))
                    index++;
                else { items.RemoveAt(index); changed = true; }
            }
        }
        foreach (string id in quotas.Select(item => item.Key).Where(id => !kept.Contains(id)).ToArray())
        { quotas.Remove(id); changed = true; }
        return changed ? root.ToJsonString() : json;
    }

    /// A second read asks Core for missing rings without changing the saved Show choice.
    internal static string RingConfiguration(string json)
    {
        var root = JsonNode.Parse(json)!.AsObject();
        foreach (var (_, quota) in root["quotas"]!.AsObject())
            if (quota?["show"]?.GetValue<string>() == "numberOnly") quota["show"] = "ringAndNumber";
        return root.ToJsonString();
    }
}
