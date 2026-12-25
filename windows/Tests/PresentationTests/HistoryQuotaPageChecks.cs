using System;
using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Input;
using CodexPacer.Windows;

internal static class HistoryQuotaPageChecks
{
    private const string Id = "settings.history.quota.";
    private static void Check(bool ok, string message)
    {
        if (!ok) throw new InvalidOperationException("History Quota " + message);
    }

    private static EngineSnapshot Snapshot(HistorySamples samples)
    {
        var f = samples.Format;
        var ui = f.Labels.Catalog;
        bool zh = ui.Language == "zh-Hans";
        string now = zh ? "刚刚" : "Just now";
        string today = f.Labels.Text("today");
        var days = Enumerable.Range(0, 7).Select(i =>
        {
            long date = f.Midnight(samples.Now, i - 6);
            return new DeepSeekDay(date / 1000d, f.Label(date, "E"), i == 6, .2 + (i * 3 % 7) * .1, 0, f.Day(date));
        }).ToArray();
        var week = new DeepSeekWeekPresentation(ui.Text("panel.block.deepseekWeek"), null, .45, days, "Sample week");
        var wallet = new EngineWallet("ready", 86.4, "86", ".40", "", null, [], [], 0, false, 1, 0, null, null,
            Solo: new(today, "1", "", null, null, null, week, []));
        var current = samples.Quota.Allowances[0].Cycles[^1];
        var points = Enumerable.Range(0, 19).Select(i =>
        {
            long at = current.Start + (samples.Now - current.Start) * i / 18;
            double value = 100 - Math.Floor(i * 2.5);
            return new QuotaChartPoint(at / 1000d, (double)(at - current.Start) / (current.Reset - current.Start),
                value, f.Day(at) + " " + f.Time(at), f.Percent(value), f.Percent(value));
        }).ToArray();
        var chart = new QuotaChartPresentation(ui.Language, current.Start / 1000d, current.Reset / 1000d, f.Day(current.Start),
            f.Day(current.Reset), points, [], false, f.Labels.Text("remaining"), ui.Text("quota.track_help"));
        string expiry = zh ? "1 张重置券" : "1 reset";
        var account = new QuotaAccountPresentation("sample", expiry, false, "", expiry, "10", "10 " + f.Labels.Text("credits"), null,
            [new(samples.Now / 1000d, today, "1", expiry, "2h")], null, null, null);
        var reading = new DashboardReading("codex", "7d", "available", "week", 10080, null, null, null, 55, 50, 110,
            "55%", "", "", "", null, now, null, null, null, false, f.Labels.Text("projected", "90%"), null, false, null, "", "", "55%", "55%");
        var detail = new LegacyQuotaWindow("week", f.Labels.Text("week"), 55, 50, 110, "55", "3d", f.Day(current.Reset), "110%", "55%");
        var history = new QuotaHistoryPresentation("Codex", null, now, false, null, null, chart,
            [new("main", null, [detail])], account, null, ui.Text("common.refresh"), false);
        var grouped = new EngineQuotaGroups("pools", "Pools", [new("a", "Gemini"), new("b", "Claude + GPT")], "a");
        var dashboard = new EngineQuotaDashboard(1, new("split", []), new("classic", []),
        [
            new("codex", reading, reading, History: history),
            new("claude", reading, reading, History: history with { Title = "Claude", Account = null }),
            new("antigravity", reading, reading, History: history with { Title = "Antigravity", Account = null },
                GroupWeeks: [new("a", "Gemini", "55%", chart), new("b", "Claude + GPT", "55%", chart)])
        ]);
        EngineModule[] modules =
        [
            new("codex", "enabled", true, true, DisplayName: "Codex", Balance: "quotaWindows"),
            new("claude", "enabled", true, true, DisplayName: "Claude", Balance: "quotaWindows"),
            new("deepseek", "enabled", true, true, DisplayName: "DeepSeek", Balance: "wallet"),
            new("workbuddy", "enabled", true, true, DisplayName: "WorkBuddy", ReportsAccountCredits: true, Week: week),
            new("antigravity", "enabled", true, true, DisplayName: "Antigravity", QuotaGroups: grouped),
            new("unmetered", "enabled", true, true)
        ];
        var credits = new EngineAccountCredits("workbuddy", new("ready", 625, 1000, 0, null), false,
            new(new(.625, "625", null, false, null, "", null, "625"), null, [new(f.Labels.Text("credits"), "625", null, false)], [], "625"));
        return new(1, "snapshot", 1, true, samples.Now / 1000d, [], [], [], [], [], 0, 0, null, false,
            Wallet: wallet, Modules: modules, QuotaDashboard: dashboard, AccountCredits: [credits]);
    }

    private static HistoryQuotaReply Grouped(HistorySamples samples)
    {
        var data = samples.Quota;
        var week = data.Allowances[0];
        var shortTerm = data.Allowances[1];
        return data with
        {
            Allowances =
            [
                week, shortTerm, week with { Provider = "claude" }, shortTerm with { Provider = "claude" },
                week with { Provider = "antigravity", Group = "a" }, week with { Provider = "antigravity", Group = "b" },
                shortTerm with { Provider = "antigravity", Group = "b" },
                week with { Provider = "new-service" }
            ]
        };
    }

    private static HistoryQuotaReply Warmup(HistorySamples sample, bool dots)
    {
        var week = sample.Quota.Allowances[0];
        var cycle = week.Cycles[^1] with { ApiDollars = null, Value = null, Support = 0,
            Observations = dots ? [new(sample.Now, 0, false)] : [] };
        return sample.Quota with { Allowances = [week with { Cycles = [cycle], Models = [], AverageUsed = null }] };
    }

    private static HistoryClient Client(HistoryQuotaReply? data) => new((method, _, _) => Task.FromResult<object>(method switch
    {
        "historyQuota" => data ?? throw new HistoryException("historyUnavailable"),
        "historyLeave" => new HistoryEmpty(),
        _ => throw new InvalidOperationException("Unexpected request")
    }));

    internal static async Task Run()
    {
        foreach (string language in new[] { "en", "zh-Hans" })
        {
            var samples = new HistorySamples(language);
            var host = new HistoryPageSampleHost(samples) { Snapshot = Snapshot(samples) };
            var page = new HistoryQuotaPage(host, "codex", true);
            var f = samples.Format;
            var labels = f.Labels;
            host.Mount(page);
            await page.Work;
            var reset = host.Find<Button>("quota.history.resets");
            var details = host.Find<Expander>(Id + "account.details");
            Check(AutomationProperties.GetItemStatus(reset) == host.Ui.Text("account.expiries_expanded"), "reset link opens deadlines");
            details.IsExpanded = true;
            host.Layout(575);
            Check(host.Says(labels.Text("remaining")) && HistoryPageSampleHost.Tree(host.Root).OfType<LegacyQuotaTrack>()
                .Any(track => track.ToolTip == null), "snapshot details");
            var cycleChart = HistoryPageSampleHost.Tree(host.Root).OfType<QuotaHistoryChart>().Single();
            cycleChart.SelectAt(new(QuotaHistoryChart.AxisWidth + 4, 60));
            Check(cycleChart.SelectionText == "100%", "left axis keeps current-cycle hit testing aligned");
            host.Click(Id + "account.refresh");
            Check(host.Commands.SequenceEqual(["retryQuota"]), "independent refresh");
            var chart = host.Find<HistoryWindows>(Id + "codex.windows.chart");
            var shortTerm = samples.Quota.Allowances.Single(a => a.Minutes == 300);
            var first = shortTerm.Windows[0];
            Check(shortTerm.Windows.Length > 1 && first.ExhaustedAt != null, "full window");
            chart.HoverAt(new(chart.Plot.Left + 2, chart.Plot.Top + 60));
            chart.HandleKey(Key.Enter);
            Check(host.Selection == new HistoryTaskQuery(HistoryTaskRange.Span(first.Start,
                Math.Max(first.Start + 1, Math.Min(first.Reset, samples.Now))), Provider: shortTerm.Provider),
                "first window opens its own span");
            chart.HandleKey(Key.End);
            chart.HandleKey(Key.Space);
            Check(host.Selection?.Range.End == samples.Now, "live window stops at the reply clock");
            Check(HistoryWindows.Range(first, first.Start - 1).End == first.Start + 1, "never an empty range");
            var strip = host.Find<HistoryQuotaStrip>(Id + "codex.strip");
            strip.HandleKey(Key.End);
            Check(strip.FocusedIndex == 95 && strip.AccessibleValue.StartsWith(f.Time(samples.Now - 900_000), StringComparison.Ordinal),
                "96 quarter hours on the clock");
            var week = samples.Quota.Allowances[0];
            var shifted = week with { Bars = [.. week.Bars[1..], new(samples.Now, 2, null, null)] };
            var shiftedStrip = new HistoryQuotaStrip(f, shifted, "Codex");
            shiftedStrip.HandleKey(Key.Home);
            Check(shiftedStrip.AccessibleValue.StartsWith(f.Time(samples.Now - 86_400_000 + 900_000), StringComparison.Ordinal),
                "off the quarter hour the strip begins with the next bin");
            shiftedStrip.HandleKey(Key.End);
            Check(shiftedStrip.FocusedIndex == 95 && shiftedStrip.AccessibleValue.StartsWith(f.Time(samples.Now), StringComparison.Ordinal),
                "last bin includes the running quarter hour");
            Check(host.Says(labels.Text("confidence", f.Count(week.Cycles[^1].Support))) &&
                host.Says(labels.Text("estimate", f.WholeDollars(shortTerm.Cycles[^1].ApiDollars!.Value))), "weekly and short limits");
            page.Refresh();
            await page.Work;
            Check(host.Find<Button>("quota.history.resets") == reset && details.IsExpanded &&
                host.Find<HistoryWindows>(Id + "codex.windows.chart") == chart && chart.FocusedIndex == shortTerm.Windows.Length - 1,
                "refresh keeps both disclosures and the selected bar");
            host.Client = Client(Grouped(samples));
            page.Refresh();
            await page.Work;
            page.Select("antigravity");
            host.Layout();
            var groupCharts = HistoryPageSampleHost.Tree(host.Root).OfType<QuotaHistoryChart>().ToArray();
            Check(groupCharts.Length == 2 && host.Says("Gemini") && host.Says("Claude + GPT") &&
                HistoryPageSampleHost.Tree(host.Root).OfType<HistoryDots>().Count() == 2 &&
                HistoryPageSampleHost.Tree(host.Root).OfType<HistoryWindows>().Count() == 1, "separate grouped windows and facts");
            host.Find<HistoryWindows>(Id + "antigravity.b.windows.chart").HandleKey(Key.Home);
            host.Find<HistoryWindows>(Id + "antigravity.b.windows.chart").HandleKey(Key.Space);
            Check(host.Selection?.Provider == "antigravity", "group uses its service");
            page.Select("new-service");
            host.Layout();
            Check(host.Says(labels.Text("quotaOff")) && page.SelectedProvider == "new-service" &&
                !HistoryPageSampleHost.Tree(host.Root).Any(e => AutomationProperties.GetAutomationId(e) == Id + "provider.unmetered"),
                "recorded service remains available, unmetered service is absent");
            page.Select("codex");
            foreach (bool dots in new[] { true, false })
            {
                host.Client = Client(Warmup(samples, dots));
                page.Refresh();
                await page.Work;
                host.Layout();
                Check(host.Says(labels.Text("warmup")) && (HistoryPageSampleHost.Tree(host.Root).OfType<HistoryDots>().Any() == dots),
                    "zero observations keep the legend only when there are dots");
                Check(host.Says(labels.Text("onlyLocal")) == dots, "warmup legend");
            }
            if (language == "zh-Hans")
                Check(labels.Text("warmup") == "这台电脑上的用量还不够估算每周上限。" && labels.Text("cycles", "3") == "近 3 个周期平均用了",
                    "Chinese weekly copy");
            host.Client = Client(null);
            page.SourcesChanged();
            await page.Work;
            Check(host.Find<Button>(Id + "account.refresh").IsEnabled && host.Says(labels.Text("remaining"))
                && !HistoryPageSampleHost.Tree(host.Root).OfType<HistoryChart>().Any(), "live account without recordings");
            foreach (string provider in new[] { "deepseek", "workbuddy" })
            {
                page.Select(provider);
                var disclosure = host.Find<Expander>(Id + provider + ".history");
                var view = host.Find<DeepSeekWeekView>(Id + provider + ".week");
                Check(!disclosure.IsExpanded && AutomationProperties.GetName(view) == "", "balance starts folded");
                if (provider == "deepseek") Check(disclosure.Header as string == labels.Text("wallet") && host.Says("¥86.40"), "wallet without spend");
                disclosure.IsExpanded = true;
                page.SnapshotChanged(host.Snapshot);
                Check(AutomationProperties.GetName(view) == "Sample week" && disclosure.IsExpanded, "last seven days survive a snapshot");
            }
            page.Leave();
        }
    }

    internal static void Save(HistorySamples samples, bool dark, Action<string, FrameworkElement> save)
    {
        var host = new HistoryPageSampleHost(samples, dark) { Snapshot = Snapshot(samples), Client = Client(Grouped(samples)) };
        var page = new HistoryQuotaPage(host, "codex", false);
        host.Mount(page);
        void Capture(string state) => save("Quota-" + state, host.Root);
        Capture("Codex");
        page.Select("codex", true);
        host.Find<Expander>(Id + "account.details").IsExpanded = true;
        Capture("resets-details");
        foreach (string provider in new[] { "claude", "antigravity", "new-service", "deepseek", "workbuddy" })
        {
            page.Select(provider);
            Capture(provider);
            if (provider is "deepseek" or "workbuddy")
            {
                host.Find<Expander>(Id + provider + ".history").IsExpanded = true;
                Capture(provider + "-week");
            }
        }
        page.Select("codex");
        var week = samples.Quota.Allowances[0];
        var shortTerm = samples.Quota.Allowances[1];
        var current = week.Cycles[^1] with { ChangePercent = -15, PossibleReduction = true, Partial = true };
        var reduced = week with { Cycles = [.. week.Cycles[..^1], current], Models = [new("astra", 3, 16_000_000)] };
        host.Client = Client(samples.Quota with { Allowances = [reduced, shortTerm] });
        page.Refresh();
        host.Find<HistoryWindows>(Id + "codex.windows.chart").HandleKey(Key.Home);
        host.Find<HistoryQuotaStrip>(Id + "codex.strip").HandleKey(Key.End);
        Capture("limit-reduction");
        host.Client = Client(samples.Quota with { Allowances = [shortTerm] });
        page.Refresh();
        Capture("short-only");
        foreach (bool dots in new[] { true, false })
        {
            host.Client = Client(Warmup(samples, dots));
            page.Refresh();
            Capture(dots ? "warmup-dots" : "warmup");
        }
        host.Client = Client(null);
        page.SourcesChanged();
        Capture("unavailable");
        host.Client = null;
        page.SourcesChanged();
        Capture("snapshot");
        page.Leave();
    }
}
