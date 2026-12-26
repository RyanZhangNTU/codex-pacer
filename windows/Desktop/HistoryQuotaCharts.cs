using System;
using System.Collections.Generic;
using System.Linq;
using System.Windows;
using System.Windows.Media;
using static CodexPacer.Windows.HistoryPalette;

namespace CodexPacer.Windows;

internal sealed class HistoryQuotaStrip : HistoryColumns
{
    private readonly HistoryQuotaBar[] rows;
    internal HistoryQuotaStrip(HistoryFormat format, HistoryAllowance allowance, string providerName, HistoryInk? ink = null)
        : this(format, allowance, Bars(format, allowance, providerName, ink: ink)) { }

    private HistoryQuotaStrip(HistoryFormat format, HistoryAllowance allowance, HistoryBar[] bars)
        : base(format, format.Labels.Text("recentHours"), allowance.Bars.Select(b => format.Time(b.Start)).ToArray(),
            bars, HistoryScale.Ticks(Math.Max(4, Maximum(bars))), v => format.Percent(v), 104)
    {
        rows = allowance.Bars;
        AxisLabelWidth = 40;
        Labeled = Enumerable.Range(0, rows.Length).Where(i => format.Date(rows[i].Start) is { Minute: 0 } t && t.Hour % 3 == 0).ToHashSet();
    }

    internal static HistoryBar[] Bars(HistoryFormat format, HistoryAllowance allowance, string providerName,
        bool grouped = false, string? groupId = null, HistoryInk? ink = null)
    {
        string group = grouped ? groupId ?? allowance.Group ?? allowance.Provider : "";
        HistoryInk local = ink ?? (p => p.Service(allowance.Provider));
        HistoryInk other = p => Fade(local(p), .32);
        List<HistoryBar> result = [];
        for (int i = 0; i < allowance.Bars.Length; i++)
        {
            var bar = allowance.Bars[i];
            if (bar.Observed is not double total) continue;
            string key = grouped || bar.Local == null ? providerName : format.Labels.Text("local");
            result.Add(new(i, key, local, bar.Local ?? total, group));
            if (bar.Other is double rest) result.Add(new(i, format.Labels.Text("other"), other, rest, group));
        }
        return result.ToArray();
    }
    protected override string Reading(int index) => Format.Time(rows[index].Start) + "–" +
        Format.Time(rows[index].Start + 900_000) + " " + Format.Percent(rows[index].Observed) +
        (rows[index].Local is double local ? ", " + Labels.Text("shortLocal") + " " + Format.Percent(local) : "") +
        (rows[index].Other is double other ? ", " + Labels.Text("other") + " " + Format.Percent(other) : "");
}

internal sealed class HistoryWindows : HistoryChart
{
    private readonly HistoryWindowUse[] rows;
    private readonly HistoryInk color;
    private readonly string[] days;
    private readonly HashSet<int> firsts;
    protected override int Count => rows.Length;
    internal HistoryWindows(HistoryFormat format, HistoryAllowance allowance, HistoryInk? ink = null)
        : base(format, format.Labels.Text("windows"), 132)
    {
        rows = allowance.Windows; color = ink ?? (p => p.Service(allowance.Provider));
        days = rows.Select(w => format.Label(w.Start, "E")).ToArray();
        firsts = Enumerable.Range(0, Count).Where(i => i == 0 ||
            format.Date(rows[i].Start).Date != format.Date(rows[i - 1].Start).Date).ToHashSet();
    }
    internal static HistoryTaskRange Range(HistoryWindowUse window, long now) =>
        HistoryTaskRange.Span(window.Start, Math.Max(window.Start + 1, Math.Min(window.Reset, now)));

    internal (string Title, string Value, string Note) Readout(int? focus)
    {
        if (focus is not int i || (uint)i >= Count)
            return (Labels.Text("shortUsed"), Format.Count(rows.Count(w => w.ExhaustedAt != null)), "");
        var w = rows[i];
        List<string> details = [];
        if (w.ExhaustedAt is long at) details.Add(Labels.Text("ranOutAt", Format.Time(at)));
        if (w.Local.HasValue) details.Add(Labels.Text("shortLocal") + " " + Format.Percent(w.Local));
        if (w.Other.HasValue) details.Add(Labels.Text("other") + " " + Format.Percent(w.Other));
        if (HistoryCycles.EndKey(w.Ended) is string key) details.Add(Labels.Text(key));
        return (days[i] + " " + Format.Time(w.Start) + "–" + Format.Time(w.Reset), Format.Percent(w.Used), string.Join(" · ", details));
    }
    protected override string Reading(int index)
    {
        var (title, value, note) = Readout(index);
        return title + " " + value + " " + note;
    }
    protected override void Draw(DrawingContext dc)
    {
        Axes(dc, [0, 50, 100], v => Format.Percent(v), top: 18);
        Dates(dc, days, firsts);
        if (Count == 0 || Plot.Width <= 0) return;
        double width = Math.Min(18, .62 * Plot.Width / Count);
        var ink = color(Palette);
        var dim = Fade(ink, .38);
        int spacing = (int)Math.Ceiling(34 * Count / Plot.Width), previous = -spacing;
        for (int i = 0; i < Count; i++)
        {
            var w = rows[i];
            double x = Center(i), y = Y(Plot, w.Used, 0, 100);
            HistoryDrawing.Bar(dc, new(x - width / 2, y, width, Plot.Bottom - y), w.ExhaustedAt.HasValue ? ink : dim);
            if (w.ExhaustedAt is long when && i - previous >= spacing)
            {
                Label(dc, Format.Time(when), x, y - 10);
                previous = i;
            }
        }
    }
}

internal abstract class HistoryCycleChart(HistoryFormat format, HistoryAllowance allowance, string name, double height, HistoryInk? ink)
    : HistoryChart(format, name, height + PlanLine(allowance))
{
    private static double PlanLine(HistoryAllowance series) => series.Cycles.Skip(1).Any(r => r.PlanChanged) ? 14 : 0;
    protected double PlanHeight => PlanLine(allowance);
    protected HistoryCycle[] Rows => allowance.Cycles;
    protected SolidColorBrush Ink => ink?.Invoke(Palette) ?? Palette.Service(allowance.Provider);
    protected override int Count => Rows.Length;
    internal static long Begin(HistoryCycle[] rows, int i) => i > 0 && rows[i].Start < rows[i - 1].Reset
        ? Math.Max(rows[i].Start, rows[i - 1].Last) : rows[i].Start;
    internal static string? EndKey(string? reason) => reason switch
    {
        "plan" => "planChange", "redeemed" => "redeemed", "early" => "earlyReset", _ => null
    };
    protected void PlanChanges(DrawingContext dc, bool weekly = false)
    {
        for (int i = 1; i < Count; i++)
        {
            if (!Rows[i].PlanChanged) continue;
            double x = (Center(i) + Center(i - 1)) / 2;
            Rule(dc, x, 0, x, Plot.Bottom, Palette.Reference, true);
            string label = Labels.Text("planChange");
            bool left = weekly ? i > Count / 2 : x + 4 + Text(label).Width > ActualWidth;
            Label(dc, label, x + (left ? -4 : 4), PlanHeight / 2, left ? TextAlignment.Right : TextAlignment.Left);
        }
    }
}

internal sealed class HistoryCycles(HistoryFormat format, HistoryAllowance allowance, HistoryInk? ink = null)
    : HistoryCycleChart(format, allowance, format.Labels.Text("pastCycles"), 160, ink)
{
    protected override string Reading(int index)
    {
        var row = Rows[index];
        List<string> values = [Format.Day(Begin(Rows, index)), Format.Percent(row.Used)];
        if (row.Projected != null) values.Add(Labels.Text("projected", Format.Percent(row.Projected)));
        if (row.Value.HasValue) values.Add(Format.WholeDollars(row.Value.Value));
        if (row.PlanChanged) values.Add(Labels.Text("planChange"));
        if (EndKey(row.Ended) is string key) values.Add(Labels.Text(key));
        return string.Join(", ", values);
    }
    protected override void Draw(DrawingContext dc)
    {
        bool ended = Rows.Any(r => r.Ended is "redeemed" or "early");
        Axes(dc, [0, 50, 100], v => Format.Percent(v), top: 24 + PlanHeight,
            bottom: ended ? 44 : 32, right: Count > 4 ? 26 : 0);
        PlanChanges(dc);
        if (Count == 0 || Plot.Width == 0) return;
        double slot = Plot.Width / Count, width = Math.Min(28, slot * .8);
        var dim = Fade(Ink, .32);
        string? Ending(int i) => Rows.ElementAtOrDefault(i)?.Ended is string reason && reason != "plan" ? EndKey(reason) : null;
        double DateWidth(int i) => (uint)i >= Count ? 0 : Rows[i].Provisional ? slot : Text(Format.Day(Begin(Rows, i))).Width;
        for (int i = 0; i < Count; i++)
        {
            var row = Rows[i];
            double x = Center(i), y = Y(Plot, row.Used, 0, 100);
            bool projected = row.Projected > row.Used;
            if (projected && row.Projected is double projection)
            {
                double top = Y(Plot, projection, 0, 100);
                HistoryDrawing.Bar(dc, new(x - width / 2, top, width, y - top), dim);
            }
            HistoryDrawing.Bar(dc, new(x - width / 2, y, width, Plot.Bottom - y), row.Interrupted || row.CoverageGap ? dim : Ink);
            Label(dc, Format.Percent(row.Used), x + (projected ? width / 2 + 18 : 0), y - 10);
            double room = row.Provisional ? 2 * slot - Math.Max(DateWidth(i - 1), DateWidth(i + 1)) - 4 : slot;
            Label(dc, row.Provisional ? Labels.Text("cycle") : Format.Day(Begin(Rows, i)), x, Plot.Bottom + 10, maxWidth: Math.Max(slot, room));
            if (row.Value is double value) Label(dc, Format.WholeDollars(value), x, Plot.Bottom + 23, maxWidth: slot);
            if (Ending(i) is string key)
            {
                bool Occupied(int j) => Ending(j) != null || row.Value == null && Rows.ElementAtOrDefault(j)?.Value != null;
                Label(dc, Labels.Text(key), x, Plot.Bottom + (row.Value == null ? 23 : 36), ink: Palette.Warning,
                    maxWidth: Occupied(i - 1) || Occupied(i + 1) ? slot : 2 * slot - 4);
            }
        }
    }
}

internal sealed class HistoryDots : HistoryCycleChart
{
    private readonly double[] ticks;
    internal HistoryDots(HistoryFormat format, HistoryAllowance allowance, HistoryInk? ink = null)
        : base(format, allowance, format.Labels.Text("point"), 154, ink)
    {
        ticks = HistoryScale.Ticks(Rows.Select(r => Math.Max((r.ApiDollars ?? 0) / 100,
            r.Observations.Select(o => o.DollarsPerPoint).DefaultIfEmpty().Max())).DefaultIfEmpty().Max());
    }
    protected override string Reading(int index)
    {
        var row = Rows[index];
        return Format.Day(Begin(Rows, index)) + ", " + Format.Dollars(row.ApiDollars / 100) + ", " +
            Labels.Text("confidence", Format.Count(row.Support)) + (row.PlanChanged ? ", " + Labels.Text("planChange") : "");
    }
    protected override void Draw(DrawingContext dc)
    {
        double top = ticks[^1];
        int decimals = HistoryScale.Decimals(ticks);
        Axes(dc, ticks, v => top >= 10 ? Format.WholeDollars(v) : "$" + Format.Number(v, decimals), top: 16 + PlanHeight);
        PlanChanges(dc, weekly: true);
        if (Count == 0) return;
        double width = Plot.Width / Count;
        var included = HistoryDrawing.Stroke(Palette.Card, .8);
        var line = HistoryDrawing.Stroke(Ink, 2);
        var gray = Palette.HighContrast ? Palette.Highlight : Brushes.Gray;
        var faint = Fade(gray, .18);
        var other = Fade(gray, .5);
        for (int i = 0; i < Count; i++)
        {
            var row = Rows[i];
            double x = Plot.Left + i * width;
            long begin = Begin(Rows, i);
            Label(dc, Format.Day(begin), x, Plot.Bottom + 12, TextAlignment.Left, maxWidth: width);
            if (row.ApiDollars is double cap)
            {
                double y = Y(Plot, cap / 100, 0, top);
                dc.DrawLine(line, new(x, y), new(x + width, y));
            }
            foreach (var dot in row.Observations)
            {
                double fraction = Math.Clamp((double)(dot.At - begin) / Math.Max(1, row.Reset - begin), 0, 1);
                bool low = dot.DollarsPerPoint < top * .02;
                double r = dot.Included ? 3 : low ? 1 : 1.75;
                dc.DrawEllipse(dot.Included ? Ink : low ? faint : other, dot.Included ? included : null,
                    new(x + fraction * width, Y(Plot, dot.DollarsPerPoint, 0, top)), r, r);
            }
        }
    }
}
