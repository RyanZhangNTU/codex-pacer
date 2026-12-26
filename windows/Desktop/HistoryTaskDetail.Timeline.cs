using System;
using System.Collections.Generic;
using System.Linq;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using static CodexPacer.Windows.HistoryControls;
using static CodexPacer.Windows.TaskParts;

namespace CodexPacer.Windows;

internal sealed partial class HistoryTaskDetail
{
    private const int RequestPageSize = 256;
    private StackPanel timelineSection = null!;
    private HistoryTimeline timeline = null!;
    private TaskMenuButton agentMenu = null!, messageMenu = null!;
    private TextBlock timelineNote = null!, readoutName = null!, readoutRate = null!, readoutNote = null!;
    private Grid readout = null!;
    private WrapPanel legend = null!;
    private Border requestCard = null!;
    private TextBlock requestNumber = null!, who = null!, compaction = null!, partial = null!, afterValue = null!;
    private StackPanel after = null!;
    private Button prevRequest = null!, nextRequest = null!;
    private readonly List<(TextBlock Name, TextBlock Value, TextBlock Hint)> readings = [];

    private void BuildTimeline(HistoryTaskPage current)
    {
        agentMenu = new("task.conversation", Labels.Text("subagents"), AgentChoices) { MaxWidth = 190 };
        messageMenu = new("task.message", Labels.Text("timeline"), MessageChoices);
        timelineNote = Text("", 12, true);
        var head = Row(8, 1, Heading(Labels.Text("timeline")), timelineNote, agentMenu, messageMenu);
        head.Margin = new(4, 0, 0, 0);
        readoutName = Text("", 12, true);
        readoutRate = Value("", 13);
        readoutNote = Note("");
        readout = Identify(Row(7, 2, readoutName, readoutRate, readoutNote), "task.readout");
        timeline = Identify(new HistoryTimeline(Format, current)
        {
            PickRequest = SelectRequest, PickAgent = FocusAgent, Cursor = Cursors.Hand
        }, "task.timeline");
        timeline.FocusChanged = _ => UpdateReadout();
        legend = new();
        BuildRequest();
        timelineSection = Stack(8, head, Card(Stack(10, readout, timeline, legend), requestCard));
    }

    private IEnumerable<MenuItem> AgentChoices()
    {
        if (page == null) yield break;
        int i = 0;
        foreach (var agent in page.Agents)
        {
            var id = agent.Main ? null : agent.Id;
            yield return Option("task.conversation." + i++, Join(names.Title(agent), names.Tag(agent), names.When(agent)),
                page.Focus == id, () => FocusAgent(id));
        }
    }

    private IEnumerable<MenuItem> MessageChoices()
    {
        yield return Option("task.message.all", Labels.Text("all"), message == null, () => SelectMessage(null));
        int i = 0;
        foreach (var item in page?.Messages ?? [])
            yield return Option("task.message." + i++, Format.Time(item.At), message == item.Id, () => SelectMessage(item.Id));
    }

    internal void FocusAgent(string? agent)
    {
        if (!IsOpen || page == null || agent == request.Agent) return;
        message = null;
        targetIndex = 0;
        request = request with { Agent = agent, Offset = 0, Reuse = true };
        Refresh();
    }

    internal void SelectMessage(string? id)
    {
        if (!IsOpen || page == null) return;
        message = id;
        var target = id == null ? null : page.Timeline.FirstOrDefault(s => s.Segment == id);
        if (target == null && Zoom is { } zoom)
            target = page.Timeline.FirstOrDefault(s => s.Start >= zoom.At && s.Start < zoom.End);
        if (target == null) UpdateTimeline(page);
        else SelectRequest(target.Number - 1);
    }

    internal void SelectRequest(int position)
    {
        if (!IsOpen || page == null || position < 0 || position >= page.Count) return;
        int local = position - page.Offset;
        if ((uint)local < page.Requests.Length)
        {
            index = local;
            if (message != null)
                message = page.Messages.LastOrDefault(m => m.At <= page.Requests[index].At)?.Id;
            UpdateTimeline(page);
            if (request.Reuse && (request.Offset != page.Offset || request.Agent != page.Focus))
            {
                targetIndex = local;
                request = request with { Offset = page.Offset, Agent = page.Focus };
                Refresh();
            }
        }
        else
        {
            targetIndex = position % RequestPageSize;
            request = request with { Agent = page.Focus, Offset = position - targetIndex, Reuse = true };
            Refresh();
        }
    }

    private void MoveRequest(int step)
    {
        if (page == null || Selected is not { } selection) return;
        int target = selection.Number - 1 + step;
        if (target < 0 || target >= page.Count) return;
        if ((uint)(target - page.Offset) >= page.Requests.Length) message = null;
        SelectRequest(target);
    }

    private void UpdateTimeline(HistoryTaskPage current)
    {
        var focus = Focused;
        string? model = focus?.Model == null ? null : reply!.ModelName(current.Task.Provider, focus.Model);
        timelineNote.Text = current.Truncated ? Labels.Text("partial") : focus == null ? "" : Join(names.Tag(focus), names.When(focus), model);
        Show(agentMenu, Many);
        agentMenu.SetCaption(focus == null ? Labels.Text("mainAgent") : names.Title(focus));
        Show(messageMenu, current.Messages.Length > 1);
        messageMenu.SetCaption(Zoom is { } zoom ? Format.Time(zoom.At) : Labels.Text("allMessages"));
        timeline.UpdatePage(current, commands, Zoom, Selected?.Number);
        UpdateReadout();
        UpdateLegend(legend, timeline, false);
        Show(requestCard, Selected != null);
        if (Selected is { } requestDetail) UpdateRequest(current, requestDetail);
    }

    private void UpdateReadout()
    {
        var shown = timeline.FocusedIndex is int i ? timeline.RequestAt(i) : null;
        int? number = Selected?.Number;
        shown ??= timeline.Samples.FirstOrDefault(s => s.Number == number) ?? timeline.Samples.FirstOrDefault();
        Show(readout, shown != null);
        timeline.Margin = new(0, shown == null ? 0 : 10, 0, 0);
        if (shown == null) return;
        readoutName.Text = Labels.Text("request") + " " + Format.Count(shown.Number);
        Show(readoutRate, shown.Rate.HasValue);
        readoutRate.Text = Format.Rate(shown.Rate);
        readoutNote.Text = timeline.Readout(shown, false);
    }

    private void UpdateLegend(WrapPanel panel, HistoryTracks chart, bool live)
    {
        var samples = chart.Samples;
        var lanes = chart.Lanes;
        string provider = page!.Task.Provider;
        List<(string Key, HistoryInk Ink, HistoryMark Mark)> entries = [];
        if (lanes.Any(l => l.Kind == "model" && l.FirstOutput != null))
            entries.Add(("firstShort", p => HistoryPalette.Fade(p.Service(provider), .45), HistoryMark.Dot));
        if (!live && lanes.Any(l => l.Kind == "backgroundWait")) entries.Add(("waitShort", p => p.Secondary, HistoryMark.Outline));
        if (samples.Any(s => s.Trend != null)) entries.Add(("median", p => p.Service(provider), HistoryMark.Bar));
        if (samples.Any(s => s.Read > 0)) entries.Add(("read", p => p.Read, HistoryMark.Dot));
        if (samples.Any(s => s.Write > 0)) entries.Add(("write", p => p.Write, HistoryMark.Dot));
        if (samples.Any(s => s.Input > 0)) entries.Add(("input", p => p.Input, HistoryMark.Dot));
        if (!live && samples.Any(s => s.Output > 0)) entries.Add(("output", p => p.Output, HistoryMark.Dot));
        string key = string.Join(",", entries.Select(e => e.Key));
        if (panel.Tag is string prior && prior == key) return;
        panel.Tag = key;
        panel.Children.Clear();
        Show(panel, entries.Count > 0);
        panel.Margin = new(0, 10, -12, -5);
        foreach (var entry in entries)
        {
            var item = LegendItem(Labels.Text(entry.Key), entry.Ink, entry.Mark);
            item.Margin = new(0, 0, 12, 5);
            panel.Children.Add(item);
        }
    }

    private void BuildRequest()
    {
        var heading = Value(Labels.Text("request"), 12.5);
        AutomationProperties.SetHeadingLevel(heading, AutomationHeadingLevel.Level3);
        requestNumber = Identify(Note(""), "task.request.number");
        who = Note("");
        compaction = Note("");
        partial = Note(Labels.Text("partial"));
        prevRequest = Identify(kit.Arrow(false, () => MoveRequest(-1)), "task.request.previous");
        nextRequest = Identify(kit.Arrow(true, () => MoveRequest(1)), "task.request.next");
        var header = Row(8, 2, heading, requestNumber, who, compaction, partial, prevRequest, nextRequest);
        readings.Clear();
        UniformGrid Stats(params string[] keys)
        {
            var grid = new UniformGrid { Rows = 1, Columns = keys.Length, Margin = new(0, 0, -8, 0) };
            foreach (var key in keys)
            {
                var caption = Note(Labels.Text(key));
                var value = Identify(Text("", 13), "task.request." + key);
                var hint = Note("");
                var stat = Stack(2, caption, Row(5, 1, value, hint));
                stat.Margin = new(0, 0, 8, 0);
                grid.Children.Add(stat);
                readings.Add((caption, value, hint));
            }
            return grid;
        }
        afterValue = Identify(Text("", 12.5), "task.request.after");
        afterValue.TextAlignment = TextAlignment.Right;
        afterValue.TextWrapping = TextWrapping.Wrap;
        after = Stack(8, RowDivider(0), Row(8, 1, Text(Labels.Text("after")), afterValue));
        requestCard = Identify(new Border { Padding = new(14), CornerRadius = new(10), Child = Stack(11, header,
            Stats("sent", "ttft", "replyTime", "speed", "context"), Stats("read", "write", "plainInput", "output", "hit"), after) },
            "task.request", Labels.Text("request"));
        requestCard.SetResourceReference(Border.BackgroundProperty, "SettingsFill");
    }

    private void UpdateRequest(HistoryTaskPage current, HistoryRequestDetail r)
    {
        requestNumber.Text = Format.Count(r.Number) + " / " + Format.Count(current.Count);
        who.Text = !Many ? "" : Focused is { } focus ? Join(names.Title(focus), names.Tag(focus)) : Labels.Text("mainAgent");
        compaction.Text = r.Compaction ? Labels.Text("compaction") : r.AfterCompaction ? Labels.Text("afterCompact") : "";
        Show(compaction, compaction.Text.Length > 0);
        Show(partial, r.Partial);
        prevRequest.IsEnabled = r.Number > 1;
        nextRequest.IsEnabled = r.Number < current.Count;
        string[] values = [r.Sent.HasValue ? Format.Time(r.Sent.Value, true) : "—", Format.Seconds(r.TtftMS),
            Format.Seconds(r.DurationMS), Format.Rate(r.Rate), Format.Percent(r.ContextPercent),
            Format.Tokens(r.Tokens.Read), Format.Tokens(r.Tokens.Write), Format.Tokens(r.Tokens.Input),
            Format.Tokens(r.Tokens.Output), Format.Percent(r.Tokens.HitPercent)];
        for (int i = 0; i < values.Length; i++)
        {
            var cell = readings[i];
            cell.Value.Text = values[i];
            AutomationProperties.SetName(cell.Value, cell.Name.Text + " " + values[i]);
            cell.Hint.Text = i switch
            {
                3 => r.SpeedMode.Name(Host.Ui) ?? "",
                4 when r.Context != null => Format.Tokens(r.Context),
                _ => ""
            };
            Show(cell.Hint, cell.Hint.Text.Length > 0);
        }
        var lane = current.Lanes.FirstOrDefault(l => l.Id == r.NextTool);
        afterValue.Text = lane != null && (commands.GetValueOrDefault(lane.Id) ?? lane.Tool) is string name
            ? Join(name, Format.ToolDuration(lane.End - lane.Start)) : "";
        Show(after, afterValue.Text.Length > 0);
    }
}
