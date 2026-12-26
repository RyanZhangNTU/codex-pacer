using System;
using System.Collections.Generic;
using System.Linq;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Media;
using static CodexPacer.Windows.HistoryControls;
using static CodexPacer.Windows.TaskParts;

namespace CodexPacer.Windows;

internal sealed partial class HistoryTaskDetail
{
    private CancellationTokenSource? loop;
    private Border? liveCard;
    private TaskServiceDot? liveDot;
    private HistoryLiveChart? liveChart;
    private Measures turn = null!;
    private TextBlock stage = null!, elapsed = null!, typed = null!, others = null!, quietNote = null!, percent = null!;
    private TextBlock window = null!, spent = null!, recent = null!;
    private Border progress = null!;
    private WrapPanel liveLegend = null!;
    private StackPanel jobs = null!;
    private readonly List<(TextBlock Name, TextBlock Mode, TextBlock Elapsed)> work = [];
    private long? liveStart;
    private long observed;
    private double? fraction;
    private (string? Digest, string? Id, ulong Sequence) digestMatch;

    private long ClockTime => liveStart.GetValueOrDefault() + Environment.TickCount64 - observed;
    private static readonly Regex DirectoryChange = new(
        @"^cd (""[^""]*""|'[^']*'|(\\.|[^\s;&|\\])+) ?(&&|;) ?(?=\S)", RegexOptions.CultureInvariant);

    internal static string Command(string text)
    {
        string line = string.Join(" ", text.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));
        while (DirectoryChange.Match(line) is { Success: true } match) line = line[match.Length..];
        return line;
    }

    private static string ToolName(string name)
    {
        if (!name.StartsWith("mcp__", StringComparison.Ordinal)) return name;
        string last = name.Split("__")[^1];
        return last.Length > 0 ? last : name;
    }

    private string Runs(string name) => HistoryOpenWork.Command(name) ? Host.Ui.Text("overview.runs_command")
        : name == "exec" ? Host.Ui.Text("activity.tool") : Labels.Text("liveTool", ToolName(name));

    protected override void OnLiveChanged(bool live)
    {
        foreach (var line in agentLines.Values) line.Motion();
        liveDot?.SetRunning(live);
        if (!live) { Stop(); return; }
        Watch();
        if (wasVisible)
        {
            Tick();
            _ = Poll();
        }
        wasVisible = true;
    }

    private void Watch()
    {
        if (!Live || page == null || page.Live == null && reply?.Running != true) { Stop(); return; }
        if (loop != null) return;
        loop = new();
        _ = Loop(loop.Token);
    }

    private void Stop()
    {
        loop?.Cancel();
        loop?.Dispose();
        loop = null;
        digestMatch = default;
    }

    private async Task Loop(CancellationToken token)
    {
        try
        {
            int seconds = 0;
            while (!token.IsCancellationRequested)
            {
                await Task.Delay(1000, token);
                if (token.IsCancellationRequested) break;
                Tick();
                if (++seconds % 2 == 0) _ = Poll();
            }
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
    }

    internal Task Poll() => Live && !failed && !Reading && loop != null
        ? ReadTask(true, loop.Token) : Task.CompletedTask;

    internal override void SnapshotChanged(EngineSnapshot? snapshot)
    {
        if (Live && page?.Live is { } live && liveChart != null) UpdateTurn(live, liveChart.End);
    }

    internal void Tick()
    {
        if (!Live || liveChart == null || page?.Live is not { } live) return;
        long now = ClockTime;
        liveChart.Advance(now);
        UpdateTurn(live, now);
        UpdateWindow(live);
        UpdateLegend(liveLegend, liveChart, true);
    }

    private static TextBlock Monospace(double size)
    {
        var label = Text("", size);
        label.FontFamily = new FontFamily("Cascadia Mono, Consolas");
        return label;
    }

    private void BuildLive(HistoryTaskPage current, long now)
    {
        string provider = current.Task.Provider;
        liveDot = new(this, provider, true);
        liveDot.SetRunning(Live);
        stage = Identify(Value("", 13.5), "task.live.stage");
        stage.MaxWidth = 280;
        elapsed = Text("", 12.5, true);
        typed = Identify(Monospace(12), "task.live.command");
        others = Text("", 12.5, true);
        quietNote = Note("");
        percent = Identify(Value("", 12.5), "task.live.progress");
        progress = new();
        fraction = null;
        var header = Row(8, 3, liveDot, stage, elapsed, typed, others, quietNote, progress, percent);
        turn = new("task.turn");
        turn.View.Margin = new(0, 2, 0, 0);
        window = Identify(Text("", 12, true), "task.live.window");
        AutomationProperties.SetHeadingLevel(window, AutomationHeadingLevel.Level2);
        spent = Value("", 12);
        AutomationProperties.SetHelpText(spent, Labels.Text("value"));
        recent = Note("");
        recent.TextAlignment = TextAlignment.Right;
        var top = Row(8, 2, window, spent, recent);
        liveChart = Identify(new HistoryLiveChart(Format, current, now, commands), "task.live.chart");
        liveChart.FocusChanged = _ => UpdateRecent();
        liveLegend = new();
        var chart = Stack(10, top, liveChart, liveLegend);
        chart.Margin = new(0, 6, 0, 0);
        jobs = new() { Margin = new(0, 0, 0, -8) };
        work.Clear();
        for (int i = 0; i < 5; ++i)
        {
            var name = Monospace(11.5);
            var mode = Text(Labels.Text("background"), 12, true);
            var clock = Text("", 12, true);
            var line = Row(8, 0, name, mode, clock);
            line.Height = 32;
            jobs.Children.Add(Identify(Stack(0, RowDivider(0), line), "task.job." + i));
            work.Add((name, mode, clock));
        }
        liveCard = Identify(Card(header, turn.View, chart, jobs), "task.live", Labels.Text("live"));
    }

    private void UpdateLive(HistoryTaskPage current)
    {
        if (current.Live is not { } live)
        {
            liveChart = null;
            liveCard = null;
            liveDot = null;
            liveStart = null;
            return;
        }
        if (liveStart != live.At)
        {
            liveStart = live.At;
            observed = Environment.TickCount64;
        }
        long at = Live ? ClockTime : liveChart?.End ?? live.At;
        if (liveChart == null) BuildLive(current, at);
        else liveChart.UpdatePage(current, commands, now: at);
        UpdateWindow(live);
        UpdateTurn(live, at);
        UpdateLegend(liveLegend, liveChart!, true);
    }

    private void UpdateRecent()
    {
        if (liveChart == null) return;
        var shown = liveChart.FocusedIndex is int i ? liveChart.RequestAt(i) : null;
        shown ??= liveChart.Samples.LastOrDefault();
        recent.Text = shown == null ? Labels.Text("liveEmpty") : liveChart.Readout(shown);
    }

    private void UpdateWindow(HistoryLiveTask live)
    {
        if (liveChart == null) return;
        long duration = liveChart.End - liveChart.Start;
        window.Text = Labels.Text("liveWindow", Format.Count(duration / 60_000));
        spent.Text = liveChart.End - live.TurnStart > duration && live.Recent.ApiDollars is > 0
            ? Format.Dollars(live.Recent.ApiDollars) : "";
        Show(spent, spent.Text.Length != 0);
        UpdateRecent();
    }

    private string? Typed(HistoryOpenWork call) =>
        !Host.HideProjects && commands.TryGetValue(call.Id, out string? text) ? Command(text) : null;

    private HistoryStep Step(HistoryLiveTask live, EngineTaskRow? island, bool waiting)
    {
        var open = live.Open.Where(w => !w.Background).ToArray();
        var calls = open.Where(w => w.Tool is not ("Agent" or "Task" or "wait_agent")).ToArray();
        if (island != null)
        {
            if (waiting) return new(island.Status, calls.Length == 1 ? Typed(calls[0]) : null);
            if (island.CompactingSince is double since) return new(island.Status, Since: (long)Math.Round(since * 1000));
            if (island.Symbol == "moon.zzz") return new(island.Status);
            if (island.Symbol != "terminal")
            {
                long last = live.Lanes.Where(l => l.Open != true && l.Kind != "background").Select(l => l.End).DefaultIfEmpty().Max();
                return new(island.Status, Since: Math.Max(live.TurnStart, last));
            }
            if (calls.Length == 0 && open.Length != 0) return new(Host.Ui.Text("subagent.waiting_parent"), Since: open[0].Start);
        }
        else
        {
            int running = page!.Agents.Count(a => !a.Main && a.Result == "running");
            if (running > 0) return new(HistoryLabels.Fill(Host.Ui.Text(running == 1 ?
                "activity.subagent_running" : "activity.subagents_running"), running));
            if (live.State == "background") return new(Host.Ui.Text("activity.background_wait"));
        }
        string fallback = island?.Status ?? Labels.Text("liveWorking");
        if (calls.Length == 0) return new(fallback);
        var call = calls[0];
        string? command = Typed(call);
        return new(command != null ? Host.Ui.Text("overview.runs_command") : call.Tool == null ? fallback : Runs(call.Tool),
            command, calls.Length - 1, call.Start);
    }

    private EngineTaskRow? LiveRow(EngineSnapshot? snapshot, string? id)
    {
        if (id == null || snapshot == null || snapshot.Presentation == null) return null;
        var rows = snapshot.Presentation.Rows.SelectMany(r => (r.Delegations ?? []).Prepend(r));
        var row = rows.FirstOrDefault(r => r.Id == id);
        if (row != null || !Host.HideProjects) return row;
        if (snapshot.ActivityLinks?.FirstOrDefault(l => l.Context == id) is { } link)
            return rows.FirstOrDefault(r => r.Id == link.ActivityID);
        if (id.Length != 64) return null;

        // Runs without a link use a digest. Keep the ID across snapshots, but retry a miss on the next one.
        if (digestMatch.Digest == id)
        {
            if (digestMatch.Id != null) return rows.FirstOrDefault(r => r.Id == digestMatch.Id);
            if (digestMatch.Sequence == snapshot.Sequence) return null;
        }
        row = rows.FirstOrDefault(r => Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(r.Id))) == id);
        digestMatch = (id, row?.Id, snapshot.Sequence);
        return row;
    }

    private void UpdateTurn(HistoryLiveTask live, long at)
    {
        var task = page!.Task;
        var snapshot = Host.Snapshot;
        var island = LiveRow(snapshot, reply?.Activity);
        var activity = island == null ? null : snapshot?.Tasks.FirstOrDefault(t => t.Id == island.Id);
        bool waiting = island?.Attention != null || island?.Phase == "waitingForInput";
        var step = Step(live, island, waiting);
        stage.Text = step.Text;
        stage.SetResourceReference(TextBlock.ForegroundProperty, waiting ? "SettingsWarning" : "SettingsPrimary");
        elapsed.Text = step.Since is long since ? HistoryFormat.Clock(at - since) : "";
        Show(elapsed, step.Since != null);
        typed.Text = step.Command ?? "";
        others.Text = step.Others > 0 ? "+" + Format.Count(step.Others) : "";
        Show(others, step.Others > 0);
        long quiet = at - live.LastEvent;
        quietNote.Text = quiet >= 15_000 && step.Since == null ? Labels.Text("liveQuiet", Format.Duration(quiet / 1000 * 1000)) : "";
        Show(quietNote, quietNote.Text.Length > 0);
        double? reported = island?.ProgressState == "reported" ? island.ProgressFraction : null;
        if (fraction != reported)
        {
            fraction = reported;
            progress.Child = reported.HasValue ? Ring(task.Provider, reported.Value) : null;
            percent.Text = reported.HasValue ? Format.Percent(Math.Round(reported.Value * 100)) : "";
        }
        Show(progress, reported.HasValue);
        Show(percent, reported.HasValue);
        long start = activity?.StartedAt is double seconds ? (long)Math.Round(seconds * 1000) : live.TurnStart;
        turn.Set(0, table.Name(HistoryColumn.Turn), HistoryFormat.Clock(at - start), Host.Ui.Text("overview.turn.help"));
        Usage(turn, live.Turn);
        double? fresh = island?.RateIsFresh == true ? island.TokensPerSecond : null;
        turn.Set(4, Labels.Text("speed"), Format.Rate(fresh ?? live.Rate), faint: fresh == null);
        var level = island?.ContextLevel;
        long? used = level?.UsedTokens ?? live.Context, capacity = level?.CapacityTokens ?? live.Capacity;
        string? room = used != null && capacity != null ? Format.Tokens(used) + " / " + Format.Tokens(capacity) : null;
        bool compacting = island?.CompactingSince != null;
        turn.Set(5, Labels.Text("context"), compacting ? Host.Ui.Text("activity.compacting_context") :
            Format.Percent(level?.Fraction * 100 ?? live.ContextPercent), detail: compacting ? null : room);

        int from = Math.Max(0, live.Open.Length - work.Count);
        Show(jobs, live.Open.Length > 1 || live.Open.Any(w => w.Background));
        for (int i = 0; i < work.Count; ++i)
        {
            Show(jobs.Children[i], from + i < live.Open.Length);
            if (from + i >= live.Open.Length) continue;
            var call = live.Open[from + i];
            work[i].Name.Text = Typed(call) ?? (call.Tool == null ? "—" : ToolName(call.Tool));
            Show(work[i].Mode, call.Background);
            work[i].Elapsed.Text = HistoryFormat.Clock(at - call.Start);
        }
    }

    private static FrameworkElement Ring(string provider, double value) => new HistoryDecoration((dc, palette, _) =>
    {
        var color = palette.Service(provider);
        dc.DrawEllipse(null, HistoryDrawing.Stroke(HistoryPalette.Fade(color, .22), 2.5), new(8, 8), 6.75, 6.75);
        if (value <= 0) return;
        var pen = HistoryDrawing.Stroke(color, 2.5);
        if (value >= 1) { dc.DrawEllipse(null, pen, new(8, 8), 6.75, 6.75); return; }
        var path = new StreamGeometry();
        double angle = 2 * Math.PI * value;
        using (var geometry = path.Open())
        {
            geometry.BeginFigure(new(8, 1.25), false, false);
            geometry.ArcTo(new(8 + 6.75 * Math.Sin(angle), 8 - 6.75 * Math.Cos(angle)), new(6.75, 6.75),
                0, value > .5, SweepDirection.Clockwise, true, false);
        }
        dc.DrawGeometry(null, pen, path);
    }) { Width = 16, Height = 16 };
}
