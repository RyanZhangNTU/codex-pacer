using System;
using System.Collections.Generic;
using System.Linq;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Input;
using CodexPacer.Windows;
using static TaskHistoryFixture;

internal static class HistoryTaskDetailChecks
{
    private static HistoryTaskReply Local(HistoryTaskReply reply)
    {
        var page = reply.Page!;
        var task = page.Task with { Host = null, Transport = HistoryTransport.Local };
        long middle = task.Start + 300_000;
        return reply with
        {
            Title = null, Places = [new("project", "sample-app")],
            Page = page with
            {
                Task = task,
                Messages = [new("ask", task.Start, middle, ""), new("next", middle, task.Last, "")],
                Requests = [page.Requests[0] with { NextTool = "call" }, .. page.Requests[1..]],
                Tools = [.. page.Tools, new("exec_command", "foreground", 1, 1, 11_000, 11_000),
                    new("Build", "background", 1, 1, 530_000, 530_000)]
            }
        };
    }

    private static HistoryTaskTextReply Text(HistorySamples data) => new(data.Finished.Title, new Dictionary<string, string>
    {
        ["call"] = "npm test", ["job"] = "npm run dev"
    }, new Dictionary<string, HistoryAgentName> { ["agent-1"] = new("Explore sources", "Explore") });

    private static HistoryTaskReply Focus(HistoryTaskReply reply, string id)
    {
        var p = reply.Page!;
        var agent = p.Agents.First(a => a.Id == id);
        var samples = p.Timeline.Where(s => s.Start >= agent.Start && s.End < agent.Last)
            .Select((s, i) => s with { Number = i + 1 }).ToArray();
        return reply with { Page = p with
        {
            Focus = id, Messages = [], Lanes = p.Lanes.Where(l => (l.Kind is "model" or "tool") && l.Start >= agent.Start && l.End < agent.Last).ToArray(),
            Timeline = samples, Count = samples.Length, Requests = samples.Select(s => p.Requests.First(r => r.Sent == s.Start)
                with { Number = s.Number }).ToArray(), Tools = p.Tools[..1]
        } };
    }

    private static HistoryPageLink LinkFor(HistoryTaskReply reply)
    {
        var task = reply.Page!.Task;
        return new(task.Id, task.Day, task.Last);
    }

    internal static async Task Run()
    {
        foreach (string language in new[] { "en", "zh-Hans" })
        {
            var data = new HistorySamples(language);
            await Details(data);
            await OvernightWindow(data);
            await DollarCost(data);
            await Privacy(data);
            await Live(data);
            await HiddenLive(data);
        }
        await Paging();
        await Expanded();
        await DelayedText();
    }

    private static async Task OvernightWindow(HistorySamples data)
    {
        var page = data.Finished.Page!;
        long start = data.Format.Midnight(data.Now) - 3_600_000, end = page.Task.Last;
        var task = page.Task with { Day = data.Format.Midnight(start), Start = start };
        var sample = data.Finished with { Page = page with { Task = task } };
        var host = new TaskHistoryFixture(data, new((method, body, _) =>
        {
            if (method != "historyTask") return Result(method == "historyTaskText" ? Text(data) : new HistoryEmpty());
            var span = body.GetProperty("range");
            Check(span.GetProperty("start").GetInt64() == start && span.GetProperty("end").GetInt64() == end,
                "task detail keeps the quota window");
            return Result(sample);
        }));
        var detail = new HistoryTaskDetail(host, LinkFor(sample), new(HistoryTaskRange.Span(start, end), "duration"));
        var view = host.Mount(detail);
        await detail.Work;
        Layout(view);
        var subtitle = Find<TextBlock>(view, "task.subtitle").Text;
        Check(subtitle.Contains(data.Format.Day(start) + " " + data.Format.Time(start)) &&
            subtitle.Contains(data.Format.Day(end) + " " + data.Format.Time(end)), "an overnight task shows both dates");
        detail.Leave();
    }

    private static async Task Details(HistorySamples data)
    {
        var local = Local(data.Finished);
        var page = local.Page!;
        var reads = new List<JsonElement>();
        var host = new TaskHistoryFixture(data, new((method, body, _) =>
        {
            if (method == "historyTask")
            {
                reads.Add(body);
                return Result(body.TryGetProperty("agent", out var id) ? Focus(local, id.GetString()!) : local);
            }
            return Result(method == "historyTaskText" ? Text(data) : new HistoryEmpty());
        }));
        var detail = new HistoryTaskDetail(host, LinkFor(local), new(new("all"), "duration", "codex", "sample-app", "host01"));
        var view = host.Mount(detail);
        await detail.Work;
        Layout(view);
        Check(reads[0].GetProperty("last").GetInt64() == page.Task.Last && !reads[0].GetProperty("reuse").GetBoolean() &&
            reads[0].GetProperty("project").GetString() == "sample-app", "ranked task opens through its last day");
        var title = Find<TextBlock>(view, "task.title");
        string words = Words(view);
        Check(title.Text == data.Finished.Title && words.Contains("npm test") && words.Contains("npm run dev") &&
            words.Contains("Explore sources") && words.Contains(data.Format.Time(page.Task.Start)), "title, calls and agent names");
        Check(System.Windows.Automation.AutomationProperties.GetName(Find<TextBlock>(view, "task.summary.requests")).EndsWith(" " + data.Format.Count(page.Agents.Sum(a => a.Requests))),
            "summary includes all conversations");
        var commands = new Dictionary<string, string>(Text(data).Commands) { ["call"] = "npm run build" };
        var rows = HistoryTaskDetail.LiveTools(page, commands);
        Check(rows.Single(r => r.Name == "npm run build").Count == 1 && rows.Sum(r => r.Count) == page.ToolCount &&
            HistoryTaskDetail.LiveTools(page, new Dictionary<string, string>()).Any(r => r.Name == "exec_command"),
            "split complete groups, preserve counts and fallback tool labels");
        Check(HistoryTaskDetail.LiveTools(page with { Lanes = page.Lanes.Where(l => l.Id != "call").ToArray() }, commands)
            .Any(r => r.Name == "exec_command" && r.TotalMS == 11_000), "clipped calls keep authoritative totals");
        Check(HistoryTaskDetail.Command("cd 'sample app' && cd src;  npm   test") == "npm test", "command display");
        var chart = Find<HistoryTimeline>(view, "task.timeline");
        var split = Find<HistorySplitBar>(view, "task.split");
        var next = Find<Button>(view, "task.request.next");
        Check(!Find<Button>(view, "task.request.previous").IsEnabled && next.IsEnabled, "first request");
        var speed = Find<TextBlock>(view, "task.request.speed");
        var hint = (TextBlock)((Grid)speed.Parent).Children[1];
        string ultra = host.Ui.Text("model.ultrafast");
        Check(hint.Text == ultra && AutomationProperties.GetName(Find<Button>(view, "task.agent.0")).Contains("Astra, " + ultra),
            "request speed detail and spoken agent mode");
        detail.SelectRequest(1);
        Check(hint.Visibility == Visibility.Collapsed && hint.Text == "", "Standard clears the request detail");
        detail.SelectRequest(0);
        chart.HandleKey(Key.Home);
        chart.HandleKey(Key.Right);
        chart.HandleKey(Key.Right);
        chart.HandleKey(Key.Enter);
        Check(Find<TextBlock>(view, "task.request.speed").Text == data.Format.Rate(1700) &&
            new HistorySpeedScale(page.Timeline).Clips(1700), "outlier remains visible on request");
        detail.SelectMessage("next");
        Check(chart.Start == page.Messages[1].At && Find<TextBlock>(view, "task.request.number").Text == "13 / 24",
            "message selects first request by time when segment is unavailable");
        Click(Find<Button>(view, "task.request.previous"));
        Check(chart.Start == page.Messages[0].At && Find<TextBlock>(view, "task.request.number").Text == "12 / 24", "arrows follow message");
        detail.SelectMessage(null);
        host.ScrollOffset = 155;
        detail.Refresh();
        await detail.Work;
        Layout(view, 575, true);
        Check(ReferenceEquals(chart, Find<HistoryTimeline>(view, "task.timeline")) &&
            ReferenceEquals(split, Find<HistorySplitBar>(view, "task.split")) && ReferenceEquals(next, Find<Button>(view, "task.request.next")) &&
            host.ScrollOffset == 155 && title.Text == data.Finished.Title, "refresh keeps text, charts, request and viewport");
        chart.HandleKey(Key.End);
        chart.HandleKey(Key.Space);
        await detail.Work;
        Check(reads[^1].GetProperty("agent").GetString() == "agent-3" && reads[^1].GetProperty("reuse").GetBoolean() &&
            reads[^1].GetProperty("offset").GetInt32() == 0 && chart.Start == page.Agents[3].Start, "keyboard picks a subagent");
        Click(Find<Button>(view, "task.agent.0"));
        await detail.Work;
        Check(!reads[^1].TryGetProperty("agent", out _) && reads[^1].GetProperty("reuse").GetBoolean() &&
            chart.Start == page.Task.Start && Words(view).Contains("Explore sources"), "main conversation retains names");
        detail.Leave();
    }

    private static async Task DollarCost(HistorySamples data)
    {
        var page = data.Finished.Page!;
        var task = page.Task with { Provider = "deepseek", Usage = new() { Usd = .00075 } };
        var reply = data.Finished with { Page = page with { Task = task } };
        var host = new TaskHistoryFixture(data, new((method, _, _) => Result(method switch
        {
            "historyTask" => reply, "historyTaskText" => Text(data), _ => new HistoryEmpty()
        })));
        var detail = new HistoryTaskDetail(host, LinkFor(reply), null);
        var view = host.Mount(detail);
        await detail.Work;
        Layout(view);
        Check(Tree(view).OfType<TextBlock>().Any(t => t.Text == "<$0.001" &&
            AutomationProperties.GetName(t) == data.Format.Labels.Text("cost") + " <$0.001"), "task summary labels a small dollar cost");
        detail.Leave();
    }

    private static async Task Privacy(HistorySamples data)
    {
        var methods = new List<string>();
        var local = Local(data.Finished);
        var host = new TaskHistoryFixture(data, new((method, body, cancellation) =>
        {
            methods.Add(method);
            if (method == "historyTask")
            {
                Check(!body.TryGetProperty("last", out _), "newest uses one day");
                if (methods.Count == 1) return Result(local);
                Check(!body.TryGetProperty("project", out _) && !body.TryGetProperty("host", out _), "privacy drops routing names");
                return Result(local with { Title = "Private title", Places = [.. data.Finished.Places, new("collaboration", "private")],
                    Page = local.Page! with { Task = local.Page!.Task with { Origin = "delegated" } } });
            }
            return Result(method == "historyTaskText" ? Text(data) : new HistoryEmpty());
        }));
        var detail = new HistoryTaskDetail(host, LinkFor(local), new(new("sevenDays"), Project: "sample-app", Host: "host01"));
        var root = host.Mount(detail);
        await detail.Work;
        Layout(root);
        Check(Words(root).Contains("npm test"), "commands before privacy change");
        host.HideProjects = true;
        detail.SourcesChanged();
        await detail.Work;
        Layout(root);
        string words = Words(root);
        Check(methods.Count(m => m == "historyTaskText") == 1 &&
            !new[] { "npm", "Explore sources", "workbench", "sample-app", "Private title", data.Finished.Title! }.Any(words.Contains) &&
            words.Contains(data.Format.Labels.Text("viaClaude")), "redact every surface on source change");
        detail.Leave();

        var remote = new TaskHistoryFixture(data, data.Client());
        var task = new HistoryTaskDetail(remote, LinkFor(data.Finished), null);
        var view = remote.Mount(task);
        await task.Work;
        Layout(view);
        Check(Words(view).Contains("workbench") && Words(view).Contains("Read") &&
            !Tree(view).Any(c => AutomationProperties.GetAutomationId(c) == "settings.history.task.tools.info"), "remote tools without local command hint");
        task.Leave();
    }

    private static async Task Paging()
    {
        var data = new HistorySamples();
        var local = Local(data.Finished);
        var p = local.Page!;
        var requests = Enumerable.Range(1, 258).Select(n => p.Requests[0] with { Id = "r" + n, Number = n }).ToArray();
        var requestsSent = new List<JsonElement>();
        var host = new TaskHistoryFixture(data, new((method, body, _) =>
        {
            if (method == "historyTask")
            {
                requestsSent.Add(body);
                int offset = body.GetProperty("offset").GetInt32();
                return Result(local with { Page = p with { Count = 258, Offset = offset, Requests = requests.Skip(offset).Take(256).ToArray(),
                    Split = new(Model: 12_000), Agents = [], Lanes = [], Tools = [] } });
            }
            return Result(method == "historyTaskText" ? Text(data) : new HistoryEmpty());
        }));
        var detail = new HistoryTaskDetail(host, LinkFor(local), null);
        var view = host.Mount(detail);
        await detail.Work;
        Layout(view);
        Check(Words(view).Contains(data.Format.Labels.Text("model") + " " + data.Format.Duration(12_000)) &&
            !Words(view).Contains(data.Format.Labels.Text("waitShort")), "unsplit model and no empty legend");
        var number = Find<TextBlock>(view, "task.request.number");
        detail.SelectRequest(255);
        Click(Find<Button>(view, "task.request.next"));
        await detail.Work;
        Check(number.Text == "257 / 258" && requestsSent[^1].GetProperty("offset").GetInt32() == 256, "next request page");
        Click(Find<Button>(view, "task.request.previous"));
        await detail.Work;
        Check(number.Text == "256 / 258" && requestsSent[^1].GetProperty("offset").GetInt32() == 0, "previous request page");
        detail.SelectRequest(257);
        await detail.Work;
        Check(number.Text == "258 / 258" && !Find<Button>(view, "task.request.next").IsEnabled &&
            requestsSent.Skip(1).All(b => b.GetProperty("reuse").GetBoolean()), "direct request paging reuses analysis");
        detail.Leave();
    }

    private static HistoryTaskReply Many(HistorySamples data)
    {
        var local = Local(data.Finished);
        var page = local.Page!;
        return local with { Page = page with
        {
            Agents = [.. page.Agents, .. Enumerable.Range(4, 10).Select(i => page.Agents[1] with { Id = "extra-" + i })],
            Tools = [.. page.Tools, .. Enumerable.Range(1, 9).Select(i => new HistoryToolSummary("mcp__demo__check_" + i, "foreground", i, i, i * 300, 300))]
        } };
    }

    private static async Task Expanded()
    {
        var data = new HistorySamples();
        var many = Many(data);
        var host = new TaskHistoryFixture(data, new((method, _, _) => Result(method switch
        {
            "historyTask" => many,
            "historyTaskText" => Text(data),
            _ => new HistoryEmpty()
        })));
        var detail = new HistoryTaskDetail(host, LinkFor(many), null);
        var root = host.Mount(detail);
        await detail.Work;
        Layout(root);
        int Count(string prefix) => Tree(root).Count(node =>
            AutomationProperties.GetAutomationId(node).StartsWith("settings.history.task." + prefix + ".", StringComparison.Ordinal));
        Check(Count("agent") == 9 && Count("tool") == 8, "conversation and tool limits");
        var info = Find<Button>(root, "task.tools.info");
        Click(info);
        Click(Find<Button>(root, "task.agents.all"));
        Click(Find<Button>(root, "task.tools.all"));
        detail.Refresh();
        await detail.Work;
        Layout(root, 900);
        Check(Count("agent") == 14 && Count("tool") == 12 && ReferenceEquals(info, Find<Button>(root, "task.tools.info")) &&
            AutomationProperties.GetItemStatus(info) == host.Ui.Text("main.info_shown") && info.ToolTip == null,
            "show all and the command explanation survive refresh");
        detail.Leave();
    }

    private static async Task DelayedText()
    {
        var data = new HistorySamples();
        var local = Local(data.Finished);
        var pending = new TaskCompletionSource<object>(TaskCreationOptions.RunContinuationsAsynchronously);
        CancellationToken token = default;
        var host = new TaskHistoryFixture(data, new((method, _, cancellation) =>
        {
            if (method == "historyTaskText") { token = cancellation; return pending.Task; }
            return Result(method == "historyTask" ? local : new HistoryEmpty());
        }));
        var detail = new HistoryTaskDetail(host, LinkFor(local), null);
        var root = host.Mount(detail);
        await detail.Work;
        Layout(root);
        Check(Find<TextBlock>(root, "task.title").Text == "sample-app", "project until resolved");
        detail.Leave();
        pending.SetResult(Text(data));
        await Drain();
        Check(token.IsCancellationRequested && !Words(root).Contains("npm test") && !Words(root).Contains(data.Finished.Title!), "late commands after leaving");
    }

    private static EngineSnapshot Island(HistorySamples data)
    {
        var task = data.Running.Page!.Task;
        var row = HistoryTaskTable.GlyphRow(new HistoryIcon("terminal", "provider", null, task.Provider,
            "reported", "working", .64), data.Running.Activity!) with { Phase = "running", Status = data.Format.Labels.Text("liveWorking"),
                TokensPerSecond = 85, RateIsFresh = true, ContextLevel = new(24_000, 48_000, .5, data.Now / 1000d) };
        return new(1, "snapshot", 1, true, data.Now / 1000d, [], [], [], [], [], 1, 0, 85, true,
            new([row], 1, 1, 1, new(1, null, new Dictionary<string, int>(), null, null, null, false)));
    }

    private static async Task HiddenLive(HistorySamples data)
    {
        var snapshot = Island(data);
        var shown = snapshot.Presentation!;
        var run = shown.Rows[0] with { Id = "remote-ssh-discovered:workbench:review", Title = "Private title", Source = "workbench",
            Symbol = "sparkle", Status = data.Format.Labels.Catalog.Text("activity.thinking") };
        var parent = run with { Id = "remote-ssh-discovered:workbench:parent", ProgressFraction = .31, Delegations = [run] };
        var reply = data.Running with { Activity = "context" };
        var host = new TaskHistoryFixture(data, new((method, _, _) => Result(method == "historyTask" ? reply : new HistoryEmpty())))
        {
            HideProjects = true,
            Snapshot = snapshot with { Presentation = shown with { Rows = [parent] }, ActivityLinks = [new(parent.Id, parent.Provider, "context")] }
        };
        var detail = new HistoryTaskDetail(host, LinkFor(reply), null);
        var root = host.Mount(detail);
        await detail.Work;
        Layout(root);
        detail.SetLive(true);
        var progress = Find<TextBlock>(root, "task.live.progress");
        var speed = Find<StackPanel>(root, "task.turn.4");
        Check(progress.Text == "31%", "hidden remote task matches its link context");
        reply = reply with { Activity = Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(run.Id))) };
        detail.Refresh();
        await detail.Work;
        string words = Words(root);
        Check(progress.Text == "64%" && Find<TextBlock>(root, "task.live.stage").Text == run.Status && Words(speed).Contains("85 t/s") &&
            Find<TextBlock>(root, "task.live.command").Text == "" &&
            !new[] { run.Title, data.Running.Title!, "sample-app", "workbench" }.Any(words.Contains), "hidden run matches its digest without exposing names");
        var updated = parent with { Delegations = [run with { ProgressFraction = .72 }] };
        host.Snapshot = snapshot with { Sequence = 2, Presentation = shown with { Rows = [updated] } };
        detail.SnapshotChanged(host.Snapshot);
        Check(progress.Text == "72%", "a cached match reads the latest progress");
        reply = reply with { Activity = new string('0', 64) };
        detail.Refresh();
        await detail.Work;
        Check(progress.Visibility == Visibility.Collapsed && Words(speed).Contains(data.Format.Rate(data.Running.Page!.Live!.Rate)),
            "unknown digest falls back to History");
        detail.Leave();
    }

    private static async Task Live(HistorySamples data)
    {
        var local = Local(data.Running);
        var task = local.Page!.Task;
        int polls = 0, texts = 0;
        var host = new TaskHistoryFixture(data, new((method, body, _) =>
        {
            if (method == "historyTask" && body.TryGetProperty("since", out var since))
            {
                Check(!body.GetProperty("reuse").GetBoolean() && since.GetString() == (polls == 2 ? "25" : "24"), "since follows last published revision");
                ++polls;
                if (polls == 1) return Result(new HistoryTaskReply("24") { Unchanged = true });
                if (polls == 2) return Result(local with { Revision = "25" });
                return Result(local with { Running = false, Revision = "26", Page = local.Page! with
                    { Live = null, Task = task with { Result = "completed" } } });
            }
            if (method == "historyTaskText") { ++texts; return Result(Text(data)); }
            return Result(method == "historyTask" ? local : new HistoryEmpty());
        }));
        var detail = new HistoryTaskDetail(host, LinkFor(local), null);
        var root = host.Mount(detail);
        await detail.Work;
        Layout(root);
        var chart = Find<HistoryLiveChart>(root, "task.live.chart");
        Check(chart.End == data.Now && chart.Start == data.Now - 600_000 && Words(root).Contains("npm run dev"), "live window and jobs");
        detail.SetLive(true);
        host.Snapshot = Island(data);
        var working = host.Snapshot.Presentation!;
        // A Codex for Claude run has its row under the task that started it.
        host.Snapshot = host.Snapshot with { Presentation = working with { Rows = [working.Rows[0] with { Id = "parent", ProgressState = null, Delegations = working.Rows }] } };
        detail.SnapshotChanged(host.Snapshot);
        Check(Find<TextBlock>(root, "task.live.progress").Text == "64%" &&
            Find<TextBlock>(root, "task.live.command").Text == "npm test" && Words(root).Contains("85 t/s"),
            "matched live activity shows progress, command and fresh speed");
        await detail.Poll();
        Check(ReferenceEquals(chart, Find<HistoryLiveChart>(root, "task.live.chart")) && texts == 1, "unchanged live read");
        detail.SetLive(false);
        long stopped = chart.End;
        await Task.Delay(15);
        detail.Tick();
        await detail.Poll();
        Check(polls == 1 && stopped == chart.End, "hidden task clock and reads stop");
        detail.SetLive(true);
        Check(polls == 2 && chart.End > stopped && texts == 1, "resume catches up, throttles lookup");
        await detail.Poll();
        await detail.Poll();
        Check(polls == 3 && !Tree(root).OfType<HistoryLiveChart>().Any() &&
            Find<TextBlock>(root, "task.subtitle").Text.Contains(data.Format.Labels.Text("completed")), "ending stops the loop");
        detail.Leave();
    }

    internal static void Gallery(HistorySamples data, Action<string, FrameworkElement> save)
    {
        void Render(string id, HistoryTaskReply? value, Action<HistoryTaskDetail>? select = null, bool hide = false, bool loading = false)
        {
            var host = new TaskHistoryFixture(data, new((method, _, token) => method switch
            {
                "historyTask" when loading => new TaskCompletionSource<object>().Task.WaitAsync(token),
                "historyTask" => Result(value ?? throw new HistoryException("historyReadFailed")),
                "historyTaskText" => Result(Text(data)),
                _ => Result(new HistoryEmpty())
            })) { HideProjects = hide };
            if (id == "-live") host.Snapshot = Island(data);
            var detail = new HistoryTaskDetail(host, LinkFor(value?.Page == null ? data.Finished : value), null);
            var root = host.Mount(detail);
            select?.Invoke(detail);
            save("Task" + id, root);
            detail.Leave();
        }
        var local = Local(data.Finished);
        var page = local.Page!;
        Render("", local);
        Render("-remote", data.Finished);
        Render("-hidden", local, hide: true);
        Render("-message", local, d => d.SelectMessage("next"));
        Render("-agent", Focus(local, "agent-1"));
        Render("-live", Local(data.Running));
        Render("-live-records", Local(data.Running));
        Render("-quiet", Local(data.Running) with { Page = data.Running.Page! with
        {
            Live = data.Running.Page!.Live! with { LastEvent = data.Now - 90_000, Timeline = [], Open = [], Lanes = [] }, Agents = []
        } });
        Render("-partial", local with { Page = page with { Truncated = true, Agents = [], Split = new(Model: 12_000),
            Requests = [page.Requests[0] with { Partial = true }], Count = 1, Tools = [], Timeline = page.Timeline[..1] } });
        Render("-no-requests", local with { Page = page with { Messages = [], Agents = [], Requests = [], Count = 0,
            Lanes = [], Timeline = [], Tools = [], ToolCount = 0, Split = new(), Task = page.Task with { Usage = new(), Rate = new() } } });
        var many = Many(data);
        Render("-collapsed", many);
        Render("-expanded", many, d =>
        {
            Click(Find<Button>(d, "task.agents.all"));
            Click(Find<Button>(d, "task.tools.all"));
        });
        Render("-empty", new("7"));
        Render("-loading", null, loading: true);
        Render("-error", null);
    }
}
