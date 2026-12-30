using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Threading;
using static CodexPacer.Windows.HistoryControls;
using static CodexPacer.Windows.TaskParts;

namespace CodexPacer.Windows;

internal sealed partial class HistoryTaskDetail : HistoryPage
{
    private readonly Button back;
    private readonly TextBlock title, subtitle;
    private readonly Border location = new();
    private readonly HistoryControls kit;
    private readonly HistoryTaskTable table;
    private HistoryTaskRequest request;
    private HistoryTaskReply? reply;
    private HistoryTaskPage? page;
    private HistoryAgentNames names = null!;
    private string? resolvedTitle, message;
    private IReadOnlyDictionary<string, string> commands = new Dictionary<string, string>();
    private IReadOnlyDictionary<string, HistoryAgentName> agentNames = new Dictionary<string, HistoryAgentName>();
    private long? lastLookup;
    private int index, textVersion, targetIndex;
    private bool failed, wasVisible;
    private bool Local => page?.Task is { Host: null, Transport: HistoryTransport.Local };
    private bool Many => page?.Agents.Any(a => !a.Main) == true;
    private HistoryAgent? Focused => page is { } current ? current.Agents.FirstOrDefault(a => a.Id == current.Focus) : null;
    private HistoryRequestDetail? Selected => page?.Requests.ElementAtOrDefault(index) ?? page?.Requests.FirstOrDefault();
    private HistoryMessage? Zoom => page?.Messages.FirstOrDefault(m => m.Id == message);
    private readonly TextBlock missing;
    private (string Provider, string Model, HistorySpeed Mode, HistoryPlace[] Places)? lastPlace;

    internal HistoryTaskDetail(IHistoryHost host, HistoryPageLink link, HistoryTaskQuery? filter) : base(host, HistorySlot.Task)
    {
        Identify(this, "task");
        kit = new(Format);
        table = new(Format);
        request = new(link.Id, link.Day, filter?.Sort == "newest" ? null : link.Last, Provider: filter?.Provider,
            Project: host.HideProjects ? null : filter?.Project, Host: host.HideProjects ? null : filter?.Host,
            Range: filter?.Range is { Kind: "span" } span ? span : null);
        title = Identify(Heading(host.Ui.Text("activity.hidden_name"), 1), "task.title");
        title.TextWrapping = TextWrapping.Wrap;
        title.MaxHeight = 56;
        subtitle = Identify(Text("", 12.5, true), "task.subtitle");
        missing = Identify(Note(Labels.Text("emptyTask")), "task.empty");
        back = new TaskNavigationButton { Content = Glyph("chevron.left", 16), Width = 27, Height = 26, Padding = new(0),
            VerticalAlignment = VerticalAlignment.Center, Cursor = System.Windows.Input.Cursors.Hand };
        back.SetResourceReference(StyleProperty, "SettingsSidebarButton");
        back.SetResourceReference(Control.BackgroundProperty, "SettingsButton");
        back.Click += (_, _) => host.Back();
        AutomationProperties.SetName(back, Labels.Text("back"));
        AutomationProperties.SetAutomationId(back, "history.task.back");
    }

    protected override void OnOpen()
    {
        SetHeader(Row(14, 1, back, Stack(3, title, Row(12, 1, subtitle, location))));
    }

    internal void FocusBack()
    {
        _ = Dispatcher.InvokeAsync(() =>
        {
            if (IsOpen && back.IsVisible && Host.Owner.IsActive) back.Focus();
        }, DispatcherPriority.Loaded);
    }

    private void Reset()
    {
        Stop();
        ++textVersion;
        reply = null;
        page = null;
        message = resolvedTitle = null;
        index = targetIndex = 0;
        lastLookup = null;
        lastPlace = null;
        commands = new Dictionary<string, string>();
        agentNames = new Dictionary<string, HistoryAgentName>();
        title.Text = Host.Ui.Text("activity.hidden_name");
        subtitle.Text = "";
        location.Child = null;
        ResetSections();
    }

    protected override void OnSourcesChanged()
    {
        Reset();
        request = request with { Project = Host.HideProjects ? null : request.Project,
            Host = Host.HideProjects ? null : request.Host, Agent = null, Offset = 0, Reuse = false };
    }

    protected override void OnLeave() => Reset();

    protected override Task Load()
    {
        failed = true;
        return ReadTask(false, default);
    }

    private Task ReadTask(bool quiet, CancellationToken live)
    {
        var query = quiet ? request with { Reuse = false, Since = reply?.Revision } : request;
        return Read(async (client, token) =>
        {
            using var linked = CancellationTokenSource.CreateLinkedTokenSource(token, live);
            return await client.TaskAsync(query, linked.Token).WaitAsync(linked.Token);
        }, data =>
        {
            if (live.IsCancellationRequested || data.Unchanged) return;
            failed = false;
            if (data.Page is not { } next)
            {
                Reset();
                ArrangeChildren(Body, [missing]);
                return;
            }
            if (Host.HideProjects)
            {
                next = next with { Task = next.Task with { Project = null, Host = null },
                    Messages = next.Messages.Select(m => m with { Label = "" }).ToArray() };
                data = data with { Page = next, Title = null, Machines = new Dictionary<string, HistoryMachine>(),
                    Places = Places(Host, next.Task, data.Places, "") };
            }
            bool first = page == null;
            if (query.Reuse) index = targetIndex;
            if (page != null && page.Focus != next.Focus) { message = null; index = 0; }
            if (index >= next.Requests.Length) index = 0;
            if (message != null && !next.Messages.Any(m => m.Id == message)) message = null;
            page = next;
            reply = data;
            request = request with { Offset = next.Offset, Agent = next.Focus, Reuse = false };
            if (!Host.HideProjects && data.Title != null) resolvedTitle = data.Title;
            if (first) BuildSections(next);
            UpdateSections(next);
            Watch();
            if (Host.HideProjects) return;
            bool unnamed = next.Focus == null && next.Lanes.Any(l => l.Open == true && !commands.ContainsKey(l.Id));
            long now = Environment.TickCount64;
            if (!first && (quiet && !unnamed || lastLookup.HasValue && now - lastLookup.Value < 10_000)) return;
            if (query.Reuse && lastLookup.HasValue) return;
            lastLookup = now;
            int ticket = ++textVersion;
            _ = Lookup((client, token) => client.TaskTextAsync(!first, token), text =>
            {
                if (ticket != textVersion || Host.HideProjects || page is not { } current) return;
                if (data.Title == reply?.Title || reply?.Title == null) resolvedTitle = text.Title ?? resolvedTitle;
                if (Local)
                {
                    commands = text.Commands;
                    agentNames = text.Agents;
                }
                UpdateSections(current);
            });
        }, quiet);
    }

    private void UpdateHeader(HistoryTaskRow task)
    {
        var data = reply!;
        string name = Host.HideProjects ? Host.Ui.Text("activity.hidden_name") :
            (task.Origin == "delegated" ? null : resolvedTitle) ?? task.Project ?? Host.Ui.Text("activity.hidden_name");
        title.Text = name;
        string times = task.Result == "running" || Format.Midnight(task.Start) == Format.Midnight(task.Last) ? Format.Times(task)
            : Format.Time(task.Start) + "–" + Format.Day(task.Last) + " " + Format.Time(task.Last);
        subtitle.Text = Format.Day(task.Start) + " " + times + (task.Result == "running" ? "" :
            " · " + Labels.Text(Host.Ui.Has("history." + task.Result) ? task.Result : "unknown"));
        var places = Places(Host, task, data.Places, name);
        string model = task.Model == null ? data.ProviderName(task.Provider) : data.ModelName(task.Provider, task.Model);
        if (lastPlace is { } previous && previous.Provider == task.Provider && previous.Model == model && previous.Mode == task.SpeedMode &&
            previous.Places.SequenceEqual(places)) return;
        lastPlace = (task.Provider, model, task.SpeedMode, places);
        var end = table.Model(model, null, task.Provider, task.SpeedMode, 12.5);
        end.MaxWidth = 180;
        var head = HistoryTaskTable.Places(places, name);
        head.HorizontalAlignment = HorizontalAlignment.Left;
        location.Child = places.Length > 0 ? Row(12, 0, head, end) : end;
        location.HorizontalAlignment = HorizontalAlignment.Left;
    }

    private static string Join(params string?[] words) =>
        string.Join(" · ", words.Where(w => !string.IsNullOrEmpty(w)));

    private void UpdateSections(HistoryTaskPage current)
    {
        names = new(Format, current.Agents, agentNames);
        UpdateHeader(current.Task);
        UpdateSummary(current);
        UpdateAgents(current);
        UpdateTimeline(current);
        UpdateTools(current);
        UpdateLive(current);
        List<FrameworkElement> sections = [];
        if (liveCard != null) sections.Add(liveCard);
        else sections.Add(summary);
        if (Many) sections.Add(agentSection);
        if (liveCard != null) sections.Add(summary);
        sections.Add(timelineSection);
        if (current.Tools.Length > 0) sections.Add(toolSection);
        for (int i = 0; i < sections.Count; i++) sections[i].Margin = new(0, i == 0 ? 0 : 22, 0, 0);
        ArrangeChildren(Body, sections);
    }

    private void ResetSections()
    {
        if (agentMenu != null) agentMenu.ContextMenu.IsOpen = false;
        if (messageMenu != null) messageMenu.ContextMenu.IsOpen = false;
        agentLines.Clear();
        toolRows.Clear();
        allAgents = allTools = false;
        liveCard = null;
        liveChart = null;
        liveDot = null;
        liveStart = null;
        priorSplit = null;
        priorDetails = null;
        split = null;
        names = null!;
        Body.Children.Clear();
    }

    private void BuildSections(HistoryTaskPage current)
    {
        BuildSummary();
        BuildAgents();
        BuildTimeline(current);
        BuildTools();
    }
}
