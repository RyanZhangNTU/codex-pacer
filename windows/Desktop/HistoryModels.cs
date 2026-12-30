using System;
using System.Collections.Generic;
using System.Linq;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace CodexPacer.Windows;

// Times and durations use milliseconds throughout. Core's HistoryTransport is
// integer-backed. The separate display names in the envelope use strings.
internal enum HistoryTransport { Local, Ssh, Wsl }

[JsonConverter(typeof(HistorySpeedConverter))]
internal enum HistorySpeed { Unspecified = 0, Standard = 1, Fast = 2, Ultrafast = 3 }

internal sealed class HistorySpeedConverter : JsonConverter<HistorySpeed>
{
    public override HistorySpeed Read(ref Utf8JsonReader reader, Type type, JsonSerializerOptions options) =>
        reader.TryGetInt32(out int value) && Enum.IsDefined((HistorySpeed)value) ? (HistorySpeed)value : HistorySpeed.Unspecified;

    public override void Write(Utf8JsonWriter writer, HistorySpeed value, JsonSerializerOptions options) =>
        writer.WriteNumberValue((int)value);
}

internal sealed record HistoryMachine(string Transport, string Name);
internal sealed record HistoryFolder(string Name, string? Host = null);
internal sealed record HistoryModelChoice(string Provider, string Model);
internal sealed record HistoryPlace(string Kind, string Name);
internal sealed record HistorySpan(long Start, long End);
internal sealed record HistoryQuotaGroup(string Id, string Name);
/// <summary>One quota of a service. Only a service with several has groups.</summary>
internal readonly record struct HistoryMeter(string Provider, string? Group = null);

internal abstract record HistoryNames
{
    public IReadOnlyDictionary<string, HistoryMachine> Machines { get; init; } = new Dictionary<string, HistoryMachine>();
    public IReadOnlyDictionary<string, string> Models { get; init; } = new Dictionary<string, string>();
    public IReadOnlyDictionary<string, string> Providers { get; init; } = new Dictionary<string, string>();
    public IReadOnlyDictionary<string, HistoryQuotaGroup[]> QuotaGroups { get; init; } = new Dictionary<string, HistoryQuotaGroup[]>();
    public string[] MixedVendors { get; init; } = [];
    internal string ProviderName(string id) => Providers.GetValueOrDefault(id) ?? id;
    internal string? GroupName(HistoryMeter meter) => meter.Group == null ? null
        : QuotaGroups.GetValueOrDefault(meter.Provider)?.FirstOrDefault(g => g.Id == meter.Group)?.Name ?? meter.Group;
    /// <summary>"Codex", or "Antigravity · Gemini".</summary>
    internal string MeterName(HistoryMeter meter) => GroupName(meter) is string group
        ? ProviderName(meter.Provider) + " · " + group : ProviderName(meter.Provider);
    /// <summary>A quota's place among its service's own, first for a service with one.</summary>
    internal int GroupPlace(HistoryMeter meter) => meter.Group == null ? 0
        : Math.Max(0, Array.FindIndex(QuotaGroups.GetValueOrDefault(meter.Provider) ?? [], g => g.Id == meter.Group));
    internal string ModelName(string provider, string model) => Models.GetValueOrDefault(provider + "/" + model) ?? model;
}

internal sealed record HistoryTokenBreakdown(long Read = 0, long Write = 0, long Input = 0, long Output = 0,
    long Write5m = 0, long Write1h = 0, bool Incomplete = false, long? SplitRead = null, long? SplitInput = null)
{
    internal long NewInput => Write + Input;
    internal long Total => Read + NewInput + Output;
    internal double? HitPercent => SplitRead is long read && SplitInput is long input
        ? input == 0 ? 0 : read * 100.0 / input : null;
}

/// <summary>Points of a weekly quota. Usage that drew on several of a service's
/// quotas has one part for each, and the largest stands for them.</summary>
internal sealed record HistoryShare(double Points = 0, long Tokens = 0, long Unpriced = 0, string? Group = null, HistoryShare[]? Others = null)
{
    internal IEnumerable<HistoryShare> Parts => Others == null ? [this] : Others.Prepend(this with { Others = null });
    internal double? Shown => Parts.Max(p => p.Points > 0 && p.Unpriced <= p.Tokens / 50 ? p.Points : (double?)null);
}

internal sealed record HistoryValue(double Read = 0, double Input = 0, double Output = 0, double Saved = 0, long Unpriced = 0)
{
    internal double Total => Read + Input + Output;
    internal double? Shown(long tokens) => Total > 0 && Unpriced <= tokens / 50 ? Total : null;
}

internal sealed record HistoryUsage
{
    public long RunningMS { get; init; }
    public int Tasks { get; init; }
    public int Requests { get; init; }
    public int Peak { get; init; }
    public HistoryTokenBreakdown Tokens { get; init; } = new();
    public bool Partial { get; init; }
    public double? Cny { get; init; }
    public double? Usd { get; init; }
    internal double? Cost => Usd ?? Cny;
    public double? Credits { get; init; }
    public HistoryShare Share { get; init; } = new();
    public HistoryValue Api { get; init; } = new();
    internal double? EstimatedPoints => Share.Shown;
    internal double? ApiDollars => Api.Shown(Tokens.Total);
}

internal sealed record HistoryServiceUsage(string Provider, HistoryUsage Usage);
internal sealed record HistoryRate(double? Median = null, int Samples = 0, double? TtftMS = null, int TtftSamples = 0);
internal sealed record HistoryGroup(string Kind, string? Provider = null, string? Model = null,
    string? Name = null, string? Host = null, HistoryTransport? Transport = null);
internal sealed record HistorySeries(HistoryGroup Group, double[] Values, double Total);
internal sealed record HistoryOverviewBin(long Start, long End, string Label, int Days);
internal sealed record HistoryMetricSeries(string Metric, double? Total, double? Previous, double?[] Values,
    IReadOnlyDictionary<string, HistorySeries[]> Groups, double?[] Heat, bool Partial);
internal sealed record HistoryQuotaSeries(string Provider, double? Total, double? Previous, double? Local,
    double?[] Values, double?[] Locals, double?[] Heat, bool Partial, string? Group = null,
    double? Undivided = null, double?[]? UndividedValues = null)
{
    internal HistoryMeter Meter => new(Provider, Group);
    /// <summary>What fits beside other numbers: one per service, the quota used
    /// most. A single service shows all of its quotas.</summary>
    internal static HistoryQuotaSeries[] Summary(HistoryQuotaSeries[] all)
    {
        var services = all.GroupBy(s => s.Provider).ToArray();
        return services.Length > 1 ? services.Select(own => own.MaxBy(s => s.Total ?? -1)!).ToArray() : all;
    }
}
internal sealed record HistoryActivity(long Start, long?[] Days, int ActiveDays, long[]? Highlight = null);
internal sealed record HistoryBand(double Low, double Median, double High, int Samples);
internal sealed record HistoryModelStat(string Provider, string Model, string Name, HistoryUsage Usage, double? Share,
    HistoryBand? Speed, HistoryBand? Ttft, HistoryBand? Previous, HistoryBand?[] ByDate, HistoryBand?[] ByHour,
    HistoryBand?[] TtftByDate, HistoryBand?[] TtftByHour, HistorySpeed SpeedMode = HistorySpeed.Unspecified);
internal sealed record HistoryProjectStat(string Project, string? Host, HistoryUsage Usage, HistoryServiceUsage[] Services,
    double[] Tokens, double[] Value, double[] Time);
internal sealed record HistorySaving(string Provider, double Saved, double? Previous);
internal sealed record HistorySpend(string Provider, string Unit, double Total, double? Previous, double? Average,
    long? HighestAt, double?[] Values, bool Partial);
internal sealed record HistoryCacheCost(string Provider, double? Points, double? Cny, string? Group = null, double? Usd = null)
{
    internal double? Cost => Usd ?? Cny;
}
internal sealed record HistoryCache(int Automatic, string? TopProject, string? TopHost, int? TopCount,
    int Rewrites, int Eligible, HistoryCacheCost[] Extra);
internal sealed record HistoryInsight(string Kind, string Severity, string? Provider, string? Model, int? WindowMinutes,
    double? ChangePercent, int? Count, string Text);

internal sealed record HistoryOverview
{
    public required string Period { get; init; }
    public long Start { get; init; }
    public long End { get; init; }
    public long Through { get; init; }
    public long Back { get; init; }
    public long? Next { get; init; }
    public string Title { get; init; } = "";
    public HistoryOverviewBin[] Bins { get; init; } = [];
    public HistoryUsage? Usage { get; init; }
    public HistoryUsage? Previous { get; init; }
    public HistoryServiceUsage[] Services { get; init; } = [];
    public HistoryMetricSeries[] Metrics { get; init; } = [];
    public HistoryQuotaSeries[] Quota { get; init; } = [];
    public HistoryActivity Activity { get; init; } = new(0, [], 0);
    public HistoryModelStat[] Models { get; init; } = [];
    public HistoryModelChoice[] ModelOrder { get; init; } = [];
    public HistoryProjectStat[] Projects { get; init; } = [];
    public int ProjectCount { get; init; }
    public HistorySaving[] Savings { get; init; } = [];
    public HistorySpend[] Spending { get; init; } = [];
    public HistoryCache? Cache { get; init; }
    public string[] Providers { get; init; } = [];
    public HistoryFolder[] Folders { get; init; } = [];
    public IReadOnlyDictionary<string, HistoryTransport> Machines { get; init; } = new Dictionary<string, HistoryTransport>();
    public HistoryInsight[] Insights { get; init; } = [];
    internal HistoryMetricSeries? Metric(string metric) => Metrics.FirstOrDefault(m => m.Metric == metric);
}

internal sealed record HistoryStatsReply(HistoryOverview Overview) : HistoryNames;

internal sealed record HistoryCrossing(long At, double DollarsPerPoint, bool Included);
internal sealed record HistoryCycle(long Start, long Last, long Reset, double Used, double? Projected, long? ExhaustedAt,
    bool Provisional, bool Interrupted, bool Partial, bool CoverageGap, double? ApiDollars, double? ChangePercent,
    bool PossibleReduction, int Support, HistoryCrossing[] Observations, string? Ended, bool PlanChanged, double? Value);
internal sealed record HistoryQuotaBar(long Start, double? Observed, double? Local, double? Other, bool Partial = false);
internal sealed record HistoryWindowUse(long Start, long Reset, double Used, long? ExhaustedAt, double? Local,
    double? Other, string? Ended, bool Interrupted, bool Partial);
internal sealed record HistoryModelCap(string Model, double Times, double Tokens);
internal sealed record HistoryAllowance
{
    public required string Provider { get; init; }
    public int Minutes { get; init; }
    public string? Group { get; init; }
    internal HistoryMeter Meter => new(Provider, Group);
    public HistoryCycle[] Cycles { get; init; } = [];
    public HistoryModelCap[] Models { get; init; } = [];
    public double? TypicalDollars { get; init; }
    public int ExhaustedCount { get; init; }
    public double? AverageUsed { get; init; }
    public int AverageCycleCount { get; init; }
    public HistoryQuotaBar? Previous { get; init; }
    public long? PeakAt { get; init; }
    public double? WeeklyAverage { get; init; }
    public HistoryQuotaBar Total { get; init; } = new(0, null, null, null);
    public HistoryQuotaBar[] Bars { get; init; } = [];
    public HistoryWindowUse[] Windows { get; init; } = [];
}
internal sealed record HistoryQuotaReply(HistoryAllowance[] Allowances, long Now) : HistoryNames;

internal sealed record HistoryTaskRow(long Day, string Id, string Provider, string? Project, string? Host, string? Model,
    string Origin, HistoryTransport Transport, long Start, long Last, string Result, HistoryUsage Usage, HistoryRate Rate, int Agents = 0,
    HistorySpeed SpeedMode = HistorySpeed.Unspecified);
internal sealed record HistoryRow(HistoryTaskRow Task, HistoryPlace[] Places, string? Title = null);
internal sealed record HistoryTasksReply(string Revision) : HistoryNames
{
    internal const int PageSize = 50;
    public bool Unchanged { get; init; }
    public bool SourceDropped { get; init; }
    public long Now { get; init; }
    public HistorySpan Interval { get; init; } = new(0, 0);
    public int Offset { get; init; }
    public int Total { get; init; }
    public int Count { get; init; }
    public int Pages { get; init; }
    public HistoryUsage Usage { get; init; } = new();
    public HistoryRow[] Rows { get; init; } = [];
    public HistoryRow[] Running { get; init; } = [];
    public string[] ProvidersInRange { get; init; } = [];
    public HistoryFolder[] Folders { get; init; } = [];
    public HistoryModelChoice[] ModelsInRange { get; init; } = [];
}
internal sealed record HistoryTitlesReply(IReadOnlyDictionary<string, string> Titles);

internal sealed record HistoryMessage(string Id, long At, long End, string Label);
internal sealed record HistoryLane(string Kind, string Id, long Start, long End, int? RequestNumber = null,
    long? FirstOutput = null, string? Tool = null, bool? Open = null);
internal sealed record HistoryRequestDetail(string Id, string Segment, int Number, long At, string? Model, long? Sent,
    long? End, long? TtftMS, long? DurationMS, double? Rate, HistoryTokenBreakdown Tokens, long? Context, long? Capacity,
    double? ContextPercent, bool Compaction, bool AfterCompaction, long? CompactionAt, string? NextTool, bool Estimated, bool Partial,
    HistorySpeed SpeedMode = HistorySpeed.Unspecified);
internal sealed record HistoryTimelineSample(int Number, string Segment, long Start, long End,
    long Read, long Write, long Input, long Output, double? ContextPercent, long? CompactionAt, double? Rate, double? Trend = null)
{
    internal long Midpoint => Start + (End - Start) / 2;
    internal bool Follows(HistoryTimelineSample prior) =>
        Segment == prior.Segment && Start - prior.End <= 60_000 && Midpoint > prior.Midpoint;
}
internal sealed record HistoryToolSummary(string? Name, string Mode, int Count, int Measured, long? TotalMS, long? LongestMS);
internal sealed record HistoryTimeSplit(long Generation = 0, long FirstOutput = 0, long Tools = 0,
    long BackgroundWait = 0, long Other = 0, long Subagents = 0, long? Model = null)
{
    internal (long Model, long Generation, long FirstOutput) Reply => (Model ?? 0) * 10 > Generation + FirstOutput + (Model ?? 0)
        ? (Generation + FirstOutput + (Model ?? 0), 0, 0) : (0, Generation + (Model ?? 0), FirstOutput);
    internal long Total => Generation + FirstOutput + (Model ?? 0) + Tools + Subagents + BackgroundWait + Other;
}
internal sealed record HistoryAgent(string Id, bool Main, string? Model, long Start, long Last, HistorySpan[] Spans,
    long RunningMS, int Requests, int Tools, long Tokens, double? Rate, string Result,
    double? LatestRate = null, string? Running = null, HistoryUsage? Usage = null, HistorySpeed SpeedMode = HistorySpeed.Unspecified)
{
    internal static HistoryAgent[] Order(IEnumerable<HistoryAgent> agents) => agents.OrderBy(a =>
        a.Main ? 0 : a.Result == "running" ? 1 : 2).ThenByDescending(a => a.Result == "running" ? null : a.Usage?.ApiDollars).ToArray();
}
internal sealed record HistoryOpenWork(string Id, string? Tool, bool Background, long Start)
{
    internal static bool Command(string? tool) => tool?.ToLowerInvariant() is "bash" or "exec_command" or "shell_command";
    internal bool IsCommand => Command(Tool);
}
internal sealed record HistoryLiveTask(string State, long TurnStart, long LastEvent, HistoryUsage Turn, HistoryUsage Recent,
    double? Rate, long? Context, long? Capacity, double? ContextPercent, int Compactions, HistoryOpenWork[] Open,
    long At, long AgentTokens, HistoryLane[] Lanes, HistoryTimelineSample[] Timeline)
{
    internal HistoryLane? LastCommand => Lanes.Where(l => l.Kind == "tool" && l.Start >= TurnStart && HistoryOpenWork.Command(l.Tool))
        .MaxBy(l => l.End);
}
internal sealed record HistoryTaskPage(HistoryTaskRow Task, HistoryMessage[] Messages, int UserMessages, HistoryLane[] Lanes,
    HistoryTimeSplit Split, HistoryTimelineSample[] Timeline, HistoryRequestDetail[] Requests, int Offset, int Count,
    HistoryToolSummary[] Tools, int ToolCount, int CommandCount, int Automatic, double? PeakContextPercent,
    bool Truncated, HistoryLiveTask? Live, HistoryAgent[] Agents, string? Focus);
internal sealed record HistoryTaskReply(string Revision) : HistoryNames
{
    public bool Unchanged { get; init; }
    public HistoryTaskPage? Page { get; init; }
    public HistoryPlace[] Places { get; init; } = [];
    public string? Title { get; init; }
    public bool Running { get; init; }
    /// The running task's id on the island.
    public string? Activity { get; init; }
}
internal sealed record HistoryAgentName(string? Title, string? Type = null);
internal sealed record HistoryTaskTextReply(string? Title, IReadOnlyDictionary<string, string> Commands,
    IReadOnlyDictionary<string, HistoryAgentName> Agents);

internal sealed record HistoryStep(string Text, string? Command = null, int Others = 0, long? Since = null);
internal sealed record HistoryPageLink(string Id, long Day, long Last);
internal sealed record HistoryIcon(string Symbol, string? Tone, string? Attention, string Provider,
    string? ProgressState = null, string? ProgressMode = null, double? ProgressFraction = null,
    bool? ProgressStale = null, JsonElement? Progress = null, double? Context = null, long? CompactingSince = null,
    string? Id = null, bool Dimmed = false, string? ProgressText = null, HistoryContextLevel? ContextLevel = null);
internal sealed record HistoryContextLevel(long UsedTokens, long CapacityTokens, double Fraction, long MeasuredAt);
internal sealed record HistoryBranchLine(string Id, string Title, HistoryStep? Step = null, string? Model = null,
    string? Effort = null, double? Rate = null, HistoryUsage? Usage = null, long? Since = null,
    bool NeedsUser = false, HistoryPageLink? Page = null, HistoryIcon? Icon = null, HistorySpeed SpeedMode = HistorySpeed.Unspecified);
internal sealed record HistoryBranch(string Kind, string Name, HistoryBranchLine[] Lines, string? Rest = null, HistoryUsage? RestUsage = null);
internal sealed record HistoryOverviewCard(string Id, string Provider, string Title, string State, HistoryStep Step,
    string? LastCommand, long? TurnStart, string Model, string? Effort, HistoryPlace[] Places, double? Rate,
    bool RateIsFresh, HistoryUsage? Usage, string? Cost, HistoryStep[] Jobs, HistoryBranch[] Branches,
    HistoryPageLink? Page, HistoryIcon Icon, bool CanOpen, HistorySpeed SpeedMode = HistorySpeed.Unspecified);
internal sealed record HistoryEnding(string Id, string? Activity, HistoryPageLink? Page, string Provider, string Title,
    HistoryPlace[] Places, string Model, string? Effort, HistoryIcon Icon, bool Unread, long? RunningMS,
    HistoryUsage? Usage, long Ended, bool CanOpen, HistorySpeed SpeedMode = HistorySpeed.Unspecified);
internal sealed record HistoryTodayQuota(string Provider, double Percent, string? Group = null, string? Name = null);
internal sealed record HistoryToday(HistoryUsage Usage, HistoryTodayQuota[] Quota);
internal sealed record HistoryOverviewReply(string Tag)
{
    public bool Unchanged { get; init; }
    public long Now { get; init; }
    public bool Connected { get; init; }
    public int Active { get; init; }
    public HistoryOverviewCard[] Cards { get; init; } = [];
    public HistoryEnding[] Endings { get; init; } = [];
    public HistoryToday? Today { get; init; }
}

internal sealed record HistoryRecordsReply(int Retention, int[] RetentionChoices, string? Issue = null);
internal sealed record HistoryEstimateReply(HistoryImport? Import);
internal sealed record HistoryImportProvider([property: JsonRequired] string Id, [property: JsonRequired] string Name);
internal sealed record HistoryImport([property: JsonRequired] string State, [property: JsonRequired] long Bytes,
    [property: JsonRequired] string BytesText, [property: JsonRequired] HistoryImportProvider[] Providers,
    [property: JsonRequired] bool Started, long? Total = null, string? TotalText = null,
    long? First = null, long? Last = null, int? Failures = null)
{
    internal bool Valid => !string.IsNullOrEmpty(State) && Bytes >= 0 && BytesText != null && Total is not < 0 &&
        Providers != null && Providers.All(p => p != null && !string.IsNullOrEmpty(p.Id) && p.Name != null);
}
internal sealed record HistoryEmpty;
