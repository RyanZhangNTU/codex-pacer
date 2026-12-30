using System;
using System.Collections.Generic;
using System.Linq;
using System.Text.Json;
using System.Threading.Tasks;
using CodexPacer.Windows;

internal sealed class HistorySamples
{
    internal HistoryFormat Format { get; }
    internal long Now { get; } = new DateTimeOffset(2026, 12, 14, 16, 15, 0, TimeSpan.Zero).ToUnixTimeMilliseconds();
    internal HistoryStatsReply Week { get; }
    internal HistoryStatsReply Month { get; }
    internal HistoryStatsReply Year { get; }
    internal HistoryTasksReply List { get; }
    internal HistoryTaskReply Finished { get; }
    internal HistoryTaskReply Running { get; }
    internal HistoryQuotaReply Quota { get; }
    internal IReadOnlyDictionary<string, HistoryQuotaGroup[]> QuotaGroups { get; }
    internal HistoryOverviewReply Overview { get; }
    private const long Day = 86_400_000;
    private readonly Dictionary<string, string> providers = new() { ["codex"] = "Codex", ["claude"] = "Claude Code", ["new-service"] = "Orbit", ["antigravity"] = "Antigravity" };
    private readonly Dictionary<string, string> models = new() { ["codex/astra"] = "Astra", ["claude/claude-opus-5-6"] = "Opus 5.6" };
    private readonly Dictionary<string, HistoryMachine> machines = new() { ["host01"] = new("ssh", "workbench"), ["host02"] = new("wsl", "Ubuntu") };
    private readonly HistoryFolder[] folders = [new("sample-app"), new("sample-app", "host01"), new("sandbox", "host02")];
    private readonly HistoryModelChoice[] choices = [new("codex", "astra"), new("claude", "claude-opus-5-6")];
    private bool Chinese => Format.Labels.Catalog.Language == "zh-Hans";
    private string Title => Chinese ? "检查示例项目" : "Review the sample project";

    internal HistorySamples(string language = "en")
    {
        Format = new(HistoryFormats.Default(language), UiText.For(language == "zh-Hans"), TimeZoneInfo.Utc);
        QuotaGroups = new Dictionary<string, HistoryQuotaGroup[]>
        {
            ["antigravity"] = new[] { "gemini", "3p" }.Select(id => new HistoryQuotaGroup(id,
                Format.Labels.Catalog.Text("antigravity.quota." + id))).ToArray()
        };
        Week = Stats("week"); Month = Stats("month"); Year = Stats("year");
        Running = Detail(true); Finished = Detail(false);
        var live = Running.Page!.Task;
        var first = new HistoryRow(live, Running.Places, Title);
        var rows = Enumerable.Range(0, 49).Select(i =>
        {
            var choice = choices[i % 2];
            long day = Format.Midnight(Now, -i / 8), last = Now - (i / 8) * Day - (i % 8 + 1) * 900_000;
            var row = Finished.Page!.Task with { Id = i == 0 ? "finished" : "example-" + i, Day = day, Last = last,
                Start = last - 600_000, Model = choice.Model, Provider = choice.Provider, Usage = Usage(i + 1),
                SpeedMode = (i % 4) switch { 0 => HistorySpeed.Ultrafast, 1 => HistorySpeed.Fast, _ => HistorySpeed.Standard } };
            return new HistoryRow(row, Finished.Places, i % 3 == 2 ? null : Title + " " + (i + 1));
        }).ToArray();
        List = new("24")
        {
            Providers = providers, Models = models, Machines = machines, Now = Now, Interval = new(Format.Midnight(Now, -6), Now + 1000),
            Total = 63, Count = 61, Pages = 2, Usage = Usage(63), Rows = [first, .. rows], Running = [first],
            ProvidersInRange = ["codex", "claude"], Folders = folders, ModelsInRange = choices
        };
        Quota = new([Allowance(10080), Allowance(300)], Now) { Providers = providers, Machines = machines, Models = models };
        var icon = new HistoryIcon("terminal", "provider", null, "codex", "reported", "working", .57, false);
        var step = new HistoryStep(Chinese ? "运行检查" : "Running checks", "check sample", 1, Now - 32_000);
        var card = new HistoryOverviewCard(live.Id, live.Provider, Title, "running", step, null, live.Start, "Astra", "High",
            first.Places, 96, true, live.Usage, null, [step],
            [new("subagents", Format.Labels.Text("subagents"), [new("a", "Explore", step, "Astra", Rate: 70, Usage: Usage(1), Since: live.Start,
                SpeedMode: HistorySpeed.Ultrafast)])],
            new(live.Id, live.Day, live.Last), icon, true, live.SpeedMode);
        var ending = new HistoryEnding("finished", null, new("finished", live.Day, Now - 900_000), "codex", Title, Finished.Places,
            "Astra", null, icon with { Symbol = "checkmark.circle", ProgressState = null }, true, 600_000, Usage(2), Now - 900_000, true, HistorySpeed.Ultrafast);
        Overview = new("sample") { Now = Now, Connected = true, Active = 2, Cards = [card with
            { Id = "waiting", State = "waiting", Step = new(Chinese ? "等待批准" : "Waiting for approval"),
              Icon = icon with { Symbol = "hand.raised", Attention = "approval", Tone = "attention" }, Rate = null, RateIsFresh = false }, card],
            Endings = [ending], Today = new(Usage(5), [new("codex", 14), new("claude", 8)]) };
    }

    internal HistoryClient Client(Action<string, JsonElement>? observe = null) => new((method, body, _) =>
    {
        observe?.Invoke(method, body);
        return Task.FromResult<object>(method switch
        {
            "historyFormats" => HistoryFormats.Default(Format.Labels.Catalog.Language),
            "historyOverview" => Overview,
            "historyTasks" => List,
            "historyTask" => body.GetProperty("id").GetString() == "running" ? Running : Finished,
            "historyStats" => body.GetProperty("period").GetString() switch { "year" => Year, "month" => Month, _ => Week },
            "historyQuota" => Quota,
            "historyRecords" => new HistoryRecordsReply(90, [30, 90]),
            "historyLeave" => new HistoryEmpty(),
            _ => throw new HistoryException("historyUnavailable")
        });
    });

    private static HistoryUsage Usage(int n) => new()
    {
        RunningMS = 300_000L * n, Tasks = n, Requests = 12 * n, Peak = 3,
        Tokens = new(45_000L * n, 2_000L * n, 3_000L * n, 1_200L * n, SplitRead: 45_000L * n, SplitInput: 50_000L * n),
        Share = new(.4 * n, 51_200L * n), Api = new(.31 * n, .55 * n, .37 * n, 2.2 * n)
    };

    private HistoryStatsReply Stats(string period)
    {
        bool year = period == "year";
        DateTime start = year ? new(2026, 1, 1) : period == "month" ? new(2026, 12, 1) : new(2026, 12, 8);
        long Ms(DateTime d) => new DateTimeOffset(d, TimeSpan.Zero).ToUnixTimeMilliseconds();
        int count = year ? 12 : period == "month" ? 31 : 7;
        var bins = Enumerable.Range(0, count).Select(i =>
        {
            DateTime a = year ? start.AddMonths(i) : start.AddDays(i), b = year ? a.AddMonths(1) : a.AddDays(1);
            return new HistoryOverviewBin(Ms(a), Ms(b), year ? Format.Label(Ms(a), "MMM") :
                period == "month" ? Format.Count(i + 1) : Format.Label(Ms(a), "E"), (b - a).Days);
        }).ToArray();
        var ticks = Enumerable.Range(0, count).Select(i => bins[i].Start > Now ? 0d : 3 + i * 7 % 11).ToArray();
        HistoryMetricSeries Metric(string metric)
        {
            double scale = metric switch { "tokens" => 51_200, "time" => 300_000, "value" => 1.23, _ => 6 };
            var values = ticks.Select(v => v * scale).ToArray();
            var heat = Enumerable.Range(0, 168).Select(i => (double?)(i % 24 is < 7 or > 21 ? 0 : scale * (1 + i * 7 % 9))).ToArray();
            HistorySeries Part(HistoryGroup group, double factor) => new(group, values.Select(v => v * factor).ToArray(), values.Sum() * factor);
            var groups = new Dictionary<string, HistorySeries[]>
            {
                ["service"] = [Part(new("service", "codex"), .6), Part(new("service", "claude"), .4)],
                ["type"] = [Part(new("read"), .7), Part(new("input"), .2), Part(new("output"), .1)],
                ["agent"] = [Part(new("main"), .8), Part(new("subagent"), .2)],
                ["project"] = [Part(new("project", Name: "sample-app"), .7), Part(new("other"), .3)],
                ["source"] = [Part(new("local"), .6), Part(new("machine", Host: "host01"), .4)],
                ["model"] = choices.Select((c, i) => Part(new("model", c.Provider, c.Model, models[c.Provider + "/" + c.Model]), i == 0 ? .6 : .4)).ToArray()
            };
            double total = metric == "hit" ? 90 : values.Sum();
            return new(metric, total, total * .93, values.Select(v => v > 0 ? (double?)v : null).ToArray(), groups, heat, false);
        }
        HistoryBand?[] Bands(int n, double scale) => Enumerable.Range(0, n).Select(i => i % 9 == 3 ? null :
            new HistoryBand((42 + i % 6) * scale, (68 + i * 11 % 38) * scale, (125 + i % 5 * 10) * scale, 14)).ToArray();
        var days = Enumerable.Range(0, 371).Select(i => i > 364 ? (long?)null : (i % 7 == 6 ? 0 : 60_000L * (i * 11 % 90))).ToArray();
        var usage = Usage((int)ticks.Sum());
        HistoryServiceUsage[] services = [new("codex", Usage(30)), new("claude", Usage(20))];
        HistoryModelStat Stat(int index, HistorySpeed mode, int tasks, double scale = 1)
        {
            var c = choices[index];
            return new(c.Provider, c.Model, models[c.Provider + "/" + c.Model], Usage(tasks), 12,
                new(44 * scale, 82 * scale, 124 * scale, 60), new(630, 900, 1440, 60), new(42 * scale, 76 * scale, 115 * scale, 30),
                Bands(count, scale), Bands(24, scale), Bands(count, 12), Bands(24, 12), mode);
        }
        var result = new HistoryOverview
        {
            Period = period, Start = bins[0].Start, End = bins[^1].End, Through = Now,
            Back = Ms(year ? start.AddYears(-1) : period == "month" ? start.AddMonths(-1) : start.AddDays(-7)),
            Title = year ? "2026" : period == "month" ? Format.Label(Ms(start), "yMMMM") : Format.Day(Ms(start)) + " – " + Format.Day(Now),
            Bins = bins, Usage = usage, Previous = Usage(37), Services = services, Providers = ["codex", "claude"],
            Folders = folders, Machines = new Dictionary<string, HistoryTransport> { ["host01"] = HistoryTransport.Ssh, ["host02"] = HistoryTransport.Wsl },
            Metrics = [Metric("tokens"), Metric("value"), Metric("time"), Metric("hit")],
            Quota = [new("codex", 62, 48, 49, ticks.Select(v => (double?)v).ToArray(), ticks.Select(v => (double?)(v * .8)).ToArray(),
                Metric("value").Heat, false)],
            Activity = new(Format.Midnight(Now, -364), days, days.Count(v => v > 0), [bins[0].Start, bins[^1].End]),
            Models = period == "week" ? [Stat(0, HistorySpeed.Standard, 30), Stat(1, HistorySpeed.Standard, 20)] :
                [Stat(0, HistorySpeed.Standard, 15), Stat(0, HistorySpeed.Fast, 10, 1.5),
                 Stat(0, HistorySpeed.Ultrafast, 5, 2), Stat(1, HistorySpeed.Standard, 20)],
            ModelOrder = choices, Projects = [new("sample-app", null, usage, services, ticks, ticks, ticks)], ProjectCount = 1,
            Savings = [new("codex", 168, 155)], Cache = new(3, "sample-app", null, 3, 2, 16, [new("codex", .3, null)]),
            Spending = [new("new-service", "credits", 72, 65, 9, bins[1].Start, ticks.Select(v => (double?)v).ToArray(), false)]
        };
        return new(result) { Providers = providers, Models = models, Machines = machines };
    }

    private HistoryTaskReply Detail(bool running)
    {
        string id = running ? "running" : "finished";
        long end = running ? Now : Now - 900_000, start = end - 600_000;
        var row = new HistoryTaskRow(Format.Midnight(start), id, "codex", "sample-app", "host01", "astra", "direct",
            HistoryTransport.Ssh, start, end, running ? "running" : "completed", Usage(2), new(95, 24, 890, 24), 3,
            running ? HistorySpeed.Fast : HistorySpeed.Ultrafast);
        var samples = Enumerable.Range(0, 24).Select(i =>
        {
            long at = start + i * 25_000;
            return new HistoryTimelineSample(i + 1, id, at, at + 12_000, 7000 + i % 12 * 3000, 2200, 3200,
                1000 + 75 * (i % 6), 22 + i % 12 * 6, i == 11 ? at + 18_000 : null, i == 2 ? 1700 : 70 + i * 11 % 52, 85 + i % 4 * 5);
        }).ToArray();
        var requests = samples.Select(s => new HistoryRequestDetail("r" + s.Number, id, s.Number, s.End, "astra", s.Start, s.End,
            900, s.End - s.Start, s.Rate, new(s.Read, s.Write, s.Input, s.Output), s.Read + s.Write + s.Input, 52_000,
            s.ContextPercent, s.CompactionAt != null, s.Number == 13, s.CompactionAt, null, false, false,
            s.Number == 2 ? HistorySpeed.Standard : row.SpeedMode)).ToArray();
        HistoryLane[] lanes = [new("user", "ask", start, start + 1000),
            .. samples.Select(s => new HistoryLane("model", "r" + s.Number, s.Start, s.End, s.Number, s.Start + 2300)),
            .. samples.Select(s => new HistoryLane("tool", "t" + s.Number, s.End, s.End + 9000, Tool: "Read")),
            new("background", "job", start + 60_000, end - 10_000, Tool: "Build", Open: running),
            new("backgroundWait", "wait", start + 13_000, start + 23_000),
            new("tool", "call", end - 11_000, end, Tool: "exec_command", Open: running)];
        var agents = Enumerable.Range(0, 4).Select(i => new HistoryAgent(i == 0 ? id : "agent-" + i, i == 0,
            "astra", start + i * 70_000, end - i * 24_000, [new(start + i * 70_000, end - i * 24_000)], 100_000,
            8, 6, 23_000, 92, running && i < 3 ? "running" : "completed", Usage: Usage(i + 1),
            SpeedMode: i == 0 ? row.SpeedMode : i == 1 ? HistorySpeed.Fast : HistorySpeed.Standard)).ToArray();
        HistoryLiveTask? live = running ? new("working", start, end, row.Usage, row.Usage, 98, 16_000, 24_000, 67, 1,
            [new("call", "exec_command", false, end - 11_000), new("job", "Build", true, start + 60_000)],
            end, 7_200, lanes, samples) : null;
        var page = new HistoryTaskPage(row, [new("ask", start, end, Title)], 1, lanes,
            new(250_000, 65_000, 152_000, 33_000, 10_000, 90_000), samples, requests, 0, 24,
            [new("Read", "foreground", 24, 24, 216_000, 9000)], 26, 1, 1, 88, false, live, agents, null);
        return new("24") { Page = page, Running = running, Activity = running ? "claude:sample" : null, Title = Title, Providers = providers, Models = models, Machines = machines,
            Places = [new("server", "workbench"), new("project", "sample-app")] };
    }

    internal HistoryAllowance PlanChange(int change)
    {
        var week = Quota.Allowances[0];
        return week with { Cycles = week.Cycles.Select((row, i) => row with
        {
            PlanChanged = i == change, Ended = i + 1 == change ? "plan" : null,
            Used = i == change ? 100 : row.Used, Projected = i == change ? null : row.Projected
        }).ToArray() };
    }

    private HistoryAllowance Allowance(int minutes)
    {
        long interval = minutes * 60_000L;
        var cycles = Enumerable.Range(0, 8).Select(i =>
        {
            long start = Now - (7 - i) * interval - interval / 2;
            var dots = Enumerable.Range(0, 14).Select(j => new HistoryCrossing(start + j * interval / 16,
                1.32 + i * .03 + (j % 6 - 2) * .18, j % 3 != 0)).ToArray();
            return new HistoryCycle(start, Math.Min(Now, start + interval), start + interval, i == 7 ? 45 : 48 + i * 13 % 53,
                i == 7 ? 88 : null, null, i == 7, i == 1, false, false, 135 + i * 3, 2, false, 9, dots,
                i == 1 ? "early" : null, i == 4, 80 + i);
        }).ToArray();
        var bars = Enumerable.Range(0, 96).Select(i => new HistoryQuotaBar(Now - Day + i * 900_000L,
            (i * 7 % 13) / 10d, (i * 7 % 13) * .07, (i * 7 % 13) * .03)).ToArray();
        var windows = Enumerable.Range(0, 34).Select(i =>
        {
            long start = Now - (33 - i) * 18_000_000L - 7_200_000;
            double used = i % 6 == 0 ? 100 : 12 + i * 17 % 80;
            return new HistoryWindowUse(start, start + 18_000_000, used, used == 100 ? start + 15_000_000 : null, used * .7,
                used * .3, null, false, false);
        }).ToArray();
        return new() { Provider = "codex", Minutes = minutes, Cycles = cycles, AverageUsed = 72, AverageCycleCount = 6,
            TypicalDollars = 147, Models = [new("astra", 1, 3_200_000)], Total = new(Now - Day, 58, 41, 17),
            Bars = bars, Windows = minutes == 300 ? windows : [] };
    }
}
