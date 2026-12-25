using System;
using System.Collections.Generic;
using System.Linq;
using System.Windows;
using System.Windows.Input;
using System.Windows.Media;
using static CodexPacer.Windows.HistoryPalette;

namespace CodexPacer.Windows;

internal sealed record HistoryHeatRow(string Label, int Weekday, bool Current = false);

internal sealed class HistoryHeatMap : HistoryChart
{
    private readonly HistoryHeatRow[] rows;
    private readonly double?[] values;
    private readonly double peak;
    private readonly HistoryInk tint;
    private readonly Func<double, string> reading;
    private const double Left = 56, Pitch = 20;
    protected override int Count => rows.Length * 24;
    protected override int Index(int position) => rows[position / 24].Weekday * 24 + position % 24;
    protected override int Position(int index) => index < 0 ? -1 : Array.FindIndex(rows, r => r.Weekday == index / 24) * 24 + index % 24;
    protected override int Move(int position, Key key) => key switch
    {
        Key.Up => position >= 24 ? position - 24 : position,
        Key.Down => position + 24 < Count ? position + 24 : position,
        _ => base.Move(position, key)
    };

    internal HistoryHeatMap(HistoryFormat format, HistoryHeatRow[] rows, double?[] values, HistoryInk tint, Func<double, string> reading)
        : base(format, format.Labels.Text("hour"), rows.Length * Pitch + 18)
    {
        this.rows = rows; this.values = values; this.tint = tint; this.reading = reading;
        peak = values.Max() ?? 0;
    }

    internal static HistoryHeatRow[] Rows(HistoryOverview overview, HistoryFormat format)
    {
        var axis = new HistoryStatsAxis(overview, format);
        static int Weekday(DateTime date) => ((int)date.DayOfWeek + 6) % 7;
        if (overview.Period == "week")
            return overview.Bins.Select((bin, i) => new HistoryHeatRow(axis.Labels[i], Weekday(format.Date(bin.Start)), axis.Current == i)).ToArray();
        int weekday = Weekday(format.Date(overview.Start));
        return Enumerable.Range(0, 7).Select(i => new HistoryHeatRow(format.Label(format.Midnight(overview.Start, i - weekday), "E"), i)).ToArray();
    }

    internal static double Shade(double value, double peak) => value > 0 && peak > 0 ? .2 + .8 * Math.Sqrt(value / peak) : 0;
    internal static HistoryInk[] Shades(HistoryInk tint) => new[] { 0, .05, .25, .55, 1 }.Select<double, HistoryInk>(v =>
        p => v == 0 ? p.Fill : Fade(tint(p), Shade(v, 1))).ToArray();
    internal override int? Hit(Point point)
    {
        if (!Plot.Contains(point) || Plot.Width <= 0 || point.X >= Plot.Right || point.Y >= Plot.Bottom) return null;
        int index = Index((int)(point.Y / Pitch) * 24 + (int)((point.X - Left) * 24 / Plot.Width));
        return (uint)index < values.Length ? index : null;
    }
    protected override bool CanPick(int index) => values.ElementAtOrDefault(index) > 0;
    protected override string Reading(int index) => Format.SlotLabel(index) + " " +
        (values.ElementAtOrDefault(index) is double n ? reading(n) : "—");
    protected override void Draw(DrawingContext dc)
    {
        Plot = new(Left, 0, Math.Max(0, ActualWidth - Left), Pitch * rows.Length);
        double cell = Plot.Width / 24;
        if (cell < 2) return;
        var ink = tint(Palette);
        var rim = HistoryDrawing.Stroke(Palette.Primary, 1.5);
        for (int r = 0; r < rows.Length; r++)
        {
            var row = rows[r];
            Label(dc, row.Label, 0, (r + .5) * Pitch, TextAlignment.Left, row.Current ? Palette.Primary : Palette.Secondary, row.Current, Left - 3);
            for (int hour = 0; hour < 24; hour++)
            {
                int index = row.Weekday * 24 + hour;
                double alpha = Shade(values.ElementAtOrDefault(index) ?? 0, peak);
                dc.DrawRoundedRectangle(alpha == 0 ? Palette.Fill : Fade(ink, alpha), FocusedIndex == index ? rim : null,
                    new(Left + cell * hour + 1, r * Pitch + 1, cell - 2, Pitch - 2), 3.5, 3.5);
            }
        }
        for (int hour = 0; hour < 24; hour += 3)
            Label(dc, $"{hour:00}:00", Left + hour * cell + 1, Plot.Bottom + 10, TextAlignment.Left);
    }
}

internal sealed class HistoryActivityGrid : HistoryChart
{
    private const double Left = 34, Top = 16;
    private readonly double pitch;
    private readonly int first, weeks;
    private readonly HistoryActivity activity;
    private readonly int[] indices;
    private readonly long[] dates, steps;
    private readonly HashSet<int> marked;
    private static readonly double[] Opacities = [0, .28, .5, .74, 1];
    internal static HistoryInk[] Shades => Opacities.Select<double, HistoryInk>(v => p => v == 0 ? p.Fill : Fade(p.Amount, v)).ToArray();

    internal HistoryActivityGrid(HistoryFormat format, HistoryActivity activity, bool fills = false)
        : base(format, format.Labels.Text("activity"), 114)
    {
        this.activity = activity;
        weeks = Weeks(activity);
        first = 53 - weeks;
        pitch = fills && weeks <= 15 ? 17 : 14;
        Height = Top + 7 * pitch;
        steps = Steps(activity.Days);
        dates = Enumerable.Range(0, 371).Select(i => format.Midnight(activity.Start, i)).ToArray();
        indices = Enumerable.Range(first * 7, weeks * 7).Where(i => activity.Days.ElementAtOrDefault(i) != null).ToArray();
        marked = indices.Where(i => activity.Highlight is [var start, var end] && dates[i] >= start && dates[i] < end).ToHashSet();
    }
    internal static int Weeks(HistoryActivity activity) =>
        53 - Math.Min(41, Math.Max(0, Array.FindIndex(activity.Days, value => value > 0)) / 7);
    internal static long[] Steps(long?[] values)
    {
        var active = values.OfType<long>().Where(v => v > 0).Order().ToArray();
        return active.Length == 0 ? [] : [active[active.Length / 4], active[active.Length / 2], active[3 * active.Length / 4]];
    }
    internal static double Shade(long value, long[] thresholds) => value <= 0 ? 0 : Opacities[1 + thresholds.Count(s => value > s)];
    internal long DateAt(int index) => dates[index];
    protected override int Count => indices.Length;
    protected override int Index(int position) => indices[position];
    protected override int Position(int index) => Array.BinarySearch(indices, index);
    protected override int Move(int position, Key key)
    {
        int next = Position(indices[position] + (key switch { Key.Left => -7, Key.Right => 7, Key.Up => -1, _ => 1 }));
        return next < 0 ? position : next;
    }
    internal override int? Hit(Point point)
    {
        if (!Plot.Contains(point) || Plot.Width <= 0 || point.X >= Plot.Right || point.Y >= Plot.Bottom) return null;
        int i = (first + (int)((point.X - Left) * weeks / Plot.Width)) * 7 + (int)((point.Y - Top) / pitch);
        return Position(i) >= 0 ? i : null;
    }
    protected override bool CanPick(int index) => activity.Days[index] > 0;
    protected override string Summary => Labels.Text("activeDays") + " " + Labels.Text("days", Format.Count(activity.ActiveDays));
    protected override string Reading(int index) => Format.Label(dates[index], "MMMdE") + "  " +
        (activity.Days[index] is > 0 ? Format.Duration(activity.Days[index].GetValueOrDefault()) : Labels.Text("noTasks"));

    protected override void Draw(DrawingContext dc)
    {
        double cell = Math.Max(0, Math.Min(pitch, (ActualWidth - Left) / weeks));
        Plot = new(Left, Top, cell * weeks, 7 * pitch);
        if (cell <= 2) return;
        var shades = Shades.Select(s => s(Palette)).ToArray();
        var outline = Fade(Palette.Primary, Palette.HighContrast ? 1 : .42);
        foreach (int i in indices)
        {
            var r = new Rect(Left + (i / 7 - first) * cell, Top + i % 7 * pitch, cell, pitch);
            var inner = Rect.Inflate(r, -1, -1);
            long value = activity.Days[i] ?? 0;
            var fill = shades[Array.IndexOf(Opacities, Shade(value, steps))];
            dc.DrawRoundedRectangle(fill, FocusedIndex == i ? HistoryDrawing.Stroke(Palette.Primary, 1.5) : null, inner, 3, 3);
            if (!marked.Contains(i)) continue;
            if (i % 7 == 0 || !marked.Contains(i - 1)) Rule(dc, r.Left, r.Top, r.Right, r.Top, outline);
            if (i % 7 == 6 || !marked.Contains(i + 1)) Rule(dc, r.Left, r.Bottom, r.Right, r.Bottom, outline);
            if (!marked.Contains(i - 7)) Rule(dc, r.Left, r.Top, r.Left, r.Bottom, outline);
            if (!marked.Contains(i + 7)) Rule(dc, r.Right, r.Top, r.Right, r.Bottom, outline);
        }
        int last = -1;
        for (int week = first; week < 53; week++)
        {
            long sunday = dates[week * 7 + 6];
            int month = Format.Date(sunday).Month;
            if (month == last) continue;
            if (last != -1 || Format.Date(dates[week * 7]).Day <= 14)
                Label(dc, Format.Label(sunday, "MMM"), Left + (week - first) * cell + 1, 6, TextAlignment.Left);
            last = month;
        }
        for (int day = 0; day < 7; day += 2)
            Label(dc, Format.Label(dates[day], "E"), 0, Top + (day + .5) * pitch, TextAlignment.Left);
    }
}

internal sealed record HistorySplitPart(string Key, long Duration, HistoryInk Color);
internal sealed class HistorySplitBar : HistoryChart
{
    internal HistorySplitPart[] Parts { get; private set; }
    private Rect[] boxes = [];
    protected override int Count => Parts.Length;
    internal HistorySplitBar(HistoryFormat format, HistoryTimeSplit split, string provider)
        : base(format, format.Labels.Text("split"), 10)
        => Parts = PartsFor(split, provider);
    private static HistorySplitPart[] PartsFor(HistoryTimeSplit split, string provider)
    {
        var reply = split.Reply;
        HistoryInk tint = p => p.Service(provider);
        HistorySplitPart[] parts =
        [
            new("model", reply.Model, tint), new("generating", reply.Generation, tint),
            new("firstShort", reply.FirstOutput, p => Fade(tint(p), .45)), new("toolCount", split.Tools, p => p.Tool),
            new("subagents", split.Subagents, tint), new("waitShort", split.BackgroundWait, p => p.Background),
            new("uncategorized", split.Other, p => Fade(p.Primary, .14))
        ];
        return parts.Where(part => part.Duration > 0 && part.Duration * 200 >= split.Total).ToArray();
    }
    protected override string Reading(int index) => Labels.Text(Parts[index].Key) + " " + Format.Duration(Parts[index].Duration);
    internal void UpdateSplit(HistoryTimeSplit split, string provider)
    {
        string? selected = FocusedIndex is int i ? Parts[i].Key : null;
        SetFocus(null);
        Parts = PartsFor(split, provider);
        boxes = [];
        if (selected != null) SetFocus(Array.FindIndex(Parts, p => p.Key == selected));
        InvalidateVisual();
    }
    protected override string Summary => string.Join(", ", Enumerable.Range(0, Count).Select(Reading));
    internal override int? Hit(Point point)
    {
        int i = Array.FindIndex(boxes, box => box.Contains(point));
        return i >= 0 ? i : null;
    }
    protected override void Draw(DrawingContext dc)
    {
        double total = Parts.Sum(p => p.Duration), x = 0;
        boxes = new Rect[Count];
        dc.PushClip(new RectangleGeometry(Plot, 4, 4));
        for (int i = 0; i < Count; i++)
        {
            var part = Parts[i];
            double width = Math.Max(1, (ActualWidth - 2 * (Count - 1)) * part.Duration / total);
            var box = boxes[i] = new(x, 0, width, ActualHeight);
            if (part.Key == "subagents") HistoryDrawing.Hatch(dc, box, part.Color(Palette));
            else dc.DrawRectangle(part.Color(Palette), null, box);
            if (FocusedIndex == i) dc.DrawRectangle(null, HistoryDrawing.Stroke(Palette.Primary, 2), box);
            x += width + 2;
        }
        dc.Pop();
    }
}
