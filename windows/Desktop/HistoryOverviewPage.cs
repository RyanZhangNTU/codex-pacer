using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Input;
using static CodexPacer.Windows.HistoryControls;

namespace CodexPacer.Windows;

internal sealed partial class HistoryOverviewPage : HistoryPage
{
    private const string Prefix = "settings.history.overview.";
    private UiText Ui => Host.Ui;
    private HistoryTaskTable table = null!;
    private readonly Button refresh = new();
    private readonly StackPanel running = new(), endings = new();
    private readonly TextBlock count = Text("", 12, true);
    private readonly Border todayBody = new() { MinHeight = 40 };
    private readonly TodayLayout figures = new();
    private readonly Dictionary<string, TextBlock> metrics = [];
    private readonly WrapPanel shares = new();
    private Button stats = null!;
    private FrameworkElement quotaUsed = null!, endedLabel = null!;
    private readonly Dictionary<string, TaskRowView> tasks = [], finished = [];
    private readonly List<Cells> headings = [];
    private readonly Stopwatch elapsed = new();
    private FrameworkElement today = null!, inProgress = null!, ended = null!, noTasks = null!, tasksCard = null!;
    private Button allTasks = null!;
    private HistoryToday? totals;
    private bool narrow, appeared, again, explicitRead, scheduled, connected;
    private string? tag;
    private long engineTime;
    private int generation;
    private CancellationTokenSource? lifetime;
    private CancellationTokenSource? active;
    private Task? reading;
    private EngineSnapshot? snapshot;

    internal HistoryOverviewPage(IHistoryHost host) : base(host, HistorySlot.Overview)
    {
        AutomationProperties.SetAutomationId(this, "settings.history.overview");
        AutomationProperties.SetName(this, Ui.Text("main.pane.overview"));
        if (host.Owner is SettingsWindow window) Children.Insert(0, window.OverviewBanners());
    }

    protected override void OnOpen()
    {
        table = new(Format);
        var title = Text(Ui.Text("main.pane.overview"), 22, weight: FontWeights.Bold);
        AutomationProperties.SetHeadingLevel(title, AutomationHeadingLevel.Level1);
        var glyph = Glyph("arrow.clockwise", 13);
        glyph.SetResourceReference(IconGlyph.InkProperty, "SettingsPrimary");
        refresh.Content = glyph;
        refresh.ContentTemplate = null;
        refresh.Width = 34;
        refresh.Height = 24;
        refresh.Padding = new(0);
        Identify(refresh, "refresh", Ui.Text("common.refresh"));
        refresh.Click += async (_, _) =>
        {
            if (!IsOpen || Host.Busy) return;
            try { await Host.Send("refresh", new { discover = true }); }
            catch (Exception e) when (Recoverable(e)) { if (IsOpen) Host.ShowIssue("windows.connection.refresh_failed"); }
        };
        SetHeader(Row(8, 0, title, refresh));

        stats = Plain("today.open", Labels.Text("today"), () => _ = Host.OpenPane("stats"));
        stats.Content = todayBody;
        stats.Padding = new(15, 13, 15, 13);
        quotaUsed = Number(Ui.Text("overview.quota_used"), shares);
        foreach (string key in new[] { "tokens", "value", "time", "hit" })
        {
            var number = metrics[key] = Value("");
            figures.Children.Add(Number(Labels.Text(key), number));
        }
        today = Section("today", Labels.Text("today"), Surface(RowHighlight(stats)), () => _ = Host.OpenPane("stats"),
            help: Ui.Text("main.quota.trend"));
        today.Visibility = Visibility.Collapsed;
        noTasks = Text(Ui.Text("activity.no_tasks"), 12.5, true);
        noTasks.Margin = new(4, 0, 4, 0);
        tasksCard = Surface(running);
        inProgress = Section("running", Ui.Text("main.overview.running"), Stack(0, noTasks, tasksCard), columns: true);
        inProgress.Visibility = Visibility.Collapsed;
        endings.Margin = new(0, 2, 0, 2);
        ended = Section("ended", Ui.Text("overview.ended"), Surface(endings), () => { if (connected) _ = Host.OpenTasks(new()); },
            columns: true, help: Ui.Text("overview.all_tasks"));
        ended.Visibility = Visibility.Collapsed;
        BuildQuota();
        // Snapshot cards stay available even when History cannot be read.
        Children.Add(Stack(0, noServices, today, inProgress, quota, ended));
        snapshot = Host.Snapshot;
        RefreshServices();
    }

    private StackPanel Section(string part, string name, FrameworkElement content, Action? open = null, bool columns = false, string? help = null)
    {
        var label = Text(name, 12, true, FontWeights.SemiBold);
        FrameworkElement title = label;
        if (open != null)
        {
            var button = Plain(part + ".title", name, open);
            button.Content = Row(4, 0, label, Glyph("chevron.right", 12));
            button.Height = 20;
            if (help != null) AutomationProperties.SetHelpText(button, help);
            title = button;
            if (part == "ended")
            {
                allTasks = button;
                endedLabel = Text(name, 12, true, FontWeights.SemiBold);
                AutomationProperties.SetHeadingLevel(endedLabel, AutomationHeadingLevel.Level2);
                AutomationProperties.SetHeadingLevel(allTasks, AutomationHeadingLevel.Level2);
                title = new Grid { Children = { allTasks, endedLabel } };
            }
        }
        else Identify(label, part + ".title", name);
        AutomationProperties.SetHeadingLevel(title, AutomationHeadingLevel.Level2);
        var parts = new List<FrameworkElement> { title };
        Border? info = null;
        if (columns)
        {
            var text = Ui.Text("overview.value.help") + "\n" + Ui.Text("overview.quota_used.help");
            if (part == "running") text = Ui.Text("overview.turn.help") + "\n" + text;
            info = SettingsWindow.InfoBox(text);
            info.Margin = new(4, 0, 4, 0);
            parts.Add(SettingsWindow.InfoButton(Ui, name, info, Prefix + part));
        }
        int flexible = parts.Count;
        parts.Add(part == "running" ? count : new Border());
        if (columns)
        {
            var cells = new Cells(this, part == "ended", header: true);
            headings.Add(cells);
            cells.Margin = new(0, 0, HistoryTaskTable.Inset + HistoryTaskTable.Button - 4, 0);
            parts.Add(cells);
        }
        var header = Row(6, flexible, parts.ToArray());
        header.Margin = new(4, 0, 4, 0);
        header.MinHeight = 18;
        var result = info == null ? Stack(8, header, content) : Stack(8, header, info, content);
        result.Margin = new(0, 0, 0, 22);
        Identify(result, part, name);
        return result;
    }

    private static void Identify(DependencyObject element, string part, string name)
    {
        AutomationProperties.SetAutomationId(element, Prefix + part);
        AutomationProperties.SetName(element, name);
    }

    private Button Plain(string part, string name, Action click)
    {
        var button = new Button { Height = double.NaN, Padding = new(0), ContentTemplate = null };
        button.SetResourceReference(StyleProperty, "SettingsSidebarButton");
        Identify(button, part, name);
        button.Click += (_, _) => { if (IsOpen && button.IsEnabled) click(); };
        return button;
    }

    // Reuse the controls in place, including those following an insertion.
    private static void ArrangeItems(Panel parent, IReadOnlyList<FrameworkElement> items)
    {
        if (parent.Children.Count == items.Count && parent.Children.Cast<FrameworkElement>().SequenceEqual(items)) return;
        var focus = parent.IsKeyboardFocusWithin ? Keyboard.FocusedElement as UIElement : null;
        var keep = items.ToHashSet();
        for (int i = parent.Children.Count - 1; i >= 0; --i)
        {
            var child = (FrameworkElement)parent.Children[i];
            if (keep.Contains(child)) continue;
            PageAccessibility.Retire(child);
            parent.Children.RemoveAt(i);
        }
        for (int i = 0; i < items.Count; ++i)
        {
            var child = items[i];
            if (i < parent.Children.Count && parent.Children[i] == child) continue;
            if (child.Parent == parent) parent.Children.Remove(child);
            parent.Children.Insert(i, child);
        }
        if (focus is { IsKeyboardFocused: false, IsVisible: true, IsEnabled: true } && focus.IsDescendantOf(parent))
            focus.Focus();
    }

    protected override Task Load() => !Live && appeared ? Task.CompletedTask : Request(false);

    private Task Request(bool quiet)
    {
        if (reading is { IsCompleted: false })
        {
            again = true;
            explicitRead |= !quiet;
            return reading;
        }
        return reading = ReadPending(quiet, generation);
    }

    private async Task ReadPending(bool quiet, int ticket)
    {
        do
        {
            again = explicitRead = false;
            using var request = new CancellationTokenSource();
            active = request;
            async Task<HistoryOverviewReply> Query(HistoryClient client, CancellationToken cancellation)
            {
                using var linked = CancellationTokenSource.CreateLinkedTokenSource(cancellation, request.Token);
                try { return await client.OverviewAsync(tag, linked.Token); }
                catch (OperationCanceledException) when (request.IsCancellationRequested) { throw new HistoryException("historyCancelled"); }
            }
            void Publish(HistoryOverviewReply reply)
            {
                if (request.IsCancellationRequested || ticket != generation || reply.Unchanged) return;
                tag = reply.Tag;
                engineTime = reply.Now;
                elapsed.Restart();
                Show(reply);
            }
            if (quiet && tag == null)
            {
                // Keep the first read's Retry until a background look succeeds.
                HistoryOverviewReply? recovered = null;
                await Lookup(Query, reply => recovered = reply);
                if (recovered is { Unchanged: false } result && !request.IsCancellationRequested && ticket == generation)
                    await Read((_, _) => Task.FromResult(result), Publish, quiet: true);
            }
            else await Read(Query, Publish, quiet);
            if (active == request) active = null;
            quiet = !explicitRead;
        } while (IsOpen && Live && ticket == generation && again);
    }

    internal override void SnapshotChanged(EngineSnapshot? value)
    {
        if (!IsOpen) return;
        RefreshServices();
        if (ReferenceEquals(snapshot, value)) return;
        snapshot = value;
        if (!Live || lifetime == null) return;
        if (reading is { IsCompleted: false }) again = true;
        else if (!scheduled) _ = AfterSnapshot(lifetime.Token);
    }

    private async Task AfterSnapshot(CancellationToken token)
    {
        scheduled = true;
        try { await Task.Delay(100, token); }
        catch (OperationCanceledException) { return; }
        if (token.IsCancellationRequested) return;
        scheduled = false;
        await Request(true);
    }

    protected override void OnLiveChanged(bool live)
    {
        if (!live) Stop();
        else
        {
            lifetime = new();
            if (appeared) _ = Request(tag != null);
            appeared = true;
            _ = Poll(lifetime.Token);
            _ = Tick(lifetime.Token);
        }
        foreach (var row in tasks.Values.Concat(finished.Values)) row.Motion();
    }

    private async Task Poll(CancellationToken token)
    {
        try
        {
            while (true)
            {
                await Task.Delay(2000, token);
                if (!token.IsCancellationRequested && !scheduled && reading is not { IsCompleted: false })
                    await Request(true);
            }
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
    }

    private long Now => engineTime + elapsed.ElapsedMilliseconds;
    internal static int UntilTick(long now) => 1000 - (int)(now % 1000);
    private async Task Tick(CancellationToken token)
    {
        try
        {
            while (!token.IsCancellationRequested)
            {
                long now = Now;
                foreach (var row in tasks.Values) row.Advance(now);
                await Task.Delay(UntilTick(now), token);
            }
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
    }

    private void Stop()
    {
        active?.Cancel();
        lifetime?.Cancel();
        lifetime?.Dispose();
        lifetime = null;
        scheduled = again = explicitRead = false;
    }

    protected override void OnLeave()
    {
        ++generation;
        Stop();
    }

    protected override void OnSourcesChanged()
    {
        ++generation;
        Stop();
        reading = null;
        tag = null;
        totals = null;
        todayBody.Child = null;
        elapsed.Reset();
        ArrangeItems(running, []);
        ArrangeItems(endings, []);
        tasks.Clear();
        finished.Clear();
        today.Visibility = inProgress.Visibility = ended.Visibility = Visibility.Collapsed;
        snapshot = Host.Snapshot;
        RefreshServices();
        if (Live)
        {
            lifetime = new();
            _ = Poll(lifetime.Token);
            _ = Tick(lifetime.Token);
        }
    }

    private void Show(HistoryOverviewReply reply)
    {
        connected = reply.Connected;
        today.Visibility = reply.Connected ? Visibility.Visible : Visibility.Collapsed;
        ShowToday(reply.Connected ? reply.Today : null);
        inProgress.Visibility = Visibility.Visible;
        count.Text = reply.Active > 0 ? Format.Count(reply.Active) : "";
        headings[0].Visibility = reply.Active > 0 ? Visibility.Visible : Visibility.Collapsed;
        noTasks.Visibility = reply.Cards.Length == 0 ? Visibility.Visible : Visibility.Collapsed;
        tasksCard.Visibility = reply.Cards.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
        UpdateTable(running, tasks, reply.Cards, c => c.Id, (row, item, i) => row.Update(item, i));
        UpdateTable(endings, finished, reply.Endings, c => c.Id, (row, item, i) => row.Update(item, i));
        ended.Visibility = reply.Endings.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
        allTasks.Visibility = reply.Connected ? Visibility.Visible : Visibility.Collapsed;
        endedLabel.Visibility = reply.Connected ? Visibility.Collapsed : Visibility.Visible;
    }

    protected override Size MeasureOverride(Size constraint)
    {
        bool next = !HistoryTaskTable.Running(constraint.Width).Contains(HistoryColumn.Tokens);
        if (next != narrow)
        {
            narrow = next;
            foreach (var cells in headings) cells.Fit();
            foreach (var row in tasks.Values.Concat(finished.Values)) row.Fit();
        }
        return base.MeasureOverride(constraint);
    }

    private void ShowToday(HistoryToday? next)
    {
        if (next == null)
        {
            totals = null;
            todayBody.Child = null;
            AutomationProperties.SetHelpText(stats, "");
            return;
        }
        if (totals != null && totals.Usage == next.Usage && totals.Quota.SequenceEqual(next.Quota)) return;
        var used = next.Usage.Tokens.Total > 0 ? next.Usage : null;
        var spoken = new List<string>();
        void Metric(string key, string value)
        {
            var number = metrics[key];
            string name = Labels.Text(key) + " " + value;
            spoken.Add(name);
            if (number.Text == value) return;
            number.Text = value;
            Identify(number, "today." + key, name);
        }
        Metric("tokens", Format.Tokens(used?.Tokens.Total));
        Metric("value", Format.Dollars(used?.ApiDollars));
        if (next.Quota.Length == 0)
        {
            if (quotaUsed.Parent != null) figures.Children.Remove(quotaUsed);
        }
        else
        {
            if (quotaUsed.Parent == null) figures.Children.Insert(2, quotaUsed);
            spoken.Add(Ui.Text("overview.quota_used"));
            if (totals == null || !totals.Quota.SequenceEqual(next.Quota))
            {
                shares.Children.Clear();
                var order = Host.ProviderOrder.ToList();
                int Rank(HistoryTodayQuota item)
                {
                    int index = order.IndexOf(item.Provider);
                    return index < 0 ? int.MaxValue : index;
                }
                // Of a service's quotas, the one used most.
                foreach (var share in next.Quota.GroupBy(q => q.Provider).Select(own => own.MaxBy(q => q.Percent)!).OrderBy(Rank))
                {
                    string percent = Format.Percent(share.Percent);
                    var pair = Row(4, 1, ProviderIcon.Create(share.Provider, 14), Value(percent));
                    if (shares.Children.Count != 0) pair.Margin = new(10, 0, 0, 0);
                    Identify(pair, "today.quota." + share.Provider, (share.Name ?? Host.ProviderName(share.Provider)) + " " + percent);
                    shares.Children.Add(pair);
                }
            }
            foreach (UIElement pair in shares.Children) spoken.Add(AutomationProperties.GetName(pair));
        }
        Metric("time", next.Usage.RunningMS > 0 ? Format.Duration(next.Usage.RunningMS) : "—");
        Metric("hit", Format.Percent(used?.Tokens.HitPercent));
        totals = next;
        if (todayBody.Child == null) todayBody.Child = figures;
        AutomationProperties.SetHelpText(stats, string.Join(", ", spoken));
    }

    private sealed class TodayLayout : Panel
    {
        private readonly List<Rect> frames = [];
        protected override Size MeasureOverride(Size availableSize)
        {
            double width = double.IsFinite(availableSize.Width) ? availableSize.Width : 900;
            double top = 0;
            frames.Clear();
            foreach (UIElement item in Children) item.Measure(new(width, double.PositiveInfinity));
            for (int i = 0; i < Children.Count;)
            {
                double total = 0, height = 0;
                int start = i;
                while (i < Children.Count)
                {
                    var size = Children[i].DesiredSize;
                    if (i > start && total + size.Width + 12 * (i - start) > width) break;
                    total += size.Width;
                    height = Math.Max(height, size.Height);
                    ++i;
                }
                double x = 0, gap = (width - total) / Math.Max(1, i - start - 1);
                for (int j = start; j < i; j++)
                {
                    var size = Children[j].DesiredSize;
                    frames.Add(new(new Point(x, top), size));
                    x += size.Width + gap;
                }
                top += height + (i == Children.Count ? 0 : 10);
            }
            return new(width, top);
        }
        protected override Size ArrangeOverride(Size finalSize)
        {
            for (int i = 0; i < Children.Count; i++) Children[i].Arrange(frames[i]);
            return finalSize;
        }
    }
}
