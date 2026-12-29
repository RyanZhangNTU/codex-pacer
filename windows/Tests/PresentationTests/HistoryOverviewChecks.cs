using System;
using System.Collections.Generic;
using System.Linq;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Media;
using CodexPacer.Windows;

internal static class HistoryOverviewChecks
{
    internal sealed class Host(HistorySamples data, HistoryClient client) : IHistoryHost, IDisposable
    {
        public UiText Ui => Format.Labels.Catalog;
        public HistoryClient Client => client;
        public HistoryFormat Format => data.Format;
        public EngineSnapshot? Snapshot { get; set; }
        public bool HideProjects { get; set; }
        public bool Busy { get; set; }
        public Window Owner { get; } = new() { ShowActivated = false, ShowInTaskbar = false, Width = 740, Height = 520 };
        public string ProviderName(string id) => data.Week.ProviderName(id);
        public IReadOnlyList<string> ProviderOrder => ["codex", "claude", "deepseek", "workbuddy", "new-service"];
        public IReadOnlyList<string> EnabledProviders => (Snapshot?.Modules ?? []).Where(m => m.Enabled).Select(m => m.Provider).ToArray();
        internal string? Command, Pane, Provider, Chat;
        internal HistoryPageLink? Link;
        internal FrameworkElement Header = new Border();
        public Task Send(string command, object? parameters = null) { Command = command; return Task.CompletedTask; }
        public Task OpenTasks(HistoryTaskQuery filter) => OpenPane("tasks");
        public void OpenTask(HistoryPageLink link, HistoryTaskQuery? filter = null) => Link = link;
        public bool Back() { Link = null; return true; }
        public Task OpenQuota(string provider, bool showResets = false) { Provider = provider; return OpenPane("quota"); }
        public Task OpenRecording() => OpenPane("general");
        public Task OpenPane(string pane) { Pane = pane; return Task.CompletedTask; }
        public Task OpenChat(string taskId) { Chat = taskId; return Task.CompletedTask; }
        public void ShowIssue(string key) => throw new InvalidOperationException(key);
        public void SetHeader(HistoryPage page, FrameworkElement element) => Header = element;
        public double ScrollOffset { get; set; }
        public void ScrollToTop() => ScrollOffset = 0;
        public void Dispose() => Owner.Close();
    }

    internal static IEnumerable<FrameworkElement> Tree(DependencyObject root)
    {
        if (root is FrameworkElement element) yield return element;
        for (int i = 0; i < VisualTreeHelper.GetChildrenCount(root); ++i)
            foreach (var child in Tree(VisualTreeHelper.GetChild(root, i))) yield return child;
    }
    internal static T Find<T>(DependencyObject root, string part) where T : FrameworkElement =>
        Tree(root).OfType<T>().Single(t => AutomationProperties.GetAutomationId(t) == "settings.history." + part);
    internal static void Click(Button button) => button.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
    internal static void Check(bool value, string message)
    {
        if (!value) throw new InvalidOperationException("History " + message);
    }

    private static EngineSnapshot Services(HistorySamples data, bool issues = false)
    {
        var ui = data.Format.Labels.Catalog;
        bool zh = ui.Language == "zh-Hans";
        double now = data.Now / 1000d;
        var five = new DashboardReading("codex", "5h", "available", "a", 300, now + 4030, now, null, 84, 62, 100,
            "84", "", "", "", null, "", null, null, null, false, null, null, false, null, "", "", "", "");
        var seven = five with { Period = "7d", WindowID = "b", ResetsAt = now + 192000, DurationMinutes = 10080,
            ValueText = "35", RemainingPercent = 35, ProjectionWarns = true, ProjectionInline = zh ? "明天用完" : "Out tomorrow" };
        DashboardProvider Group(string name) => new("new-service",
            five with { Provider = "new-service", WindowID = null, RemainingPercent = null },
            seven with { Provider = "new-service", BucketName = name, Availability = "stale" });
        var status = new QuotaConnectionStatus("error", ui.Text("claude.quota.connection_failed"),
            [new("retry", ui.Text("connections.retry"), true), new("settings", ui.Text("common.open_settings"), false)]);
        var dashboard = new EngineQuotaDashboard(1, new("split", []), new("classic", []),
            [new("codex", five, seven), new("claude", five with { Provider = "claude", Availability = issues ? "stale" : "available" },
                seven with { Provider = "claude", ProjectionWarns = false }, issues ? status : null), Group("Pro"), Group("Lite")]);
        var budget = new DeepSeekBudgetPresentation("day", ui.Text("deepseek.budget.day"), .6, .5, null, "", null, null,
            false, false, "¥12", ".34", "5h", "", null, false, "", "");
        var wallet = new EngineWallet(issues ? "low" : "normal", 84.23, "84", ".23", zh ? "还够 2 天" : "2 days left",
            null, [], [], 0, false, 4, 0, null, null, Solo: new(ui.Text("deepseek.group.today"), "¥4.00", "", null, null, null, null,
                [budget, budget with { Kind = "week", Exceeded = issues, Whole = issues ? "−¥3" : "¥37" }]));
        var credits = new EngineAccountCredits("workbuddy", new("ready", 83, 100, null, null), false,
            new(new(.83, "83", zh ? "还有 8 天" : "8 days left", false, null, "", null, ""), null,
                [new(zh ? "本月" : "Month", "83 / 100", null, false)], [], ""));
        return new(1, "snapshot", 1, true, now, [], [], [], [], [], 6, 1, null, false, Wallet: wallet,
            Modules: [new("codex", "enabled", true, true), new("claude", "enabled", true, true), new("deepseek", "enabled", true, true),
                new("workbuddy", "enabled", true, true, ReportsAccountCredits: true),
                new("new-service", "enabled", true, true, Status: issues ? "incompatible" : "ready", Local: true)],
            QuotaDashboard: dashboard, ClaudeConnection: new("demo", true, false, false, false, issues ? "signedOut" : "signedIn", null),
            DeepseekConnection: issues ? new("demo", "web", "web", false, false, true, new("", "", "", "", false, false, false, null, null),
                new(ui.Text("deepseek.reading"), "attention", [])) : null, AccountCredits: issues ? [] : [credits]);
    }

    private static HistoryOverviewReply Full(HistorySamples data)
    {
        var ui = data.Format.Labels.Catalog;
        bool zh = ui.Language == "zh-Hans";
        var reply = data.Overview;
        var app = reply.Cards[1] with { Branches = [], Step = new(ui.Text("overview.runs_command"), "check sample", 1, data.Now - 47000),
            Jobs = [new(data.Format.Labels.Text("background"), "serve sample", 0, data.Now - 720000)] };
        var waiting = reply.Cards[0] with { Branches = [], Jobs = [], Title = zh ? "发布前检查" : "Check the release",
            Step = reply.Cards[0].Step with { Command = "review sample", Since = data.Now - 12000 } };
        var helpers = new HistoryBranch("subagents", data.Format.Labels.Text("subagents"), [
            new("first", zh ? "检查手机上的换行" : "Check line breaks on phones",
                new(data.Format.Labels.Text("liveTool", "screenshot")), "Sonnet 5.6", "High", 85, app.Usage, data.Now - 240000, SpeedMode: HistorySpeed.Fast),
            new("second", zh ? "核对颜色对比度" : "Measure color contrast", new(ui.Text("activity.thinking")), "Haiku 5.5", "High", 92,
                app.Usage, data.Now - 240000),
            new("third", zh ? "整理图片尺寸" : "List image sizes", new(ui.Text("activity.responding")), "Sonnet 5.6", "High", 78,
                app.Usage, data.Now - 180000)], HistoryLabels.Fill(ui.Text("overview.finished"), 2));
        var page = app with { Id = "page", Provider = "claude", Icon = app.Icon with { Provider = "claude" }, Model = "Opus 5.6", SpeedMode = HistorySpeed.Fast,
            Title = zh ? "落地页首屏改版" : "Redesign the landing page", Jobs = [], Step = new(ui.Text("subagent.waiting_parent")),
            Branches = [helpers], Usage = data.Overview.Today!.Usage };
        var runs = new HistoryBranch("codex", ui.Text("overview.codex"), Enumerable.Range(3, 2).Select(i =>
            new HistoryBranchLine("run-" + i, (zh ? "核对打分公式 " : "Verify the scoring ") + i,
                new(ui.Text(i == 3 ? "overview.runs_command" : "activity.thinking")), "Astra 6.3", "High", 101, app.Usage, data.Now - i * 60000,
                Page: new("run-" + i, data.Now - i * 60000, data.Now), Icon: app.Icon, SpeedMode: i == 3 ? HistorySpeed.Ultrafast : HistorySpeed.Standard)).ToArray(),
            HistoryLabels.Fill(ui.Text("overview.finished"), 3), app.Usage);
        var remote = page with { Id = "remote", Title = zh ? "跑通评测脚本，再对照两种打分方式的结果" :
            "Get the evaluation script to run and compare two ways to score", Step = new(ui.Text("overview.runs_command")),
            Places = [new("server", "build-server"), new("project", "research-scripts")], Branches = [runs] };
        var cost = app with { Id = "cost", Provider = "deepseek", Model = "DeepSeek V4", SpeedMode = HistorySpeed.Unspecified, Icon = app.Icon with { Provider = "deepseek" },
            Title = zh ? "汇总实验结果" : "Summarize the results", Jobs = [], Usage = app.Usage! with { Cny = .45 }, RateIsFresh = false,
            Step = new(ui.Text("activity.thinking")), LastCommand = "summarize sample" };
        var plain = app with { Id = "plain", Title = zh ? "同步冲突处理" : "Resolve sync conflicts", Page = null, Usage = null,
            Provider = "new-service", Model = "Orbit", SpeedMode = HistorySpeed.Unspecified, Jobs = [], Cost = "¥0.73", Icon = app.Icon with { Provider = "new-service" } };
        var lost = plain with { Id = "lost", Title = zh ? "整理依赖版本" : "Tidy up the dependencies",
            State = "unconfirmed", Icon = new("moon", "secondary", null, "codex"), Step = new(data.Format.Labels.Text("unconfirmed")) };
        var end = reply.Endings[0];
        return reply with { Active = 6, Cards = [waiting, app, page, remote, cost, plain, lost],
            Today = new(reply.Today!.Usage, [new("claude", 8), new("codex", 3), new("antigravity", 2, "gemini", "Antigravity · Gemini"),
                new("antigravity", 5, "3p", "Antigravity · Claude + GPT")]),
            Endings = new[] { "ended", "tests", "noon", "fix", "morning" }.Select((id, i) =>
                end with { Id = id, Title = (zh ? "审阅发布说明 " : "Review the release notes ") + (i + 1),
                    Activity = i == 0 ? "ended-chat" : null, Unread = i == 0, CanOpen = i == 0,
                    Ended = end.Ended - new long[] { 0, 300000, 900000, 86400000, 172800000 }[i],
                    Page = end.Page! with { Id = id } }).ToArray() };
    }

    private static HistoryClient Reply(HistoryOverviewReply value) => new((method, _, _) =>
        Task.FromResult<object>(method == "historyOverview" ? value : new HistoryEmpty()));

    internal static IEnumerable<(string Id, FrameworkElement View)> Gallery(HistorySamples data)
    {
        var full = Full(data);
        foreach (string state in new[] { "full", "private", "disconnected", "empty", "no-services", "issues", "pending-today", "finished-runs", "loading", "failure" })
        {
            var reply = state switch
            {
                "disconnected" => full with { Connected = false, Today = null,
                    Cards = [full.Cards[5]], Active = 1, Endings = [full.Endings[0] with { Page = null, Usage = null }] },
                "empty" or "no-services" => full with { Cards = [], Active = 0, Endings = [], Today = new(new(), []) },
                "pending-today" => data.Overview with { Today = null },
                "finished-runs" => full with { Active = 1, Cards = [full.Cards[3] with
                    { Branches = [full.Cards[3].Branches[0] with { Lines = [] }] }] },
                _ => full
            };
            var client = state == "failure" ? new HistoryClient((_, _, _) => throw new HistoryException("historyReadFailed")) : Reply(reply);
            using var host = new Host(data, client) { Snapshot = state == "no-services" ? null : Services(data, state == "issues"),
                HideProjects = state == "private" };
            var page = new HistoryOverviewPage(host);
            if (state == "loading") page.WaitForFormats();
            else page.Open();
            yield return ("overview-" + state, HistoryControls.Stack(22, host.Header, page));
            page.Leave();
        }
    }

    internal static async Task Run()
    {
        foreach (var language in new[] { "en", "zh-Hans" })
        {
            var data = new HistorySamples(language);
            await Rows(data);
            await Live(data);
        }
        Check(HistoryOverviewPage.Columns(0, 640) == 1 && HistoryOverviewPage.Columns(5, 640) == 3 &&
            HistoryOverviewPage.Columns(6, 900) == 3 && HistoryOverviewPage.Columns(3, 309) == 1 &&
            HistoryOverviewPage.Columns(3, 310) == 2, "quota balances equal-width rows at the threshold");
        Check(HistoryOverviewPage.UntilTick(100400) == 600 && HistoryOverviewPage.UntilTick(101000) == 1000,
            "clocks align to whole seconds");
    }

    private static async Task Rows(HistorySamples data)
    {
        var reply = Full(data);
        var methods = new List<string>();
        using var host = new Host(data, new HistoryClient((method, _, _) =>
        {
            methods.Add(method);
            return Task.FromResult<object>(method == "historyOverview" ? reply : new HistoryEmpty());
        })) { Snapshot = Services(data) };
        var page = new HistoryOverviewPage(host);
        double scale = host.Ui.Language == "zh-Hans" ? 2 : 1;
        VisualTreeHelper.SetRootDpi(page, new DpiScale(scale, scale));
        page.Resources.MergedDictionaries.Add(new ResourceDictionary
            { Source = new Uri("/CodexPacer;component/SettingsStyles.xaml", UriKind.Relative) });
        SettingsPalette.Apply(page.Resources, false, true, main: true);
        page.Open();
        await page.Work;
        void Layout(double width)
        {
            page.Measure(new(width, double.PositiveInfinity));
            page.Arrange(new Rect(0, 0, width, page.DesiredSize.Height));
            page.UpdateLayout();
        }
        Layout(900);
        var labels = data.Format.Labels;
        Button Button(string part) => Find<Button>(page, "overview." + part);
        string[] Texts() => Tree(page).OfType<TextBlock>().Select(t => t.Text).ToArray();
        var texts = Texts();
        var today = reply.Today!.Usage;
        Check(Find<TextBlock>(page, "overview.today.tokens").Text == data.Format.Tokens(today.Tokens.Total)
            && Find<TextBlock>(page, "overview.today.value").Text == data.Format.Dollars(today.ApiDollars)
            && Find<TextBlock>(page, "overview.today.time").Text == data.Format.Duration(today.RunningMS)
            && Find<TextBlock>(page, "overview.today.hit").Text == data.Format.Percent(today.Tokens.HitPercent)
            && Array.IndexOf(texts, "3%") < Array.IndexOf(texts, "8%"), "Today metrics and registry order");
        Check(!texts.Contains("2%") && Tree(page).Any(c => AutomationProperties.GetName(c) == "Antigravity · Claude + GPT 5%"),
            "Today shows a service's most used quota");
        var parts = new[] { "today", "running", "quota", "ended" }.Select(s => "settings.history.overview." + s).ToArray();
        Check(Tree(page).Select(AutomationProperties.GetAutomationId).Where(parts.Contains).SequenceEqual(parts), "overview order");
        Check(Enumerable.Range(0, 7).Select(i => AutomationProperties.GetName(Button("running." + i + ".open")))
            .SequenceEqual(reply.Cards.Select(c => c.Title)) && texts.Contains("6"), "waiting through unconfirmed, active count");
        Check(Enumerable.Range(0, 5).Select(i => AutomationProperties.GetName(Button("ended." + i + ".open")))
            .SequenceEqual(reply.Endings.Select(e => e.Title)), "one row for each ending, newest first");
        foreach (var text in new[] { "review sample", "check sample", "serve sample", "+1", "0:47", "12:00", "build-server", "research-scripts",
            "Sonnet 5.6", "Haiku 5.5", "Astra 6.3", "High", "summarize sample", "¥0.73", data.Format.Money(.45),
            data.Format.Rate(101), labels.Text("yesterday"), data.Format.Day(reply.Endings[^1].Ended), "3%", "8%" })
            Check(texts.Contains(text), "overview live text and usage");
        foreach (var branch in reply.Cards.SelectMany(c => c.Branches))
        {
            Check(texts.Contains(branch.Rest!) && branch.Lines.All(l => texts.Contains(l.Title) && texts.Contains(l.Step!.Text)),
                "branch state, names and summary");
            foreach (var usage in branch.Lines.Select(line => line.Usage).Append(branch.RestUsage).OfType<HistoryUsage>())
                Check(texts.Contains(data.Format.PercentCell(usage.EstimatedPoints)) &&
                    texts.Contains(data.Format.TokensCell(usage.Tokens.Total)), "per-turn shares and tokens");
        }
        Check(Button("running.5.open").Visibility == Visibility.Collapsed && Button("running.6.chat").Visibility == Visibility.Collapsed,
            "missing pages and unconfirmed actions");
        var row = Button("running.1.open");
        string[] Modes(string part) => Tree(Button(part).Parent).OfType<SpeedMark>().Select(m => AutomationProperties.GetName(m)).ToArray();
        string fast = host.Ui.Text("collab.fast"), ultra = host.Ui.Text("model.ultrafast");
        Check(Modes("running.1.open").SequenceEqual([fast]) && Modes("running.3.open").SequenceEqual([fast, ultra])
            && Modes("running.2.open").SequenceEqual([fast, fast]) && Modes("ended.0.open").SequenceEqual([ultra]),
            "running, delegated, subagent and ended models carry their own speed");
        var changed = reply.Cards.ToArray();
        changed[1] = changed[1] with { SpeedMode = HistorySpeed.Ultrafast };
        reply = reply with { Cards = changed };
        page.Refresh(); await page.Work;
        Layout(900);
        Check(row == Button("running.1.open") && Modes("running.1.open").SequenceEqual([ultra]),
            "a change of speed alone redraws the model in place");
        Click(row);
        Check(host.Link == reply.Cards[1].Page && host.Back(), "running page days and Back");
        Click(Button("running.1.chat"));
        Check(host.Chat == reply.Cards[1].Id, "open the current conversation");
        for (int i = 0; i < 2; i++)
        {
            Click(Button("running.3.codex." + i + ".open"));
            Check(host.Link == reply.Cards[3].Branches[0].Lines[i].Page, "each Codex run opens its own page");
        }
        Click(Button("ended.0.open"));
        Click(Button("ended.0.chat"));
        Check(host.Link == reply.Endings[0].Page && host.Chat == "ended-chat", "ending opens its history or conversation");
        Click(Button("today.open"));
        Check(host.Pane == "stats", "today opens Stats");
        Click(Button("ended.title"));
        Check(host.Pane == "tasks", "recently ended opens Tasks");
        var weekly = Button("quota.codex.7d");
        Click(weekly);
        Check(host.Pane == "quota" && host.Provider == "codex" &&
            AutomationProperties.GetName(Button("quota.new-service.Pro.7d")).Contains("Pro", StringComparison.Ordinal) &&
            AutomationProperties.GetName(Button("quota.new-service.Lite.7d")).Contains(host.Ui.Text("common.not_updated"), StringComparison.Ordinal),
            "selected provider and grouped windows");
        Click(Find<Button>(host.Header, "overview.refresh"));
        Check(host.Command == "refresh", "refresh asks for discovery");
        var services = Services(data);
        var dollars = services.Wallet! with { Currency = "usd", Symbol = "$", Solo = null };
        host.Snapshot = services with { Wallet = dollars };
        page.SnapshotChanged(host.Snapshot);
        var cards = reply.Cards.ToArray();
        cards[4] = cards[4] with { Usage = new() { Usd = .018 } };
        reply = reply with { Cards = cards };
        page.Refresh(); await page.Work;
        Layout(900);
        Check(Texts().Contains("$84.23") && Texts().Contains(HistoryLabels.Fill(host.Ui.Text("deepseek.today"), "$4.00"))
            && Texts().Contains("≈$0.018"), "dollar balance, today's spend and running turn cost");
        host.Snapshot = Services(data, true);
        page.SnapshotChanged(host.Snapshot);
        Layout(900);
        Check(weekly == Button("quota.codex.7d") && !Button("quota.claude.settings").IsEnabled &&
            Texts().Contains(host.Ui.Text("deepseek.over")), "wallet, disabled actions and stable controls");
        Click(Button("quota.claude.retry"));
        Check(host.Command == "retryQuota", "connection retry");
        Click(Button("quota.deepseek.settings"));
        Check(host.Pane == "deepseek", "wallet settings fallback");
        var tokens = Tree(Find<StackPanel>(page, "overview.running")).OfType<TextBlock>().First(t => t.Text == labels.Text("tokens"));
        Layout(659);
        Check(tokens.Visibility == Visibility.Collapsed, "narrow table drops tokens");
        Layout(660);
        Check(tokens.Visibility == Visibility.Visible && row == Button("running.1.open"), "wide table restores tokens without replacing rows");
        var contrast = new SystemAppearance(true, false, true, false, 22621, true,
            new(Colors.Black, Colors.White, Colors.Black, Colors.White, Colors.Yellow, Colors.Black, Colors.Gray));
        SettingsPalette.Apply(page.Resources, true, true, contrast, main: true);
        Layout(590);
        Check(new HistoryPalette(row).HighContrast && row == Button("running.1.open"), "contrast follows the window at minimum width");
        var tokenTotal = Find<TextBlock>(page, "overview.today.tokens");
        var next = reply.Cards.ToArray();
        next[1] = next[1] with { Step = new("stage"), LastCommand = "quick sample", Jobs = [new("background", "watch sample")] };
        reply = reply with { Cards = next, Endings = [reply.Endings[0] with { Title = "Later title" }],
            Today = new(new HistoryUsage { RunningMS = 60000 }, []) };
        page.Refresh(); await page.Work;
        Check(tokenTotal == Find<TextBlock>(page, "overview.today.tokens") && tokenTotal.Text == "—"
            && Find<TextBlock>(page, "overview.today.value").Text == "—" && Find<TextBlock>(page, "overview.today.hit").Text == "—"
            && Find<TextBlock>(page, "overview.today.time").Text == data.Format.Duration(60000), "time without token usage keeps Today in place");
        Check(row == Button("running.1.open") && Texts().Contains("quick sample") && Texts().Contains("watch sample") &&
            Texts().Contains("Later title"), "late title and last command update together");
        host.HideProjects = true;
        var remote = HistoryTaskTable.GlyphRow(reply.Cards[3].Icon, "claude:remote-ssh-discovered:build-server:task");
        var ended = HistoryTaskTable.GlyphRow(reply.Endings[0].Icon, "wsl:sample:ended");
        host.Snapshot = host.Snapshot! with
        {
            Presentation = new([remote, ended], 2, 2, 1, new(1, null, new Dictionary<string, int>(), null, null, null, false)),
            ActivityLinks = [new(remote.Id, remote.Provider, reply.Cards[3].Id), new(ended.Id, ended.Provider, reply.Endings[0].Activity!)]
        };
        page.SourcesChanged(); await page.Work;
        Layout(640);
        Check(Button("running.3.chat").Visibility == Visibility.Visible && Button("ended.0.chat").Visibility == Visibility.Visible,
            "hidden remote tasks keep their chat buttons");
        Click(Button("running.3.chat"));
        Check(host.Chat is string runningId && SettingsWindow.HistoryChatRow(host, runningId) == remote, "hidden running chat resolves its link");
        Click(Button("ended.0.chat"));
        Check(host.Chat is string endedId && SettingsWindow.HistoryChatRow(host, endedId) == ended, "hidden ending resolves its activity link");
        string visible = string.Join("\n", Tree(page).Select(t => (t as TextBlock)?.Text + AutomationProperties.GetName(t)
            + AutomationProperties.GetHelpText(t) + AutomationProperties.GetAutomationId(t)));
        foreach (var secret in new[] { "Later title", "build-server", "research-scripts", "check sample", "quick sample",
            "watch sample", "review sample", "summarize sample", reply.Cards[2].Branches[0].Lines[0].Title, reply.Cards[1].Title })
            Check(!visible.Contains(secret, StringComparison.Ordinal), "privacy removes private content from visuals and automation");
        Check(methods.All(m => m == "historyOverview"), "the host never looks up names or opens a task list on a row click");
        reply = reply with { Connected = false, Today = null };
        page.Refresh(); await page.Work;
        Check(Find<StackPanel>(page, "overview.today").Visibility == Visibility.Collapsed && Button("ended.title").Visibility == Visibility.Collapsed &&
            Texts().Contains(host.Ui.Text("activity.hidden_name")), "no recorder keeps island rows without Today");
        page.Leave();
    }

    private static async Task Live(HistorySamples data)
    {
        var pending = new List<TaskCompletionSource<object>>();
        var tags = new List<string?>();
        var tokens = new List<CancellationToken>();
        int leaves = 0;
        using var host = new Host(data, new HistoryClient((method, body, token) =>
        {
            if (method == "historyLeave") { leaves++; return Task.FromResult<object>(new HistoryEmpty()); }
            tags.Add(body.TryGetProperty("tag", out JsonElement tag) ? tag.GetString() : null);
            tokens.Add(token);
            pending.Add(new(TaskCreationOptions.RunContinuationsAsynchronously));
            return pending[^1].Task;
        })) { Snapshot = Services(data) };
        var page = new HistoryOverviewPage(host);
        page.Open();
        page.SetLive(true);
        Check(pending.Count == 1 && Find<StackPanel>(page, "overview.running").Visibility == Visibility.Collapsed,
            "one opening look without an empty state");
        for (ulong sequence = 2; sequence <= 9; ++sequence)
            page.SnapshotChanged(host.Snapshot = host.Snapshot! with { Sequence = sequence });
        Check(pending.Count == 1, "a burst does not interrupt an active look");
        pending[0].SetResult(data.Overview);
        await PresentationWait.UntilAsync(() => pending.Count == 2, "Overview follows the latest snapshot");
        var row = Find<Button>(page, "overview.running.1.open");
        Check(tags.SequenceEqual([null, "sample"]), "next look carries the last published tag");
        pending[1].SetResult(new HistoryOverviewReply("sample") { Unchanged = true });
        await page.Work;
        Check(pending.Count == 2 && Find<Button>(page, "overview.running.1.open") == row, "unchanged leaves the same controls");
        page.SnapshotChanged(host.Snapshot = host.Snapshot! with { Sequence = 10 });
        await PresentationWait.UntilAsync(() => pending.Count == 3, "a snapshot after a read schedules a fresh look");
        pending[2].SetResult(new HistoryOverviewReply("sample") { Unchanged = true });
        var clock = Tree(page).OfType<TextBlock>().First(t => t.Text == "0:32");
        await PresentationWait.UntilAsync(() => clock.Text != "0:32", "Overview clock advances while live");
        await PresentationWait.UntilAsync(() => pending.Count == 4, "two-second live look");
        page.SetLive(false);
        Check(tokens[3].IsCancellationRequested, "cover cancels an outstanding look");
        string stopped = clock.Text;
        int before = pending.Count;
        page.SnapshotChanged(host.Snapshot = host.Snapshot! with { Sequence = 11 });
        await Task.Delay(1100);
        Check(clock.Text == stopped && pending.Count == before, "covered page stops clocks and reads");
        pending[^1].SetResult(data.Overview with { Tag = "late", Cards = [] });
        page.SetLive(true);
        await PresentationWait.UntilAsync(() => pending.Count > before && clock.Text != stopped, "uncover catches up immediately");
        Check(tags[^1] == "sample" && row == Find<Button>(page, "overview.running.1.open"), "late reply after cover stays out");
        page.Leave();
        await page.Leaving;
        Check(tokens[^1].IsCancellationRequested && leaves == 1, "leaving cancels the look and releases Overview");
        pending[^1].TrySetResult(data.Overview);
    }
}
