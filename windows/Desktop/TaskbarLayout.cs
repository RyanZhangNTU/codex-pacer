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

    internal static bool Busy(EngineHeader? header) =>
        header is { ActiveCount: > 0 } or { Attention: not null } or { Ending: not null };

    // Without a projection every placed quota is eligible. Visibility never changes the set of UIDs.
    internal static TaskbarIcon[] Icons(CompactBarSettings? settings, EngineHeader? header = null, bool hasWarning = false,
        IReadOnlySet<string>? visibleQuotaIds = null) => Icons(settings, header, hasWarning, visibleQuotaIds, out _);

    internal static TaskbarIcon[] Icons(CompactBarSettings? settings, EngineHeader? header, bool hasWarning,
        IReadOnlySet<string>? visibleQuotaIds, out string? primaryQuota)
    {
        string[] ids = settings == null ? [] : settings.Leading.Concat(settings.Trailing).ToArray();
        var quotas = ids.Where(id => QuotaId(id, out _) && settings!.Quotas.ContainsKey(id)).Distinct(StringComparer.OrdinalIgnoreCase).ToArray();
        bool activity = ids.Contains("activity"), dot = hasWarning && ids.Contains("warnings");
        bool separate = settings?.SeparateIcons == true;
        string? quota = separate || visibleQuotaIds == null ? quotas.FirstOrDefault() : quotas.FirstOrDefault(visibleQuotaIds.Contains);
        // The editor keeps the idle quota selectable even when activity takes its place.
        primaryQuota = separate && activity ? null : quota ?? quotas.FirstOrDefault();
        var first = activity && (separate || Busy(header) || quota == null)
            ? new TaskbarIcon(PrimaryUid, TaskbarFaceKind.Activity, "activity", dot)
            : new TaskbarIcon(PrimaryUid, quota == null ? TaskbarFaceKind.Logo : TaskbarFaceKind.Quota, quota, dot);
        if (!separate) return [first];

        var extras = quotas.Skip(activity ? 0 : 1);
        var used = new HashSet<uint> { 0, PrimaryUid };
        var assigned = new Dictionary<string, uint>(StringComparer.OrdinalIgnoreCase);
        // Version 4 callbacks carry only 16 bits of the ID. Resolve collisions in UUID order.
        foreach (string id in extras.OrderBy(id => id, StringComparer.OrdinalIgnoreCase))
        {
            QuotaId(id, out var uuid);
            uint hash = 2166136261;
            foreach (char digit in uuid.ToString("D")) hash = unchecked((hash ^ digit) * 16777619);
            uint uid = hash & 0xffff;
            while (!used.Add(uid)) uid = (uid + 1) & 0xffff;
            assigned.Add(id, uid);
        }
        return [first, .. extras.Select(id => new TaskbarIcon(assigned[id], TaskbarFaceKind.Quota, id))];
    }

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
