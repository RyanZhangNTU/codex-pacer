using System;
using System.Collections.Generic;
using System.Linq;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Threading;
using CodexPacer.Windows;

internal sealed class HistoryPageSampleHost : IHistoryHost
{
    public UiText Ui => Format.Labels.Catalog;
    public HistoryClient? Client { get; set; }
    public HistoryFormat Format { get; }
    public EngineSnapshot? Snapshot { get; set; }
    public bool HideProjects { get; set; }
    public bool Busy { get; set; }
    public Window Owner => throw new InvalidOperationException("A sample page has no owner.");
    public IReadOnlyList<string> ProviderOrder => (Snapshot?.Modules ?? []).Select(m => m.Provider).ToArray();
    public IReadOnlyList<string> EnabledProviders => (Snapshot?.Modules ?? []).Where(m => m.Enabled).Select(m => m.Provider).ToArray();
    public double ScrollOffset { get; set; }
    internal StackPanel Root { get; } = new();
    internal HistoryTaskQuery? Selection { get; set; }
    internal List<string> Commands { get; } = [];
    internal HistoryPageSampleHost(HistorySamples samples, bool dark = false)
    {
        Client = samples.Client();
        Format = samples.Format;
        Root.Resources.MergedDictionaries.Add(new ResourceDictionary { Source = new Uri("/CodexPacer;component/SettingsStyles.xaml", UriKind.Relative) });
        SettingsPalette.Apply(Root.Resources, dark, true, main: true);
    }
    public string ProviderName(string id) => Snapshot?.Modules?.FirstOrDefault(m => m.Provider == id)?.DisplayName ?? id;
    public Task Send(string command, object? parameters = null) { Commands.Add(command); return Task.CompletedTask; }
    public Task OpenTasks(HistoryTaskQuery filter) { Selection = filter; return Task.CompletedTask; }
    public void OpenTask(HistoryPageLink link, HistoryTaskQuery? filter = null) => throw new InvalidOperationException();
    public bool Back() => false;
    public Task OpenQuota(string provider, bool showResets = false) => throw new InvalidOperationException();
    public Task OpenRecording() => throw new InvalidOperationException();
    public Task OpenPane(string pane) { Commands.Add(pane); return Task.CompletedTask; }
    public Task OpenChat(string taskId) => throw new InvalidOperationException();
    public void ShowIssue(string key) => throw new InvalidOperationException(key);
    public void ScrollToTop() => ScrollOffset = 0;
    public void SetHeader(HistoryPage page, FrameworkElement element)
    {
        element.Margin = new(0, 0, 0, 22);
        if (Root.Children.Count > 1) Root.Children.RemoveAt(0);
        Root.Children.Insert(0, element);
    }

    internal void Mount(HistoryPage page)
    {
        Root.Children.Add(page);
        page.Open();
    }
    internal void Layout(double width = 640)
    {
        Root.Measure(new(width, double.PositiveInfinity));
        Root.Arrange(new Rect(0, 0, width, Root.DesiredSize.Height));
        Root.UpdateLayout();
    }
    internal static IEnumerable<FrameworkElement> Tree(DependencyObject parent)
    {
        if (parent is FrameworkElement element) yield return element;
        for (int i = 0; i < VisualTreeHelper.GetChildrenCount(parent); i++)
            foreach (var child in Tree(VisualTreeHelper.GetChild(parent, i))) yield return child;
    }
    internal T Find<T>(string id) where T : FrameworkElement
    {
        Layout();
        return Tree(Root).OfType<T>().Single(item => AutomationProperties.GetAutomationId(item) == id);
    }
    internal void Click(string id) => Find<Button>(id).RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
    internal bool Says(string text)
    {
        static bool Shown(DependencyObject? element)
        {
            for (; element != null; element = VisualTreeHelper.GetParent(element))
                if (element is UIElement { Visibility: not Visibility.Visible }) return false;
            return true;
        }
        return Tree(Root).OfType<TextBlock>().Any(b => b.Text == text && Shown(b));
    }
}

internal static class HistoryStatsChecks
{
    private const string Id = "settings.history.stats.";
    private static void Check(bool ok, string message)
    {
        if (!ok) throw new InvalidOperationException("History Stats " + message);
    }

    internal static async Task Run()
    {
        foreach (string language in new[] { "en", "zh-Hans" })
        {
            var samples = new HistorySamples(language);
            var host = new HistoryPageSampleHost(samples);
            var requests = new List<JsonElement>();
            host.Client = samples.Client((method, body) => { if (method == "historyStats") requests.Add(body); });
            var page = new HistoryStatsPage(host);
            host.Mount(page);
            await page.Work;
            var f = host.Format;
            var week = samples.Week.Overview;
            var tasks = host.Find<HistoryColumns>(Id + "days");
            var period = host.Find<Border>(Id + "period");
            Check(period.ActualHeight == host.Find<Border>(Id + "axis").ActualHeight &&
                period.ActualHeight == host.Find<Button>(Id + "back").ActualHeight &&
                period.VerticalAlignment == VerticalAlignment.Center, "period, axis and arrows share a height");
            var series = week.Metric("time")!;
            Check(requests[0].GetProperty("period").GetString() == "week" && week.Bins.Length == 7 &&
                !requests[0].TryGetProperty("anchor", out _) && !host.Find<Button>(Id + "next").IsEnabled, "initial week");
            Check(tasks.Average == series.Values.Select(v => v / 3_600_000).Average() && host.Says(f.Labels.Text("avg")),
                "mean of measured bins in hours");
            tasks.HoverAt(new Point(tasks.Plot.Right - 2, tasks.Plot.Top + 30));
            Check(tasks.FocusedIndex == 6 && host.Says(new HistoryStatsAxis(week, f).Titles[6]), "last day hover");
            tasks.HandleKey(Key.Enter);
            Check(host.Selection?.Range == HistoryTaskRange.Day(f.Midnight(samples.Now)), "last day opens the anchor");
            tasks.SetFocus(null);
            var menu = host.Find<ComboBox>(Id + "grouping");
            Check(menu.Items.Count == 4, "time omits type and agent");
            page.Refresh();
            await page.Work;
            Check(host.Find<HistoryColumns>(Id + "days") == tasks && host.Find<ComboBox>(Id + "grouping") == menu, "refresh keeps controls");
            host.Click(Id + "provider.claude");
            host.Find<ComboBox>(Id + "project").SelectedIndex = 2;
            Check(requests.Count == 4, "activation, service and project each read again");
            host.Click(Id + "metric.tokens");
            Check(menu.Items.Count == 6, "all token groupings");
            menu.SelectedIndex = 2;
            Check(menu.SelectedIndex == 2 && requests.Count == 4, "metric and model grouping use the current week");
            var bar = host.Find<HistoryColumns>(Id + "days");
            bar.HandleKey(Key.End);
            bar.HandleKey(Key.Space);
            Check(host.Selection == new HistoryTaskQuery(HistoryTaskRange.Day(week.Bins[^1].Start), Provider: "claude",
                Project: "sample-app", Host: "host01"), "a chart adds a day to the selected remote folder and service");
            host.Click(Id + "model.codex.astra.open");
            Check(host.Selection == new HistoryTaskQuery(HistoryTaskRange.Span(week.Start, week.End), Provider: "codex",
                Project: "sample-app", Host: "host01", Model: "astra"), "model replaces the service and keeps the folder");
            host.Click(Id + "project.0");
            Check(host.Selection is { Project: "sample-app", Host: null, Provider: "claude" }, "local project replaces remote host");
            host.Find<RadioButton>(Id + "axis.hour").IsChecked = true;
            Check(requests.Count == 4, "hour view uses the current week");
            var heat = host.Find<HistoryHeatMap>(Id + "hours.all");
            Check(host.Says(f.Labels.Text("busiestHour")), "busiest hour at rest");
            host.Selection = null;
            heat.SetFocus(0);
            heat.HandleKey(Key.Enter);
            Check(host.Selection == null, "zero heat has no action");
            heat.SetFocus(32);
            heat.HandleKey(Key.Enter);
            Check(host.Selection?.Slot == 32 && host.Selection.Range == HistoryTaskRange.Span(week.Start, week.End)
                && host.Says(f.SlotLabel(32)), "hour of week");
            host.Click(Id + "model.claude.claude-opus-5-6");
            host.Find<RadioButton>(Id + "measure.ttft").IsChecked = true;
            var range = host.Find<HistoryRangeChart>(Id + "range");
            range.HandleKey(Key.End);
            Check(range.FocusedIndex == 23 && host.Says("23:00–24:00"), "hourly TTFT band");
            range.SetFocus(3);
            Check(host.Says(f.Labels.Text("noSpeed")), "bands keep gaps");
            host.Click(Id + "provider.codex");
            Check(requests.Count == 5 && requests[^1].GetProperty("grouping").GetString() == "model" &&
                requests[^1].GetProperty("metric").GetString() == "tokens" && requests[^1].GetProperty("axis").GetString() == "hour",
                "the next read keeps the metric, model grouping and hour view");
            Check(!requests[^1].TryGetProperty("host", out _) && !requests[^1].TryGetProperty("project", out _), "service clears project");
            host.Find<RadioButton>(Id + "axis.date").IsChecked = true;
            host.Find<RadioButton>(Id + "period.year").IsChecked = true;
            var year = samples.Year.Overview;
            var december = host.Find<HistoryColumns>(Id + "days");
            december.HandleKey(Key.End);
            december.HandleKey(Key.Enter);
            Check(year.Bins.Length == 12 && host.Selection?.Range == HistoryTaskRange.Span(year.Bins[11].Start, year.End), "December is a span");
            var spending = host.Find<HistoryColumns>(Id + "spend.new-service.days");
            spending.HandleKey(Key.End);
            spending.HandleKey(Key.Enter);
            Check(host.Selection?.Provider == "codex" && host.Selection.Range.End == year.End, "spend uses Stats filters");
            var activity = host.Find<HistoryActivityGrid>(Id + "activity");
            activity.HandleKey(Key.End);
            activity.HandleKey(Key.Enter);
            Check(host.Selection?.Range == HistoryTaskRange.Day(f.Midnight(samples.Now)), "activity day");
            host.Client = Reply(Expanded(samples));
            page.Refresh();
            await page.Work;
            Check(AutomationProperties.GetName(host.Find<Button>(Id + "project.0")).StartsWith("sample-09,", StringComparison.Ordinal),
                "projects sort by descending tokens");
            var expanded = Expanded(samples);
            var dollarSpend = expanded.Overview.Spending[0] with { Unit = "usd", Total = 134.5 };
            host.Client = Reply(expanded with { Overview = expanded.Overview with
            {
                Spending = [dollarSpend, expanded.Overview.Spending[1]],
                Cache = expanded.Overview.Cache! with { Extra = [new("deepseek", null, null, Usd: .24)] }
            } });
            page.Refresh(); await page.Work;
            var walletChart = host.Find<HistoryColumns>(Id + "spend.deepseek.days");
            Check(host.Says("$134.50") && walletChart.ValueLabel?.Invoke(.05) == "$0.05" &&
                host.Says(f.Labels.Text("estimate", "$0.24")), "dollar spend, chart labels and extra cache cost");
            host.Client = Reply(expanded);
            page.Refresh(); await page.Work;
            host.Click(Id + "projects.all");
            host.Click(Id + "project.9");
            Check(host.Selection?.Project == "sample-00", "show all projects");
            host.Click(Id + "metric.time");
            host.Click(Id + "project.0");
            Check(host.Selection?.Project == "sample-00", "rank follows the selected number");
            host.Click(Id + "metric.quota");
            host.Find<RadioButton>(Id + "axis.hour").IsChecked = true;
            var first = host.Find<HistoryHeatMap>(Id + "hours.codex");
            first.SetFocus(32);
            Check(host.Find<HistoryHeatMap>(Id + "hours.claude").FocusedIndex == 32 &&
                !host.Says(f.Labels.Text("busiestHour")), "quota maps share the same slot");
            host.Client = samples.Client();
            host.Find<RadioButton>(Id + "axis.date").IsChecked = true;
            host.Click(Id + "metric.tokens");
            host.HideProjects = true;
            page.SourcesChanged();
            await page.Work;
            Check(host.Find<ComboBox>(Id + "project").Visibility == Visibility.Collapsed &&
                host.Find<ComboBox>(Id + "grouping").Items.Count == 5, "privacy hides project controls");
            host.Find<ComboBox>(Id + "grouping").SelectedIndex = 3;
            host.Layout(575);
            var exposed = HistoryPageSampleHost.Tree(host.Root).SelectMany(e => new[]
            {
                AutomationProperties.GetName(e), AutomationProperties.GetHelpText(e), (e as TextBlock)?.Text ?? ""
            });
            Check(!exposed.Any(t => t.Contains("sample-app") || t.Contains("workbench") || t.Contains("Ubuntu")), "untrusted names are never shown");
            Check(f.Tokens(15_800_000) == f.Number(15.8, 1) + "M", "compact tokens");
            if (language == "en") Check(f.Labels.Text("comparison.week") == "vs previous 7 days" &&
                f.Labels.Text("compare.week") == "the previous 7 days", "separate comparison labels");
            page.Leave();
            await Quotas(samples);
            await ProjectShares(samples);
            await ModelColors(samples);
            await SpeedModes(samples);
        }
        await Navigation();
        if (!PresentationInput.SkipForeground("HistoryStatsChecks.RefreshFocus")) await RefreshFocus();
    }

    private static async Task ProjectShares(HistorySamples samples)
    {
        // The content widths of the smallest and the default window.
        const double smallest = 575, normal = 695;
        var week = samples.Week.Overview;
        var project = week.Projects[0];
        var usage = project.Usage with { Share = new(88.8, 100) };
        var host = new HistoryPageSampleHost(samples);
        var labels = host.Format.Labels;
        string share = host.Format.Percent(88.8);
        var page = new HistoryStatsPage(host);
        host.Mount(page);
        await page.Work;
        var section = host.Find<FrameworkElement>(Id + "projects");
        var row = host.Find<Button>(Id + "project.0");
        IEnumerable<TextBlock> Texts(FrameworkElement parent) => HistoryPageSampleHost.Tree(parent).OfType<TextBlock>();
        void Whole(TextBlock block, string message)
        {
            double room = block.ActualWidth;
            block.ClearValue(FrameworkElement.WidthProperty);
            block.Measure(new(double.PositiveInfinity, double.PositiveInfinity));
            Check(block.DesiredSize.Width <= room, $"{message}: {block.DesiredSize.Width:0.##} of {room:0.##}");
        }
        foreach (int count in new[] { 1, 2, 3 })
        {
            var services = new[] { "codex", "claude", "antigravity" }.Take(count).Select(p => new HistoryServiceUsage(p, usage)).ToArray();
            host.Client = Reply(samples.Week with { Overview = week with { Projects = [project with { Services = services }] } });
            page.Refresh();
            await page.Work;
            host.Layout(smallest);
            Whole(Texts(row).Single(b => b.Inlines.OfType<System.Windows.Documents.Run>().Count(r => r.Text == share) == count),
                count + " quota shares fit their column");
            Whole(Texts(row).Single(b => b.Text == project.Project), "the project name stays whole beside " + count + " quota shares");
        }
        host.Click(Id + "metric.hit");
        await page.Work;
        foreach (double width in new[] { normal, smallest, normal })
        {
            host.Layout(width);
            string[] Columns() => Texts(section).Where(b => !row.IsAncestorOf(b)).Select(b => b.Text).ToArray();
            string spoken = AutomationProperties.GetName(row);
            Check(Columns().Contains(labels.Text("column.hit")) && spoken.Contains(labels.Text("column.hit")), "cache hits have a column at " + width);
            Check(Columns().Contains(labels.Text("time")) == (width == normal) && spoken.Contains(labels.Text("time")) == (width == normal),
                "beside cache hits the task time needs the default width, not " + width);
            Whole(Texts(row).Single(b => b.Text == project.Project), "the project name stays whole beside cache hits at " + width);
        }
        page.Leave();
    }

    private static async Task Quotas(HistorySamples samples)
    {
        var reply = MultiQuota(samples);
        var host = new HistoryPageSampleHost(samples) { Client = Reply(reply) };
        var page = new HistoryStatsPage(host);
        host.Mount(page);
        await page.Work;
        host.Click(Id + "metric.quota");
        await page.Work;
        var f = host.Format;
        string gemini = reply.MeterName(new("antigravity", "gemini")), third = reply.MeterName(new("antigravity", "3p"));
        var tile = host.Find<Button>(Id + "metric.quota");
        string[] Amounts(double size) => HistoryPageSampleHost.Tree(tile).OfType<TextBlock>()
            .Where(b => b.FontSize == size).Select(b => b.Text).ToArray();
        string spoken = AutomationProperties.GetName(tile);
        Check(Amounts(13).SequenceEqual(["62%", "43%", "29%"]) && spoken.Contains(third + " 29%") &&
            !spoken.Contains(gemini) && host.Says(f.Labels.Text("was", "48% · 36% · 19%")), "one rounded value per service and its own prior");
        Check(host.Says(third + " · " + f.Labels.Text("extra")), "cache names the meter");
        string project = AutomationProperties.GetName(host.Find<Button>(Id + "project.0"));
        Check(project.Contains("Antigravity 7%") && !project.Contains("2%"), "project uses the largest eligible share per service");
        var chart = host.Find<HistoryColumns>(Id + "days");
        chart.SetFocus(0);
        string other = f.Labels.Text("other");
        Check(chart.AccessibleValue.Contains(gemini + " · " + other) && chart.AccessibleValue.Contains(third + " · " + other),
            "each quota has its own bar reading");
        var legend = host.Find<Border>(Id + "legend");
        var names = HistoryPageSampleHost.Tree(legend).OfType<TextBlock>().Where(b => b.Text == other).ToArray();
        Check(names.Length == 4 && AutomationProperties.GetName(names[^1]) == third + " · " + other, "short legend, full spoken name");
        host.Layout();
        var palette = new HistoryPalette(chart);
        var ink = HistoryPalette.Quota(reply, new("antigravity", "3p"))(palette);
        var bars = HistoryGallery.Drawings(VisualTreeHelper.GetDrawing(chart)!).OfType<GeometryDrawing>()
            .Where(d => d.Brush is SolidColorBrush b && b.Color == ink.Color && Math.Abs(b.Opacity - .42) < .001).ToArray();
        Check(bars.Length >= 7, "second quota has a translucent other-devices segment per day");
        double firstDay = chart.Plot.Left + chart.Plot.Width / reply.Overview.Bins.Length;
        int columns = HistoryGallery.Drawings(VisualTreeHelper.GetDrawing(chart)!).OfType<GeometryDrawing>()
            .Where(d => d.Brush is SolidColorBrush b && Math.Abs(b.Opacity - .42) < .001 && d.Bounds.Left < firstDay)
            .Select(d => d.Bounds.Left).Distinct().Count();
        Check(columns == 4, "four meters have distinct columns on the first day");
        host.Find<RadioButton>(Id + "axis.hour").IsChecked = true;
        var first = host.Find<HistoryHeatMap>(Id + "hours.antigravity/gemini");
        var second = host.Find<HistoryHeatMap>(Id + "hours.antigravity/3p");
        first.SetFocus(32);
        Check(second.FocusedIndex == 32 && host.Says(gemini) && host.Says(third) &&
            AutomationProperties.GetName(second).Contains(third) && first.AccessibleValue.EndsWith("6%") &&
            second.AccessibleValue.EndsWith("9%"), "one named heat map per meter, sharing a slot");
        var quotas = reply.Overview.Quota;
        host.Client = Reply(reply with { Overview = reply.Overview with { Quota = [quotas[0], quotas[1] with { Total = .3 }, .. quotas[2..]] } });
        host.Find<RadioButton>(Id + "axis.date").IsChecked = true;
        page.Refresh();
        await page.Work;
        host.Layout();
        Check(Amounts(13).SequenceEqual(["62%", "<1%", "29%"]) && AutomationProperties.GetName(tile).Contains(" <1%"),
            "a small share is not shown as none");
        var own = quotas[2..];
        host.Client = Reply(reply with { Overview = reply.Overview with { Quota = [own[0] with { Locals = [], Local = null }, own[1]] } });
        page.Refresh();
        await page.Work;
        host.Layout();
        Check(Amounts(16).SequenceEqual(["12.3%", "28.5%"]) && host.Says(third + " · " + other) &&
            host.Says(gemini), "one service shows both quotas and unpaired legends keep the name");
        var mixed = own[0] with { Total = 10, Local = 5, Undivided = 3,
            Values = [7, 3, null, null, null, null, null], Locals = [4, 1, null, null, null, null, null],
            UndividedValues = [3, null, null, null, null, null, null] };
        host.Client = Reply(reply with { Overview = reply.Overview with { Quota = [mixed] } });
        page.Refresh();
        await page.Work;
        chart = host.Find<HistoryColumns>(Id + "days");
        chart.SetFocus(0);
        Check(chart.AccessibleValue.Contains(gemini + " · " + f.Labels.Text("local") + " 4%") &&
            chart.AccessibleValue.Contains(gemini + " 3%") && !chart.AccessibleValue.Contains(other) && host.Says(gemini),
            "a rise without a split uses only the meter name");
        chart.SetFocus(1);
        Check(chart.AccessibleValue.Contains(gemini + " · " + other + " 2%") &&
            !chart.AccessibleValue.Contains(gemini + " 0%"), "only known shares count as other devices");
        host.Client = Reply(reply with { Overview = reply.Overview with { Quota = [own[0] with { Previous = null }] } });
        page.Refresh();
        await page.Work;
        host.Layout();
        Check(Amounts(20).SequenceEqual(["12.3%"]) && !AutomationProperties.GetName(tile).Contains(f.Labels.Text("was", "")),
            "single quota without a prior");
        page.Leave();
    }

    private static async Task SpeedModes(HistorySamples samples)
    {
        var week = samples.Week.Overview;
        var standard = week.Models[0];
        var fast = standard with { SpeedMode = HistorySpeed.Fast };
        var ultra = standard with { SpeedMode = HistorySpeed.Ultrafast };
        HistoryClient Models(params HistoryModelStat[] rows) => Reply(samples.Week with { Overview = week with { Models = rows } });
        var host = new HistoryPageSampleHost(samples) { Client = Models(standard, fast, ultra) };
        var page = new HistoryStatsPage(host);
        host.Mount(page);
        await page.Work;
        const string id = Id + "model.codex.astra";
        var initial = host.Find<HistoryRangeChart>(Id + "range");
        var pick = host.Find<Button>(id + ".fast");
        host.Click(id + ".fast");
        string name = "Astra " + host.Ui.Text("collab.fast");
        Check(AutomationProperties.GetItemStatus(pick) == host.Ui.Text("main.panel.selected") &&
            AutomationProperties.GetItemStatus(host.Find<Button>(id)).Length == 0 &&
            AutomationProperties.GetName(pick).StartsWith(name, StringComparison.Ordinal) &&
            AutomationProperties.GetName(host.Find<Button>(id + ".fast.open")).EndsWith(name, StringComparison.Ordinal) &&
            host.Find<HistoryRangeChart>(Id + "range") != initial, "each mode selects its own chart even for identical samples");
        host.Click(id + ".fast.open");
        Check(host.Selection is { Provider: "codex", Model: "astra", SpeedMode: HistorySpeed.Fast }, "open only Fast tasks");
        host.Click(id + ".ultrafast");
        Check(AutomationProperties.GetItemStatus(pick).Length == 0 &&
            HistoryPageSampleHost.Tree(host.Find<Border>(Id + "model.readout")).OfType<SpeedMark>().Single().Width == 14 * 1.52,
            "Ultrafast has its own selection and readout");
        host.Click(id + ".open");
        Check(host.Selection?.SpeedMode == HistorySpeed.Standard, "the unmarked row opens Standard tasks");

        var others = Enumerable.Range(1, 9).Select(i => standard with { Model = "other-" + i }).ToArray();
        host.Client = Models([.. others, fast, ultra]);
        page.Refresh();
        await page.Work;
        Check(host.Find<Button>(id + ".fast") == pick && !HistoryPageSampleHost.Tree(host.Root)
            .Any(e => AutomationProperties.GetAutomationId(e) == id + ".ultrafast"), "the table stops after ten rows");
        host.Click(id + ".fast.open");
        Check(host.Selection is { Model: "astra", SpeedMode: null }, "a cached row ignores a second mode outside the table");
        page.Leave();
    }

    private static async Task ModelColors(HistorySamples samples)
    {
        var week = samples.Week.Overview;
        var models = week.Models.Select(m => m with { Provider = "antigravity" }).ToArray();
        var metric = week.Metric("time")!;
        var groups = new Dictionary<string, HistorySeries[]>(metric.Groups)
        {
            ["model"] = metric.Groups["model"].Select(s => s with { Group = s.Group with { Provider = "antigravity" } }).ToArray()
        };
        var overview = week with
        {
            Models = models, ModelOrder = models.Select(m => new HistoryModelChoice(m.Provider, m.Model)).ToArray(),
            Metrics = [metric with { Groups = groups }],
            Spending = [week.Spending[0] with { Average = null, Values = [.009, .004, null, null, null, null, null] }]
        };
        var reply = samples.Week with { Overview = overview };
        var host = new HistoryPageSampleHost(samples) { Client = Reply(reply) };
        var page = new HistoryStatsPage(host);
        host.Mount(page);
        await page.Work;
        host.Find<ComboBox>(Id + "grouping").SelectedIndex = 1;
        string id = Id + "model.antigravity." + models[1].Model;
        host.Click(id);
        host.Client = Reply(reply with { MixedVendors = ["antigravity"] });
        page.Refresh();
        await page.Work;
        var expected = new HistoryModelColors(overview.ModelOrder, ["antigravity"]).Color("antigravity", models[1].Model);
        bool Painted(HistoryChart chart)
        {
            var ink = expected(new HistoryPalette(chart));
            return HistoryGallery.Drawings(VisualTreeHelper.GetDrawing(chart)!).OfType<GeometryDrawing>()
                .Any(d => d.Brush is SolidColorBrush b && b.Color == ink.Color && Math.Abs(b.Opacity - ink.Opacity) < .001);
        }
        Check(Painted(host.Find<HistoryColumns>(Id + "days")) && Painted(host.Find<HistoryRangeChart>(Id + "range")) &&
            Painted(HistoryPageSampleHost.Tree(host.Find<Button>(id)).OfType<HistoryRangeBar>().Single()),
            "model columns, trend and table follow mixed vendors on refresh");
        var spend = host.Find<HistoryColumns>(Id + "spend.new-service.days");
        var labels = HistoryGallery.Drawings(VisualTreeHelper.GetDrawing(spend)!).OfType<GlyphRunDrawing>()
            .Select(d => new string(d.GlyphRun.Characters.ToArray()));
        Check(string.Concat(labels).Contains("0.005"), "spend axis keeps sub-cent ticks distinct");
        page.Leave();
    }

    private static async Task RefreshFocus()
    {
        var samples = new HistorySamples();
        var settings = new PreferencesSession(new DesktopPreferences { LastSettingsPane = "stats" },
            _ => Task.CompletedTask, _ => true);
        var window = new SettingsWindow(UiText.For(false), settings, new DemoStartupRegistration(), true, historyClient: samples.Client())
            { ShowInTaskbar = false, AllowClose = true };
        try
        {
            window.Show();
            await window.HistoryOpening;
            var page = (HistoryStatsPage)window.CurrentHistoryPage!;
            await page.Work;
            window.Activate();
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            var services = HistoryPageSampleHost.Tree(page).OfType<HistoryServiceChips>().Single();
            var chip = HistoryPageSampleHost.Tree(services).OfType<Button>()
                .Single(b => AutomationProperties.GetAutomationId(b) == Id + "provider.claude");
            var picker = HistoryPageSampleHost.Tree(services).OfType<ComboBox>().Single();
            services.Width = 400;
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            Check(chip.IsVisible && !picker.IsVisible && chip.Focus(), "service chip takes focus");
            services.Width = 125;
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            Check(!chip.IsVisible && picker.IsKeyboardFocused && AutomationProperties.GetAutomationId(picker) == Id + "services.menu",
                "focus moves to the service menu");
            services.Width = 400;
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            Check(chip.IsKeyboardFocused, "wide row restores the focused chip");
            services.Width = 125;
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            picker.SelectedIndex = 1;
            await page.Work;
            services.Width = 400;
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            Check(Keyboard.FocusedElement is Button selected && AutomationProperties.GetAutomationId(selected) == Id + "provider.codex",
                "a changed selection receives focus");
            services.ClearValue(FrameworkElement.WidthProperty);
            var menu = HistoryPageSampleHost.Tree(page).OfType<ComboBox>()
                .Single(c => AutomationProperties.GetAutomationId(c) == Id + "grouping");
            Check(menu.Focus(), "grouping menu takes focus");
            menu.IsDropDownOpen = true;
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            page.Refresh();
            await page.Work;
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            Check(menu.IsDropDownOpen, "open menu survives refresh");
            menu.IsDropDownOpen = false;
            var chart = HistoryPageSampleHost.Tree(page).OfType<HistoryActivityGrid>().Single();
            Check(chart.Focus(), "activity takes focus");
            PresentationInput.KeyDown(chart, Key.End);
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            double offset = ((IHistoryHost)window).ScrollOffset;
            int? index = chart.FocusedIndex;
            page.Refresh();
            await page.Work;
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            Check(chart.IsKeyboardFocused && index == chart.FocusedIndex && Math.Abs(((IHistoryHost)window).ScrollOffset - offset) < 1,
                "refresh retains activity focus and viewport");
        }
        finally { window.Close(); }
    }

    private static async Task Navigation()
    {
        var sample = new HistorySamples();
        var pending = new List<(JsonElement Request, CancellationToken Token, TaskCompletionSource<object> Reply)>();
        var host = new HistoryPageSampleHost(sample)
        {
            Client = new HistoryClient((method, body, token) =>
            {
                if (method == "historyLeave") return Task.FromResult<object>(new HistoryEmpty());
                pending.Add((body, token, new(TaskCreationOptions.RunContinuationsAsynchronously)));
                return pending[^1].Reply.Task;
            })
        };
        var page = new HistoryStatsPage(host);
        host.Mount(page);
        Check(host.Find<FrameworkElement>(Id + "empty").Visibility == Visibility.Collapsed, "no empty state during first read");
        pending[0].Reply.SetResult(sample.Week);
        await page.Work;
        var original = host.Find<HistoryColumns>(Id + "days");
        host.Click(Id + "back");
        var week = sample.Week.Overview;
        Check(pending[1].Request.GetProperty("anchor").GetInt64() == week.Back && host.Find<HistoryColumns>(Id + "days") == original,
            "back uses engine anchor and keeps the original chart");
        var prior = week with { Start = week.Start - 604800000, End = week.Start, Next = week.Start, Title = "Earlier" };
        pending[1].Reply.SetResult(sample.Week with { Overview = prior });
        await page.Work;
        host.Click(Id + "next");
        Check(pending[2].Request.GetProperty("anchor").GetInt64() == week.Start, "forward to the same week");
        pending[2].Reply.SetResult(sample.Week);
        await page.Work;
        host.Find<RadioButton>(Id + "period.month").IsChecked = true;
        var slow = page.Work;
        host.Find<RadioButton>(Id + "period.year").IsChecked = true;
        Check(pending[3].Token.IsCancellationRequested, "superseded read cancelled");
        host.Click(Id + "metric.tokens");
        host.Find<ComboBox>(Id + "grouping").SelectedIndex = 2;
        host.Find<RadioButton>(Id + "axis.hour").IsChecked = true;
        Check(pending.Count == 5 && !pending[4].Token.IsCancellationRequested, "display choices keep the pending year read");
        pending[4].Reply.SetResult(sample.Year);
        await page.Work;
        Check(host.Find<HistoryHeatMap>(Id + "hours.all").Visibility == Visibility.Visible && host.Find<ComboBox>(Id + "grouping").Visibility == Visibility.Collapsed,
            "the reply keeps the hour view");
        host.Find<RadioButton>(Id + "axis.date").IsChecked = true;
        var grouping = host.Find<ComboBox>(Id + "grouping");
        Check(grouping.Items.Count == 6 && grouping.SelectedIndex == 2 && pending.Count == 5, "the reply keeps tokens by model");
        pending[3].Reply.SetResult(sample.Month);
        await slow;
        Check(host.Find<TextBlock>(Id + "subtitle").Text == sample.Year.Overview.Title, "late month cannot replace year");
        page.Refresh();
        pending[5].Reply.SetResult(Empty(sample));
        await page.Work;
        Check(host.Find<FrameworkElement>(Id + "empty").Visibility == Visibility.Visible, "a fresh empty read replaces the period");
        page.Refresh();
        pending[6].Reply.SetResult(sample.Week);
        await page.Work;
        Check(host.Find<FrameworkElement>(Id + "usage").Visibility == Visibility.Visible, "reload after a write");
        host.Find<RadioButton>(Id + "axis.hour").IsChecked = true;
        page.Leave();
        var reopened = new HistoryStatsPage(new HistoryPageSampleHost(sample) { Client = host.Client });
        reopened.Open();
        var request = pending[7].Request;
        Check(request.GetProperty("metric").GetString() == "tokens" && request.GetProperty("grouping").GetString() == "model" &&
            request.GetProperty("axis").GetString() == "hour" && request.GetProperty("period").GetString() == "week" &&
            !request.TryGetProperty("anchor", out _), "reopening remembers only the display choices");
        pending[7].Reply.SetResult(sample.Week);
        await reopened.Work;
        reopened.Leave();
    }

    private static HistoryClient Reply(HistoryStatsReply response) => new((method, _, _) =>
        Task.FromResult<object>(method == "historyLeave" ? new HistoryEmpty() : response));

    private static HistoryStatsReply Expanded(HistorySamples s)
    {
        var week = s.Week.Overview;
        var project = week.Projects[0];
        var projects = Enumerable.Range(0, 10).Select(i => project with
        {
            Project = "sample-" + i.ToString("00", System.Globalization.CultureInfo.InvariantCulture),
            Usage = project.Usage with { RunningMS = (10 - i) * 1200000, Tokens = new(Output: (i + 1) * 32000) }
        }).ToArray();
        var label = s.Format.Labels;
        return s.Week with { Overview = week with
        {
            Usage = week.Usage! with { Partial = true },
            Insights = [new("exhausted", "attention", "codex", null, 300, null, 1, label.Text("insight.short", "Codex")),
                new("tokens", "change", null, null, null, 22, null, label.Text("insight.tokensUp", "22", label.Text("compare.week")))],
            Projects = projects, ProjectCount = projects.Length,
            Activity = week.Activity with { Days = week.Activity.Days.Select((v, i) => i < 295 ? null : v).ToArray() },
            Quota = [week.Quota[0], week.Quota[0] with { Provider = "claude", Total = 43, Previous = 36, Local = 30 }],
            Spending = [week.Spending[0] with { Provider = "deepseek", Unit = "cny" }, week.Spending[0]]
        } };
    }

    private static HistoryStatsReply MultiQuota(HistorySamples samples)
    {
        var week = samples.Week.Overview;
        var codex = week.Quota[0];
        HistoryQuotaSeries Meter(string id, double total, double before, double heat) => codex with
        {
            Provider = "antigravity", Group = id, Total = total, Previous = before, Local = total * .8,
            Values = codex.Values.Select(v => v * total / 62).ToArray(),
            Locals = codex.Locals.Select(v => v * total / 62).ToArray(),
            Heat = codex.Heat.Select((v, i) => i == 32 ? heat : v).ToArray()
        };
        var project = week.Projects[0];
        var usage = project.Usage with { Share = new(2, 100, Group: "gemini", Others: [new(7, 100, Group: "3p")]) };
        return samples.Week with { QuotaGroups = samples.QuotaGroups, MixedVendors = ["antigravity"], Overview = week with
        {
            Providers = ["codex", "claude", "antigravity"],
            Quota = [codex, codex with { Provider = "claude", Total = 43.4, Previous = 36, Local = 30 },
                Meter("gemini", 12.3, 8, 6), Meter("3p", 28.5, 19, 9)],
            Cache = week.Cache! with { Extra = [new("antigravity", .3, null, "3p")] },
            Projects = [project with { Services = [new("antigravity", usage)] }]
        } };
    }

    private static HistoryStatsReply Empty(HistorySamples s) => new(new HistoryOverview { Period = "week", Title = s.Week.Overview.Title });

    internal static void Save(HistorySamples sample, bool dark, Action<string, FrameworkElement> save)
    {
        var host = new HistoryPageSampleHost(sample, dark);
        var page = new HistoryStatsPage(host);
        host.Mount(page);
        void Capture(string state) => save("Stats-" + state, host.Root);
        Capture("week");
        host.Click(Id + "metric.tokens");
        host.Find<ComboBox>(Id + "grouping").SelectedIndex = 2;
        Capture("week-models");
        host.Find<RadioButton>(Id + "axis.hour").IsChecked = true;
        Capture("week-hours");
        host.Find<RadioButton>(Id + "axis.date").IsChecked = true;
        host.Click(Id + "metric.quota");
        Capture("week-quota");
        var multi = MultiQuota(sample);
        host.Client = Reply(multi with { Overview = multi.Overview with { Quota = multi.Overview.Quota[1..] } });
        page.Refresh();
        Capture("week-three-quotas");
        host.Client = Reply(multi);
        page.Refresh();
        Capture("week-three-services");
        host.Find<RadioButton>(Id + "axis.hour").IsChecked = true;
        Capture("week-meter-hours");
        host.Client = sample.Client();
        host.Find<RadioButton>(Id + "axis.date").IsChecked = true;
        host.Find<RadioButton>(Id + "period.month").IsChecked = true;
        host.Click(Id + "metric.tokens");
        host.Find<ComboBox>(Id + "grouping").SelectedIndex = 1;
        host.Click(Id + "model.codex.astra.fast");
        Capture("month");
        host.Find<RadioButton>(Id + "period.year").IsChecked = true;
        host.Click(Id + "metric.value");
        host.Find<ComboBox>(Id + "grouping").SelectedIndex = 3;
        host.Click(Id + "model.codex.astra.ultrafast");
        Capture("year");
        host.Click(Id + "metric.hit");
        host.Find<RadioButton>(Id + "measure.ttft").IsChecked = true;
        Capture("year-hit-ttft");
        host.Client = Reply(Expanded(sample));
        host.Find<RadioButton>(Id + "period.week").IsChecked = true;
        host.Click(Id + "metric.time");
        host.Find<HistoryColumns>(Id + "days").HandleKey(Key.End);
        host.Find<HistoryRangeChart>(Id + "range").HandleKey(Key.Home);
        Capture("week-focus");
        host.Click(Id + "projects.all");
        host.Click(Id + "metric.quota");
        host.Find<RadioButton>(Id + "axis.hour").IsChecked = true;
        Capture("week-quota-hours");
        host.Find<RadioButton>(Id + "axis.date").IsChecked = true;
        host.Click(Id + "metric.tokens");
        host.HideProjects = true;
        page.SourcesChanged();
        Capture("hidden");
        host.Client = Reply(Empty(sample));
        page.Refresh();
        Capture("empty");
        host.Client = null;
        page.Refresh();
        Capture("error");
        page.Leave();
    }
}
