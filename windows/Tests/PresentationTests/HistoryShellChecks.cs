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
using Microsoft.Win32;

internal static class HistoryShellChecks
{
    private static readonly (string Pane, HistorySlot Slot)[] Pages =
    [
        ("overview", HistorySlot.Overview), ("tasks", HistorySlot.Tasks), ("stats", HistorySlot.Stats),
        ("quota", HistorySlot.Quota), ("general", HistorySlot.Records)
    ];
    private static void Check(bool value, string message)
    {
        if (!value) throw new InvalidOperationException(message);
    }
    private static async Task Drain() => await Dispatcher.Yield(DispatcherPriority.ContextIdle);
    private static IEnumerable<DependencyObject> Tree(DependencyObject node)
    {
        yield return node;
        for (int i = 0; i < VisualTreeHelper.GetChildrenCount(node); i++)
            foreach (var child in Tree(VisualTreeHelper.GetChild(node, i))) yield return child;
    }
    private static T Find<T>(DependencyObject node, string id) where T : FrameworkElement =>
        Tree(node).OfType<T>().Single(c => AutomationProperties.GetAutomationId(c) == id);
    private static void Click(Button button) => button.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
    private static PreferencesSession Session(string pane) => new(new DesktopPreferences { LastSettingsPane = pane },
        _ => Task.CompletedTask, _ => true);
    private static SettingsWindow Create(PreferencesSession session, HistoryClient? client = null, EngineClient? engine = null) =>
        new(UiText.For(false), session, new DemoStartupRegistration(), true, engine: engine, historyClient: client)
        { ShowActivated = false, ShowInTaskbar = false, AllowClose = true };

    private static async Task<HistoryPage> Ready(SettingsWindow window)
    {
        await window.HistoryOpening;
        var page = window.CurrentHistoryPage ?? throw new InvalidOperationException("Expected a history page.");
        await page.Work;
        await Drain();
        Check(page.IsOpen, "The page opened after format resolution");
        return page;
    }

    internal static async Task Run()
    {
        await Unavailable(null);
        await using (var engine = new EngineClient())
        {
            await engine.StartAsync(Environment.ProcessPath!, true, "historyFixtureShell", referenceFixture: true);
            await Unavailable(engine);
            await Links(engine);
            await Presence(engine);
        }
        await Generation();
        await Navigation();
    }

    private static async Task Unavailable(EngineClient? engine)
    {
        var window = Create(Session("history"), engine: engine);
        try
        {
            window.Show();
            Check((await Ready(window)).Slot == HistorySlot.Tasks, "Stored History opens Tasks");
            foreach (var (pane, slot) in Pages)
            {
                await window.NavigateAsync(pane);
                var page = await Ready(window);
                if (slot == HistorySlot.Records && engine != null)
                {
                    Check(page.Visibility == Visibility.Collapsed, "An engine without a recorder hides General's History card");
                    continue;
                }
                var retry = Find<Button>(page, "history." + slot.ToString().ToLowerInvariant() + ".retry");
                Check(page.Slot == slot && retry.IsVisible && retry.IsEnabled, "Unavailable " + pane + " offers Retry");
            }
            await window.NavigateAsync("history");
            ((IHistoryHost)window).OpenTask(new("example", 1000, 2000));
            Check(Find<Button>(await Ready(window), "history.task.retry").IsVisible, "Unavailable detail remains navigable");
            Check(((IHistoryHost)window).Back(), "Back still works after a failed read");
        }
        finally { window.Close(); }
    }

    private static async Task Generation()
    {
        var samples = new HistorySamples();
        var replies = new List<TaskCompletionSource<object>>();
        var requests = new List<CancellationToken>();
        var formats = new TaskCompletionSource<object>(TaskCreationOptions.RunContinuationsAsynchronously);
        int leaves = 0;
        var client = new HistoryClient((method, body, cancellation) =>
        {
            if (method == "historyFormats") return formats.Task;
            if (method == "historyLeave")
            {
                if (body.GetProperty("slot").GetString() == "tasks") leaves++;
                return Task.FromResult<object>(new HistoryEmpty());
            }
            if (method == "historyEstimate") return Task.FromResult<object>(new HistoryEstimateReply(null));
            if (method == "historyTitles") return Task.FromResult<object>(new HistoryTitlesReply(new Dictionary<string, string>()));
            if (method != "historyTasks") return Task.FromResult<object>(samples.Week);
            requests.Add(cancellation);
            replies.Add(new(TaskCreationOptions.RunContinuationsAsynchronously));
            return replies[^1].Task;
        });
        var window = Create(Session("tasks"), client);
        try
        {
            window.Show(); await Drain();
            Check(replies.Count == 0, "The first read waits for formats");
            formats.SetException(new HistoryException("historyUnavailable"));
            await window.HistoryOpening;
            var page = window.CurrentHistoryPage!;
            Check(replies.Count == 1 && ((IHistoryHost)window).Format.Number(1234) == "1,234", "A failed format read uses the language default");
            Check(Find<StackPanel>(page, "history.tasks.loading").IsVisible, "First read shows progress");
            var first = page.Work;
            page.Refresh();
            Check(requests[0].IsCancellationRequested && replies.Count == 2, "A newer read cancels the previous read");
            replies[1].SetResult(samples.List);
            await page.Work; await Drain();
            var row = Find<Button>(page, "history.tasks.open.0");
            replies[0].SetResult(samples.List with { Revision = "old", Rows = [], Running = [] });
            await first;
            Check(ReferenceEquals(row, Find<Button>(page, "history.tasks.open.0")), "A late first read cannot replace the second");
            page.Refresh();
            Check(row.IsVisible && !Find<StackPanel>(page, "history.tasks.loading").IsVisible, "Refresh keeps the visible page");
            replies[2].SetException(new HistoryException("historyReadFailed"));
            await page.Work;
            var retry = Find<Button>(page, "history.tasks.retry");
            Check(retry.IsVisible, "Read failure exposes Retry");
            Click(retry);
            Check(replies.Count == 4 && !retry.IsVisible, "Retry starts the same page read");
            var late = page.Work;
            await window.NavigateAsync("stats");
            page.Leave();
            await page.Leaving;
            Check(leaves == 1 && requests[3].IsCancellationRequested && !page.Live, "A slot leaves once and cancels in-flight work");
            replies[3].SetResult(samples.List with { Revision = "late", Rows = [], Running = [] });
            await late;
            Check(ReferenceEquals(row, Find<Button>(page, "history.tasks.open.0")) && window.CurrentHistoryPage is HistoryStatsPage,
                "A reply after leaving cannot publish");
        }
        finally { window.Close(); }
    }

    private static async Task Presence(EngineClient engine)
    {
        using var presence = new DisplayPresence(observe: false);
        var island = new IslandWindow(engine, true, false, presence: presence) { AllowClose = true };
        int reads = 0;
        var client = new HistorySamples().Client((method, _) => { if (method == "historyOverview") reads++; });
        var window = new SettingsWindow(UiText.For(false), Session("overview"), new DemoStartupRegistration(), true,
            surfaceWindow: island, historyClient: client) { ShowActivated = false, ShowInTaskbar = false, AllowClose = true };
        try
        {
            window.Show();
            var page = await Ready(window);
            Check(page.Live, "Overview starts live");
            int before = reads;
            presence.Apply(SessionSwitchReason.SessionLock);
            Check(!page.Live, "Lock pauses Overview");
            presence.ApplyDisplayState(0);
            presence.Apply(SessionSwitchReason.SessionUnlock);
            Check(!page.Live && reads == before, "Unlock with the display off stays paused");
            presence.ApplyDisplayState(1);
            Check(page.Live && reads == before + 1, "Display on refreshes Overview once");
            before = reads;
            presence.Apply(SessionSwitchReason.RemoteDisconnect);
            Check(!page.Live, "Disconnect pauses Overview");
            presence.Apply(SessionSwitchReason.RemoteConnect);
            Check(page.Live && reads == before + 1, "Reconnect refreshes Overview once");
        }
        finally { window.Close(); island.Close(); }
    }

    private static async Task Navigation()
    {
        var samples = new HistorySamples();
        var methods = new List<string>();
        var leaves = new List<string>();
        JsonElement lastTasks = default, lastDetail = default;
        var client = samples.Client((method, body) =>
        {
            methods.Add(method);
            if (method == "historyLeave") leaves.Add(body.GetProperty("slot").GetString()!);
            if (method == "historyTasks") lastTasks = body;
            if (method == "historyTask") lastDetail = body;
        });
        var session = Session("overview");
        var window = Create(session, client);
        var host = (IHistoryHost)window;
        bool foreground = !PresentationInput.SkipForeground("HistoryShellChecks.BackFocus");
        window.ShowActivated = foreground;
        try
        {
            window.Show();
            foreach (var (pane, slot) in Pages)
            {
                if (pane != "overview") await host.OpenPane(pane);
                var page = await Ready(window);
                Check(page.Slot == slot && !Find<Button>(page, "history." + slot.ToString().ToLowerInvariant() + ".retry").IsVisible,
                    "Canned reply for " + pane);
                if (slot == HistorySlot.Overview)
                {
                    Click(Find<Button>(page, "settings.history.overview.running.0.open"));
                    Check((await Ready(window)).Slot == HistorySlot.Task && !page.Live, "Overview opens detail above itself");
                    Check(host.Back() && ReferenceEquals(page, window.CurrentHistoryPage), "Back preserves Overview");
                }
            }
            Check(methods.Count(m => m == "historyFormats") == 1, "Formats are shared across pages");
            await host.OpenTasks(new(new HistoryTaskRange("sevenDays"), Provider: "codex", Project: "sample-app", Host: "host01"));
            var tasks = await Ready(window);
            Check(lastTasks.GetProperty("project").GetString() == "sample-app", "Tasks receives the calling page's filter");
            var opener = Find<Button>(tasks, "history.tasks.open.18");
            if (foreground)
            {
                window.Activate(); await Drain();
                Check(opener.Focus(), "Task row accepts focus");
            }
            host.ScrollOffset = 650;
            await Drain();
            double before = host.ScrollOffset;
            Check(before > 0, "Task list scrolls");
            int taskLeaves = leaves.Count(s => s == "tasks");
            Click(opener);
            var detail = await Ready(window);
            Check(detail.Slot == HistorySlot.Task && !tasks.Live && !opener.IsVisible && !Tree(window).Contains(tasks)
                && leaves.Count(s => s == "tasks") == taskLeaves, "Covered list leaves the visual tree but retains its slot");
            Check(lastDetail.GetProperty("host").GetString() == "host01" && lastDetail.GetProperty("provider").GetString() == "codex",
                "Detail receives the list filters");
            Click(Find<Button>(window, "history.task.back")); await Drain();
            Check(ReferenceEquals(window.CurrentHistoryPage, tasks) && ReferenceEquals(opener, Find<Button>(window, "history.tasks.open.18"))
                && Math.Abs(host.ScrollOffset - before) < 1, "Back restores the list and viewport");
            if (foreground) Check(opener.IsKeyboardFocused, "Back restores keyboard focus");
            Click(opener); await Ready(window);
            PresentationInput.KeyDown(window, Key.Escape); await Drain();
            Check(window.IsVisible && window.CurrentHistoryPage == tasks, "Escape returns to the underlying list");
            Click(opener); await Ready(window);
            window.RaiseEvent(new MouseButtonEventArgs(Mouse.PrimaryDevice, Environment.TickCount, MouseButton.XButton1)
                { RoutedEvent = Mouse.PreviewMouseDownEvent });
            Check(window.CurrentHistoryPage == tasks, "Mouse Back closes detail");
            Click(opener);
            Find<RadioButton>(window, "settings.pane.tasks").RaiseEvent(new RoutedEventArgs(RadioButton.ClickEvent));
            Check(window.CurrentHistoryPage == tasks, "Re-selecting Tasks closes detail");
            Click(opener);
            await session.ChangeAsync(p => p with { HideProjects = true });
            await Drain();
            Check(!lastTasks.TryGetProperty("project", out _) && !lastDetail.TryGetProperty("host", out _)
                && !Tree(window).OfType<TextBlock>().Any(t => t.Text == samples.Finished.Title), "Hiding names resets both pages");
            int detailLeaves = leaves.Count(s => s == "task");
            await host.OpenRecording();
            Check(window.CurrentHistoryPage is HistoryRecordsCard && Find<HistoryRecordsCard>(window, HistoryRecordsCard.Anchor).IsVisible
                && !detail.IsOpen && !tasks.IsOpen && leaves.Count(s => s == "tasks") == taskLeaves + 1
                && leaves.Count(s => s == "task") == detailLeaves + 1,
                "Recording anchor leaves both pages, including the detail refreshed for privacy");
            int reads = methods.Count(m => m == "historyRecords");
            await session.ChangeAsync(p => p with { CodexHome = "C:\\sample" });
            Check(methods.Count(m => m == "historyRecords") == reads + 1, "A changed home invalidates records");
            await session.ChangeAsync(p => p with { ProviderModes = new(p.ProviderModes) { ["codex"] = "disabled" } });
            Check(methods.Count(m => m == "historyRecords") == reads + 2, "Module changes reconnect the page");
            window.WindowState = WindowState.Minimized;
            await Drain();
            Check(window.CurrentHistoryPage?.Live == false, "Minimizing pauses live work");
            window.WindowState = WindowState.Normal;
            await Drain();
            window.Hide();
            Check(window.CurrentHistoryPage?.Live == false, "A hidden page has no live work");
        }
        finally { window.Close(); }
    }

    private static async Task Links(EngineClient engine)
    {
        var window = Create(Session("quota"), engine: engine);
        try
        {
            window.Show(); await Ready(window);
            Check(Tree(window).OfType<DeepSeekWeekView>().Count() == 2, "Quota preserves both spend and credit weeks without a recorder");
            foreach (string provider in new[] { "codex", "deepseek" })
            {
                await window.NavigateAsync(provider); await Drain();
                var trend = Find<Button>(window, provider == "deepseek" ? "settings.deepseek.trend" : "settings.codex.quota_trend");
                Check(trend.IsVisible, "The service offers its trend");
                Click(trend);
                await PresentationWait.UntilAsync(() => window.CurrentHistoryPage is HistoryQuotaPage q && q.SelectedProvider == provider,
                    "Trend selects " + provider + " on Quota");
                await Ready(window);
            }
            await window.ShowResetExpiriesAsync(); await Drain();
            var resets = Find<Button>(window, "quota.history.resets");
            Check(window.CurrentHistoryPage is HistoryQuotaPage { SelectedProvider: "codex" } &&
                AutomationProperties.GetItemStatus(resets) == UiText.For(false).Text("account.expiries_expanded"), "Reset link opens Codex deadlines");
            var quota = window.CurrentHistoryPage!;
            var old = quota.Work;
            await engine.SendAsync("sampleScope"); await Drain();
            Check(!ReferenceEquals(old, quota.Work) && !resets.IsVisible, "A different account discards the old quota view");
        }
        finally { window.Close(); }
    }

    internal static object Snapshot(int sequence, string scope)
    {
        var days = Enumerable.Range(0, 7).Select(i => new DeepSeekDay(i * 86400, "Day", i == 6, .4, 0, "Day")).ToArray();
        var week = new DeepSeekWeekPresentation("Week", null, null, days, "Sample week");
        var wallet = new EngineWallet("ready", 10, "10", ".00", "", null, [], [], 0, false, 1, 0, null, null,
            Solo: new("Today", "1", "", null, null, null, week, []), Settings: new(1, 5, null, null, "10", null, null, null, false));
        var reading = new DashboardReading("codex", "7d", "available", "week", 10080, null, null, null, 50, 50, 100,
            "50%", "", "", "", null, "Now", null, null, null, false, null, null, false, null, "", "", "50%", "50%");
        var account = new QuotaAccountPresentation(scope, "1 reset", false, "", "1 reset", "10", "10 credits", null,
            [new(1800000000, "Today", "1", "One reset")], null, null, null);
        var history = new QuotaHistoryPresentation("Codex", null, "Now", false, null, null, null, [], account, null, "Refresh", false);
        var dashboard = new EngineQuotaDashboard(1, new("split", []), new("classic", []), [new("codex", reading, reading, History: history)]);
        return new
        {
            protocolVersion = 1, type = "snapshot", sequence, demo = true, tasks = Array.Empty<object>(), sources = Array.Empty<object>(),
            requests = Array.Empty<object>(), quota = Array.Empty<object>(), notices = Array.Empty<object>(), wallet, quotaDashboard = dashboard,
            modules = new EngineModule[] { new("codex", "enabled", true, true), new("deepseek", "enabled", true, true),
                new("workbuddy", "enabled", true, true, ReportsAccountCredits: true, Week: week) }
        };
    }
}
