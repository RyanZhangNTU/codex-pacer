using System;
using System.Linq;
using System.Collections.Generic;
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
    private EngineTaskAlert? alert;
    private EngineTaskRow? alertRow;
    private string? alertNoticeId;
    private EngineAlertPalette? alertPalette;
    private IReadOnlyList<EngineAlertGroup> alertSummary = [];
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
        if (!CanPresentAlert) return;
        var lead = snapshot.Notices.FirstOrDefault(n => n.Alert?.InitialSummary != null);
        if (lead?.Alert is not { InitialSummary: { } groups, AlertAnnouncement: { } announcement } next ||
            snapshot.AlertPalette is not { } palette || (compactPreferences.HideProjects && !next.ProjectsHidden))
        {
            if (alert != null && snapshot.AlertTaskId == alert.TaskId && snapshot.AlertNoticeId == alertNoticeId &&
                snapshot.AlertSummary is { } live && snapshot.AlertAnnouncement is { } full)
            {
                AutomationProperties.SetName(AlertAction, full);
                if (!alertSummary.SequenceEqual(live))
                {
                    bool resize = (live.Count == 0) != (alertSummary.Count == 0);
                    alertSummary = live;
                    UpdateAlertSummary();
                    if (resize) Relayout();
                }
            }
            return;
        }
        bool replacing = alert != null;
        alert = next; alertNoticeId = lead.Id; alertPalette = palette; alertSummary = groups;
        alertRow = snapshot.Presentation?.Rows.FirstOrDefault(row => row.Id == next.TaskId);
        _ = Send("setAlertTask", new { id = next.TaskId });
        collapse.Stop(); CancelHiddenHover();
        ShowAlertContent(next, replacing);
        RefreshSurface();
        AlertAction.IsEnabled = true; AlertAction.Visibility = Visibility.Visible;
        AutomationProperties.SetName(AlertAction, announcement);
        UIElementAutomationPeer.FromElement(this)?.ResetChildrenCache();
        var peer = UIElementAutomationPeer.CreatePeerForElement(AlertAction);
        peer.RaiseNotificationEvent(AutomationNotificationKind.Other, AutomationNotificationProcessing.MostRecent, announcement, "island.alert");
        if (!replacing)
        {
            alertInside = false;
            if (Shell.IsMouseOver) TrackAlertPointer(true);
        }
        else if (alertLanded && !alertInside) ArmAlertDeadline(5);
        Relayout();
        if (demo) firstDemoAlert.TrySetResult();
    }

    private double AlertHeight => alertSummary.Count > 0 ? motion.AlertSummaryHeight : motion.AlertHeight;
    private MotionBounds AlertTargetFrame()
    {
        var screen = screenGeometry?.Invoke().Screen ?? IslandScreen.Read(this, SelectedDisplay.Display).Screen;
        return new(screen.X + (screen.Width - motion.AlertWidth) / 2, screen.Y, motion.AlertWidth, AlertHeight);
    }

    private void UpdateAlertSummary()
    {
        alertView?.SetSummary(alertSummary, ui.Text("island_alert.summary.also"), AlertHeight);
        alertView?.Apply(lastFrame.Alert);
    }

    private void ShowAlertContent(EngineTaskAlert content, bool replacing)
    {
        var previous = alertView;
        ClearAlertViews();
        var next = new TaskAlertView(content, alertPalette!, islandAppearance == "liquidGlassLight", motion.AlertWidth);
        alertView = next;
        if (replacing && previous != null)
        {
            AlertLayers.Children.Add(previous);
            oldAlertFade = Fade(previous, 1, 0, () => AlertLayers.Children.Remove(previous));
            newAlertFade = Fade(next, 0, 1, null);
        }
        AlertLayers.Children.Add(next);
        UpdateAlertSummary();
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
            Canvas.SetLeft(view, (bounds.Width - view.Width) / 2);
            Canvas.SetTop(view, 0);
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
        alertPanelTask = scrollToAlertTask = alert.TaskId;
        pageBeforeAlert = page; scrollBeforeAlert = ExpandedScroll.VerticalOffset;
        int index = rows.ToList().FindIndex(row => row.Id == alertPanelTask);
        if (index >= 0) { page = index / PageSize; panelDirty = true; }
        SetExpanded(true);
    }
    private void DismissAlert(bool layoutNow = true)
    {
        if (alert == null) return;
        alertDeadline.Stop(); alertLanded = alertInside = false;
        _ = Send("setAlertTask", new { id = (string?)null });
        alert = null; alertRow = null; alertNoticeId = null; alertSummary = [];
        AlertAction.IsEnabled = false; AlertAction.Visibility = Visibility.Collapsed;
        UIElementAutomationPeer.FromElement(this)?.ResetChildrenCache();
        if (layoutNow) Relayout();
    }
    private async void OnAlertAction(object sender, RoutedEventArgs args)
    {
        if (alert == null || !CanPresentAlert) return;
        var row = alertRow;
        DismissAlert();
        if (row != null) await OpenFromWindowAsync(row);
    }
    private void ScrollToAlertRow()
    {
        if (scrollToAlertTask == null || currentPage == null) return;
        var row = TaskRowsIn(currentPage).FirstOrDefault(control => ((TaskRowState)control.DataContext).Value.Id == scrollToAlertTask);
        scrollToAlertTask = null;
        row?.BringIntoView();
    }
}
