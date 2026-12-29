using System;
using System.Collections.Generic;
using System.Linq;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Automation.Peers;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Threading;
using CodexPacer.Windows;
using static TaskHistoryFixture;

internal sealed class TaskHistoryFixture(HistorySamples samples, HistoryClient client) : IHistoryHost
{
    public UiText Ui => Format.Labels.Catalog;
    public HistoryFormat Format => samples.Format;
    public HistoryClient Client => client;
    public EngineSnapshot? Snapshot { get; set; }
    public bool HideProjects { get; set; }
    public bool Busy { get; set; }
    public Window Owner => throw new InvalidOperationException("A fixture must not show a dialog.");
    public string ProviderName(string id) => samples.List.ProviderName(id);
    public IReadOnlyList<string> ProviderOrder => samples.List.ProvidersInRange;
    public IReadOnlyList<string> EnabledProviders => ProviderOrder;
    public Task Send(string command, object? parameters = null) => throw new NotSupportedException();
    public Task OpenTasks(HistoryTaskQuery filter) => throw new NotSupportedException();
    public HistoryPageLink? Link { get; private set; }
    public HistoryTaskQuery? Query { get; private set; }
    public void OpenTask(HistoryPageLink link, HistoryTaskQuery? filter = null) { Link = link; Query = filter; }
    public bool Back() => true;
    public Task OpenQuota(string provider, bool showResets = false) => throw new NotSupportedException();
    public bool Recording { get; private set; }
    public Task OpenRecording() { Recording = true; return Task.CompletedTask; }
    public Task OpenPane(string pane) => throw new NotSupportedException();
    public Task OpenChat(string taskId) => throw new NotSupportedException();
    public void ShowIssue(string key) => throw new NotSupportedException();
    public double ScrollOffset { get; set; }
    public void ScrollToTop() => ScrollOffset = 0;
    private readonly Border header = new() { Margin = new(0, 0, 0, 22) };
    public void SetHeader(HistoryPage page, FrameworkElement element) => header.Child = element;
    internal FrameworkElement Mount(HistoryPage page)
    {
        var view = new StackPanel { Children = { header, page } };
        page.Open();
        return view;
    }
    internal static void Layout(FrameworkElement view, double width = 640, bool contrast = false)
    {
        if (view.Resources.MergedDictionaries.Count == 0)
            view.Resources.MergedDictionaries.Add(new ResourceDictionary { Source = new Uri("/CodexPacer;component/SettingsStyles.xaml", UriKind.Relative) });
        SettingsPalette.Apply(view.Resources, contrast, true, contrast ? new SystemAppearance(true, false, true, false, 22621, true,
            new(Colors.Black, Colors.White, Colors.Black, Colors.White, Colors.Yellow, Colors.Black, Colors.Gray)) : null, main: true);
        view.Measure(new Size(width, double.PositiveInfinity));
        view.Arrange(new Rect(0, 0, width, view.DesiredSize.Height));
        view.UpdateLayout();
    }

    internal static IEnumerable<FrameworkElement> Tree(DependencyObject node)
    {
        if (node is FrameworkElement view) yield return view;
        for (int i = 0; i < VisualTreeHelper.GetChildrenCount(node); ++i)
            foreach (var child in Tree(VisualTreeHelper.GetChild(node, i))) yield return child;
    }
    internal static T Find<T>(DependencyObject node, string part) where T : FrameworkElement =>
        Tree(node).OfType<T>().Single(c => AutomationProperties.GetAutomationId(c) == "settings.history." + part);
    internal static Button Opener(DependencyObject root, int i) =>
        Tree(root).OfType<Button>().Single(b => AutomationProperties.GetAutomationId(b) == "history.tasks.open." + i);
    internal static void Click(Button button) => button.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
    internal static void Check(bool condition, string test)
    {
        if (!condition) throw new InvalidOperationException("History tasks " + test);
    }
    internal static async Task Drain() => await Dispatcher.Yield(DispatcherPriority.ContextIdle);
    internal static string Words(DependencyObject root) => string.Join(" ", Tree(root).SelectMany(c => new[]
    {
        AutomationProperties.GetName(c), AutomationProperties.GetHelpText(c), AutomationProperties.GetItemStatus(c),
        c is TextBlock block ? block.Text : c is TextBox box ? box.Text : ""
    }));
    internal static HistoryImport Idle => new("idle", 8_200_000_000, "8.2 GB", [new("codex", "Codex")], false);
    internal static Task<object> Result(object value) => Task.FromResult(value);
}

internal static class HistoryTasksChecks
{
    internal static async Task Run()
    {
        foreach (string language in new[] { "en", "zh-Hans" })
        {
            var data = new HistorySamples(language);
            await ListAndExport(data);
            await MenuChoices(data);
            await Privacy(data);
            await Delayed(data);
        }
        await LiveList();
    }

    private static async Task MenuChoices(HistorySamples data)
    {
        string machine = string.Concat(Enumerable.Repeat("dev-", 16));
        var local = data.List.Rows[1];
        var row = local with { Task = local.Task with { Origin = "delegated" },
            Places = [new("server", machine), new("collaboration", data.Format.Labels.Text("viaClaude")), new("project", "sample-app")] };
        var list = data.List with {
            Rows = [row], Running = [], Count = 1, Pages = 1, Total = 1,
            ProvidersInRange = [.. data.List.ProvidersInRange, "new-service", "future"],
            ModelsInRange = [.. data.List.ModelsInRange, new("future", "astra")],
            Machines = new Dictionary<string, HistoryMachine>(data.List.Machines) { ["host01"] = new("ssh", machine) }
        };
        var host = new TaskHistoryFixture(data, new((method, _, _) => Result(method switch
        {
            "historyTasks" => list,
            "historyEstimate" => new HistoryEstimateReply(null),
            _ => new HistoryEmpty()
        })));
        var tasks = new HistoryTasksPage(host, new(HistoryTaskRange.Span(list.Interval.Start, list.Interval.End),
            Model: "astra", SpeedMode: HistorySpeed.Standard));
        var root = host.Mount(tasks);
        await tasks.Work;
        Layout(root, 575);
        Check(Find<Button>(root, "tasks.service.future").IsEnabled &&
            AutomationProperties.GetName(Opener(root, 0)).Contains(machine + ", " + data.Format.Labels.Text("viaClaude")),
            "additional service and full spoken machine before collaboration");
        var services = Find<ComboBox>(root, "tasks.services.menu");
        Check(services.Visibility == Visibility.Visible && services.Items.Count == 5 &&
            AutomationProperties.GetName(services) == host.Ui.Text("layout.quota_component.service") &&
            (string)services.Items[0] == data.Format.Labels.Text("allServices"), "narrow service menu");
        Check(Words(root).Contains("Astra · " + host.Ui.Text("delegation.detail.standard")), "Standard speed tag");
        services.SelectedIndex = 4;
        await tasks.Work;
        Check(tasks.Filter is { Provider: "future", SpeedMode: HistorySpeed.Standard }, "a compatible service keeps the model and mode");
        Layout(root, 900);
        var chip = Find<Button>(root, "tasks.service.future");
        Check(services.Visibility != Visibility.Visible && ((StackPanel)chip.Parent).Visibility == Visibility.Visible &&
            AutomationProperties.GetItemStatus(chip) == host.Ui.Text("main.panel.selected"), "wide services keep the selection");
        Click(Find<Button>(root, "tasks.service.all"));
        await tasks.Work;
        Check(tasks.Filter.Provider == null && services.SelectedIndex == 0, "all services from a chip");
        Check(Find<Button>(root, "tasks.export").ActualHeight is > 0 and < 30, "the export button keeps its own height beside the title");
        var range = Find<TaskMenuButton>(root, "tasks.range");
        range.Fill();
        Check(range.ContextMenu.Items.Count == 4, "picked span precedes normal ranges");
        string caption = AutomationProperties.GetName(range);
        Check(caption.Contains(data.Format.Time(list.Interval.Start)) && caption.Contains(data.Format.Time(list.Interval.End)),
            "a partial range shows both times");
        var filters = Find<TaskMenuButton>(root, "tasks.filter");
        filters.Fill();
        var groups = filters.ContextMenu.Items.Cast<MenuItem>().ToArray();
        Check(groups.Select(g => AutomationProperties.GetName(g)).SequenceEqual(new[] { "source", "project", "model", "result" }
            .Select(key => data.Format.Labels.Text(key))) && groups[0].Items.Count == 5 &&
            groups[2].Items.Count == 3 && groups[3].Items.Count == 7, "all filters, one choice per model");
        ((MenuItem)groups[2].Items[2]).RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
        await tasks.Work;
        Check(tasks.Filter is { Model: "claude-opus-5-6", SpeedMode: null }, "another model clears the speed filter");
        ((MenuItem)groups[0].Items[2]).RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
        await tasks.Work;
        Check(tasks.Filter.Source?.Kind == "collaboration", "source menu selection");
        Click(Find<Button>(root, "tasks.remove.source"));
        await tasks.Work;
        Check(tasks.Filter.Source == null, "tag removes only its own filter");
        var sort = Find<TaskMenuButton>(root, "tasks.sort");
        sort.Fill();
        Check(sort.ContextMenu.Items.Count == 5, "sort menu");
        ((MenuItem)sort.ContextMenu.Items[2]).RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
        await tasks.Work;
        Check(tasks.Filter.Sort == "tokens", "rank by tokens");
        ((MenuItem)Opener(root, 0).ContextMenu.Items[0]).RaiseEvent(new RoutedEventArgs(MenuItem.ClickEvent));
        Check(host.Link?.Last == row.Task.Last && host.Query == tasks.Filter, "row context opens the complete span");
        host.HideProjects = true;
        tasks.SourcesChanged();
        await tasks.Work;
        Layout(root);
        filters = Find<TaskMenuButton>(root, "tasks.filter");
        filters.Fill();
        Check(filters.ContextMenu.Items.Count == 3 && ((MenuItem)filters.ContextMenu.Items[0]).Items.Count == 3 &&
            !Words(root).Contains(machine), "private menu has no machine or project");
        tasks.Leave();
    }

    private static async Task ListAndExport(HistorySamples data)
    {
        var calls = new List<JsonElement>();
        var leaves = new List<string?>();
        JsonElement saved = default;
        bool fail = false;
        var client = new HistoryClient((method, body, _) =>
        {
            switch (method)
            {
                case "historyEstimate": return Result(new HistoryEstimateReply(Idle));
                case "historyTasks":
                    calls.Add(body);
                    if (body.TryGetProperty("result", out var outcome) && outcome.GetString() == "failed") return Result(Empty(data));
                    var offset = body.GetProperty("offset").GetInt32();
                    return Result(offset == 0 ? data.List : Second(data));
                case "historyTitles": return Result(new HistoryTitlesReply(new Dictionary<string, string> { ["example-2"] = "Found title" }));
                case "historyExport":
                    saved = body;
                    if (fail) throw new HistoryException("historyExportFailed");
                    break;
                case "historyLeave": leaves.Add(body.GetProperty("slot").GetString()); break;
            }
            return Result(new HistoryEmpty());
        });
        var host = new TaskHistoryFixture(data, client);
        var query = new HistoryTaskQuery(HistoryTaskRange.Day(data.Now), Provider: "codex", Project: "sample-app",
            Host: "host01", Model: "astra", Slot: 32, Source: new("machine", "host02"), Result: "completed", SpeedMode: HistorySpeed.Fast);
        var tasks = new HistoryTasksPage(host, query);
        var root = host.Mount(tasks);
        await tasks.Work;
        tasks.SetLive(true);
        Layout(root);
        Check(tasks.ListPage is { Rows.Length: 50, Total: 63 }, "50 rows per page");
        Check(UIElementAutomationPeer.CreatePeerForElement(Opener(root, 0))?.GetAutomationId() == "settings.history.tasks.open.0",
            "task rows use settings automation IDs");
        Check(Tree(root).OfType<Button>().Count(b => AutomationProperties.GetAutomationId(b).StartsWith("history.tasks.open.", StringComparison.Ordinal)) == 50,
            "running row is excluded from day groups");
        Check(AutomationProperties.GetName(Opener(root, 3)).Contains("Found title", StringComparison.Ordinal), "late list title");
        string words = Words(root);
        string fast = host.Ui.Text("collab.fast");
        Check(words.Contains("Astra · " + fast) && calls[0].GetProperty("speedMode").GetInt32() == 2 &&
            AutomationProperties.GetName(Opener(root, 0)).Contains("Astra, " + fast), "model filter, request and spoken speed");
        Check(words.Contains("sample-app · workbench") && words.Contains("WSL · Ubuntu") && words.Contains(data.Format.SlotLabel(32)) &&
            words.Contains(data.Format.Labels.Text("importHint", Idle.BytesText)), "source, duplicate folder, hour and import tags");
        var settings = Find<Button>(root, "tasks.recording");
        Click(settings);
        Check(host.Recording, "opens records");
        foreach (string state in new[] { "running", "failed", "stopped", "done" })
        {
            client.PublishImport(Idle with { State = state, Started = true });
            if (state is "running" or "done") Check(settings.Parent is Grid { Visibility: Visibility.Collapsed }, "no import hint " + state);
        }
        client.PublishImport(Idle with { Started = true });
        Check(settings.Parent is Grid { Visibility: Visibility.Collapsed }, "checkpoint suppresses the hint");
        var row = Opener(root, 4);
        host.ScrollOffset = 610;
        tasks.Refresh();
        await tasks.Work;
        Layout(root, 900);
        Check(ReferenceEquals(row, Opener(root, 4)) && host.ScrollOffset == 610, "refresh and resize preserve rows and scroll");
        Click(Find<Button>(root, "tasks.next"));
        await tasks.Work;
        Layout(root, 575, true);
        Check(tasks.ListPage is { Offset: 50, Rows.Length: 13 } && host.ScrollOffset == 0, "next opens at top");
        Check(!Find<Button>(root, "tasks.next").IsEnabled && Find<Button>(root, "tasks.previous").IsEnabled, "pager boundaries");
        host.ScrollOffset = 210;
        tasks.Refresh();
        await tasks.Work;
        Click(Opener(root, 0));
        Check(host.Query == query && host.Link?.Id == Second(data).Rows[0].Task.Id &&
            calls[^1].GetProperty("offset").GetInt32() == 50 && host.ScrollOffset == 210, "same offset and filters when activated and opened");
        await tasks.Export(@"C:\synthetic\Pacer-History.csv");
        Check(saved.GetProperty("provider").GetString() == "codex" && saved.GetProperty("host").GetString() == "host01" &&
            saved.GetProperty("project").GetString() == "sample-app" && saved.GetProperty("model").GetString() == "astra" &&
            saved.GetProperty("speedMode").GetInt32() == 2 &&
            saved.GetProperty("slot").GetInt32() == 32 && saved.GetProperty("result").GetString() == "completed" &&
            saved.GetProperty("source").GetProperty("host").GetString() == "host02" &&
            saved.GetProperty("interval").GetProperty("start").GetInt64() == data.List.Interval.Start &&
            saved.GetProperty("interval").GetProperty("end").GetInt64() == data.List.Interval.End &&
            !saved.TryGetProperty("offset", out _) && !saved.TryGetProperty("since", out _) &&
            !saved.GetRawText().Contains("Found title"), "export uses displayed filters, no lookup fields");
        fail = true;
        await tasks.Export(@"C:\synthetic\Pacer-History.csv");
        Check(Find<TextBlock>(root, "tasks.exportError").Parent is Grid { Visibility: Visibility.Visible }, "export failure is in the page");
        tasks.Change(query with { Sort = "tokens" });
        await tasks.Work;
        Check(tasks.ListPage?.Offset == 0 && tasks.Filter.Project == query.Project, "sort starts over");
        tasks.Change(tasks.Filter with { Provider = "claude" });
        await tasks.Work;
        Check(tasks.Filter is { Model: null, SpeedMode: null, Host: null, Project: null, Slot: 32 },
            "new provider drops incompatible model, mode and folder");
        tasks.Change(tasks.Filter with { Model = "claude-opus-5-6" });
        await tasks.Work;
        tasks.Change(tasks.Filter with { SpeedMode = HistorySpeed.Fast });
        await tasks.Work;
        Layout(root);
        Click(Find<Button>(root, "tasks.remove.model"));
        await tasks.Work;
        Check(tasks.Filter is { Model: null, SpeedMode: null } && !calls[^1].TryGetProperty("speedMode", out _),
            "removing the model tag drops its mode from the query");
        tasks.Change(tasks.Filter with { Result = "failed" });
        await tasks.Work;
        Layout(root);
        Click(Find<Button>(root, "tasks.clearFilters"));
        await tasks.Work;
        Check(tasks.Filter == new HistoryTaskQuery(query.Range, "tokens", "claude"), "clear keeps range, provider and order");
        tasks.Leave();
        await tasks.Leaving;
        Check(leaves.SequenceEqual(new[] { "records", "tasks" }) && tasks.ListPage == null, "release estimate and list");
    }

    private static async Task Privacy(HistorySamples data)
    {
        var methods = new List<string>();
        var local = data.List.Rows[0];
        var delegated = local with { Task = local.Task with { Origin = "delegated" },
            Places = [.. local.Places, new("collaboration", data.Format.Labels.Text("viaClaude"))] };
        var fixture = data.List with { Rows = [delegated], Running = [] };
        var host = new TaskHistoryFixture(data, new((method, body, cancellation) =>
        {
            methods.Add(method);
            if (method == "historyTasks")
            {
                Check(!body.TryGetProperty("host", out _) && !body.TryGetProperty("source", out _) && !body.TryGetProperty("project", out _),
                    "private filters removed");
                return Result(fixture);
            }
            return Result(method == "historyEstimate" ? new HistoryEstimateReply(null) : new HistoryEmpty());
        })) { HideProjects = true };
        var tasks = new HistoryTasksPage(host, new(new("all"), Project: "sample-app", Host: "host01",
            Source: new("machine", "host02"), Text: "workbench"));
        var root = host.Mount(tasks);
        await tasks.Work;
        Layout(root);
        string words = Words(root);
        Check(words.Contains(host.Format.Labels.Text("viaClaude")) && !words.Contains("workbench") && !words.Contains("sample-app") &&
            !words.Contains(data.Running.Title!) && !methods.Contains("historyTitles") && tasks.ListPage?.Folders.Length == 0,
            "collaboration stays, project and machine go");
        tasks.Leave();
    }

    private static async Task Delayed(HistorySamples data)
    {
        var first = new TaskCompletionSource<object>(TaskCreationOptions.RunContinuationsAsynchronously);
        var current = new TaskCompletionSource<object>(TaskCreationOptions.RunContinuationsAsynchronously);
        var last = new TaskCompletionSource<object>(TaskCreationOptions.RunContinuationsAsynchronously);
        int reads = 0, lookups = 0;
        CancellationToken token = default;
        var row = data.List.Rows[1] with { Title = null };
        var host = new TaskHistoryFixture(data, new((method, body, cancellation) =>
        {
            if (method == "historyEstimate") return Result(new HistoryEstimateReply(null));
            if (method == "historyTasks")
            {
                ++reads;
                return Result(data.List with { Rows = [row], Running = [], SourceDropped = true });
            }
            if (method == "historyTitles")
            {
                token = cancellation;
                return (++lookups) switch { 1 => first.Task, 2 => current.Task, _ => last.Task };
            }
            return Result(new HistoryEmpty());
        }));
        var tasks = new HistoryTasksPage(host, new(new("sevenDays"), Source: new("machine", "gone")));
        var root = host.Mount(tasks);
        await tasks.Work;
        Layout(root);
        var opener = Opener(root, 0);
        Check(tasks.Filter.Source == null, "missing machine dropped");
        var search = Find<TextBox>(root, "tasks.search");
        search.Text = "f";
        search.Text = "final";
        Check(reads == 1 && ReferenceEquals(opener, Opener(root, 0)), "nonempty search is delayed");
        await tasks.Work;
        Check(reads == 2 && tasks.Filter.Text == "final", "only latest term is sent");
        first.SetResult(new HistoryTitlesReply(new Dictionary<string, string> { [row.Task.Id] = "obsolete" }));
        await Drain();
        Check(!Words(root).Contains("obsolete"), "late title cannot replace newer search");
        double height = opener.ActualHeight;
        current.SetResult(new HistoryTitlesReply(new Dictionary<string, string> { [row.Task.Id] = "Resolved task title" }));
        await PresentationWait.UntilAsync(() => AutomationProperties.GetName(opener).Contains("Resolved task title"), "Title lookup");
        Layout(root);
        Check(ReferenceEquals(opener, Opener(root, 0)) && opener.ActualHeight == height, "title fills without moving the row");
        row = row with { Task = row.Task with { Id = "another" } };
        search.Text = "";
        await tasks.Work;
        Check(lookups == 3, "newly visible tasks get a lookup");
        tasks.Leave();
        Check(token.IsCancellationRequested, "leaving cancels title lookup");
        last.SetResult(new HistoryTitlesReply(new Dictionary<string, string> { [row.Task.Id] = "departed" }));
        await Drain();
        Check(!Words(root).Contains("departed"), "departed page drops titles");
    }

    private static async Task LiveList()
    {
        var data = new HistorySamples();
        var pending = new TaskCompletionSource<object>(TaskCreationOptions.RunContinuationsAsynchronously);
        int polls = 0;
        var host = new TaskHistoryFixture(data, new((method, body, _) =>
        {
            if (method == "historyTasks" && body.TryGetProperty("since", out var since))
            {
                Check(since.GetString() == data.List.Revision, "live list revision");
                if (++polls == 1) return Result(new HistoryTasksReply("24") { Unchanged = true });
                if (polls == 2) return pending.Task;
                return Result(Second(data) with { Running = [], Revision = "25" });
            }
            if (method == "historyTasks") return Result(body.GetProperty("offset").GetInt32() > 0 ? Second(data) : data.List);
            if (method == "historyTitles") throw new HistoryException("historyReadFailed");
            return Result(method == "historyEstimate" ? new HistoryEstimateReply(null) : new HistoryEmpty());
        }));
        var tasks = new HistoryTasksPage(host, new());
        host.Mount(tasks);
        tasks.SetLive(true);
        await tasks.Poll();
        Check(tasks.ListPage == data.List, "unchanged retains the list");
        var old = tasks.Poll();
        tasks.PageAt(50);
        await tasks.Work;
        pending.SetResult(data.List);
        await old;
        Check(tasks.ListPage?.Offset == 50, "late live read loses to paging");
        tasks.SetLive(false);
        await tasks.Poll();
        Check(polls == 2, "hidden list does not poll");
        tasks.SetLive(true);
        await tasks.Poll();
        Check(polls == 3 && tasks.ListPage?.Running.Length == 0, "catch up once and stop");
        tasks.Leave();
    }

    private static HistoryTasksReply Second(HistorySamples data) => data.List with { Offset = 50, Rows = data.List.Rows[^13..] };
    private static HistoryTasksReply Empty(HistorySamples data) => data.List with
        { Rows = [], Running = [], Count = 0, Total = 0, Pages = 1, Usage = new() };

    internal static void Gallery(HistorySamples data, Action<string, FrameworkElement> save)
    {
        void Render(string id, HistoryTasksReply? list, HistoryTaskQuery? filter = null, bool hidden = false,
            bool idle = false, bool loading = false, bool exportError = false)
        {
            var host = new TaskHistoryFixture(data, new((method, _, cancellation) => method switch
            {
                "historyTasks" when loading => new TaskCompletionSource<object>().Task.WaitAsync(cancellation),
                "historyTasks" => Result(list ?? throw new HistoryException("historyReadFailed")),
                "historyEstimate" => Result(new HistoryEstimateReply(idle ? Idle : null)),
                "historyTitles" => Result(new HistoryTitlesReply(new Dictionary<string, string>())),
                "historyExport" => throw new HistoryException("historyExportFailed"),
                _ => Result(new HistoryEmpty())
            })) { HideProjects = hidden };
            var tasks = new HistoryTasksPage(host, filter ?? new());
            var root = host.Mount(tasks);
            if (exportError) _ = tasks.Export(@"C:\synthetic\Pacer-History.csv");
            save("Tasks" + id, root);
            tasks.Leave();
        }
        HistoryTasksReply Page(IEnumerable<HistoryRow> matches, int offset = 0)
        {
            var rows = matches.ToArray();
            return data.List with
            {
                Rows = rows.Skip(offset).Take(50).ToArray(), Running = [], Count = rows.Length, Total = rows.Length,
                Pages = Math.Max(1, (rows.Length + 49) / 50), Offset = offset,
                Usage = new() { Api = new(Output: rows.Sum(r => r.Task.Usage.ApiDollars ?? 0)) }
            };
        }
        var ended = Page(data.List.Rows[1..]);
        var extras = ended.Rows[..14].Select((row, i) => row with { Task = row.Task with { Id = "older-" + i } });
        var ordered = ended.Rows.Concat(extras).OrderByDescending(r => r.Task.Usage.ApiDollars).ToArray();
        Render("", ended, idle: true);
        Render("-running", data.List);
        Render("-results", ended with
        {
            Rows = new[] { "interrupted", "failed", "unconfirmed", "waiting", "completed" }
                .Select((result, i) => ended.Rows[i] with { Task = ended.Rows[i].Task with { Result = result } }).ToArray(),
            Count = 5, Total = 5, Pages = 1
        });
        Render("-services", data.List with { ProvidersInRange = [.. data.List.ProvidersInRange, "new-service", "future"] });
        Render("-services-menu", data.List with { ProvidersInRange = ["codex", "claude", "antigravity", "deepseek", "workbuddy", "new-service"] });
        Render("-filter", Page(ended.Rows.Where(r => r.Task.Provider == "claude")),
            new(new("sevenDays"), Provider: "claude"));
        Render("-sorted", Page(ordered), new(new("sevenDays"), "value"));
        Render("-sorted-page2", Page(ordered, 50), new(new("sevenDays"), "value"));
        Render("-narrowed", Page(ended.Rows.Where(r => r.Task.SpeedMode == HistorySpeed.Ultrafast).Take(6)),
            new(HistoryTaskRange.Span(data.List.Interval.Start, data.Now), Provider: "codex", Project: "sample-app",
                Host: "host01", Model: "astra", Slot: 32, Source: new("machine", "host01"), Result: "completed",
                SpeedMode: HistorySpeed.Ultrafast));
        Render("-day", Page(ended.Rows[..8]), new(HistoryTaskRange.Day(data.Now)));
        Render("-hidden", data.List, hidden: true);
        Render("-empty", Empty(data));
        Render("-no-match", Empty(data), new(new("all"), Result: "failed"));
        Render("-loading", null, loading: true);
        Render("-error", null);
        Render("-export-error", ended, exportError: true);
    }
}
