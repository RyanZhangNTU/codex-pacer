using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using static CodexPacer.Windows.HistoryControls;
using static CodexPacer.Windows.HistoryPageParts;

namespace CodexPacer.Windows;

internal sealed partial class HistoryStatsPage : HistoryPage
{
    private const string Prefix = "settings.history.stats.";
    private HistoryStatsQuery query = new(), shown = new();
    private HistoryStatsReply? data;
    private HistoryOverview Overview => data!.Overview;
    private HistoryStatsAxis axis = null!;
    private HistoryChoices choices = null!;
    private HistoryModelColors colors = null!;
    private HistoryControls kit = null!;
    private TextBlock subtitle = null!;
    private Button back = null!, next = null!;
    private HistoryServiceChips services = null!;
    private ComboBox project = null!;
    private (HistoryFolder? Folder, string Name)[] folders = [];
    private bool updating;
    private StackPanel highlights = null!, spending = null!;
    private FrameworkElement filters = null!, empty = null!;

    internal HistoryStatsPage(IHistoryHost host) : base(host, HistorySlot.Stats) { }

    protected override void OnOpen()
    {
        if (Host.Client is { } client) query = client.StatsDisplay;
        kit = new(Format);
        var title = Heading(Host.Ui.Text("main.pane.stats"), Prefix + "title");
        subtitle = Identify(Text("", 12.5, true), Prefix + "subtitle");
        var period = Options("period", title.Text, [("week", "week"), ("month", "month"), ("year", "yearPeriod")],
            query.Period, p => Change(query with { Period = p }));
        back = Identify(kit.Arrow(false, () => Jump(data?.Overview.Back)), Prefix + "back");
        next = Identify(kit.Arrow(true, () => Jump(data?.Overview.Next)), Prefix + "next");
        SetHeader(Row(6, 0, Stack(3, title, subtitle), period, back, next));
        ResetBody();
    }

    private Border Options(string part, string name, (string Id, string Key)[] options, string current, Action<string> change)
    {
        var track = Segmented(name, options.Select(x => (x.Id, Labels.Text(x.Key))).ToArray(), current, change);
        var row = (StackPanel)track.Child;
        for (int i = 0; i < options.Length; i++)
            Identify((RadioButton)row.Children[i], Prefix + part + "." + options[i].Id);
        return Identify(track, Prefix + part);
    }

    protected override void OnSourcesChanged()
    {
        services.CloseMenu();
        project.IsDropDownOpen = false;
        grouping.IsDropDownOpen = false;
        if (Host.HideProjects)
            query = query with { Project = null, Host = null, Grouping = query.Grouping == "project" ? "service" : query.Grouping };
        ResetBody();
    }

    protected override void OnLeave()
    {
        if (Host.Client is { } client)
            client.StatsDisplay = new(Metric: query.Metric, Grouping: query.Grouping, Axis: query.Axis);
        services.CloseMenu();
        project.IsDropDownOpen = grouping.IsDropDownOpen = false;
    }

    private void ResetBody()
    {
        data = null;
        shown = query;
        subtitle.Text = "";
        back.IsEnabled = next.IsEnabled = false;
        folders = [];
        project = Identify(new ComboBox { MaxWidth = 190, VerticalAlignment = VerticalAlignment.Center },
            Prefix + "project", Labels.Text("project"));
        project.SelectionChanged += (_, _) =>
        {
            if (updating || Host.HideProjects || (uint)project.SelectedIndex >= folders.Length) return;
            var folder = folders[project.SelectedIndex].Folder;
            Change(query with { Project = folder?.Name, Host = folder?.Host });
        };
        project.DropDownClosed += (sender, _) =>
        {
            if (IsOpen && sender == project && data != null && !Host.HideProjects) UpdateFilters();
        };
        services = new(kit, Prefix, ChooseService);
        var scale = Options("axis", Host.Ui.Text("main.pane.stats"), [("date", "date"), ("hour", "hour")],
            query.Axis, a => Change(query with { Axis = a }));
        filters = Row(8, 0, services, project, scale);
        filters.Visibility = Visibility.Collapsed;
        empty = Identify(kit.Nothing(), Prefix + "empty");
        empty.Visibility = Visibility.Collapsed;
        highlights = new();
        spending = new();
        spends.Clear();
        Body.Children.Add(filters);
        Body.Children.Add(highlights);
        Body.Children.Add(empty);
        BuildUsage();
        BuildModels();
        BuildProjects();
        BuildHabits();
        Body.Children.Add(spending);
    }

    private void Jump(long? anchor)
    {
        if (anchor != null) Change(query with { Anchor = anchor });
    }

    private void ChooseService(string? provider)
    {
        if (provider == query.Provider) return;
        var module = Host.Snapshot?.Modules?.FirstOrDefault(m => m.Provider == provider);
        bool paid = module?.Balance is "wallet" or "accountCredits" || module?.ReportsAccountCredits == true ||
            (data?.Overview.Spending.Any(s => s.Provider == provider) == true && !Overview.Quota.Any(q => q.Provider == provider));
        Change(query with { Provider = provider, Project = null, Host = null,
            Metric = provider != null && paid && query.Metric == "quota" ? "time" : query.Metric });
    }

    private void Change(HistoryStatsQuery selection)
    {
        if (!IsOpen || query == selection) return;
        bool displayOnly = query.Period == selection.Period && query.Anchor == selection.Anchor &&
            query.Provider == selection.Provider && query.Project == selection.Project && query.Host == selection.Host;
        query = selection;
        if (displayOnly)
        {
            if (data == null) return;
            var previous = shown;
            shown = shown with { Metric = query.Metric, Grouping = query.Grouping, Axis = query.Axis };
            UpdateUsage(Overview.Usage != null || Overview.Quota.Length > 0);
            if (previous.Axis != shown.Axis) UpdateModels();
            if (previous.Metric != shown.Metric) UpdateProjects();
            return;
        }
        if (data != null) UpdateFilters();
        Refresh();
    }

    protected override Task Load()
    {
        var request = query;
        return Read((client, token) => client.StatsAsync(request, token), reply =>
        {
            var before = data;
            data = reply;
            shown = query;
            axis = new(Overview, Format);
            choices = Host.HideProjects ? new(Format, new HistoryStatsReply(Overview), []) : new(Format, reply, Overview.Folders);
            if (before == null || !before.Overview.ModelOrder.SequenceEqual(Overview.ModelOrder) ||
                !before.MixedVendors.SequenceEqual(reply.MixedVendors))
                colors = new(Overview.ModelOrder, reply.MixedVendors);
            subtitle.Text = Overview.Title;
            back.IsEnabled = true;
            next.IsEnabled = Overview.Next != null;
            UpdateFilters();
            UpdateHighlights(before?.Overview);
            bool available = Overview.Usage != null || Overview.Quota.Length > 0;
            empty.Visibility = available ? Visibility.Collapsed : Visibility.Visible;
            UpdateUsage(available);
            UpdateModels();
            UpdateProjects();
            UpdateHabits();
            UpdateSpending();
        });
    }

    private void UpdateFilters()
    {
        filters.Visibility = Visibility.Visible;
        services.Update(Overview.Providers, query.Provider, ProviderName, true);
        project.Visibility = Host.HideProjects ? Visibility.Collapsed : Visibility.Visible;
        if (Host.HideProjects || project.IsDropDownOpen) return;
        var selected = query.Project == null ? null : new HistoryFolder(query.Project, query.Host);
        List<(HistoryFolder? Folder, string Name)> items = [(null, Labels.Text("allProjects"))];
        foreach (var folder in Overview.Folders) items.Add((folder, choices.Project(folder.Name, folder.Host)));
        if (selected != null && !Overview.Folders.Contains(selected))
            items.Add((selected, choices.Project(selected.Name, selected.Host)));
        updating = true;
        try
        {
            if (!folders.SequenceEqual(items))
            {
                folders = items.ToArray();
                project.ItemsSource = folders.Select(x => x.Name).ToArray();
            }
            project.SelectedIndex = Array.FindIndex(folders, x => x.Folder == selected);
        }
        finally { updating = false; }
    }

    private string ProviderName(string id) => data!.Providers.GetValueOrDefault(id) ?? Host.ProviderName(id);
    private HistoryTaskRange Span => HistoryTaskRange.Span(Overview.Start, Overview.End);

    private void OpenTasks(HistoryTaskRange range, int? slot = null, HistoryFolder? folder = null,
        ModelKey? model = null)
    {
        if (!IsOpen || data == null) return;
        bool split = model is { } key && VisibleModels.Any(m =>
            m.Provider == key.Provider && m.Model == key.Model && m.SpeedMode != key.Mode);
        var selection = new HistoryTaskQuery(range, Provider: model?.Provider ?? shown.Provider,
            Project: Host.HideProjects ? null : folder?.Name ?? shown.Project,
            Host: Host.HideProjects ? null : folder == null ? shown.Host : folder.Host,
            Model: model?.Model, Slot: slot, SpeedMode: split ? model?.Mode : null);
        _ = Host.OpenTasks(selection);
    }

    private void OpenBin(int i) => OpenTasks(HistoryStatsAxis.Range(Overview, i));

    private void UpdateHighlights(HistoryOverview? previous)
    {
        if (previous != null && previous.Insights.SequenceEqual(Overview.Insights)) return;
        highlights.Children.Clear();
        if (Overview.Insights.Length == 0) return;
        var rows = Overview.Insights.Select(item =>
        {
            var icon = Glyph(item.Kind switch
            {
                "time" => "clock", "tokens" => "chart.xyaxis.line", "rewrites" => "arrow.clockwise",
                "slower" => "speedometer", _ => "chart.pie"
            }, 12);
            if (item.Severity == "attention") icon.SetResourceReference(IconGlyph.InkProperty, "SettingsWarning");
            var text = Text(item.Text, 13);
            text.TextWrapping = TextWrapping.Wrap;
            return Row(10, 1, new Border { Width = 18, Child = icon }, text);
        }).ToArray();
        highlights.Children.Add(Section("insights", Card(rows)));
    }

    private FrameworkElement Section(string key, FrameworkElement card, FrameworkElement? trailing = null, TextBlock? caption = null)
    {
        var section = kit.Section(Labels.Text(key), card, trailing: trailing, caption: caption);
        section.Margin = new(0, 22, 0, 0);
        return Identify(section, Prefix + key);
    }
}
