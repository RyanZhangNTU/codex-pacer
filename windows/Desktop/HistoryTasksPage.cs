using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using Microsoft.Win32;
using static CodexPacer.Windows.HistoryControls;
using static CodexPacer.Windows.TaskParts;

namespace CodexPacer.Windows;

internal sealed partial class HistoryTasksPage : HistoryPage
{
    internal HistoryTaskQuery Filter { get; private set; }
    internal HistoryTasksReply? ListPage { get; private set; }
    private HistoryTaskQuery? displayed;
    private readonly Dictionary<string, string> titles = [];
    private HistoryClient? records;
    private CancellationTokenSource? loop;
    private int offset, listVersion, estimateVersion, sourceVersion;
    private long? lastLookup;
    private bool saving, failed, wasVisible;
    private Button export = null!;
    private TextBlock total = null!, hint = null!;
    private Grid import = null!, error = null!;
    private HistoryControls kit = null!;
    private HistoryTaskTable table = null!;

    internal HistoryTasksPage(IHistoryHost host, HistoryTaskQuery filter) : base(host, HistorySlot.Tasks)
    {
        Filter = filter;
        Identify(this, "tasks");
    }

    protected override void OnOpen()
    {
        if (Host.HideProjects) Filter = Filter with { Project = null, Host = null, Text = null,
            Source = Filter.Source?.Kind == "machine" ? null : Filter.Source };
        kit = new(Format);
        table = new(Format);
        BuildFilters();
        BuildTables();
        records = Host.Client;
        if (records != null)
        {
            records.ImportChanged += ImportChanged;
            Estimate();
        }
    }

    protected override void OnSourcesChanged()
    {
        Stop();
        CloseMenus();
        ClearState();
        OnOpen();
    }

    protected override void OnLeave()
    {
        Stop();
        CloseMenus();
        ClearState();
    }

    private void ClearState()
    {
        ++sourceVersion;
        ++listVersion;
        ++estimateVersion;
        ListPage = null;
        displayed = null;
        titles.Clear();
        cards.Clear();
        offset = 0;
        saving = failed = false;
        lastLookup = null;
        if (records != null)
        {
            records.ImportChanged -= ImportChanged;
            _ = ReleaseEstimate(records);
            records = null;
        }
    }

    private static async Task ReleaseEstimate(HistoryClient client)
    {
        try { await client.LeaveAsync(HistorySlot.Records); }
        catch (Exception ex) when (Recoverable(ex)) { }
    }

    private void Estimate()
    {
        int ticket = ++estimateVersion;
        _ = Lookup((client, token) => client.EstimateAsync(token), reply =>
        {
            if (estimateVersion == ticket) ShowImport(reply.Import);
        });
    }

    private void ImportChanged(HistoryImport update)
    {
        if (!Dispatcher.CheckAccess())
        {
            int source = sourceVersion;
            _ = Dispatcher.InvokeAsync(() => { if (source == sourceVersion) ImportChanged(update); });
            return;
        }
        if (!IsOpen) return;
        ++estimateVersion;
        ShowImport(update);
        if (update.State is "failed" or "stopped") Estimate();
        if (update.State is "done" or "stopped") Refresh();
    }

    private void ShowImport(HistoryImport? update)
    {
        bool available = update is { State: "idle", Started: false };
        hint.Text = available ? Labels.Text("importHint", update!.BytesText) : "";
        Show(import, available);
    }

    internal override void SnapshotChanged(EngineSnapshot? snapshot) => UpdateExport();

    private void UpdateExport() => export.IsEnabled = !saving && !Host.Busy && ListPage != null && displayed == Filter;

    private async Task Save()
    {
        if (!export.IsEnabled) return;
        var dialog = new SaveFileDialog { FileName = "Pacer-History.csv", DefaultExt = ".csv", AddExtension = true,
            Filter = "CSV (*.csv)|*.csv", Title = Labels.Text("export"), OverwritePrompt = true };
        int source = sourceVersion;
        if (dialog.ShowDialog(Host.Owner) == true && sourceVersion == source) await Export(dialog.FileName);
    }

    internal async Task Export(string path)
    {
        if (!IsOpen || !export.IsEnabled || ListPage is not { } page || displayed is not { } query) return;
        int source = sourceVersion;
        saving = true;
        UpdateExport();
        Show(error, false);
        bool saved = await Lookup(async (client, token) =>
        {
            await client.ExportAsync(query, page.Interval, path, token);
            return true;
        }, _ => { });
        if (source != sourceVersion || !IsOpen) return;
        saving = false;
        UpdateExport();
        Show(error, !saved);
    }

    internal void Change(HistoryTaskQuery next)
    {
        if (Host.HideProjects)
            next = next with { Project = null, Host = null, Source = next.Source?.Kind == "machine" ? null : next.Source };
        if (!IsOpen || next == Filter) return;
        if (Filter.Provider != next.Provider)
        {
            bool allowed = next.Provider == null || next.Model == null ||
                ListPage?.ModelsInRange.Contains(new HistoryModelChoice(next.Provider, next.Model)) == true;
            next = next with { Project = null, Host = null, Model = allowed ? next.Model : null };
        }
        if (next.Model != Filter.Model) next = next with { SpeedMode = null };
        Filter = next;
        UpdateFilters();
        UpdateExport();
        PageAt(0);
    }

    internal void PageAt(int start)
    {
        offset = Math.Max(0, start);
        Refresh();
    }

    protected override Task Load()
    {
        if (Filter != displayed || offset != ListPage?.Offset)
        {
            ++listVersion;
            lastLookup = null;
        }
        failed = true;
        return ReadList(false, default);
    }

    private Task ReadList(bool quiet, CancellationToken live)
    {
        var filter = Filter;
        int start = offset;
        string? since = quiet ? ListPage?.Revision : null;
        return Read(async (client, token) =>
        {
            using var linked = CancellationTokenSource.CreateLinkedTokenSource(token, live);
            if (!quiet && start == 0 && !string.IsNullOrEmpty(filter.Text))
                await Task.Delay(180, linked.Token);
            return await client.TasksAsync(filter, start, since, linked.Token).WaitAsync(linked.Token);
        }, reply =>
        {
            if (live.IsCancellationRequested || reply.Unchanged) return;
            failed = false;
            if (reply.SourceDropped) Filter = Filter with { Source = null };
            if (Host.HideProjects) reply = Redact(reply);
            bool samePage = displayed == Filter && ListPage?.Offset == reply.Offset;
            if (ListPage != null && ListPage.Offset != reply.Offset && Live) Host.ScrollToTop();
            ListPage = reply;
            displayed = Filter;
            offset = reply.Offset;
            var rows = reply.Rows.Concat(reply.Running).ToArray();
            foreach (var row in rows)
                if (row.Title != null && row.Task.Origin != "delegated") titles[row.Task.Id] = row.Title;
            total.Text = reply.Count == 0 ? " " :
                HistoryLabels.Fill(Host.Ui.Text(reply.Count == 1 ? "activity.task_count_singular" : "activity.task_count"), reply.Count)
                + (reply.Usage.ApiDollars is double cost ? " · " + Labels.Text("value") + " " + Format.Dollars(cost) : "");
            UpdateFilters();
            UpdateExport();
            UpdateTables();
            Watch();
            if (Host.HideProjects || !rows.Any(r => r.Task.Origin != "delegated" && !titles.ContainsKey(r.Task.Id))) return;
            long now = Environment.TickCount64;
            if (samePage && lastLookup.HasValue && now - lastLookup.Value < 10_000) return;
            lastLookup = now;
            int ticket = ++listVersion;
            _ = Lookup((client, token) => client.TitlesAsync(token), text =>
            {
                if (ticket != listVersion || Host.HideProjects) return;
                foreach (var (id, value) in text.Titles) titles.TryAdd(id, value);
                UpdateTables();
            });
        }, quiet);
    }

    private HistoryTasksReply Redact(HistoryTasksReply reply)
    {
        HistoryRow Strip(HistoryRow row) => new(row.Task with { Project = null, Host = null },
            Places(Host, row.Task, row.Places, ""));
        return reply with { Folders = [], Machines = new Dictionary<string, HistoryMachine>(),
            Rows = reply.Rows.Select(Strip).ToArray(), Running = reply.Running.Select(Strip).ToArray() };
    }

    protected override void OnLiveChanged(bool live)
    {
        foreach (var card in cards.Values)
            foreach (var row in card.Lines.Values) row.Motion();
        if (!live) { Stop(); return; }
        Watch();
        if (wasVisible) _ = Poll();
        wasVisible = true;
    }

    private void Watch()
    {
        if (!Live || ListPage?.Running.Length is not > 0) { Stop(); return; }
        if (loop != null) return;
        loop = new();
        _ = Loop(loop.Token);
    }

    private void Stop()
    {
        loop?.Cancel();
        loop?.Dispose();
        loop = null;
    }

    private async Task Loop(CancellationToken token)
    {
        try
        {
            while (!token.IsCancellationRequested)
            {
                await Task.Delay(4000, token);
                if (!token.IsCancellationRequested) _ = Poll();
            }
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
    }

    internal Task Poll() => Live && !failed && !Reading && loop != null
        ? ReadList(true, loop.Token) : Task.CompletedTask;
}
