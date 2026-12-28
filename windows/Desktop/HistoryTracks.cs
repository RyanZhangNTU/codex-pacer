using System;
using System.Collections.Generic;
using System.Linq;
using System.Windows;
using System.Windows.Input;
using System.Windows.Media;
using static CodexPacer.Windows.HistoryPalette;
using static CodexPacer.Windows.HistoryTrackLayout;

namespace CodexPacer.Windows;

internal sealed class HistoryTimeline : HistoryTracks
{
    internal HistoryTimeline(HistoryFormat format, HistoryTaskPage page, HistoryMessage? zoom = null,
        int? selection = null, IReadOnlyDictionary<string, string>? commands = null)
        : base(format, page, null, zoom, selection, commands) { }
}

internal sealed class HistoryLiveChart : HistoryTracks
{
    internal HistoryLiveChart(HistoryFormat format, HistoryTaskPage page, long now, IReadOnlyDictionary<string, string>? commands = null)
        : base(format, page, now, null, null, commands) { }

    // The page supplies its visible clock, shared with the elapsed-time labels.
    internal void Advance(long now)
    {
        if (now != End) SetWindow(now);
    }
}

internal abstract class HistoryTracks : HistoryChart
{
    private HistoryTaskPage page;
    private HistoryLiveTask? live;
    private HistoryAgent? focused;
    private IReadOnlyDictionary<string, string>? commands;
    private int? selection;
    private HistoryAgentStack stack = new([]);
    private HistorySpeedScale speed = new([]);
    private HistoryLane[] lanes = [];
    private HistoryAgent[] agents = [];
    private HistoryTimelineSample[] samples = [];
    private HistoryTrackBand[] bands = [];
    private double[] outputTicks = [];
    private HistoryTimelineSample[] contexts = [];
    private bool Live => live != null;
    private SolidColorBrush Tint => Palette.Service(page.Task.Provider);
    protected override int Count => samples.Length + agents.Length;
    internal long Start { get; private set; }
    internal long End { get; private set; }
    internal Action<string>? PickAgent { get; set; }
    // The request offset is zero-based even though the label is one-based.
    internal Action<int>? PickRequest { get; set; }
    protected override bool Interactive => base.Interactive || PickAgent != null || PickRequest != null;
    internal HistoryTimelineSample? RequestAt(int index) => samples.ElementAtOrDefault(index);
    internal HistoryAgent? AgentAt(int index) => agents.ElementAtOrDefault(index - samples.Length);
    internal IReadOnlyList<HistoryTimelineSample> Samples => samples;
    internal IReadOnlyList<HistoryLane> Lanes => lanes;

    internal void UpdatePage(HistoryTaskPage next, IReadOnlyDictionary<string, string>? text,
        HistoryMessage? zoom = null, int? selected = null, long? now = null)
    {
        if (page.Focus != next.Focus && !Live) SetFocus(null);
        page = next;
        commands = text;
        selection = selected;
        live = now == null ? null : next.Live;
        focused = Live ? null : page.Agents.FirstOrDefault(a => a.Id == page.Focus);
        Start = zoom?.At ?? focused?.Start ?? page.Task.Start;
        SetWindow(now ?? zoom?.End ?? focused?.Last ?? page.Task.Last);
    }

    protected HistoryTracks(HistoryFormat format, HistoryTaskPage page, long? now, HistoryMessage? zoom,
        int? selection, IReadOnlyDictionary<string, string>? commands)
        : base(format, format.Labels.Text(now == null ? "timeline" : "live"), 0)
    {
        this.page = page;
        this.selection = selection;
        this.commands = commands;
        live = now == null ? null : page.Live ?? throw new ArgumentException("A live chart needs a live task.", nameof(page));
        focused = Live ? null : page.Agents.FirstOrDefault(a => a.Id == page.Focus);
        Start = zoom?.At ?? focused?.Start ?? page.Task.Start;
        SetWindow(now ?? zoom?.End ?? focused?.Last ?? page.Task.Last);
    }

    protected void SetWindow(long end)
    {
        int? request = FocusedIndex is int selected ? RequestAt(selected)?.Number : null;
        string? agent = FocusedIndex is int index ? AgentAt(index)?.Id : null;
        SetFocus(null);
        if (live != null) Start = end - HistoryTrackLayout.Window(live.TurnStart, end);
        End = Math.Max(Start + 1, end);
        samples = (live?.Timeline ?? page.Timeline).Where(s => Live
            ? s.Start <= End && (s.End >= Start || s.CompactionAt >= Start)
            : s.Start < End && s.End >= Start).ToArray();
        lanes = (live?.Lanes ?? page.Lanes).Where(l => l.Start <= End && (l.End >= Start || Live && l.Open == true)
            && (!Live || l.Kind != "user")).ToArray();
        agents = page.Agents.Where(a => !a.Main && a.Start <= End && (a.Last >= Start || Live && a.Result == "running")).ToArray();
        stack = new(Live ? agents : page.Agents);
        bands = Bands(Rows(lanes, samples, page.Agents.Length > 0, focused != null, Live), stack.Height, Live);
        Height = bands[^1].Bottom + 22;
        speed = new(samples);
        long peak = samples.Select(s => s.Output).DefaultIfEmpty().Max();
        outputTicks = peak > 0 ? HistoryScale.Ticks(peak) : [];
        contexts = samples.Where(r => r.ContextPercent != null && r.Read + r.Write + r.Input > 0).ToArray();
        if (request != null) SetFocus(Array.FindIndex(samples, s => s.Number == request));
        if (agent != null)
        {
            int found = Array.FindIndex(agents, a => a.Id == agent);
            if (found >= 0) SetFocus(found + samples.Length);
        }
        InvalidateVisual();
    }

    protected override int Move(int position, Key key)
    {
        if (key == Key.Down && position < samples.Length && agents.Length > 0) return samples.Length;
        if (key == Key.Up && position >= samples.Length && samples.Length > 0) return 0;
        return base.Move(position, key);
    }

    protected override void Activate()
    {
        if (FocusedIndex is not int i) return;
        if (RequestAt(i) is { } request) PickRequest?.Invoke(request.Number - 1);
        else if (AgentAt(i) is { } agent) PickAgent?.Invoke(agent.Id);
        base.Activate();
    }

    internal string Readout(HistoryTimelineSample sample, bool rate = true)
    {
        List<string> parts = [Format.Time(sample.Start, true)];
        if (rate && sample.Rate != null) parts.Add(Format.Rate(sample.Rate));
        parts.Add(Labels.Text("output") + " " + Format.Tokens(sample.Output));
        if (sample.ContextPercent.HasValue) parts.Add(Labels.Text("context") + " " + Format.Percent(sample.ContextPercent));
        return string.Join(" · ", parts);
    }
    protected override string Reading(int index)
    {
        if (RequestAt(index) is { } request) return Labels.Text("request") + " " + Format.Count(request.Number) + ", " + Readout(request);
        var agent = agents[index - samples.Length];
        return Labels.Text("agentFallback", Format.Count(Array.IndexOf(page.Agents.Where(a => !a.Main).ToArray(), agent) + 1)) +
            ", " + Format.Time(agent.Start, true) + "–" + Format.Time(agent.Last, true) + ", " + Format.Rate(agent.Rate);
    }
    protected override string Summary => samples.Length > 0 ? Readout(Live ? samples[^1] : samples[0]) : Labels.Text("liveEmpty");
    private double X(long at) => Plot.Left + Plot.Width * Math.Clamp((double)(at - Start) / (End - Start), 0, 1);
    private long Until(HistoryAgent a) => Live && a.Result == "running" ? End : a.Last;
    private long Until(HistoryLane l) => Live && l.Open == true ? End : l.End;

    internal override int? Hit(Point point)
    {
        if (Plot.Width <= 0 || !Plot.Contains(point)) return null;
        var row = bands.FirstOrDefault(b => b.Row == HistoryTrack.Agents);
        if (row != null && point.Y >= row.Top - 2 && point.Y <= row.Bottom + 2)
        {
            int slot = stack.Slot(point.Y - row.Top), distance = int.MaxValue;
            int? best = null;
            for (int i = 0; i < agents.Length; i++)
            {
                var a = agents[i];
                double x = X(a.Start);
                if (point.X < x - 4 || point.X > Math.Max(x + 2, X(Until(a))) + 4) continue;
                int d = Math.Abs(stack.Slots[a.Id] - slot);
                if (d < distance) { distance = d; best = i + samples.Length; }
            }
            return best;
        }
        return Nearest(samples, Start + (long)((point.X - Plot.Left) / Plot.Width * (End - Start)));
    }

    private string RowName(HistoryTrack row) => Labels.Text(row switch
    {
        HistoryTrack.User => focused == null ? "user" : "mainLane", HistoryTrack.Model => "model",
        HistoryTrack.Tools => "toolCount", HistoryTrack.Background => "background", HistoryTrack.Agents => "subagents",
        HistoryTrack.Speed => "speed", HistoryTrack.Context => "context", _ => "output"
    });

    protected override void Draw(DrawingContext dc)
    {
        const double left = 62 + 54;
        Plot = new(left, 0, Math.Max(0, ActualWidth - left - 2), bands[^1].Bottom);
        if (Plot.Width < 4) return;
        foreach (var band in bands)
        {
            Label(dc, RowName(band.Row), 0, band.Top + band.Height / 2, TextAlignment.Left, maxWidth: Lane(band.Row) ? left - 6 : 61);
            if (Lane(band.Row))
                dc.DrawRoundedRectangle(Palette.Fill, null, new(left, band.Top, Plot.Width, band.Height), 4, 4);
        }
        double under = Plot.Bottom + 13;
        var times = HistoryScale.Times(Start, End, Math.Max(2, (int)(Plot.Width / 74)), Format);
        foreach (long time in times.Marks)
        {
            double x = X(time);
            Rule(dc, x, 0, x, Plot.Bottom, Palette.Grid);
            if (!Live || x < Plot.Right - 44)
                Label(dc, times.Label(time), x, under, x < left + 16 ? TextAlignment.Left :
                    x > Plot.Right - 16 ? TextAlignment.Right : TextAlignment.Center);
        }
        if (Live) Label(dc, Labels.Text("liveNowMark"), Plot.Right, under, TextAlignment.Right, Palette.Primary);

        int chosen = FocusedIndex ?? Array.FindIndex(samples, s => s.Number == selection);
        double scale = 1 / Pixel;
        int PixelAt(long at) => (int)Math.Floor(X(at) * scale);
        int[] merged = Merge(samples, s => PixelAt(s.Start), s => s.Rate ?? 0, chosen);
        foreach (var band in bands)
        {
            var box = new Rect(left, band.Top, Plot.Width, band.Height);
            switch (band.Row)
            {
                case HistoryTrack.Speed:
                    ValueAxis(dc, box, speed.Ticks, v => Format.Rate(v));
                    DrawSpeed(dc, box, merged, chosen);
                    break;
                case HistoryTrack.Context when contexts.Length > 0:
                    ValueAxis(dc, box, [0, 50, 100], v => Format.Percent(v));
                    DrawContext(dc, box, PixelAt);
                    break;
                case HistoryTrack.Output when outputTicks.Length > 0:
                    ValueAxis(dc, box, outputTicks, v => Format.Tokens(v));
                    foreach (int i in Merge(samples, s => PixelAt(s.Midpoint), s => s.Output, chosen))
                    {
                        var r = samples[i];
                        if (r.Output <= 0) continue;
                        double h = Math.Max(1, band.Height * r.Output / outputTicks[^1]);
                        dc.DrawRectangle(i == chosen ? Palette.Primary : Palette.Output, null, new(X(r.Midpoint) - 1.25, box.Bottom - h, 2.5, h));
                    }
                    break;
                case HistoryTrack.Agents: DrawAgents(dc, box, PixelAt); break;
                default:
                    if (Lane(band.Row)) DrawWork(dc, band.Row, box, PixelAt);
                    break;
            }
        }
        if (RequestAt(chosen) is { } mark)
            Rule(dc, X(mark.Midpoint), 0, X(mark.Midpoint), Plot.Bottom, Fade(Palette.Primary, .55));
        if (Live) dc.DrawRectangle(Fade(Palette.Primary, .35), null, new(Plot.Right - 1, 0, 1.5, Plot.Height));
    }

    private void DrawWork(DrawingContext dc, HistoryTrack row, Rect box, Func<long, int> pixel)
    {
        if (row == HistoryTrack.User && focused != null)
        {
            double at = X(focused.Start);
            dc.DrawRoundedRectangle(Tint, null, new(at, box.Top + 3, 3, box.Height - 6), 1.5, 1.5);
            Label(dc, Labels.Text("dispatchedAt", Format.Time(focused.Start, true)), at + 8, box.Top + box.Height / 2, TextAlignment.Left);
            return;
        }
        string kind = row switch { HistoryTrack.User => "user", HistoryTrack.Model => "model", HistoryTrack.Tools => "tool", _ => "background" };
        var work = lanes.Where(l => l.Kind == kind || row == HistoryTrack.Model && l.Kind == "backgroundWait").ToArray();
        var wait = HistoryDrawing.Stroke(Palette.Secondary, 1, new DashStyle(new double[] { 3, 2 }, 0));
        var first = Fade(Palette.Card, .55);
        foreach (int i in Merge(work, l => pixel(l.Start) * 2 + (l.Kind == "backgroundWait" ? 1 : 0), l => Math.Min(End, Until(l)) - Math.Max(Start, l.Start)))
        {
            var lane = work[i];
            double x = X(lane.Start);
            if (row == HistoryTrack.User)
            {
                dc.DrawRoundedRectangle(Tint, null, new(Math.Min(x, Plot.Right - 3), box.Top + 3, 3, box.Height - 6), 1.5, 1.5);
                continue;
            }
            double right = Math.Max(x + 1.5, X(Until(lane)));
            var rect = new Rect(x, box.Top + 1, right - x, box.Height - 2);
            if (lane.Kind == "backgroundWait") { dc.DrawRoundedRectangle(null, wait, rect, 2, 2); continue; }
            var color = row switch { HistoryTrack.Model => Tint, HistoryTrack.Tools => Palette.Tool, _ => Palette.Background };
            dc.DrawRoundedRectangle(color, null, rect, 2, 2);
            if (row == HistoryTrack.Model)
            {
                if (lane.FirstOutput is long sent && X(sent) - x > .5)
                    dc.DrawRectangle(first, null, new(x, rect.Y, Math.Min(rect.Width, X(sent) - x), rect.Height));
                continue;
            }
            if (Live && lane.Open == true) dc.DrawRectangle(Tint, null, new(rect.Right - 2, rect.Y, 2, rect.Height));
            if (rect.Width > 44 && (commands?.GetValueOrDefault(lane.Id) ?? lane.Tool) is string name)
                Label(dc, name, x + 4, box.Top + box.Height / 2, TextAlignment.Left,
                    Palette.HighContrast && row == HistoryTrack.Tools ? Palette.Card : Palette.Primary, maxWidth: rect.Width - 8);
        }
    }

    private void DrawAgents(DrawingContext dc, Rect box, Func<long, int> pixel)
    {
        var dim = Fade(Tint, focused == null ? .65 : .3);
        int? hover = FocusedIndex - samples.Length;
        var visible = Merge(agents, a => pixel(a.Start) * HistoryAgentStack.Limit + stack.Slots[a.Id],
            a => a == focused ? double.MaxValue : Until(a) - Math.Max(a.Start, Start), hover);
        foreach (int i in visible.OrderBy(i => i == hover || agents[i] == focused))
        {
            var a = agents[i];
            double x = X(a.Start);
            var color = i == hover || a == focused ? Tint : Live ? a.Result == "running" ? Tint : Palette.Tool : dim;
            dc.DrawRoundedRectangle(color, i == hover ? HistoryDrawing.Stroke(Palette.Primary) : null,
                new(x, box.Top + stack.Y(stack.Slots[a.Id]), Math.Max(2, X(Until(a)) - x), stack.Bar), 2, 2);
        }
    }

    private void DrawSpeed(DrawingContext dc, Rect box, int[] merged, int chosen)
    {
        if (speed.Top <= 0) return;
        var normal = Fade(Palette.Primary, Palette.HighContrast ? .55 : .16);
        var selected = Fade(Palette.HighContrast ? Palette.Highlight : Tint, .85);
        var trend = new StreamGeometry();
        using (var path = trend.Open())
        {
            int previous = -1;
            foreach (int i in merged)
            {
                var r = samples[i];
                if (r.Rate is double rate && r.End >= Start)
                {
                    double x = X(r.Start), width = X(r.End) - x, h = Math.Max(0, box.Height * speed.Share(rate));
                    var bar = new Rect(x, box.Bottom - h, Math.Max(2, width - (width > 5 ? 1 : 0)), h);
                    dc.DrawRectangle(i == chosen ? selected : normal, null, bar);
                    if (speed.Clips(rate)) dc.DrawRectangle(Palette.Card, null, new(x - 1, box.Top + 5, bar.Width + 2, 2));
                }
                if (r.Trend is double value)
                {
                    var point = new Point(X(r.Midpoint), box.Bottom - box.Height * speed.Share(value));
                    bool follows = previous >= 0 && r.Follows(samples[previous]);
                    for (int k = previous + 1; follows && k <= i; k++)
                        follows = samples[k - 1].Trend != null && samples[k].Follows(samples[k - 1]);
                    if (follows) path.LineTo(point, true, false); else path.BeginFigure(point, false, false);
                }
                previous = i;
            }
        }
        trend.Freeze();
        dc.DrawGeometry(null, HistoryDrawing.Stroke(Tint, 2), trend);
    }

    private void DrawContext(DrawingContext dc, Rect box, Func<long, int> pixel)
    {
        int[] readings = Merge(contexts, r => pixel(r.Start), r => r.Start);
        foreach (int i in readings)
        {
            var r = contexts[i];
            long until = ContextEnd(r, contexts.ElementAtOrDefault(i + 1), End, Live);
            double x = X(r.Start), right = X(until);
            if (right <= x) continue;
            double unit = box.Height * Math.Clamp(r.ContextPercent ?? 0, 0, 100) / 100 / (r.Read + r.Write + r.Input);
            double y = box.Bottom;
            void Part(long count, Brush color)
            {
                if (count <= 0) return;
                double height = unit * count;
                y -= height;
                dc.DrawRectangle(color, null, new(x, y, Math.Max(Pixel, right - x), height));
            }
            Part(r.Read, Palette.Read); Part(r.Write, Palette.Write); Part(r.Input, Palette.Input);
        }
        string text = Labels.Text("compactMark");
        double half = Math.Min(box.Width / 2, Text(text).Width / 2), free = double.NegativeInfinity;
        var mark = Fade(Palette.Primary, .7);
        int? last = null;
        foreach (var r in samples)
        {
            if (r.CompactionAt is not long at || at < Start || at > End || last == pixel(at)) continue;
            last = pixel(at);
            double x = X(at), center = Math.Min(box.Right - half, Math.Max(box.Left + half, x));
            Rule(dc, x, box.Top, x, box.Bottom, mark);
            if (center - half <= free) continue;
            Label(dc, text, center, box.Top - 7, ink: Palette.Primary);
            free = center + half + 6;
        }
    }
}
