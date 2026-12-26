using System;
using System.Collections.Generic;
using System.IO;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Shapes;

namespace CodexPacer.Windows;

internal interface IHistoryHost
{
    UiText Ui { get; }
    HistoryClient? Client { get; }
    HistoryFormat Format { get; }
    EngineSnapshot? Snapshot { get; }
    bool HideProjects { get; }
    bool Busy { get; }
    Window Owner { get; }
    string ProviderName(string id);
    IReadOnlyList<string> ProviderOrder { get; }
    IReadOnlyList<string> EnabledProviders { get; }
    Task Send(string command, object? parameters = null);
    Task OpenTasks(HistoryTaskQuery filter);
    void OpenTask(HistoryPageLink link, HistoryTaskQuery? filter = null);
    bool Back();
    Task OpenQuota(string provider, bool showResets = false);
    Task OpenRecording();
    Task OpenPane(string pane);
    Task OpenChat(string taskId);
    void ShowIssue(string key);
    void SetHeader(HistoryPage page, FrameworkElement element);
    double ScrollOffset { get; set; }
    void ScrollToTop();
}

internal abstract class HistoryPage : StackPanel
{
    protected IHistoryHost Host { get; }
    protected HistoryFormat Format => Host.Format;
    protected HistoryLabels Labels => Format.Labels;
    protected StackPanel Body { get; } = new();
    internal HistorySlot Slot { get; }
    internal bool Live { get; private set; }
    internal bool IsOpen { get; private set; }
    internal bool Reading => pending != null;
    internal Task Work { get; private set; } = Task.CompletedTask;
    internal Task Leaving { get; private set; } = Task.CompletedTask;
    private bool left, loaded, spinning;
    private int generation;
    private CancellationTokenSource? pending, lookups;
    private readonly StackPanel loading;
    private readonly Grid failure;
    private readonly TextBlock note;
    private readonly RotateTransform rotation = new();

    protected HistoryPage(IHistoryHost host, HistorySlot slot)
    {
        Host = host;
        Slot = slot;
        UseLayoutRounding = SnapsToDevicePixels = true;
        string id = "history." + slot.ToString().ToLowerInvariant();
        AutomationProperties.SetAutomationId(this, id);
        Children.Add(Body);

        var ring = new System.Windows.Shapes.Path
        {
            Width = 15, Height = 15, Stretch = Stretch.Uniform, Data = Geometry.Parse("M 7,1 A 6,6 0 1 1 1,7"),
            StrokeThickness = 2, StrokeStartLineCap = PenLineCap.Round, StrokeEndLineCap = PenLineCap.Round,
            RenderTransform = rotation, RenderTransformOrigin = new(.5, .5), Margin = new(0, 0, 8, 0)
        };
        ring.SetResourceReference(Shape.StrokeProperty, "SettingsSecondary");
        loading = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Center,
            Margin = new(0, 16, 0, 16), Visibility = Visibility.Collapsed };
        loading.Children.Add(ring);
        loading.Children.Add(HistoryControls.Note(host.Ui.Text("history.load")));
        AutomationProperties.SetAutomationId(loading, id + ".loading");
        loading.IsVisibleChanged += (_, _) => UpdateMotion();
        Children.Add(loading);

        note = HistoryControls.Note("");
        note.TextWrapping = TextWrapping.Wrap;
        AutomationProperties.SetLiveSetting(note, AutomationLiveSetting.Polite);
        var retry = new Button { Content = host.Ui.Text("connections.retry"), VerticalAlignment = VerticalAlignment.Center };
        AutomationProperties.SetName(retry, host.Ui.Text("connections.retry"));
        AutomationProperties.SetAutomationId(retry, id + ".retry");
        retry.Click += (_, _) => Refresh();
        failure = HistoryControls.Row(10, 0, note, retry);
        failure.Margin = new Thickness(4, 8, 4, 12);
        failure.Visibility = Visibility.Collapsed;
        Children.Add(failure);
    }

    internal void WaitForFormats()
    {
        if (!left && !IsOpen) loading.Visibility = Visibility.Visible;
    }

    internal void Open()
    {
        if (IsOpen || left) return;
        IsOpen = true;
        OnOpen();
        Refresh();
    }

    internal void Refresh()
    {
        if (IsOpen) Work = Load();
    }

    internal void SourcesChanged()
    {
        if (!IsOpen) return;
        CancelRead();
        CancelLookups();
        loaded = false;
        foreach (UIElement item in Body.Children) PageAccessibility.Retire(item);
        Body.Children.Clear();
        OnSourcesChanged();
        Refresh();
    }

    internal virtual void SnapshotChanged(EngineSnapshot? snapshot) { }

    internal void SetLive(bool value)
    {
        value &= IsOpen;
        if (Live == value) return;
        Live = value;
        UpdateMotion();
        OnLiveChanged(value);
    }

    internal void Leave()
    {
        if (left) return;
        left = true;
        if (!IsOpen) { loading.Visibility = Visibility.Collapsed; return; }
        IsOpen = false;
        SetLive(false);
        CancelRead();
        CancelLookups();
        OnLeave();
        if (Host.Client is { } client) Leaving = Release(client);
    }

    protected virtual void OnOpen() { }
    protected virtual void OnSourcesChanged() { }
    protected virtual void OnLiveChanged(bool live) { }
    protected virtual void OnLeave() { }
    protected abstract Task Load();

    protected void SetHeader(FrameworkElement header) => Host.SetHeader(this, header);

    private async Task Release(HistoryClient client)
    {
        try { await client.LeaveAsync(Slot); }
        catch (Exception error) when (Recoverable(error)) { }
    }

    private void CancelRead()
    {
        ++generation;
        var old = pending;
        pending = null;
        old?.Cancel();
    }

    private void CancelLookups()
    {
        lookups?.Cancel();
        lookups = null;
    }

    // Titles, commands and sizes follow what is shown. They neither cancel the
    // page's read nor show a failure, and end when the page or its sources change.
    protected async Task<bool> Lookup<T>(Func<HistoryClient, CancellationToken, Task<T>> query, Action<T> publish)
    {
        if (!IsOpen || Host.Client is not { } client) return false;
        var owner = lookups ??= new CancellationTokenSource();
        T result;
        try { result = await query(client, owner.Token); }
        catch (Exception error) when (Recoverable(error)) { return false; }
        if (!IsOpen || owner.IsCancellationRequested) return false;
        publish(result);
        return true;
    }

    // Only publish inside this callback. A replacement read can win even when
    // the previous operation ignores its token and eventually succeeds.
    protected async Task Read<T>(Func<HistoryClient, CancellationToken, Task<T>> query, Action<T> publish, bool quiet = false)
    {
        if (!IsOpen) return;
        CancelRead();
        int ticket = generation;
        using var request = new CancellationTokenSource();
        pending = request;
        failure.Visibility = Visibility.Collapsed;
        loading.Visibility = loaded || quiet ? Visibility.Collapsed : Visibility.Visible;
        bool Current() => IsOpen && generation == ticket && !request.IsCancellationRequested;
        T result;
        try
        {
            if (Host.Client is not { } client) throw new HistoryException("historyUnavailable");
            result = await query(client, request.Token);
        }
        catch (Exception error) when (Recoverable(error))
        {
            if (Current() && error is not HistoryException { Error: HistoryError.Cancelled } && !quiet)
            {
                note.Text = Labels.Text(error switch
                {
                    HistoryException { Error: HistoryError.Unavailable } when Host.Ui.Has("windows.history.unavailable") => "unavailable",
                    HistoryException { Error: HistoryError.WriteFailed } => "writeFailed",
                    HistoryException { Error: HistoryError.ExportFailed } => "exportFailed",
                    _ => "readFailed"
                });
                AutomationProperties.SetName(note, note.Text);
                failure.Visibility = Visibility.Visible;
            }
            return;
        }
        finally
        {
            if (Current())
            {
                pending = null;
                loading.Visibility = Visibility.Collapsed;
            }
        }
        if (!Current()) return;
        loaded = true;
        publish(result);
    }

    internal static bool Recoverable(Exception error) =>
        error is IOException or InvalidDataException or OperationCanceledException or TimeoutException or InvalidOperationException;

    internal void UpdateMotion()
    {
        bool animate = Live && loading.IsVisible && SystemParameters.ClientAreaAnimation &&
            (TryFindResource(typeof(ISystemAppearanceSource)) as ISystemAppearanceSource)?.Current.Animations != false;
        if (spinning == animate) return;
        spinning = animate;
        rotation.BeginAnimation(RotateTransform.AngleProperty, animate
            ? new DoubleAnimation(0, 360, TimeSpan.FromSeconds(.9)) { RepeatBehavior = RepeatBehavior.Forever } : null);
    }
}
