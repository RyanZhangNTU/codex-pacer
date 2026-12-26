using System;
using System.Collections.Generic;
using System.IO;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Threading;
using CodexPacer.Windows;

internal static class HistoryPipeChecks
{
    private const int MiB = 1024 * 1024;
    internal static int Fixture(string mode)
    {
        Console.InputEncoding = new UTF8Encoding(false);
        Console.OutputEncoding = new UTF8Encoding(false);
        void Send(object frame) { Console.WriteLine(JsonSerializer.Serialize(frame)); Console.Out.Flush(); }
        var progress = new { protocolVersion = 1, type = "historyImport",
            import = new { state = "running", bytes = 1200, bytesText = "1 KB", providers = new[] { new { id = "codex", name = "Codex" } }, started = true } };
        if (mode == "historyFixtureEarly") { Send(progress); return 0; }
        Send(new { protocolVersion = 1, type = "hello", engine = "PacerEngine" });
        int formats = 0, sequence = 0;
        string? statsId = null;
        while (Console.ReadLine() is { } line)
        {
            using var command = JsonDocument.Parse(line);
            var root = command.RootElement;
            string id = root.GetProperty("id").GetString()!;
            string method = root.GetProperty("method").GetString()!;
            void Reply(object value) => Send(new { protocolVersion = 1, type = "result", id, ok = true, value });
            void Reject(string code) => Send(new { protocolVersion = 1, type = "error", id, code });
            if (mode == "historyFixtureShell" && method is not "shutdown")
            {
                switch (method)
                {
                    case "initialize":
                    case "sampleScope":
                        Send(HistoryShellChecks.Snapshot(++sequence, method == "initialize" ? "one" : "two"));
                        Reply(new { });
                        break;
                    case "historyFormats": Reply(HistoryFormats.Default("en")); break;
                    case "historyLeave": Reply(new { }); break;
                    case "inspectCodexSource": Reply(new CodexSourceReport("", null, null, [], "", "", null, "")); break;
                    case "inspectProviderHome": Reply(new ProviderHomeReport("deepseek", "", "", null, true)); break;
                    default: Reject(method.StartsWith("history", StringComparison.Ordinal) ? "historyUnavailable" : "invalidCommand"); break;
                }
                continue;
            }
            if (method is "initialize" or "shutdown")
            {
                Reply(new { });
                if (method == "shutdown") return 0;
                continue;
            }
            var body = root.GetProperty("params").GetProperty("history");
            if (body.ValueKind != JsonValueKind.Object) return 1;
            switch (method)
            {
                case "historyFormats":
                    if (++formats > 1) Reject("invalidCommand");
                    else Reply(new { language = "en", locale = "en_SG", @decimal = ".", group = ",", patterns = new { Md = "M/d" } });
                    break;
                case "historyEstimate":
                    Send(progress); Reply(new { }); break;
                case "historyOverview":
                    if (mode == "historyFixtureBadImport")
                        Send(new { protocolVersion = 1, type = "historyImport", import = new { state = "running" } });
                    else if (mode == "historyFixtureSnapshot")
                        Send(new { protocolVersion = 1, type = "snapshot", sequence = 1, tasks = Array.Empty<object>(),
                            requests = Array.Empty<object>(), sources = Array.Empty<object>(), quota = Array.Empty<object>(),
                            notices = Array.Empty<object>(), padding = new string('a', MiB) });
                    else if (mode == "historyFixtureHuge") Reply(new { tag = new string('a', 8 * MiB + 1024) });
                    else Reply(new { tag = "large", unchanged = true, padding = new string('a', 8 * MiB - 64) });
                    break;
                case "historyStats" when mode == "historyFixtureLate":
                    statsId = id; Send(progress); break;
                case "historyStats": Reject("historyCancelled"); break;
                case "historyQuota": Reject("historyUnavailable"); break;
                case "historyRecords": Reply(new { retention = 30, retentionChoices = new[] { 30, 90 } }); break;
                case "historyRetention": Reply(new { retention = body.GetProperty("days").GetInt32(), retentionChoices = new[] { 30, 90 } }); break;
                case "historyTasks": Reply(new { revision = body.GetProperty("since").GetString(), unchanged = true }); break;
                case "historyTask": Reply(new { revision = "8", running = false }); break;
                case "historyTitles": Reply(new { titles = new { } }); break;
                case "historyTaskText": Reply(new { agents = new { }, commands = new { } }); break;
                case "historyLeave" when statsId != null && body.GetProperty("slot").GetString() == "stats":
                    Send(new { protocolVersion = 1, type = "error", id = statsId, code = "historyCancelled" });
                    statsId = null;
                    Reply(new { }); break;
                case "historyClear" when mode == "historyFixtureLate":
                    Send(new { protocolVersion = 1, type = "error", code = "snapshotLimit" });
                    Reply(new { }); break;
                case "historyLeave" when body.GetProperty("slot").GetString() == "tasks":
                case "historyImport" when body.GetProperty("action").GetString() is "start" or "stop":
                case "historyExport" when body.TryGetProperty("interval", out _) && !body.TryGetProperty("offset", out _):
                case "historyClear": Reply(new { }); break;
                default: Reject("invalidCommand"); break;
            }
        }
        return 0;
    }

    internal static async Task Run()
    {
        await using (var engine = new EngineClient())
        {
            await engine.StartAsync(Environment.ProcessPath!, true, "historyFixture", referenceFixture: true);
            var client = new HistoryClient(engine);
            var push = new TaskCompletionSource<HistoryImport>(TaskCreationOptions.RunContinuationsAsynchronously);
            int thread = Environment.CurrentManagedThreadId;
            client.ImportChanged += update =>
            {
                if (thread == Environment.CurrentManagedThreadId) push.TrySetResult(update);
                else push.TrySetException(new InvalidOperationException("Import callback off dispatcher"));
            };
            Check((await client.FormatsAsync()).Decimal == "." && (await client.FormatsAsync()).Patterns["Md"] == "M/d");
            Check((await client.OverviewAsync()).Tag == "large");
            Check((await client.EstimateAsync()).Import == null);
            Check((await push.Task.WaitAsync(TimeSpan.FromSeconds(5))).Providers[0].Id == "codex");
            Check((await client.RecordsAsync()).Retention == 30 && (await client.RetentionAsync(90)).Retention == 90);
            Check((await client.TasksAsync(new(), since: "18446744073709551615")).Revision == "18446744073709551615");
            Check((await client.TitlesAsync()).Titles.Count == 0 && (await client.TaskAsync(new("test", 0))).Page == null);
            Check((await client.TaskTextAsync(true)).Commands.Count == 0);
            await client.ImportAsync(true); await client.ImportAsync(false);
            await client.ExportAsync(new(), new(10, 20), Path.Combine(Path.GetTempPath(), "example.csv"));
            await client.LeaveAsync(HistorySlot.Tasks);
            await client.ClearAsync();
            try { await client.StatsAsync(new()); throw new InvalidOperationException(); }
            catch (HistoryException error) when (error.Error == HistoryError.Cancelled) { }
            try { await client.QuotaAsync(); throw new InvalidOperationException(); }
            catch (HistoryException error) when (error.Error == HistoryError.Unavailable) { }
            try { await client.TasksAsync(new(), cancellation: new CancellationToken(true)); throw new InvalidOperationException(); }
            catch (OperationCanceledException) { }
        }

        await using (var engine = new EngineClient())
        {
            await engine.StartAsync(Environment.ProcessPath!, true, "historyFixtureLate", referenceFixture: true);
            var client = new HistoryClient(engine);
            var statuses = new List<string>();
            engine.Status += statuses.Add;
            var received = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            client.ImportChanged += _ => received.TrySetResult();
            using var cancellation = new CancellationTokenSource();
            var stats = client.StatsAsync(new(), cancellation.Token);
            await received.Task.WaitAsync(PresentationWait.Limit);
            cancellation.Cancel();
            try { await stats; throw new InvalidOperationException(); }
            catch (OperationCanceledException) { }
            await client.LeaveAsync(HistorySlot.Stats);
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            Check(statuses.Count == 0);

            await client.ClearAsync();
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            Check(statuses is ["engineError"]);
        }

        foreach (string mode in new[] { "Early", "BadImport", "Snapshot", "Huge" })
        {
            await using var engine = new EngineClient();
            var failed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            engine.Status += status => { if (status == "engineProtocolFailed") failed.TrySetResult(); };
            try
            {
                await engine.StartAsync(Environment.ProcessPath!, true, "historyFixture" + mode, referenceFixture: true);
                await new HistoryClient(engine).OverviewAsync().WaitAsync(TimeSpan.FromSeconds(10));
                throw new InvalidOperationException("Accepted invalid history frame");
            }
            catch (IOException) { await failed.Task.WaitAsync(TimeSpan.FromSeconds(5)); }
            Check(engine.LatestSnapshot == null);
        }
    }
    private static void Check(bool ok)
    {
        if (!ok) throw new InvalidOperationException("History pipe check failed.");
    }
}
