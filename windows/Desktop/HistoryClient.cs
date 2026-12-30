using System;
using System.IO;
using System.Runtime.CompilerServices;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace CodexPacer.Windows;

internal sealed record HistoryStatsQuery(string Period = "week", long? Anchor = null, string? Provider = null,
    string? Project = null, string? Host = null, string Metric = "time", string Grouping = "service", string Axis = "date");
internal sealed record HistoryTaskRange(string Kind, long? Start = null, long? End = null)
{
    internal static HistoryTaskRange Day(long at) => new("day", at);
    internal static HistoryTaskRange Span(long start, long end) => new("span", start, end);
}
internal sealed record HistoryTaskSource(string Kind, string? Host = null);
internal sealed record HistoryTaskQuery(HistoryTaskRange Range, string Sort = "newest", string? Provider = null,
    string? Project = null, string? Host = null, string? Model = null, int? Slot = null, HistoryTaskSource? Source = null,
    string? Result = null, string? Text = null, HistorySpeed? SpeedMode = null)
{
    internal HistoryTaskQuery() : this(new HistoryTaskRange("sevenDays")) { }
}
internal sealed record HistoryTaskRequest(string Id, long Day, long? Last = null, string? Agent = null, int Offset = 0,
    bool Reuse = false, string? Since = null, string? Provider = null, string? Project = null, string? Host = null,
    HistoryTaskRange? Range = null);
internal enum HistorySlot { Stats, Quota, Tasks, Task, Overview, Records }
internal enum HistoryError { Cancelled, Unavailable, TooLarge, ReadFailed, WriteFailed, ExportFailed, Invalid, Other }
internal sealed class HistoryException(string code) : IOException("The engine rejected a history request.")
{
    internal string Code { get; } = code;
    internal HistoryError Error { get; } = code switch
    {
        "historyCancelled" => HistoryError.Cancelled,
        "historyUnavailable" => HistoryError.Unavailable,
        "historyTooLarge" or "commandLimit" => HistoryError.TooLarge,
        "historyReadFailed" => HistoryError.ReadFailed,
        "historyWriteFailed" => HistoryError.WriteFailed,
        "historyExportFailed" => HistoryError.ExportFailed,
        "invalid" or "invalidCommand" or "invalidParameters" => HistoryError.Invalid,
        _ => HistoryError.Other
    };
}

internal sealed class HistoryClient
{
    private static readonly ConditionalWeakTable<EngineClient, HistoryClient> Clients = new();
    internal static HistoryClient For(EngineClient engine) => Clients.GetValue(engine, static e => new HistoryClient(e));

    private readonly EngineClient? engine;
    internal HistoryStatsQuery StatsDisplay { get; set; } = new();
    private readonly Func<string, JsonElement, CancellationToken, Task<object>>? query;
    internal HistoryClient(EngineClient engine) => this.engine = engine;
    internal HistoryClient(Func<string, JsonElement, CancellationToken, Task<object>> query) => this.query = query;

    private static readonly JsonSerializerOptions Wire = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull
    };
    private readonly object gate = new();
    private Task<HistoryFormats>? formats;

    internal event Action<HistoryImport> ImportChanged
    {
        add { if (engine != null) engine.HistoryImport += value; else simulatedImport += value; }
        remove { if (engine != null) engine.HistoryImport -= value; else simulatedImport -= value; }
    }

    private event Action<HistoryImport>? simulatedImport;
    internal void PublishImport(HistoryImport update) => simulatedImport?.Invoke(update);

    // Cancelling one page's wait must leave the shared format request usable by the others.
    internal Task<HistoryFormats> FormatsAsync(CancellationToken cancellation = default)
    {
        cancellation.ThrowIfCancellationRequested();
        lock (gate)
        {
            if (formats == null)
                formats = Query<HistoryFormats>("historyFormats", new { }, default);
            return formats.WaitAsync(cancellation);
        }
    }

    internal Task<HistoryStatsReply> StatsAsync(HistoryStatsQuery query, CancellationToken cancellation = default) =>
        Query<HistoryStatsReply>("historyStats", query, cancellation);
    internal Task<HistoryQuotaReply> QuotaAsync(CancellationToken cancellation = default) =>
        Query<HistoryQuotaReply>("historyQuota", new { }, cancellation);
    internal Task<HistoryTasksReply> TasksAsync(HistoryTaskQuery query, int offset = 0, string? since = null,
        CancellationToken cancellation = default) => Query<HistoryTasksReply>("historyTasks", ListParameters(query, offset, since), cancellation);
    internal Task<HistoryTitlesReply> TitlesAsync(CancellationToken cancellation = default) =>
        Query<HistoryTitlesReply>("historyTitles", new { }, cancellation);
    internal Task<HistoryTaskReply> TaskAsync(HistoryTaskRequest request, CancellationToken cancellation = default) =>
        Query<HistoryTaskReply>("historyTask", request, cancellation);
    internal Task<HistoryTaskTextReply> TaskTextAsync(bool? refreshNames = null, CancellationToken cancellation = default) =>
        Query<HistoryTaskTextReply>("historyTaskText", new { refreshNames }, cancellation);
    internal Task<HistoryOverviewReply> OverviewAsync(string? tag = null, CancellationToken cancellation = default) =>
        Query<HistoryOverviewReply>("historyOverview", new { tag }, cancellation);
    internal Task<HistoryRecordsReply> RecordsAsync(CancellationToken cancellation = default) =>
        Query<HistoryRecordsReply>("historyRecords", new { }, cancellation);
    internal Task<HistoryRecordsReply> RetentionAsync(int days, CancellationToken cancellation = default) =>
        Query<HistoryRecordsReply>("historyRetention", new { days }, cancellation);
    internal Task ClearAsync(CancellationToken cancellation = default) =>
        Query<HistoryEmpty>("historyClear", new { }, cancellation);
    internal Task<HistoryEstimateReply> EstimateAsync(CancellationToken cancellation = default) =>
        Query<HistoryEstimateReply>("historyEstimate", new { }, cancellation);
    internal Task ImportAsync(bool start, CancellationToken cancellation = default) =>
        Query<HistoryEmpty>("historyImport", new { action = start ? "start" : "stop" }, cancellation);
    internal Task ExportAsync(HistoryTaskQuery query, HistorySpan interval, string path, CancellationToken cancellation = default) =>
        Query<HistoryEmpty>("historyExport", ListParameters(query, interval: interval, path: path), cancellation);
    internal Task LeaveAsync(HistorySlot slot, CancellationToken cancellation = default) =>
        Query<HistoryEmpty>("historyLeave", new { slot = slot.ToString().ToLowerInvariant() }, cancellation);

    internal static object ListParameters(HistoryTaskQuery query, int? offset = null, string? since = null,
        HistorySpan? interval = null, string? path = null) => new
        {
            query.Range, query.Sort, query.Provider, query.Project, query.Host, query.Model, query.SpeedMode, query.Slot,
            query.Source, query.Result, query.Text, offset, since, interval, path
        };

    internal static JsonElement Parameters(object body) => JsonSerializer.SerializeToElement(new { history = body }, Wire);

    private async Task<T> Query<T>(string method, object body, CancellationToken cancellation)
    {
        cancellation.ThrowIfCancellationRequested();
        var timeout = TimeSpan.FromMinutes(method is "historyEstimate" or "historyExport" ? 5 : 1);
        try
        {
            var parameters = Parameters(body);
            return query == null
                ? await engine!.QueryAsync<T>(method, parameters, timeout, cancellation).ConfigureAwait(false)
                : (T)await query(method, parameters.GetProperty("history"), cancellation).ConfigureAwait(false);
        }
        catch (EngineCommandException error) { throw new HistoryException(error.Code); }
    }
}
