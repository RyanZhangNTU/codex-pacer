using System;
using System.Collections.Generic;
using System.Linq;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Documents;
using static CodexPacer.Windows.HistoryControls;
using static CodexPacer.Windows.TaskParts;

namespace CodexPacer.Windows;

internal sealed partial class HistoryTaskDetail
{
    private bool allAgents, allTools;
    private StackPanel agentSection = null!, agentRows = null!, toolSection = null!, toolTable = null!;
    private TextBlock agentTotal = null!, toolNote = null!;
    private Button expandAgents = null!, expandTools = null!;
    private FrameworkElement moreAgents = null!, moreTools = null!;
    private readonly Dictionary<string, TaskTableLine> agentLines = [];
    private readonly List<(HistoryToolSummary Tool, FrameworkElement Row)> toolRows = [];
    private Border agentColumns = null!;
    private HistoryColumn[] layout = [];

    private void BuildAgents()
    {
        agentRows = new();
        agentColumns = new();
        layout = [];
        agentTotal = Text("", 12, true);
        var head = Row(6, 1, Heading(Labels.Text("subagents")), agentTotal, agentColumns);
        head.Margin = new(4, 0, 4, 0);
        head.MinHeight = 18;
        agentSection = Identify(Stack(8, head, Surface(agentRows)), "task.agents");
        agentSection.SizeChanged += (_, e) =>
        {
            if (IsOpen && page != null && !layout.SequenceEqual(HistoryTaskTable.All(e.NewSize.Width))) UpdateAgents(page);
        };
        expandAgents = Link("task.agents.all", "", () =>
        {
            allAgents = true;
            if (page != null) UpdateAgents(page);
        });
        moreAgents = More(expandAgents, 34);
    }

    private static FrameworkElement More(Button button, double indent)
    {
        button.Height = 36;
        button.Margin = new(indent, 0, 0, 0);
        return Stack(0, RowDivider(indent), button);
    }

    private void UpdateAgents(HistoryTaskPage current)
    {
        if (!Many) return;
        var columns = HistoryTaskTable.All(agentSection.ActualWidth > 0 ? agentSection.ActualWidth : ActualWidth);
        if (!layout.SequenceEqual(columns))
        {
            layout = columns;
            agentColumns.Child = table.ColumnNames(columns, end: 0);
        }
        var ordered = HistoryAgent.Order(current.Agents);
        agentTotal.Text = Format.Count(ordered.Count(a => !a.Main));
        string provider = current.Task.Provider;
        List<FrameworkElement> rows = [];
        for (int i = 0; i < ordered.Length; ++i)
        {
            var agent = ordered[i];
            if (!allAgents && ordered.Length > 10 && i >= 9 && agent.Id != current.Focus) continue;
            string? id = agent.Main ? null : agent.Id;
            if (!agentLines.TryGetValue(agent.Id, out var line))
                agentLines[agent.Id] = line = new(this, Format, provider, true, () => FocusAgent(id));
            Identify(line.Button, "task.agent." + i);
            string? status = agent.Result switch
            {
                "running" => agent.Running == null ? Labels.Text("running") : Runs(agent.Running),
                "failed" or "interrupted" => Labels.Text(agent.Result), _ => null
            };
            bool runs = agent.Result == "running";
            string NumberFor(HistoryColumn c) => c switch
            {
                HistoryColumn.Time => agent.RunningMS > 0 ? Format.Duration(agent.RunningMS) : "—",
                HistoryColumn.Speed => Format.Rate(runs ? agent.LatestRate ?? agent.Rate : agent.Rate),
                _ => table.Cell(c, agent.Usage)
            };
            line.Update(rows.Count == 0, names.Title(agent), status ?? "", names.Tag(agent), agent.Result, [],
                agent.Model == null ? null : reply!.ModelName(provider, agent.Model), agent.SpeedMode, 0, layout, null, NumberFor,
                runs, agent.Main, id == current.Focus, !agent.Main && !runs);
            rows.Add(line.View);
        }
        foreach (string key in agentLines.Keys.Where(k => !rows.Contains(agentLines[k].View)).ToArray())
            agentLines.Remove(key);
        if (rows.Count < ordered.Length)
        {
            string label = Labels.Text("showAll", agentTotal.Text);
            expandAgents.Content = label;
            AutomationProperties.SetName(expandAgents, label);
            rows.Add(moreAgents);
        }
        ArrangeChildren(agentRows, rows);
    }

    private void BuildTools()
    {
        toolTable = new();
        string label = Labels.Text(Local ? "tools" : "toolCount");
        toolNote = Text("", 12, true);
        List<FrameworkElement> parts = [Heading(label)];
        Border? box = null;
        if (Local && !Host.HideProjects)
        {
            box = SettingsWindow.InfoBox(Labels.Text("commandHint"));
            box.Margin = new(4, 0, 4, 0);
            parts.Add(SettingsWindow.InfoButton(Host.Ui, label, box, "settings.history.task.tools"));
        }
        int flexible = parts.Count;
        parts.Add(toolNote);
        var columnNames = ToolColumns(null);
        columnNames.Margin = new(0, 0, 12, 0);
        parts.Add(columnNames);
        var head = Row(6, flexible, parts.ToArray());
        head.Margin = new(4, 0, 4, 0);
        head.MinHeight = 18;
        var card = Surface(toolTable);
        toolSection = Identify(box == null ? Stack(8, head, card) : Stack(8, head, box, card), "task.tools");
        expandTools = Link("task.tools.all", "", () =>
        {
            allTools = true;
            if (page != null) UpdateTools(page);
        });
        moreTools = More(expandTools, 16);
    }

    // Only split a measured group when the lanes account for it in full.
    internal static HistoryToolSummary[] LiveTools(HistoryTaskPage current, IReadOnlyDictionary<string, string> text)
    {
        var calls = current.Lanes.Where(l => l.Kind is "tool" or "background").ToLookup(l => (l.Tool, l.Kind == "background"));
        List<HistoryToolSummary> rows = [];
        foreach (var group in current.Tools)
        {
            var matches = calls[(group.Name, group.Mode == "background")].ToArray();
            if (text.Count == 0 || group.Mode == "unknown" || matches.Length != group.Count || group.Measured != group.Count ||
                matches.Sum(l => l.End - l.Start) != group.TotalMS)
            {
                rows.Add(group);
                continue;
            }
            foreach (var part in matches.GroupBy(l => text.GetValueOrDefault(l.Id) ?? l.Tool))
            {
                var times = part.Select(l => l.End - l.Start).ToArray();
                rows.Add(new(part.Key, group.Mode, times.Length, times.Length, times.Sum(), times.Max()));
            }
        }
        return rows.OrderByDescending(r => r.TotalMS ?? -1).ThenBy(r => r.Name ?? "", StringComparer.Ordinal)
            .ThenBy(r => r.Mode, StringComparer.Ordinal).ToArray();
    }

    private void UpdateTools(HistoryTaskPage current)
    {
        if (current.Tools.Length == 0) return;
        toolNote.Text = !Many ? "" : Focused is { } shown ? names.Title(shown) : Labels.Text("mainAgent");
        var groups = LiveTools(current, commands);
        int count = allTools || groups.Length <= 9 ? groups.Length : 8;
        List<FrameworkElement> rows = [];
        for (int i = 0; i < count; ++i)
        {
            if (i >= toolRows.Count || toolRows[i].Tool != groups[i])
            {
                var item = (groups[i], ToolLine(groups[i], i));
                if (i >= toolRows.Count) toolRows.Add(item);
                else toolRows[i] = item;
            }
            rows.Add(toolRows[i].Row);
        }
        if (count < toolRows.Count) toolRows.RemoveRange(count, toolRows.Count - count);
        if (count < groups.Length)
        {
            string title = Labels.Text("showAll", Format.Count(groups.Length));
            expandTools.Content = title;
            AutomationProperties.SetName(expandTools, title);
            rows.Add(moreTools);
        }
        ArrangeChildren(toolTable, rows);
    }

    private FrameworkElement ToolLine(HistoryToolSummary tool, int i)
    {
        var name = tool.Name ?? "—";
        string shortName = ToolName(name);
        var label = Text(shortName, 12);
        label.TextWrapping = TextWrapping.Wrap;
        label.MaxHeight = 33;
        if (name != shortName)
        {
            var server = new Run("  " + name.Split("__")[1]) { FontSize = 11.5 };
            server.SetResourceReference(TextElement.ForegroundProperty, "SettingsSecondary");
            label.Inlines.Add(server);
        }
        AutomationProperties.SetName(label, name);
        var row = Row(10, 0, label, ToolColumns(tool));
        var padded = new Border { MinHeight = 36, Child = row, Padding = new(15, 6, 15, 6) };
        return Identify(i == 0 ? (FrameworkElement)padded : Stack(0, RowDivider(16), padded), "task.tool." + i);
    }

    private FrameworkElement ToolColumns(HistoryToolSummary? tool)
    {
        TextBlock Cell(string key, string? value, double width, bool left = false)
        {
            var text = Text(value ?? Labels.Text(key), 12, true);
            text.Width = width;
            text.TextAlignment = left ? TextAlignment.Left : TextAlignment.Right;
            if (value != null) AutomationProperties.SetName(text, Labels.Text(key) + " " + value);
            return text;
        }
        string Duration(long? time) => time.HasValue ? Format.ToolDuration(time.Value) : "—";
        return Row(10, -1, Cell("mode", tool == null ? null : Labels.Text(tool.Mode), 74, true),
            Cell("count", tool == null ? null : Format.Count(tool.Count), 52),
            Cell("total", tool == null ? null : Duration(tool.TotalMS), 86),
            Cell("longest", tool == null ? null : Duration(tool.LongestMS), 86));
    }
}
