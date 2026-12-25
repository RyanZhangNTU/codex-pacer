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
    private TaskMenuButton range = null!, filters = null!, sort = null!;
    private TextBox search = null!;
    private StackPanel chips = null!;
    private WrapPanel tags = null!;
    private readonly Dictionary<string, (string Label, bool Active, Button Button)> providers = [];
    private readonly Dictionary<string, (string Title, FrameworkElement Tag)> applied = [];
    private HistoryChoices choices = null!;
    private ScrollViewer services = null!;

    private void BuildFilters()
    {
        providers.Clear();
        applied.Clear();
        var title = Identify(Heading(Labels.Text("tasks"), 1), "tasks.title");
        total = Identify(Text(" ", 12.5, true), "tasks.total");
        export = Identify(new Button { Content = Labels.Text("export"), IsEnabled = false }, "tasks.export", Labels.Text("export"));
        export.Click += async (_, _) => await Save();
        range = new("tasks.range", Labels.Text("timeRange"), Ranges) { MaxWidth = 260 };
        SetHeader(Row(8, 0, Stack(3, title, total), range, export));

        chips = new() { Orientation = Orientation.Horizontal };
        services = Identify(new ScrollViewer { VerticalScrollBarVisibility = ScrollBarVisibility.Disabled,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Hidden, Focusable = false, Content = chips,
            Height = 26, VerticalAlignment = VerticalAlignment.Center }, "tasks.services", Labels.Text("service"));
        services.PreviewMouseWheel += (_, e) =>
        {
            if (services.ScrollableWidth <= 0) return;
            services.ScrollToHorizontalOffset(services.HorizontalOffset - e.Delta);
            e.Handled = true;
        };
        search = Identify(new TextBox { MinWidth = 90, MaxWidth = 190, VerticalContentAlignment = VerticalAlignment.Center,
            Height = 28, Text = Filter.Text ?? "" }, "tasks.search", Labels.Text("searchTasks"));
        var placeholder = Text(Labels.Text("searchTasks"), 12.5, true);
        placeholder.Margin = new(8, 0, 6, 0);
        placeholder.IsHitTestVisible = false;
        Show(placeholder, search.Text.Length == 0);
        search.TextChanged += (_, _) =>
        {
            Show(placeholder, search.Text.Length == 0);
            if (search.Text != (Filter.Text ?? "")) Change(Filter with { Text = search.Text.Length == 0 ? null : search.Text });
        };
        var field = new Grid { Children = { search, placeholder }, HorizontalAlignment = HorizontalAlignment.Right,
            MinWidth = 90, MaxWidth = 190, Width = 190 };
        filters = new("tasks.filter", Labels.Text("filter"), Filters, "M0,3 H13 M2,6.5 H11 M4,10 H9");
        sort = new("tasks.sort", Labels.Text("sortTitle"), Sorts, "M3,12 V1 M0,4 L3,1 6,4 M10,1 V12 M7,9 L10,12 13,9");
        var tools = Row(8, 0, services, field, filters, sort);
        void FitSearch()
        {
            double available = tools.ActualWidth - filters.ActualWidth - sort.ActualWidth - 24;
            field.Width = Math.Clamp(available - chips.DesiredSize.Width, 90, 190);
        }
        tools.SizeChanged += (_, _) => FitSearch();
        chips.SizeChanged += (_, _) => FitSearch();
        sort.SizeChanged += (_, _) => FitSearch();
        tags = new() { Margin = new(0, 10, -6, -6) };
        hint = Note("");
        hint.TextWrapping = TextWrapping.Wrap;
        import = Row(8, 0, hint, Link("tasks.recording", Host.Ui.Text("common.open_settings"), () => _ = Host.OpenRecording()));
        import.HorizontalAlignment = HorizontalAlignment.Left;
        import.Margin = new(0, 10, 0, 0);
        Show(import, false);
        var exportFailure = Identify(Note(Labels.Text("exportFailed")), "tasks.exportError");
        AutomationProperties.SetLiveSetting(exportFailure, AutomationLiveSetting.Polite);
        var retry = Identify(new Button { Content = Host.Ui.Text("connections.retry") }, "tasks.retryExport", Host.Ui.Text("connections.retry"));
        retry.Click += async (_, _) => await Save();
        error = Row(10, 0, exportFailure, retry);
        error.Margin = new(0, 22, 0, 0);
        Show(error, false);
        Body.Children.Add(Stack(0, tools, tags, import, error));
        UpdateFilters();
    }

    private void CloseMenus()
    {
        foreach (var button in new[] { filters, sort, range }) button.ContextMenu.IsOpen = false;
        foreach (var card in cards.Values)
            foreach (var line in card.Lines.Values) line.Button.ContextMenu.IsOpen = false;
    }

    private string RangeName(HistoryTaskRange value)
    {
        string Date(long ms)
        {
            string day = Format.Label(ms, "MMMd"), year = Format.Label(ms, "y");
            return Host.Ui.Language == "zh-Hans" ? year + day : day + (char.IsDigit(day[0]) ? " " : ", ") + year;
        }
        return value.Kind switch
        {
            "day" when value.Start is long at => Date(at),
            "span" when value.Start is long from && value.End is long until => Labels.Text("range", Date(from), Date(until - 1)),
            "all" => Labels.Text("all"),
            _ => Labels.Text("recentDays", value.Kind == "thirtyDays" ? "30" : "7")
        };
    }

    private IEnumerable<MenuItem> Ranges()
    {
        List<HistoryTaskRange> items = [new("sevenDays"), new("thirtyDays"), new("all")];
        if (Filter.Range.Kind is "day" or "span") items.Insert(0, Filter.Range);
        return items.Select(r => Option("tasks.range." + r.Kind, RangeName(r), r == Filter.Range, () => Change(Filter with { Range = r })));
    }

    private IEnumerable<MenuItem> Sorts() =>
        new[] { "newest", "value", "tokens", "duration", "slowest" }.Select(key =>
            Option("tasks.sort." + key, Labels.Text("sort." + key), Filter.Sort == key, () => Change(Filter with { Sort = key })));

    private IEnumerable<(string? Id, string Title)> Models()
    {
        yield return (null, Labels.Text("allModels"));
        if (ListPage is not { } list) yield break;
        HashSet<string> seen = [];
        foreach (var item in list.ModelsInRange)
            if ((Filter.Provider == null || item.Provider == Filter.Provider) && seen.Add(item.Model))
                yield return (item.Model, list.ModelName(item.Provider, item.Model));
        if (Filter.Model is { } model && !seen.Contains(model) &&
            (Filter.Provider ?? list.ModelsInRange.FirstOrDefault(m => m.Model == model)?.Provider) is { } provider)
            yield return (model, list.ModelName(provider, model));
    }

    private IEnumerable<MenuItem> Filters()
    {
        MenuItem Group<T>(string key, IEnumerable<(T Id, string Title)> items, T selected, Action<T> choose)
        {
            var group = Identify(new MenuItem { Header = Labels.Text(key) }, "tasks.filter." + key, Labels.Text(key));
            foreach (var item in items)
                group.Items.Add(Option("tasks.filter." + key + "." + group.Items.Count, item.Title,
                    EqualityComparer<T>.Default.Equals(item.Id, selected), () => choose(item.Id)));
            return group;
        }
        yield return Group("source", choices.Sources, Filter.Source, s => Change(Filter with { Source = s }));
        if (!Host.HideProjects)
        {
            List<(HistoryFolder?, string)> folders = [(null, Labels.Text("allProjects"))];
            foreach (var folder in ListPage?.Folders ?? [])
                folders.Add((folder, choices.Project(folder.Name, folder.Host)));
            var current = ListPage?.Folders.FirstOrDefault(f => f.Name == Filter.Project && f.Host == Filter.Host);
            yield return Group("project", folders, current, f => Change(Filter with { Project = f?.Name, Host = f?.Host }));
        }
        yield return Group("model", Models(), Filter.Model, m => Change(Filter with { Model = m }));
        string?[] results = [null, "completed", "interrupted", "failed", "unconfirmed", "running", "waiting"];
        yield return Group("result", results.Select(key => (key, Labels.Text(key ?? "all"))), Filter.Result,
            r => Change(Filter with { Result = r }));
    }

    private IEnumerable<(string Key, string Title, Func<HistoryTaskQuery, HistoryTaskQuery> Remove)> Tags()
    {
        if (choices.Source(Filter.Source) is string source)
            yield return ("source", source, q => q with { Source = null });
        if (!Host.HideProjects && Filter.Project is string project)
            yield return ("project", choices.Project(project, Filter.Host), q => q with { Project = null, Host = null });
        if (Filter.Model is string model)
            yield return ("model", Models().FirstOrDefault(m => m.Id == model).Title ?? model, q => q with { Model = null });
        if (Filter.Result is string result)
            yield return ("result", Labels.Text(result), q => q with { Result = null });
        if (Filter.Slot is int slot)
            yield return ("slot", Format.SlotLabel(slot), q => q with { Slot = null });
    }

    private void UpdateFilters()
    {
        var list = ListPage ?? new HistoryTasksReply("");
        choices = new(Format, list, list.Folders);
        range.SetCaption(RangeName(Filter.Range));
        sort.SetCaption(Labels.Text("sort." + Filter.Sort));
        if (search.Text != (Filter.Text ?? "")) search.Text = Filter.Text ?? "";
        var ids = list.ProvidersInRange.Distinct().ToList();
        if (Filter.Provider is { } current && !ids.Contains(current)) ids.Add(current);
        List<FrameworkElement> buttons = [];
        if (ids.Count > 1 || Filter.Provider != null)
        {
            foreach (string? id in ids.Prepend<string?>(null))
            {
                string key = id ?? "";
                string label = id == null ? Labels.Text("all") : list.Providers.GetValueOrDefault(id) ?? Host.ProviderName(id);
                bool active = Filter.Provider == id;
                if (!providers.TryGetValue(key, out var entry) || entry.Label != label || entry.Active != active)
                {
                    var chip = kit.Chip(label, id, active, () => Change(Filter with { Provider = id }));
                    if (active && chip.Content is Border surface)
                    {
                        var marker = new HistoryDecoration((dc, p, bounds) =>
                        {
                            if (p.HighContrast) dc.DrawRoundedRectangle(null, HistoryDrawing.Stroke(p.Highlight, 2), bounds, 11, 11);
                        }) { Margin = new(-10, 0, -10, 0), IsHitTestVisible = false };
                        var text = surface.Child;
                        surface.Child = null;
                        surface.Child = new Grid { Children = { marker, text } };
                    }
                    if (entry.Button != null)
                    {
                        var content = chip.Content;
                        chip.Content = null;
                        entry.Button.Content = content;
                        AutomationProperties.SetItemStatus(entry.Button, AutomationProperties.GetItemStatus(chip));
                        chip = entry.Button;
                    }
                    providers[key] = (label, active, chip);
                }
                var button = Identify(providers[key].Button, "tasks.service." + (id ?? "all"), label);
                button.Margin = new(buttons.Count > 0 ? 6 : 0, 0, 0, 0);
                buttons.Add(button);
            }
        }
        ArrangeChildren(chips, buttons);
        Show(services, buttons.Count > 0);
        List<FrameworkElement> views = [];
        foreach (var tag in Tags())
        {
            if (!applied.TryGetValue(tag.Key, out var prior) || prior.Title != tag.Title)
            {
                var view = (Border)kit.FilterTag(tag.Title, () => Change(tag.Remove(Filter)));
                Identify((Button)((Grid)view.Child).Children[1], "tasks.remove." + tag.Key);
                view.Margin = new(0, 0, 6, 6);
                view.MaxWidth = 500;
                applied[tag.Key] = (tag.Title, view);
            }
            views.Add(applied[tag.Key].Tag);
        }
        ArrangeChildren(tags, views);
        Show(tags, views.Count > 0);
    }

    private void ClearFilters() => Change(Filter with
    {
        Source = null, Project = null, Host = null, Model = null, Result = null, Slot = null, Text = null
    });
}
