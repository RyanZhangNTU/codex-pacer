using System;
using System.Collections.Generic;
using System.Linq;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using static CodexPacer.Windows.HistoryControls;
using static CodexPacer.Windows.TaskParts;

namespace CodexPacer.Windows;

internal sealed partial class HistoryTasksPage
{
    private sealed class TaskCard
    {
        internal readonly StackPanel View;
        internal readonly TextBlock Heading;
        internal readonly StackPanel Rows = new();
        internal readonly Border Header = new();
        internal readonly Dictionary<(string Id, long Day, string Provider), TaskTableLine> Lines = [];
        internal HistoryColumn[] Columns = [];
        internal HistoryColumn? Sort;

        internal TaskCard()
        {
            Heading = TaskParts.Heading("");
            var head = Row(6, 0, Heading, Header);
            head.Margin = new(4, 0, 4, 0);
            head.MinHeight = 18;
            View = Stack(8, head, Surface(Rows));
            View.Margin = new(0, 22, 0, 0);
        }
    }

    private readonly Dictionary<string, TaskCard> cards = [];
    private StackPanel tables = null!;
    private FrameworkElement pager = null!, noMatch = null!, empty = null!;
    private Button previous = null!, nextPage = null!;
    private TextBlock pageLabel = null!;
    private bool narrow;

    private void BuildTables()
    {
        tables = new();
        Body.Children.Add(tables);
        tables.SizeChanged += (_, e) =>
        {
            bool small = e.NewSize.Width < 660;
            if (small == narrow || !IsOpen) return;
            narrow = small;
            UpdateTables();
        };
        previous = Identify(kit.Arrow(false, () => PageAt(offset - HistoryTasksReply.PageSize)), "tasks.previous");
        nextPage = Identify(kit.Arrow(true, () => PageAt(offset + HistoryTasksReply.PageSize)), "tasks.next");
        pageLabel = Identify(Text("", 12, true), "tasks.page");
        pager = Row(8, -1, previous, pageLabel, nextPage);
        pager.HorizontalAlignment = HorizontalAlignment.Right;
        pager.Margin = new(0, 22, 0, 0);
        noMatch = Identify(kit.Nothing(ClearFilters), "tasks.noMatch");
        Identify((Button)((StackPanel)noMatch).Children[1], "tasks.clearFilters", Labels.Text("clearFilters"));
        empty = Identify(kit.Nothing(), "tasks.empty");
    }

    private void UpdateTables()
    {
        if (ListPage is not { } list || displayed is not { } query) return;
        var sorted = HistoryTaskTable.Sorted(query.Sort);
        var columns = HistoryTaskTable.All(narrow ? 575 : 695, sorted);
        List<FrameworkElement> sections = [];
        int index = 0;
        void Add(string key, string label, HistoryRow[] rows, HistoryColumn? order = null)
        {
            if (!cards.TryGetValue(key, out var card)) cards[key] = card = new TaskCard();
            sections.Add(card.View);
            card.Heading.Text = label;
            Identify(card.Heading, "tasks.group." + key);
            if (!card.Columns.SequenceEqual(columns) || card.Sort != order)
            {
                card.Header.Child = table.ColumnNames(columns, order, end: 0);
                card.Columns = columns;
                card.Sort = order;
            }
            List<FrameworkElement> lines = [];
            foreach (var row in rows)
            {
                var task = row.Task;
                var identity = (task.Id, task.Day, task.Provider);
                if (!card.Lines.TryGetValue(identity, out var line))
                {
                    void OpenRow()
                    {
                        if (IsOpen && displayed != null && cards.GetValueOrDefault(key) == card && card.Lines.TryGetValue(identity, out var current)
                            && current.Button.Tag is HistoryPageLink link)
                            Host.OpenTask(link, displayed);
                    }
                    card.Lines[identity] = line = new(this, Format, task.Provider, false, OpenRow);
                    var open = new MenuItem { Header = Host.Ui.Text("update.route.open") };
                    open.Click += (_, _) => OpenRow();
                    line.Button.ContextMenu = new ContextMenu { Items = { open } };
                }
                line.Button.Tag = new HistoryPageLink(task.Id, task.Day, task.Last);
                AutomationProperties.SetAutomationId(line.Button, "history.tasks.open." + index);
                Identify(line.View, "tasks.row." + index);
                Identify((MenuItem)line.Button.ContextMenu.Items[0], "tasks.context.open." + index, Host.Ui.Text("update.route.open"));
                index++;
                string title = Host.HideProjects ? Host.Ui.Text("activity.hidden_name") :
                    (task.Origin == "delegated" ? null : titles.GetValueOrDefault(task.Id)) ?? task.Project ?? Host.Ui.Text("activity.hidden_name");
                string when = order == null ? Format.Times(task) : Format.Day(task.Start) + " " + Format.Time(task.Start);
                string? result = task.Result is "completed" or "running" ? null :
                    Labels.Text(Host.Ui.Has("history." + task.Result) ? task.Result : "unknown");
                line.Update(lines.Count == 0, title, when, result, task.Result, Places(Host, task, row.Places, title),
                    task.Model == null ? null : list.ModelName(task.Provider, task.Model), task.SpeedMode, task.Agents, columns, order,
                    c => c == HistoryColumn.Speed ? Format.Rate(task.Rate.Median) : table.Cell(c, task.Usage), task.Result == "running");
                lines.Add(line.View);
            }
            ArrangeChildren(card.Rows, lines);
            foreach (var id in card.Lines.Keys.Where(id => !lines.Contains(card.Lines[id].View)).ToArray())
                card.Lines.Remove(id);
        }

        var running = list.Offset == 0 ? list.Running : [];
        if (running.Length > 0) Add("running", Labels.Text("runningNow"), running);
        if (sorted.HasValue && list.Rows.Length > 0)
            Add("sorted", Labels.Text("sort." + query.Sort), list.Rows, sorted);
        else
        {
            var pinned = running.Select(r => (r.Task.Id, r.Task.Day)).ToHashSet();
            foreach (var group in list.Rows.Where(r => !pinned.Contains((r.Task.Id, r.Task.Day)))
                         .GroupBy(r => r.Task.Day).OrderByDescending(g => g.Key))
                Add("day." + group.Key, table.Heading(group.Key, list.Now), group.ToArray());
        }

        if (sections.Count == 0)
            sections.Add(tags.Children.Count > 0 || !string.IsNullOrEmpty(query.Text) ? noMatch : empty);
        else if (list.Pages > 1)
        {
            int page = list.Offset / HistoryTasksReply.PageSize + 1;
            pageLabel.Text = Labels.Text("page", Format.Count(page), Format.Count(list.Pages));
            previous.IsEnabled = page > 1;
            nextPage.IsEnabled = page < list.Pages;
            sections.Add(pager);
        }
        ArrangeChildren(tables, sections);
        foreach (string key in cards.Keys.Where(key => !sections.Contains(cards[key].View)).ToArray())
            cards.Remove(key);
    }
}
