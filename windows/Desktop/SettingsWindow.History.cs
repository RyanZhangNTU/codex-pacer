using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Threading;

namespace CodexPacer.Windows;

internal sealed partial class SettingsWindow : IHistoryHost
{
    private readonly HistoryClient? historyClient;
    private HistoryFormat? historyFormat;
    private Task<HistoryFormat>? formats;
    private HistoryPage? historyPage;
    private HistoryTaskDetail? taskDetail;
    private HistoryTaskQuery? tasksFilter;
    private string? quotaSelection;
    private bool resetSelection;
    private HistorySources? historySources;
    private EngineSnapshot? historySnapshot;
    private bool historyBusy;
    private FullscreenOcclusionObserver? historyOcclusion;
    private bool historyCovered, historyActivated;
    private bool HistoryPresent => surfaceWindow?.Presence.Present != false;
    private FrameworkElement? returnHeader;
    private UIElement? returnFocus;
    private double returnOffset;
    private int overlayRevision;
    private IHistoryHost Host => this;
    internal HistoryPage? CurrentHistoryPage => taskDetail ?? historyPage;
    internal Task HistoryOpening { get; private set; } = Task.CompletedTask;

    UiText IHistoryHost.Ui => ui;
    HistoryClient? IHistoryHost.Client => providerConnectionClosed || engine?.IsConnectionClosed == true ? null : historyClient;
    HistoryFormat IHistoryHost.Format => historyFormat ?? throw new InvalidOperationException("History has not opened.");
    EngineSnapshot? IHistoryHost.Snapshot => providerConnectionClosed || engine?.IsConnectionClosed == true ? null : engine?.LatestSnapshot;
    bool IHistoryHost.HideProjects => session.Current.HideProjects;
    bool IHistoryHost.Busy => busy || session.RequiresRestart;
    Window IHistoryHost.Owner => this;
    string IHistoryHost.ProviderName(string id) => PaneTitle(id);
    IReadOnlyList<string> IHistoryHost.ProviderOrder => DesktopPreferences.LegacyProviders
        .Concat((Host.Snapshot?.Modules ?? []).Select(module => module.Provider)).Distinct().ToArray();
    IReadOnlyList<string> IHistoryHost.EnabledProviders => Host.Snapshot == null ? [] : EnabledProviders();
    async Task IHistoryHost.Send(string command, object? parameters)
    {
        await sourceReady;
        if (sourceClosed || engine == null || engine.IsConnectionClosed) throw new IOException("Engine is unavailable.");
        await engine.SendAsync(command, parameters);
    }

    Task IHistoryHost.OpenPane(string pane) => NavigateAsync(pane);
    async Task IHistoryHost.OpenTasks(HistoryTaskQuery filter)
    {
        tasksFilter = filter;
        if (activePane == "tasks") RebuildPane("tasks", scrollToTop: true);
        else await NavigateAsync("tasks");
        tasksFilter = null;
    }

    Task IHistoryHost.OpenQuota(string provider, bool showResets) => OpenQuotaAsync(provider, showResets);
    internal Task ShowResetExpiriesAsync() => OpenQuotaAsync("codex", true);

    private async Task OpenQuotaAsync(string provider, bool showResets = false)
    {
        quotaSelection = provider;
        resetSelection = showResets;
        if (historyPage is HistoryQuotaPage quota) quota.Select(provider, showResets);
        else await NavigateAsync("quota");
        quotaSelection = null;
        resetSelection = false;
        if (activePane != "quota") return;
        await HistoryOpening;
        if (activePane == "quota") paneScroller.ScrollToTop();
    }

    async Task IHistoryHost.OpenRecording()
    {
        if (activePane != "general") await NavigateAsync("general");
        await HistoryOpening;
        if (historyPage is not HistoryRecordsCard records) return;
        await System.Windows.Threading.Dispatcher.Yield(DispatcherPriority.Loaded);
        if (historyPage == records && !sourceClosed) records.BringIntoView();
    }

    internal static EngineTaskRow? HistoryChatRow(IHistoryHost host, string taskId)
    {
        static IEnumerable<EngineTaskRow> Rows(IEnumerable<EngineTaskRow> rows)
        {
            foreach (var row in rows)
            {
                yield return row;
                foreach (var child in Rows(row.Delegations ?? [])) yield return child;
                foreach (var line in row.SubagentLines ?? []) yield return line.Row;
            }
        }
        var snapshot = host.Snapshot;
        if (host.HideProjects && snapshot?.ActivityLinks?.FirstOrDefault(l => l.Context == taskId) is { } link)
            taskId = link.ActivityID;
        return Rows(snapshot?.Presentation?.Rows ?? []).FirstOrDefault(item => item.Id == taskId);
    }

    Task IHistoryHost.OpenChat(string taskId)
    {
        var row = HistoryChatRow(Host, taskId);
        if (row != null && surfaceWindow is { } island && island.CanOpenFromWindow(row)) return island.OpenFromWindowAsync(row);
        ShowIssue("activity.no_link");
        return Task.CompletedTask;
    }

    void IHistoryHost.ShowIssue(string key) => ShowIssue(key);
    void IHistoryHost.SetHeader(HistoryPage page, FrameworkElement element)
    {
        if (page == CurrentHistoryPage) SetPaneHeader(element);
        else if (page == historyPage && taskDetail != null) returnHeader = element;
    }
    double IHistoryHost.ScrollOffset
    {
        get => paneScroller.VerticalOffset;
        set => paneScroller.ScrollToVerticalOffset(Math.Max(0, value));
    }
    void IHistoryHost.ScrollToTop() => paneScroller.ScrollToTop();

    private async Task<HistoryFormat> ResolveFormats()
    {
        if (historyClient != null)
        {
            try
            {
                await sourceReady;
                var reply = await historyClient.FormatsAsync();
                if (reply.Language is { Length: > 0 } && reply.Decimal is { Length: > 0 } && reply.Group != null &&
                    reply.Patterns != null && HistoryFormats.Default(ui.Language).Patterns.Keys.All(reply.Patterns.ContainsKey))
                    return new HistoryFormat(reply, ui);
            }
            catch (Exception error) when (HistoryPage.Recoverable(error) || error is CultureNotFoundException) { }
        }
        return new HistoryFormat(HistoryFormats.Default(ui.Language), ui);
    }

    private void MountHistory(HistoryPage page)
    {
        historyPage = page;
        form.Children.Add(page);
        if (page.Slot != HistorySlot.Records) Widen();
        HistoryOpening = OpenHistory(page);
    }

    private async Task OpenHistory(HistoryPage page)
    {
        if (!IsVisible || !HistoryPresent || sourceClosed) return;
        var ready = formats ??= ResolveFormats();
        if (!ready.IsCompleted) page.WaitForFormats();
        var resolved = await ready;
        if (sourceClosed || page != historyPage || !IsVisible || !HistoryPresent || page.IsOpen) return;
        historyFormat = resolved;
        historySources = Sources();
        historySnapshot = Host.Snapshot;
        historyBusy = Host.Busy;
        page.Open();
        UpdateHistoryVisibility();
    }

    private void LeaveHistory()
    {
        BackFromTask(restore: false);
        historyPage?.Leave();
        historyPage = null;
        historySnapshot = null;
        historySources = null;
        StopHistoryOcclusion();
    }

    private sealed record HistorySources(bool Hidden, string Homes, string Modules, string Accounts, bool Connected);
    private HistorySources Sources()
    {
        var p = session.Current;
        var s = Host.Snapshot;
        return new(p.HideProjects,
            JsonSerializer.Serialize(new { p.CodexExecutable, p.CodexHome, p.ClaudeHome, p.DeepseekHome,
                homes = p.HarnessHomes.OrderBy(h => h.Key, StringComparer.Ordinal) }),
            JsonSerializer.Serialize(new { enabled = Host.EnabledProviders, modes = p.ProviderModes.OrderBy(m => m.Key, StringComparer.Ordinal) }),
            JsonSerializer.Serialize(new
            {
                p.ClaudeOrganization, claude = s?.ClaudeConnection?.Context, cloud = s?.ClaudeCloudConnection?.Context,
                deepseek = s?.DeepseekConnection?.Context, usd = s?.Wallet?.UsesUSD == true,
                scopes = s?.GroupedQuota?.Select(q => (q.Provider, q.AccountScope)).Distinct()
                    .OrderBy(q => q.Provider, StringComparer.Ordinal).Select(q => new { q.Provider, q.AccountScope }),
                accounts = s?.QuotaDashboard?.Providers.OrderBy(q => q.Provider, StringComparer.Ordinal)
                    .Select(q => new { q.Provider, context = q.History?.Account?.Context })
            }), Host.Client != null);
    }

    // The existing snapshot and disconnect handlers both enter here.
    private void RefreshHistory()
    {
        if (historyPage is not { IsOpen: true } page) return;
        var snapshot = Host.Snapshot;
        var sources = Sources();
        bool changed = sources != historySources;
        bool notify = changed || !ReferenceEquals(snapshot, historySnapshot) || historyBusy != Host.Busy;
        historySources = sources;
        historySnapshot = snapshot;
        historyBusy = Host.Busy;
        if (changed)
        {
            returnFocus = null;
            page.SourcesChanged();
            taskDetail?.SourcesChanged();
        }
        if (notify)
        {
            page.SnapshotChanged(snapshot);
            taskDetail?.SnapshotChanged(snapshot);
        }
    }

    private void HistoryVisibilityChanged()
    {
        if (historyPage is { IsOpen: false } page && IsVisible)
            HistoryOpening = OpenHistory(page);
        UpdateHistoryVisibility();
    }

    private void UpdateHistoryVisibility()
    {
        bool visible = !sourceClosed && IsVisible && WindowState != WindowState.Minimized && historyPage != null;
        var hwnd = visible && historyOcclusion == null ? new WindowInteropHelper(this).Handle : IntPtr.Zero;
        if (!visible) StopHistoryOcclusion();
        else if (hwnd != IntPtr.Zero)
        {
            ScreenRectangle Bounds()
            {
                if (!IsVisible || !client.IsVisible || PresentationSource.FromVisual(client) == null) return default;
                Point a = client.PointToScreen(new Point());
                Point b = client.PointToScreen(new Point(client.ActualWidth, client.ActualHeight));
                return new((int)Math.Floor(a.X), (int)Math.Floor(a.Y), (int)Math.Ceiling(b.X), (int)Math.Ceiling(b.Y));
            }
            // A cover must contain the whole settings client, on any display.
            historyOcclusion = new(hwnd, Bounds, Bounds, observation =>
            {
                if (historyCovered == observation.Occluded) return;
                historyCovered = observation.Occluded;
                UpdateHistoryVisibility();
            }, () => IntPtr.Zero, _ => { }, Dispatcher);
        }
        bool live = visible && !historyCovered && HistoryPresent;
        historyPage?.SetLive(live && taskDetail == null);
        taskDetail?.SetLive(live);
    }

    private void StopHistoryOcclusion()
    {
        historyOcclusion?.Dispose();
        historyOcclusion = null;
        historyCovered = false;
    }

    void IHistoryHost.OpenTask(HistoryPageLink link, HistoryTaskQuery? filter)
    {
        if (historyPage is not { IsOpen: true, Slot: HistorySlot.Tasks or HistorySlot.Overview } page || taskDetail != null) return;
        ++overlayRevision;
        returnOffset = paneScroller.VerticalOffset;
        returnFocus = Keyboard.FocusedElement as UIElement;
        returnHeader = (FrameworkElement)headerColumn.Children[0];
        page.SetLive(false);
        taskDetail = new HistoryTaskDetail(Host, link, filter);
        // Detach the form and header together so they leave both input and automation.
        form.Children.Remove(issue);
        paneScroller.Content = new StackPanel { Margin = form.Margin, MaxWidth = WidePageWidth, Children = { issue, taskDetail } };
        paneScroller.ScrollToTop();
        AutomationProperties.SetName(paneScroller, ui.Text("activity.hidden_name"));
        taskDetail.Open();
        UpdateHistoryVisibility();
        taskDetail.FocusBack();
    }

    bool IHistoryHost.Back() => BackFromTask();
    private bool BackFromTask(bool restore = true)
    {
        if (taskDetail is not { } detail) return false;
        int revision = ++overlayRevision;
        taskDetail = null;
        detail.Leave();
        PageAccessibility.Retire(detail);
        var focus = returnFocus;
        var header = returnHeader;
        double offset = returnOffset;
        returnFocus = null; returnHeader = null;
        ((StackPanel)paneScroller.Content).Children.Remove(issue);
        form.Children.Insert(0, issue);
        paneScroller.Content = form;
        AutomationProperties.SetName(paneScroller, paneTitle.Text);
        if (restore && !sourceClosed)
        {
            SetPaneHeader(header ?? defaultHeader);
            UpdateHistoryVisibility();
            paneScroller.ScrollToVerticalOffset(offset);
            _ = Dispatcher.InvokeAsync(() =>
            {
                if (sourceClosed || revision != overlayRevision || taskDetail != null) return;
                if (focus is { IsVisible: true, IsEnabled: true, Focusable: true } && IsActive) focus.Focus();
                paneScroller.ScrollToVerticalOffset(offset);
            }, DispatcherPriority.Loaded);
        }
        return true;
    }
}
