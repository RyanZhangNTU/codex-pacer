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
            host.Click(Id + "metric.tokens");
            Check(menu.Items.Count == 6, "all token groupings");
            menu.SelectedIndex = 2;
            Check(requests[^1].GetProperty("grouping").GetString() == "model", "model grouping");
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
        }
        await Navigation();
        if (!PresentationInput.SkipForeground("HistoryStatsChecks.RefreshFocus")) await RefreshFocus();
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
        pending[4].Reply.SetResult(sample.Year);
        await page.Work;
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
        page.Leave();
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
        host.Find<RadioButton>(Id + "period.month").IsChecked = true;
        host.Click(Id + "metric.tokens");
        host.Find<ComboBox>(Id + "grouping").SelectedIndex = 1;
        Capture("month");
        host.Find<RadioButton>(Id + "period.year").IsChecked = true;
        host.Click(Id + "metric.value");
        host.Find<ComboBox>(Id + "grouping").SelectedIndex = 3;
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
