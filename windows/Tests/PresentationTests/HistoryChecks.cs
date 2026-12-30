using System;
using System.Collections.Generic;
using System.Linq;
using System.Text.Json;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Media;
using CodexPacer.Windows;
using static CodexPacer.Windows.HistoryColumn;
using static CodexPacer.Windows.HistoryTrackLayout;

internal static class HistoryChecks
{
    private static void Check(bool result, string name)
    {
        if (!result) throw new InvalidOperationException("History " + name);
    }
    internal static async Task Run()
    {
        Decode();
        SpeedMarks();
        var en = new HistorySamples();
        var zh = new HistorySamples("zh-Hans");
        Formats(en.Format, zh.Format);
        Axes(en);
        Tables(en, zh);
        Controls(en);
        Tracks(en);
        Colors();
        HistoryGallery.CheckRendering(en);
        HistoryGallery.CheckRendering(zh);
        await HistoryPipeChecks.Run();
        await HistoryShellChecks.Run();
        await HistoryTasksChecks.Run();
        await HistoryTaskDetailChecks.Run();
        await HistoryOverviewChecks.Run();
        await HistoryRecordsChecks.Run();
        await HistoryStatsChecks.Run();
        await HistoryQuotaPageChecks.Run();
    }
    private static void Decode()
    {
        static T Read<T>(string json) => JsonSerializer.Deserialize<T>(json, new JsonSerializerOptions { PropertyNameCaseInsensitive = true })!;
        Check(Read<HistoryUsage>("""{"usd":0.012}""") is { Usd: .012, Cny: null } &&
            Read<HistoryCacheCost>("""{"provider":"deepseek","usd":1.23}""") is { Usd: 1.23, Cny: null },
            "dollar usage and cache costs decode independently of yuan");
        var stats = Read<HistoryStatsReply>("""
            {"overview":{"period":"week","bins":[{"label":"Mon","start":1800000000000,"end":1800086400000,"days":1}],
             "machines":{"abc":2},"metrics":[{"metric":"tokens","total":5,"values":[null,5],"partial":false,
             "groups":{"source":[{"group":{"kind":"machine","transport":1,"host":"abc"},"values":[0,5],"total":5}]},"heat":[null]}],
             "activity":{"start":1800000000000,"days":[null,20],"activeDays":1,"highlight":[1800000000000,1800086400000]},
             "providers":["future"]},"providers":{"future":"New service"},"models":{"future/one":"One"},
             "machines":{"abc":{"transport":"wsl","name":"Ubuntu"}},"unrecognized":true}
            """);
        Check(stats.Overview.Machines["abc"] == HistoryTransport.Wsl && stats.Machines["abc"].Transport == "wsl"
            && stats.ProviderName("future") == "New service" && stats.ModelName("future", "one") == "One", "open provider and transports");
        Check(stats.Overview.Metric("tokens")!.Groups["source"][0].Group.Transport == HistoryTransport.Ssh &&
            stats.Overview.Activity.Highlight![1] == stats.Overview.Bins[0].End && stats.Overview.Next == null, "stats dictionaries and dates");

        var list = Read<HistoryTasksReply>("""
            {"revision":"18446744073709551615","now":1800012345678,"rows":[{"task":{"day":1800000000000,"id":"task",
            "provider":"future","transport":0,"origin":"direct","result":"deferred","start":1800000000000,"last":1800000005678,
            "usage":{"runningMS":5678,"tokens":{"read":70,"input":10,"write":10,"output":10,"splitRead":60,"splitInput":80,"write5m":9},
            "share":{"points":5,"tokens":100,"unpriced":2},"api":{"read":1,"input":2,"output":4,"unpriced":2}},
            "rate":{"ttftMS":230.5,"samples":2,"ttftSamples":1}},"places":[{"kind":"future","name":"display"}]}],"sourceDropped":true}
            """);
        var task = list.Rows.Single().Task;
        var usage = task.Usage;
        Check(list.SourceDropped && task.Result == "deferred" && list.Rows[0].Title == null && task.Rate.TtftMS == 230.5, "task row");
        Check(usage.Tokens.Total == 100 && usage.Tokens.NewInput == 20 && usage.Tokens.Write5m == 9 &&
            usage.Tokens.HitPercent == 75 && usage.EstimatedPoints == 5 && usage.ApiDollars == 7, "2% pricing boundary");
        Check((usage.Api with { Unpriced = 3 }).Shown(100) == null && (usage.Share with { Unpriced = 3 }).Shown == null
            && new HistoryTokenBreakdown().HitPercent == null && new HistoryTokenBreakdown(SplitInput: 0, SplitRead: 0).HitPercent == 0, "missing and unpriced");
        Check(Read<HistoryTasksReply>("""{"revision":"7","unchanged":true}""").Unchanged &&
            Read<HistoryTaskReply>("""{"revision":"8","places":[]}""").Page == null &&
            Read<HistoryOverviewReply>("""{"tag":"t","unchanged":true}""").Cards.Length == 0, "short replies");
        var quota = Read<HistoryQuotaReply>("""
            {"allowances":[{"provider":"future","minutes":10080,"group":"alpha","averageUsed":67,"windows":[]},
            {"provider":"future","minutes":10080,"group":"beta","cycles":[{"start":1800000000000,"last":1800000123456,
              "reset":1800001234567,"used":81,"observations":[{"at":1800000123456,"dollarsPerPoint":3,"included":true}],
              "ended":"newReason","planChanged":true}]}],"now":1800001234567}
            """);
        Check(quota.Allowances.Length == 2 && quota.Allowances[0].AverageUsed == 67 && quota.Allowances[1].Cycles[0].Observations[0].Included
            && quota.Allowances[1].Cycles[0].Ended == "newReason", "multiple weekly allowances");
        var live = Read<HistoryLiveTask>("""
            {"state":"working","turnStart":100,"lastEvent":500,"turn":{},"recent":{},"at":500,"open":[],
             "lanes":[{"kind":"tool","id":"a","start":100,"end":200,"tool":"Bash"},
                      {"kind":"tool","id":"b","start":140,"end":300,"tool":"exec_command","open":true},
                      {"kind":"tool","id":"c","start":99,"end":400,"tool":"shell_command"}],
             "timeline":[{"number":1,"segment":"s","start":111,"end":222,"rate":88,"trend":84}]}
            """);
        Check(live.LastCommand?.Id == "b" && live.Timeline[0].Trend == 84 && live.Timeline[0].Midpoint == 166, "timeline coding");
        var overview = Read<HistoryOverviewReply>("""
            {"tag":"abc","active":1,"connected":false,"cards":[{"id":"card","provider":"future","title":"Example","state":"running",
             "step":{"text":"Checking","others":0},"model":"One","speedMode":97,"places":[],"rateIsFresh":true,"jobs":[],
             "branches":[{"kind":"codex","name":"Codex","lines":[{"id":"line","title":"Nested","speedMode":3,"needsUser":false}],"rest":"2 more"}],
             "icon":{"symbol":"terminal","provider":"future","tone":"provider","progressFraction":0.4},"canOpen":true}],"endings":[]}
            """);
        Check(overview.Cards[0].Branches[0].Rest == "2 more" &&
            HistoryTaskTable.GlyphRow(overview.Cards[0].Icon, "card").ProgressFraction == .4 && overview.Today == null, "overview");
        Check(task.SpeedMode == HistorySpeed.Unspecified && overview.Cards[0].SpeedMode == HistorySpeed.Unspecified &&
            overview.Cards[0].Branches[0].Lines[0].SpeedMode == HistorySpeed.Ultrafast,
            "missing and future speed modes leave the other readings intact");
        var query = new HistoryTaskQuery(new("day", 45), Source: new("machine", "abc"), Slot: 0);
        var listBody = HistoryClient.Parameters(HistoryClient.ListParameters(query, 0)).GetProperty("history");
        Check(listBody.GetProperty("source").GetProperty("host").GetString() == "abc" && listBody.GetProperty("offset").GetInt32() == 0
            && !listBody.TryGetProperty("speedMode", out _) && !listBody.TryGetProperty("since", out _) && !listBody.GetProperty("range").TryGetProperty("end", out _), "list envelope");
        Check(!HistoryClient.Parameters(new HistoryStatsQuery()).GetProperty("history").TryGetProperty("anchor", out _), "anchor omitted");
    }

    private static void SpeedMarks()
    {
        var ui = UiText.For(false);
        foreach (var mode in Enum.GetValues<HistorySpeed>())
        {
            var mark = new SpeedMark(mode, 11.5, ui);
            mark.Measure(new Size(100, 100));
            int bolts = mode == HistorySpeed.Fast ? 1 : mode == HistorySpeed.Ultrafast ? 2 : 0;
            if (bolts == 0)
            {
                Check(mark.DesiredSize == new Size() && SpeedMark.Advance(mode, 11.5) == 0 && mode.Name(ui) == null,
                    "unmarked speeds reserve no space");
                continue;
            }
            Check(mark.DesiredSize == new Size(bolts == 1 ? 13 : 13 * 1.52, 13) &&
                TextBlock.GetBaselineOffset(mark) == 13 - .2 * 11.5 &&
                AutomationProperties.GetName(mark) == ui.Text(bolts == 1 ? "collab.fast" : "model.ultrafast"), "speed mark size and name");
            var shape = new SpeedMark(mode, 91, ui).Shape;
            Check(shape.IsFrozen && ReferenceEquals(shape, new SpeedMark(mode, 91, ui).Shape), "shared frozen speed geometry");
            var row = Enumerable.Range(1, (int)shape.Bounds.Width - 1).Select(x => shape.FillContains(new Point(x, 50))).ToArray();
            Check(row.First() && row.Last() && row.Zip(row.Skip(1)).Count(pair => pair.First && !pair.Second) == bolts,
                "one cutout per bolt across the middle of the box");
        }
    }

    private static void Formats(HistoryFormat f, HistoryFormat zh)
    {
        string Sec(string value) => f.Labels.Text("sec", value);
        Check(f.Duration(46950) == Sec("47") && f.Duration(31540) == Sec("32") && f.Duration(10500) == Sec("11")
            && f.Duration(6720) == Sec("6.7") && f.Duration(0) == Sec("0"), "task precision");
        Check(f.ToolDuration(46950) == Sec("46.95") && f.Seconds(6720) == Sec("6.72")
            && f.SecondsCell(900) == Sec("0.9") && f.SecondsCell(3990) == Sec("4.0"), "tool precision");
        Check(new double?[] { 640, 64000, 3000000, 1200000000 }.Select(f.TokensCell).SequenceEqual(["640", "64.0K", "3.0M", "1.20B"])
            && f.Tokens(15_800_000) == "15.8M", "tokens");
        Check(new double?[] { null, 0, .01, 64, 99.34 }.Select(f.PercentCell).SequenceEqual(["—", "0.0%", "<0.1%", "64.0%", "99.3%"]), "percent");
        Check(new double?[] { null, 0, .01, .4, .5, 95.6 }.Select(f.WholePercent)
            .SequenceEqual(["—", "0%", "<1%", "<1%", "1%", "96%"]), "whole percent");
        Check(f.Number(2.5) == "2" && f.Number(-3.5) == "-4" && f.Fixed(-2.675, 2) == "-2.68" && f.Fixed(2.685, 2) == "2.68"
            && f.Number(1.25, 1) == "1.2" && f.Dollars(1234.5) == "$1,234" && f.Dollars(.0125) == "$0.012"
            && f.Money(-3.2) == "-¥3.20", "decimal rounding");
        var custom = new HistoryFormat(HistoryFormats.Default("en") with { Decimal = ",", Group = "." }, f.Labels.Catalog);
        Check(custom.Fixed(1234.5, 2) == "1.234,50", "engine separators");
        Check(HistoryFormat.Clock(61_999) == "1:01" && HistoryFormat.Clock(3_661_000) == "1:01:01" && HistoryFormat.Clock(-1) == "0:00", "clock");
        Check(HistoryLabels.Fill("%2$@ %1$@ %% %3$ld", "a", "b", 42) == "b a % 42" &&
            HistoryLabels.Fill("%@ %ld", "%@", 4) == "%@ 4", "substitutions");
        Check(f.Labels.Text("comparison.week") == "vs previous 7 days" && f.Labels.Text("compare.week") == "the previous 7 days"
            && zh.Labels.Text("cycles", "3") == "近 3 个周期平均用了", "comparison");
        Check(f.Labels.Text("importTitle") == "Import earlier records from this PC" && zh.Labels.Text("importTitle") == "导入本机以前的记录"
            && zh.Labels.Text("warmup").Contains("这台电脑") && zh.Labels.Text("onDevice") == "本机", "PC strings");
        HistoryImportProvider[] names = [new("codex", "Codex"), new("claude", "Claude Code"), new("deepseek", "DeepSeek")];
        Check(f.Labels.ProviderNames(names[..2]) == "Codex and Claude Code" && f.Labels.ProviderNames(names) == "Codex, Claude Code and DeepSeek"
            && zh.Labels.ProviderNames(names[..2]) == "Codex 和 Claude Code" && zh.Labels.ProviderNames(names) == "Codex、Claude Code 和 DeepSeek", "provider names");
        var date = new DateTime(2026, 3, 2);
        Check(f.Pattern(date, "y yy M MM MMM MMMM LLL LLLL d dd EEE EEEE ccc cccc 'it''s'") ==
            "2026 26 3 03 Mar March Mar March 2 02 Mon Monday Mon Monday it's" &&
            zh.Pattern(date, "y年M月d日") == "2026年3月2日", "ICU templates");
        var zone = new HistoryFormat(HistoryFormats.Default("en"), f.Labels.Catalog, TimeZoneInfo.FindSystemTimeZoneById("Eastern Standard Time"));
        foreach (var (month, day, hours) in new[] { (3, 8, 23), (11, 1, 25) })
        {
            long time = new DateTimeOffset(2026, month, day, 12, 0, 0, TimeSpan.Zero).ToUnixTimeMilliseconds();
            long start = zone.Midnight(time);
            Check(zone.Midnight(time, 1) - start == hours * 3600_000L &&
                HistoryScale.Times(start, zone.Midnight(time, 3), 5, zone).Marks.All(m => zone.Time(m) == "00:00"), "DST days");
        }
    }

    private static void Axes(HistorySamples data)
    {
        var f = data.Format;
        Check(HistoryScale.Ticks(87).SequenceEqual([0d, 25, 50, 75, 100]) && HistoryScale.Ticks(100).SequenceEqual([0d, 25, 50, 75, 100])
            && HistoryScale.Ticks(1).SequenceEqual([0d, .25, .5, .75, 1]) && HistoryScale.Ticks(0).SequenceEqual([0d, 1]), "plain ticks");
        Check(HistoryScale.Ticks(3, hours: true).SequenceEqual([0d, 1, 2, 3]) &&
            HistoryScale.Ticks(20, hours: true).SequenceEqual([0d, 6, 12, 18, 24]), "hour ticks");
        var steady = HistoryScale.Ticks(131, 98);
        Check(HistoryScale.Ticks(100, 20)[0] == 0 && steady[0] > 0 && steady[0] <= 98 && steady[^1] >= 131, "steady ticks");
        for (double high = .7; high <= 9000; high += 37.3)
        {
            var ticks = HistoryScale.Ticks(high);
            Check(ticks.Length is >= 3 and <= 5 && ticks[^1] * (1 + 1e-9) >= high, "axis coverage");
        }
        Check(HistoryScale.Top(211) == 240 && HistoryScale.Top(0) == 2, "half-step rounding");
        long nine = f.Midnight(data.Now) + 9 * 3_600_000;
        var hourly = HistoryScale.Times(nine + 420_000, nine + 97 * 60_000, 8, f);
        var seconds = HistoryScale.Times(nine + 4000, nine + 124_000, 8, f);
        var days = HistoryScale.Times(nine, nine + 3 * 86_400_000, 5, f);
        Check(hourly.Marks.Select(m => (m - nine) / 60_000).SequenceEqual([15L, 30, 45, 60, 75, 90]) &&
            hourly.Label(nine) == "09:00" && f.Time(data.Now + 300_000) == "16:20", "round times");
        Check(seconds.Marks.Select(m => (m - nine) / 1000).SequenceEqual([30L, 60, 90, 120]) && seconds.Marks.Select(seconds.Label).Distinct().Count() == 4
            && days.Label(days.Marks[0]) == f.Day(days.Marks[0]) && HistoryScale.Times(nine, nine, 5, f).Marks.Length == 0, "time marks");
        static bool[] Tops(params double[] values) => HistoryColumns.Segments(values.Select(v => new HistoryBar(0, "", p => p.Read, v)), 100, 100)
            .Select(p => p.IsTop).ToArray();
        Check(Tops(40, 30).SequenceEqual([false, true]) && Tops(40, 30, .2, .1).SequenceEqual([false, true, false, false])
            && Tops(.2, 40).SequenceEqual([false, true]) && Tops(.2, .1).SequenceEqual([true, false]), "round exposed ends");
        Check(HistoryColumns.Maximum([new(0, "", p => p.Read, 10, "a"), new(0, "", p => p.Read, 20, "b"), new(0, "", p => p.Read, 5, "a")]) == 20,
            "groups independent");
        var bands = new HistoryBand?[] { new(10, 40, 50, 6), null, new(30, 60, 800, 5) };
        Check(HistoryRangeChart.Ticks(bands)[^1] == 80 && HistoryRangeChart.Ticks(bands, 130)[^1] == 150
            && HistoryRangeChart.Ticks([]).SequenceEqual([0d, 1]), "range outliers");
        Check(HistoryHeatMap.Shade(0, 1) == 0 && Math.Abs(HistoryHeatMap.Shade(1, 4) - .6) < 1e-8, "heat shades");
        static int Weeks(int? first)
        {
            var values = new long?[371];
            if (first.HasValue) values[first.Value * 7 + 3] = 60_000;
            return HistoryActivityGrid.Weeks(new(0, values, 1));
        }
        Check(new int?[] { 52, 41, 40, 10, 0, null }.Select(Weeks).SequenceEqual([12, 12, 13, 43, 53, 53]), "activity weeks");
        var steps = HistoryActivityGrid.Steps([null, 0, 4, 3, 1, 2]);
        Check(steps.SequenceEqual([2L, 3, 4]) && HistoryActivityGrid.Shade(2, steps) == .28 && HistoryActivityGrid.Shade(5, steps) == 1, "quartiles");
        var year = data.Year.Overview;
        Check(HistoryStatsAxis.Range(year, 11) == HistoryTaskRange.Span(year.Bins[11].Start, year.End)
            && HistoryStatsAxis.Range(data.Week.Overview, 6) == HistoryTaskRange.Day(f.Midnight(data.Now)), "bin range");
        var weekly = data.Quota.Allowances[0];
        var window = data.Quota.Allowances[1].Windows[^1];
        Check(weekly.Bars.Length == 96 && weekly.Bars[0].Start == data.Now - 86_400_000 && weekly.Bars[^1].Start == data.Now - 900_000
            && HistoryWindows.Range(window, data.Now) == HistoryTaskRange.Span(window.Start, data.Now), "quota intervals");
        var cycles = weekly.Cycles;
        Check(HistoryCycleChart.Begin([cycles[0], cycles[1] with { Start = cycles[0].Start }], 1) == cycles[0].Last, "overlapping cycles");
    }

    private static void Tables(HistorySamples en, HistorySamples zh)
    {
        Check(HistoryTaskTable.Running(695).SequenceEqual([Turn, Tokens, Value, Quota, Speed]) &&
            HistoryTaskTable.Endings(695).SequenceEqual([Time, Tokens, Value, Quota, Ended]) &&
            HistoryTaskTable.All(660).SequenceEqual([Time, Tokens, Value, Quota, Speed]) &&
            HistoryTaskTable.Running(575).SequenceEqual([Turn, Value, Quota, Speed]) &&
            HistoryTaskTable.Endings(575).SequenceEqual([Time, Value, Quota, Ended]), "task columns");
        foreach (double width in new[] { 575d, 659, 660, 695 })
        foreach (string sort in new[] { "newest", "tokens", "value", "slowest", "duration" })
        {
            var sorted = HistoryTaskTable.Sorted(sort);
            var columns = HistoryTaskTable.All(width, sorted);
            Check(columns.Length == (width < 660 ? 4 : 5) && (sorted == null || columns.Contains(sorted.Value)), "sort column");
        }
        var table = new HistoryTaskTable(en.Format);
        var usage = new HistoryUsage { RunningMS = 60000, Share = new(.4) };
        Check(new[] { Time, Value, Quota }.All(c => table.Cell(c, new()) == "—") &&
            new[] { Time, Tokens, Value, Quota }.All(c => table.Cell(c, null) == "") &&
            table.Cell(Time, usage) == en.Format.Duration(60000) && table.Cell(Quota, usage) == "0.4%" &&
            table.Cell(Quota, usage with { Cny = 3.2 }) == en.Format.Money(3.2), "table cells");
        foreach (var (amount, text) in new[] { (0.0, "$0.00"), (0.0009, "<$0.001"), (0.001, "$0.001"), (0.032, "$0.032"), (0.10, "$0.10"), (134.5, "$134.50") })
            Check(table.Cell(Quota, usage with { Usd = amount }) == text && zh.Format.Amount(usage with { Usd = amount }) == text,
                "dollar task precision and cost before quota share");
        Check(table.Cell(Quota, usage with { Cny = .032 }) == "¥0.03", "small yuan costs keep two decimals");
        var duplicate = en.List with { Machines = new Dictionary<string, HistoryMachine>
        {
            ["abcd1"] = new("ssh", "Box"), ["abcd2"] = new("ssh", "Box"), ["pqrs"] = new("ssh", "SSH"),
            ["rstu"] = new("ssh", "SSH"), ["wxyz"] = new("wsl", "WSL")
        } };
        var choices = new HistoryChoices(en.Format, duplicate, []);
        Check(choices.Sources.Skip(3).Select(c => c.Title).SequenceEqual(["Box · abcd1", "Box · abcd2", "SSH · pqrs", "SSH · rstu", "WSL"])
            && en.Format.Labels.Text("viaClaude") == "Via Claude" && zh.Format.Labels.Text("viaClaude") == "协作", "sources");
        var places = new HistoryChoices(en.Format, en.List, en.List.Folders);
        Check(places.Project("sample-app", "host01") == "sample-app · workbench" && places.Source(new("machine", "host02")) == "WSL · Ubuntu", "remote labels");
    }

    private static void Tracks(HistorySamples data)
    {
        HistoryTimelineSample Sample(int i, double rate, double trend) => new(i + 1, "one", i * 2000, i * 2000 + 1000, 1, 1, 1, 1, 10, null, rate, trend);
        var samples = Enumerable.Range(0, 40).Select(i => Sample(i, i == 0 ? 1700 : 100, 100)).ToArray();
        var speed = new HistorySpeedScale(samples);
        Check(speed.Ticks.SequenceEqual([0d, 50, 100, 150]) && speed.Clips(1700) && speed.Share(1700) == 1 && !speed.Clips(150)
            && speed.Share(100) == 100d / 150 && data.Finished.Page!.Requests[2].Rate == 1700, "speed clamp");
        var visible = Enumerable.Range(0, 60).Select(i => Sample(i, i % 10 == 0 ? 145 : 100, 100)).ToArray();
        Check(new HistorySpeedScale(visible).Top == 150 && new HistorySpeedScale([.. visible, Sample(120, 340, 340), Sample(121, 340, 340)]).Top == 400
            && new HistorySpeedScale([]).Top == 0, "visible trend");
        Check(samples[1].Follows(samples[0]) && !Sample(40, 1, 1).Follows(samples[0]) && !(samples[1] with { Segment = "other" }).Follows(samples[0])
            && Nearest(samples, 2600) == 1 && ContextEnd(samples[0] with { CompactionAt = 1200 }, samples[1], 4000, false) == 1200, "sample continuity");
        Check(Merge(samples, s => s.Number / 100, s => s.Rate ?? 0).Single() == 0 &&
            Merge(samples, s => 0, s => s.Output, 12).Single() == 12, "pixel reduction");
        Check(new[] { .2, 3, 3.1, 5, 9, 12, 90 }.Select(m => HistoryTrackLayout.Window(0, (long)(m * 60_000)) / 60_000)
            .SequenceEqual([3L, 3, 5, 5, 10, 15, 15]), "live window");
        HistoryLane LaneOf(string kind) => new(kind, kind, 0, 10);
        Check(Rows([LaneOf("user"), LaneOf("model")], [], false, false).SequenceEqual([HistoryTrack.User, HistoryTrack.Model]) &&
            Rows([LaneOf("model"), LaneOf("tool"), LaneOf("background")], [], true, true)
                .SequenceEqual([HistoryTrack.User, HistoryTrack.Model, HistoryTrack.Tools, HistoryTrack.Background, HistoryTrack.Agents]), "track rows");
        var bands = Bands([HistoryTrack.Model, HistoryTrack.Tools, HistoryTrack.Speed, HistoryTrack.Context], 0);
        Check(bands.Select(b => b.Height).SequenceEqual([22d, 22, 64, 72]) &&
            bands.Zip(bands.Skip(1), (a, b) => b.Top - a.Bottom).SequenceEqual([5d, 16, 16]), "track heights");
        static HistoryAgent Agent(string id, string result = "completed", double? dollars = null, bool main = false) =>
            new(id, main, null, 0, 50, [], 50, 1, 0, 1, null, result, Usage: dollars.HasValue ? new() { Api = new(Output: dollars.Value) } : null);
        var order = HistoryAgent.Order([Agent("cheap", dollars: 1), Agent("new", "running"), Agent("unknown"), Agent("main", main: true),
            Agent("costly", dollars: 9), Agent("newer", "running", 5)]);
        Check(order.Select(a => a.Id).SequenceEqual(["main", "new", "newer", "costly", "cheap", "unknown"]), "agent order");
        foreach (int count in new[] { 1, 3, 12 })
        {
            var stack = new HistoryAgentStack([Agent("m", main: true), .. Enumerable.Range(0, count).Select(i => Agent("a" + i))]);
            Check(stack.Rows == Math.Min(count, 8) && stack.Bar == (count == 1 ? 6 : count == 3 ? 4 : 2)
                && stack.Y(stack.Rows - 1) + stack.Bar <= stack.Height && (count != 1 || stack.Height == 16 && stack.Y(0) == 5), "agent bars");
            for (int slot = 0; slot < stack.Rows; slot++) Check(stack.Slot(stack.Y(slot) + stack.Bar / 2) == slot, "agent hit");
        }
        Check(new HistoryTimeSplit(900, Model: 100).Reply == (0L, 1000L, 0L) &&
            new HistorySplitBar(data.Format, new(Model: 12000), "codex").Parts.Single().Key == "model", "whole replies");
    }

    private static void Controls(HistorySamples data)
    {
        var kit = new HistoryControls(data.Format);
        int calls = 0;
        void Click() => calls++;
        static void Press(Button button)
        {
            Check(!string.IsNullOrEmpty(AutomationProperties.GetName(button)) && button.ToolTip == null, "named control");
            button.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        }
        Press(kit.Arrow(true, Click));
        Press(kit.Chip("Codex", "codex", true, Click));
        var tag = (Border)kit.FilterTag("sample-app", Click);
        Press(((Grid)tag.Child).Children.OfType<Button>().Single());
        Check(calls == 3, "arrow, chip and clear actions");
        var options = new[] { (0, "A"), (1, "B") };
        int selected = -1;
        var segments = HistoryControls.Segmented("Measure", options, 0, i => selected = i);
        ((StackPanel)segments.Child).Children.OfType<RadioButton>().Last().IsChecked = true;
        Check(selected == 1, "segment action");
        var menu = HistoryControls.Menu("Period", options, 1, i => selected = i);
        menu.SelectedIndex = 0;
        Check(selected == 0, "menu action");
        var table = new HistoryTaskTable(data.Format);
        var columns = HistoryTaskTable.All(659, Tokens);
        var header = (StackPanel)table.ColumnNames(columns);
        var row = (StackPanel)table.Cells(columns, _ => "123456789012345");
        foreach (var (a, b) in header.Children.OfType<TextBlock>().Zip(row.Children.OfType<TextBlock>()))
            Check(a.FontSize == b.FontSize && a.Width == b.Width && b.TextTrimming == TextTrimming.CharacterEllipsis, "fixed table typography");
        string longName = new('a', 64);
        var places = HistoryTaskTable.Places([new("server", longName), new("project", "sample-app")], "sample-app");
        Check(AutomationProperties.GetName(places) == longName, "unabridged place name and duplicate suppression");
    }

    private static void Colors()
    {
        var owner = new Border();
        SettingsPalette.Apply(owner.Resources, true, true, main: true);
        var palette = new HistoryPalette(owner, "multicolor");
        var models = new HistoryModelColors([new("claude", "claude-opus-5-5"), new("claude", "claude-sonnet-5-5"), new("claude", "claude-opus-5-6")]);
        var newest = models.Color("claude", "claude-opus-5-6")(palette);
        var older = models.Color("claude", "claude-opus-5-5")(palette);
        var sonnet = models.Color("claude", "claude-sonnet-5-5")(palette);
        static double Hue(Color c) => System.Drawing.Color.FromArgb(c.R, c.G, c.B).GetHue() / 360;
        Check(Math.Abs(Hue(newest.Color) - Hue(older.Color)) < .02 && newest.Color.R - older.Color.R > 25.5 &&
            Math.Abs(Hue(newest.Color) - Hue(sonnet.Color)) > .1 && older.IsFrozen && older.Color.A == 255, "model family and age");
        HistoryModelChoice[] order = [.. Enumerable.Range(0, 6).Select(i => new HistoryModelChoice("antigravity", "model-" + i))];
        var mixed = new HistoryModelColors([order[0], new("claude", "claude-opus-5-5"), .. order[1..]], ["antigravity"]);
        var inks = order.Select(c => mixed.Color(c.Provider, c.Model)(palette).Color).ToArray();
        Check(inks.Distinct().Count() == 6 && inks[0] == palette.Service("antigravity").Color && Math.Abs(Hue(inks[5]) - Hue(inks[0])) < .02 &&
            mixed.Color("claude", "claude-opus-5-5")(palette).Color == palette.Service("claude").Color, "a hue for each vendor's model");
        var names = new HistoryQuotaReply([], 0)
        {
            Providers = new Dictionary<string, string> { ["antigravity"] = "Antigravity", ["codex"] = "Codex" },
            QuotaGroups = new Dictionary<string, HistoryQuotaGroup[]> { ["antigravity"] = [new("gemini", "Gemini"), new("3p", "Claude and GPT")] }
        };
        Check(names.MeterName(new("codex")) == "Codex" && names.MeterName(new("antigravity", "3p")) == "Antigravity · Claude and GPT" &&
            HistoryPalette.Quota(names, new("antigravity", "gemini"))(palette).Color == palette.Service("antigravity").Color &&
            HistoryPalette.Quota(names, new("antigravity", "3p"))(palette).Color == palette.Cool[1].Color, "quota groups");
        HistoryQuotaSeries Series(string provider, double? total, string? group = null) => new(provider, total, null, null, [], [], [], false, group);
        HistoryQuotaSeries[] quotas = [Series("codex", 8), Series("antigravity", 3, "gemini"), Series("antigravity", 5, "3p")];
        Check(HistoryQuotaSeries.Summary(quotas).Select(q => q.Total).SequenceEqual([8, 5]) && HistoryQuotaSeries.Summary(quotas[1..]).Length == 2 &&
            new HistoryShare(2, 100, 0, "gemini", [new(3, 100, 0, "3p")]).Shown == 3 && new HistoryShare(2, 100, 50).Shown == null, "one number for a service with several quotas");
        Check(HistoryScale.Decimals([0, .05, .1]) == 2 && HistoryScale.Decimals([0, .005, .01]) == 3, "small amounts of money");
        foreach (string accent in AccentPalette.Choices)
        {
            var p = new HistoryPalette(owner, accent);
            Check(p.Quota("antigravity", 1).IsFrozen && mixed.Color("antigravity", "model-3")(p).IsFrozen, "frozen quota ink");
            Check(p.Service("future").IsFrozen && models.Color("claude", "claude-sonnet-5-5")(p).IsFrozen, "frozen service ink");
        }
    }
}
