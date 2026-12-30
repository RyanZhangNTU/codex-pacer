using System;
using System.Linq;
using System.Collections.Generic;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Automation.Peers;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media.Animation;
using System.Windows.Threading;

namespace CodexPacer.Windows;

public partial class IslandWindow
{
    private readonly TaskAlertSounds taskAlertSounds;
    private void PlayTaskAlertSound() => taskAlertSounds.PlayAlert(compactPreferences.TaskAlertSoundName);

    private EngineTaskAlert? alert;
    private EngineTaskRow? alertRow;
    private string? alertNoticeId;
    private EngineAlertPalette? alertPalette;
    private IReadOnlyList<EngineAlertGroup> alertSummary = [];
    private TaskAlertView? alertView;
    private readonly DispatcherTimer alertDeadline = new();
    internal Action<DispatcherTimer>? AlertDeadlineStarting { get; init; }
    private AnimationLease? oldAlertFade, newAlertFade;
    private bool alertInside, alertLanded;
    private string? scrollToAlertTask;
    private int? pageBeforeAlert;
    private double scrollBeforeAlert;
    // Keep the placement through the outgoing face's last frame.
    private AlertPlacement alertPlacement;
    private MotionBounds alertWorkArea;
    private MotionBounds? alertHoverBounds;
    private (EngineNotice Notice, EngineAlertPalette Palette)? moveAlert;
    internal bool HoldsDemoAlert { get; init; }
    internal bool ShowingAlert => alert != null;
    private bool AlertsEnabled => compactPreferences.IslandAlertPopups && !expanded && !pinned && !updateInputSuspended &&
        !presentationStopped && presence.Present;
    private bool CanReceiveAlert => AlertsEnabled &&
        (InTaskbarMode ? compactPreferences.ShowInFullscreen || !FullscreenOnTarget : IsVisible && !FullscreenSuppressed);
    private bool CanPresentAlert => CanReceiveAlert && move == null && displayedPlacement == null;
    private readonly TaskCompletionSource firstDemoAlert = new(TaskCreationOptions.RunContinuationsAsynchronously);
    internal Task WaitForDemoAlertAsync() => firstDemoAlert.Task.WaitAsync(TimeSpan.FromSeconds(15));

    private void PresentTaskAlerts(EngineSnapshot snapshot)
    {
        if (!AlertsEnabled) return;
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
        // A fullscreen app may cover the old display or the new one.
        if (FollowsPointer && !DisplayHeld && (IsVisible || FullscreenSuppressed) && displays.Current.Count > 1)
        {
            var previous = pointerDisplay;
            FollowPointer();
            if (pointerDisplay != previous && !compactPreferences.ShowInFullscreen) occlusion?.CheckWindows();
        }
        if (!CanReceiveAlert) return;
        if (move != null || displayedPlacement != null)
        {
            moveAlert = (lead, palette);
            return;
        }
        moveAlert = null;
        if (InTaskbarMode)
        {
            CancelTaskbarPreparation();
            taskbarAlertAnchor = ReadTaskbarAnchor();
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
        void Announce() => UIElementAutomationPeer.CreatePeerForElement(AlertAction)
            .RaiseNotificationEvent(AutomationNotificationKind.Other, AutomationNotificationProcessing.MostRecent, announcement, "island.alert");
        if (!InTaskbarMode) Announce();
        if (!replacing)
        {
            alertInside = false;
            if (Shell.IsMouseOver) TrackAlertPointer(true);
        }
        else if (alertLanded && !alertInside) ArmAlertDeadline(5);
        Relayout();
        if (InTaskbarMode && ShowingAlert) Announce();
        if (demo) firstDemoAlert.TrySetResult();
    }

    private void ResumeMoveAlert()
    {
        if (moveAlert == null) return;
        // Capture release, preference changes and display layout finish before the alert opens.
        Dispatcher.BeginInvoke(() =>
        {
            if (move != null || displayedPlacement != null || moveAlert is not { } pending) return;
            moveAlert = null;
            if (!CanReceiveAlert || latest is not { } snapshot || pending.Notice.Alert is not { } item) return;
            var row = snapshot.Presentation?.Rows.FirstOrDefault(r => r.Id == item.TaskId);
            var task = snapshot.Tasks.FirstOrDefault(t => t.Id == item.TaskId);
            if (row == null || row.ParentID != null || task?.ParentThreadId != null) return;
            // A group's row can still say "running" after its primary task finishes.
            bool eligible = pending.Notice.Kind == "waitingForInput" && pending.Notice.Id.StartsWith("request:", StringComparison.Ordinal)
                ? snapshot.Requests.Any(r => r.ActivityId == row.Id && pending.Notice.Id == "request:" + r.Id)
                : (task?.Phase ?? row.Phase) == pending.Notice.Kind;
            if (eligible) PresentTaskAlerts(snapshot with { Notices = [pending.Notice], AlertPalette = pending.Palette });
        }, DispatcherPriority.ContextIdle);
    }

    private double AlertHeight => alertSummary.Count > 0 ? motion.AlertSummaryHeight : motion.AlertHeight;

    private void UpdateAlertSummary()
    {
        alertView?.SetSummary(alertSummary, ui.Text("island_alert.summary.also"), AlertHeight);
        alertView?.Apply(lastFrame.Alert);
    }

    private void ShowAlertContent(EngineTaskAlert content, bool replacing)
    {
        var previous = alertView;
        ClearAlertViews();
        var next = new TaskAlertView(InTaskbarMode && content.Layout == "wings" ? content with { Layout = "centered" } : content,
            alertPalette!, islandAppearance == "liquidGlassLight", motion.AlertWidth);
        alertView = next;
        if (replacing && previous != null && (!InTaskbarMode || AnimationsEnabled))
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
            if (alertPlacement.Frame.Width > 0) view.Width = alertPlacement.Frame.Width;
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
        if (InTaskbarMode)
        {
            if (inside) alertDeadline.Stop();
            else ArmAlertDeadline(1.5);
            return;
        }
        ArmAlertDeadline(inside ? .4 : 1.5);
    }
    private void ArmAlertDeadline(double seconds)
    {
        alertDeadline.Stop();
        if (!alertInside && demo && HoldsDemoAlert) return;
        alertDeadline.Interval = TimeSpan.FromSeconds(seconds);
        AlertDeadlineStarting?.Invoke(alertDeadline);
        alertDeadline.Start();
    }
    private void AlertDeadlineElapsed(object? sender, EventArgs args)
    {
        alertDeadline.Stop();
        if (alert == null) return;
        if (InTaskbarMode) { if (!alertInside) DismissAlert(); return; }
        if (!alertInside || !CanPresentAlert) { DismissAlert(); return; }
        scrollToAlertTask = alert.TaskId;
        pageBeforeAlert = page; scrollBeforeAlert = ExpandedScroll.VerticalOffset;
        int index = rows.ToList().FindIndex(row => row.Id == scrollToAlertTask);
        if (index >= 0) { page = index / PageSize; panelDirty = true; }
        // The panel can open away from the pointer. Keep the departing face under
        // it so the next real mouse leave still reaches this layered window.
        alertHoverBounds = lastFrame.Drawing;
        AlertHoverArea.Width = lastFrame.Drawing.Width; AlertHoverArea.Height = lastFrame.Drawing.Height;
        AlertHoverArea.CornerRadius = Shell.CornerRadius;
        AlertHoverOffset.X = lastFrame.Drawing.X - Left; AlertHoverOffset.Y = lastFrame.Drawing.Y - Top;
        AlertHoverArea.Visibility = Visibility.Visible;
        Shell.MouseMove += OnAlertPanelMouseMove;
        SetExpanded(true);
    }
    private void OnAlertPanelMouseMove(object sender, MouseEventArgs e)
    {
        if (!AlertHoverArea.IsArrangeValid || new Rect(AlertHoverArea.RenderSize).Contains(e.GetPosition(AlertHoverArea))) return;
        collapse.Stop();
        ClearAlertHoverArea();
    }
    private void ClearAlertHoverArea()
    {
        if (alertHoverBounds == null) return;
        alertHoverBounds = null;
        Shell.MouseMove -= OnAlertPanelMouseMove;
        AlertHoverArea.Visibility = Visibility.Collapsed;
    }
    private void DismissAlert(bool layoutNow = true)
    {
        moveAlert = null;
        if (alert == null) return;
        alertDeadline.Stop(); alertLanded = alertInside = false;
        _ = Send("setAlertTask", new { id = (string?)null });
        alert = null; alertRow = null; alertNoticeId = null; alertSummary = [];
        if (InTaskbarMode) taskbarAlertAnchor = null;
        AlertAction.IsEnabled = false; AlertAction.Visibility = Visibility.Collapsed;
        UIElementAutomationPeer.FromElement(this)?.ResetChildrenCache();
        if (layoutNow) { Relayout(); FollowPointer(); }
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
