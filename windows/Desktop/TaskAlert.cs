using System;
using System.Collections.Generic;
using System.Linq;
using System.Windows.Media;

namespace CodexPacer.Windows;

internal sealed record TaskAlertItem(EngineTaskRow Row, string Kind, string Detail, double Date)
{
    internal static TaskAlertItem? Resolve(EngineNotice notice, EngineSnapshot snapshot, UiText ui)
    {
        if (notice.Kind is not ("completed" or "interrupted" or "waitingForInput") || notice.TaskRowId == null) return null;
        var row = snapshot.Presentation?.Rows.FirstOrDefault(row => row.Id == notice.TaskRowId);
        if (row == null || row.ParentID != null || row.ModeTag != null ||
            snapshot.Tasks.Any(task => task.Id == row.Id && task.ParentThreadId != null)) return null;
        var date = notice.AlertDate ?? snapshot.CapturedAt;
        if (notice.Kind == "waitingForInput")
        {
            var request = snapshot.Requests.FirstOrDefault(r => r.ActivityId == row.Id &&
                (notice.RequestID != null ? r.Id == notice.RequestID : notice.Id == "request:" + r.Id));
            if (notice.RequestID != null && request == null) return null;
            var label = request?.Label ?? ui.Text("attention." + (row.Attention ?? (row.Symbol == "hand.raised" ? "approval" : "input")));
            return new(row, "waiting", label, request?.DetectedAt ?? date);
        }
        if (row.Failed || notice.Kind == "interrupted")
            return new(row, "interrupted", ui.Text(row.Failed ? "activity.failed" : "island_alert.interrupted"), date);
        string duration = notice.TurnTime is { Length: > 0 } time ? ui.Text("island_alert.duration").Replace("%@", time) : "";
        return new(row, "completed", duration, date);
    }
}

internal sealed class TaskAlert
{
    internal IReadOnlyList<TaskAlertItem> Items { get; }
    internal TaskAlertItem Latest => Items[^1];
    internal string Title { get; }
    internal string Detail { get; }
    internal string Trailing { get; }
    internal string Announcement { get; }
    internal string Model => Items.Count == 1 ? Latest.Row.Model : "";

    internal TaskAlert(TaskAlert? previous, IEnumerable<TaskAlertItem> arrivals, UiText ui)
    {
        Items = (previous?.Items ?? []).Concat(arrivals.OrderBy(item => item.Date))
            .Reverse().DistinctBy(item => item.Row.Id).Reverse().ToArray();
        bool single = Items.Count == 1;
        string kind = Items.All(item => item.Kind == Latest.Kind) ? Latest.Kind : "mixed";
        Title = single ? Latest.Row.Title : ui.Text("island_alert.count." + kind).Replace("%ld", Items.Count.ToString());
        Detail = single ? Latest.Kind == "completed" ? Latest.Detail : "" : string.Join(" · ", Items.Reverse().Select(item => item.Row.Title));
        Trailing = single && Latest.Kind != "completed" ? Latest.Detail : ui.Text("island_alert." + Latest.Kind);
        var parts = new List<string>();
        foreach (string part in new[] { Title, Model, Detail, Trailing })
            if (part.Length > 0 && parts.LastOrDefault() != part) parts.Add(part);
        Announcement = string.Join(", ", parts);
    }

    internal Color Tint(bool light) => Latest.Kind switch
    {
        "completed" => light ? Color.FromRgb(0x13, 0x90, 0x6F) : Color.FromRgb(0x5F, 0xD0, 0xB0),
        "interrupted" => light ? Color.FromRgb(0xC2, 0x45, 0x3A) : Color.FromRgb(0xFF, 0x8A, 0x7A),
        _ => light ? Color.FromRgb(0xB5, 0x69, 0x0F) : Color.FromRgb(0xF0, 0xB2, 0x60)
    };
}
