using System;
using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Automation.Peers;
using System.Windows.Controls;
using System.Windows.Media.Animation;
using System.Windows.Threading;

namespace CodexPacer.Windows;

public partial class IslandWindow
{
    private TaskAlert? alert;
    private TaskAlertView? alertView;
    private readonly DispatcherTimer alertDeadline = new();
    private AnimationLease? oldAlertFade, newAlertFade;
    private bool alertInside, alertLanded;
    private string? alertPanelTask, scrollToAlertTask;
    private int pageBeforeAlert;
    private double scrollBeforeAlert;
    internal bool HoldsDemoAlert { get; init; }
    internal bool ShowingAlert => alert != null;
    private bool CanPresentAlert => compactPreferences.IslandAlertPopups && !expanded && !pinned && !updateInputSuspended &&
        !presentationStopped && presence.Present && IsVisible && !FullscreenSuppressed && move == null && displayedPlacement == null;
    private readonly TaskCompletionSource firstDemoAlert = new(TaskCreationOptions.RunContinuationsAsynchronously);
    internal Task WaitForDemoAlertAsync() => firstDemoAlert.Task.WaitAsync(TimeSpan.FromSeconds(15));

    private void PresentTaskAlerts(EngineSnapshot snapshot)
    {
        if (!CanPresentAlert || snapshot.Notices.Count == 0) return;
        var arrivals = snapshot.Notices.Select(n => TaskAlertItem.Resolve(n, snapshot, ui)).OfType<TaskAlertItem>().ToArray();
        if (arrivals.Length == 0) return;
        bool replacing = alert != null;
        alert = new(alert, arrivals, ui);
        collapse.Stop(); CancelHiddenHover();
        ShowAlertContent(alert, replacing);
        AlertAction.IsEnabled = true; AlertAction.Visibility = Visibility.Visible;
        AutomationProperties.SetName(AlertAction, alert.Announcement);
        UIElementAutomationPeer.FromElement(this)?.ResetChildrenCache();
        var peer = UIElementAutomationPeer.CreatePeerForElement(AlertAction);
        peer.RaiseNotificationEvent(AutomationNotificationKind.Other, AutomationNotificationProcessing.MostRecent, alert.Announcement, "island.alert");
        if (!replacing)
        {
            alertInside = false;
            if (Shell.IsMouseOver) TrackAlertPointer(true);
        }
        else if (alertLanded && !alertInside) ArmAlertDeadline(5);
        Relayout();
        if (demo) firstDemoAlert.TrySetResult();
    }

    private void ShowAlertContent(TaskAlert content, bool replacing)
    {
        var previous = alertView;
        ClearAlertViews();
        var next = new TaskAlertView(content, islandAppearance == "liquidGlassLight");
        alertView = next;
        if (replacing && previous != null)
        {
            AlertLayers.Children.Add(previous);
            oldAlertFade = Fade(previous, 1, 0, () => AlertLayers.Children.Remove(previous));
            newAlertFade = Fade(next, 0, 1, null);
        }
        AlertLayers.Children.Add(next);
        next.Apply(lastFrame.Alert);
        PositionAlertLayers(lastFrame.Drawing);

        static AnimationLease Fade(TaskAlertView view, double from, double to, Action? done) =>
            new(new DoubleAnimation(from, to, TimeSpan.FromSeconds(.15)) { EasingFunction = new SineEase { EasingMode = EasingMode.EaseInOut } },
                clock => view.ApplyAnimationClock(OpacityProperty, clock), done);
    }
    private void ClearAlertViews()
    {
        oldAlertFade?.Dispose(); newAlertFade?.Dispose(); oldAlertFade = newAlertFade = null;
        AlertLayers.Children.Clear(); alertView = null;
    }
    private void PositionAlertLayers(MotionBounds bounds)
    {
        foreach (TaskAlertView view in AlertLayers.Children)
        {
            Canvas.SetLeft(view, (bounds.Width - TaskAlertView.ShellWidth) / 2);
            Canvas.SetTop(view, bounds.Height - TaskAlertView.ShellHeight);
        }
    }
    private void ApplyAlertFrame(MotionFrame frame)
    {
        if (frame.Alert.HasAlert && alertView != null)
        {
            PositionAlertLayers(frame.Drawing);
            foreach (TaskAlertView view in AlertLayers.Children) view.Apply(frame.Alert);
            if (ShowingAlert && !alertLanded && frame.Alert.DidLand)
            {
                alertLanded = true;
                if (!alertInside && !alertDeadline.IsEnabled) ArmAlertDeadline(5);
            }
        }
        else if (!ShowingAlert && alertView != null) ClearAlertViews();
    }

    private void TrackAlertPointer(bool inside)
    {
        if (alertInside == inside) return;
        alertInside = inside;
        ArmAlertDeadline(inside ? .4 : 1.5);
    }
    private void ArmAlertDeadline(double seconds)
    {
        alertDeadline.Stop();
        if (!alertInside && demo && HoldsDemoAlert) return;
        alertDeadline.Interval = TimeSpan.FromSeconds(seconds); alertDeadline.Start();
    }
    private void AlertDeadlineElapsed(object? sender, EventArgs args)
    {
        alertDeadline.Stop();
        if (alert == null) return;
        if (!alertInside || !CanPresentAlert) { DismissAlert(); return; }
        alertPanelTask = scrollToAlertTask = alert.Latest.Row.Id;
        pageBeforeAlert = page; scrollBeforeAlert = ExpandedScroll.VerticalOffset;
        int index = rows.ToList().FindIndex(row => row.Id == alertPanelTask);
        if (index >= 0) { page = index / PageSize; panelDirty = true; }
        SetExpanded(true);
    }
    private void DismissAlert(bool layoutNow = true)
    {
        if (alert == null) return;
        alertDeadline.Stop(); alertLanded = alertInside = false;
        alert = null; AlertAction.IsEnabled = false; AlertAction.Visibility = Visibility.Collapsed;
        UIElementAutomationPeer.FromElement(this)?.ResetChildrenCache();
        if (layoutNow) Relayout();
    }
    private async void OnAlertAction(object sender, RoutedEventArgs args)
    {
        if (alert == null || !CanPresentAlert) return;
        var row = alert.Latest.Row;
        DismissAlert();
        await OpenFromWindowAsync(row);
    }
    private void ScrollToAlertRow()
    {
        if (scrollToAlertTask == null || currentPage == null) return;
        var row = TaskRowsIn(currentPage).FirstOrDefault(control => ((TaskRowState)control.DataContext).Value.Id == scrollToAlertTask);
        scrollToAlertTask = null;
        row?.BringIntoView();
    }
}
