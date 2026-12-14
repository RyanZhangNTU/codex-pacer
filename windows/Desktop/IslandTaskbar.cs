using System;
using System.Linq;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Threading;

namespace CodexPacer.Windows;

public partial class IslandWindow
{
    private bool InTaskbarMode => compactPreferences.TaskbarMode;
    private TaskbarAnchor? taskbarPanelAnchor, taskbarAlertAnchor;
    private ScreenRectangle taskbarMonitor;
    private uint taskbarPanelUid;
    private long? taskbarDeactivationClose;
    private (TaskbarAnchor Anchor, MotionRest Face, MotionBounds Pixels, double Width)? taskbarCanvas;
    private readonly record struct TaskbarMotion(double From, double To, TimeSpan Duration, double RequestedAt, double? Start,
        TimeSpan FrameInterval, int NormalIntervals = 0, TimeSpan Elapsed = default);
    private const double TaskbarStartTimeout = .120;
    private TaskbarMotion? taskbarMotion;
    private TimeSpan? taskbarLastRender;
    private bool taskbarRenderCallback;
    private double taskbarProgress;
    private bool replacingTaskbarFace, taskbarAnchorRefreshPending;
    private TaskbarAnchor? taskbarPrimaryAnchor;
    private bool taskbarPreparationNeeded;
    private int taskbarPreparationFrames;
    private TimeSpan? taskbarPreparationLastFrame;
    private TimeSpan taskbarPreparationMinInterval;
    private IntPtr taskbarPreparationWindow;
    private DispatcherOperation? taskbarPreparationOperation;
    private (TaskbarAnchor Anchor, double Width, double Height)? taskbarPreparedSize;
    private (bool Expanded, bool Pinned, IntPtr? Foreground) islandBeforeTaskbar;
    private TaskbarAnchor? ActiveTaskbarAnchor => expanded ? taskbarPanelAnchor : taskbarAlertAnchor;
    private bool TaskbarFaceVisible => taskbarCanvas != null && (TaskbarPanelOpen || ShowingAlert || taskbarProgress > 0);
    private bool TaskbarPanelSettled => TaskbarPanelOpen && taskbarProgress == 1;
    internal Func<uint, TaskbarAnchor>? TaskbarIconAnchor { get; set; }
    internal TimeSpan? ManualTaskbarFrameInterval { get; init; }
    internal bool TaskbarPanelOpen => InTaskbarMode && expanded;
    internal int TaskbarBoundsApplications { get; private set; }
    internal bool TaskbarPreparing { get; private set; }
    internal int TaskbarPreparations { get; private set; }

    internal void StartTaskbarPresentation()
    {
        // Instance activation and fullscreen observation need an HWND even if no panel has opened.
        new WindowInteropHelper(this).EnsureHandle();
        visibleRequested = true;
        RefreshTaskbarAnchor();
    }

    private TaskbarAnchor ReadTaskbarAnchor(uint uid = TaskbarLayout.PrimaryUid) => TaskbarIconAnchor?.Invoke(uid) ?? TrayScreen.Read();

    private bool CanPrepareTaskbar => InTaskbarMode && !presentationStopped && !updateInputSuspended && presence.Present
        && latest?.Presentation != null && !TaskbarPreparing && !expanded && !ShowingAlert && !IsVisible && taskbarMotion == null;

    private void QueueTaskbarPreparation()
    {
        if (!taskbarPreparationNeeded || taskbarPreparationOperation != null || !CanPrepareTaskbar) return;
        QueueTaskbarPreparationStep(() =>
        {
            if (!CanPrepareTaskbar) return;
            taskbarPreparationNeeded = false;
            TaskbarPreparing = true;
            RefreshDirtyPanel();
            Relayout(prepareTaskbar: ReadTaskbarAnchor());
            if (TaskbarPreparing) QueueTaskbarPreparationStep(ShowMaskedFlyout);
        });

        void ShowMaskedFlyout()
        {
            UpdateTaskbarActivation();
            var hwnd = new WindowInteropHelper(this).Handle;
            NativeWindowBounds.ClipToPolygon(hwnd, []);
            taskbarPreparationWindow = hwnd;
            // Keep the WPF render target at full size and opacity. The empty
            // native region keeps the layered bitmap off the desktop.
            Show();
            if (!TaskbarPreparing) return;
            if (!IsVisible) { CancelTaskbarPreparation(); return; }
            QueueTaskbarPreparationStep(PrepareBackdrop);
        }

        void PrepareBackdrop()
        {
            SyncBackdrop(prepareTaskbar: true);
            if (TaskbarPreparing) QueueTaskbarPreparationStep(WaitForFullOpacityFrames);
        }

        void WaitForFullOpacityFrames()
        {
            taskbarPreparationMinInterval = TaskbarFrameInterval() * .5;
            CompositionTarget.Rendering += OnTaskbarPreparationRender;
        }
    }

    private void QueueTaskbarPreparationStep(Action step)
    {
        taskbarPreparationOperation = Dispatcher.BeginInvoke(() =>
        {
            taskbarPreparationOperation = null;
            try { step(); }
            catch { CancelTaskbarPreparation(); throw; }
        }, DispatcherPriority.ApplicationIdle);
    }

    private void OnTaskbarPreparationRender(object? sender, EventArgs args)
    {
        if (!TaskbarPreparing || args is not RenderingEventArgs frame) return;
        var interval = frame.RenderingTime - taskbarPreparationLastFrame;
        if (interval >= TimeSpan.Zero && interval < taskbarPreparationMinInterval) return;
        taskbarPreparationLastFrame = frame.RenderingTime;
        bool partial = taskbarProgress > 0;
        // Rendering fires before submission. Wait for two full-opacity
        // frames and one partial-opacity frame before hiding the HWND.
        if (++taskbarPreparationFrames <= (partial ? 1 : 2)) return;
        CompositionTarget.Rendering -= OnTaskbarPreparationRender;
        if (!partial)
        {
            QueueTaskbarPreparationStep(PreparePartialOpacityFrame);
            return;
        }
        QueueTaskbarPreparationStep(() =>
        {
            CancelTaskbarPreparation();
            TaskbarPreparations++;
        });
    }

    private void PreparePartialOpacityFrame()
    {
        ApplyTaskbarMotion(0, 1, .25);
        if (!TaskbarPreparing) return;
        taskbarPreparationFrames = 0;
        taskbarPreparationLastFrame = null;
        CompositionTarget.Rendering += OnTaskbarPreparationRender;
    }

    private void CancelTaskbarPreparation()
    {
        taskbarPreparationOperation?.Abort();
        taskbarPreparationOperation = null;
        if (!TaskbarPreparing) return;
        CompositionTarget.Rendering -= OnTaskbarPreparationRender;
        taskbarPreparationFrames = 0;
        taskbarPreparationLastFrame = null;
        // Keep the native region empty until the HWND is hidden and its
        // backing bitmap has been cleared, even on interruption.
        var hwnd = taskbarPreparationWindow;
        taskbarPreparationWindow = IntPtr.Zero;
        try
        {
            if (taskbarProgress > 0)
            {
                taskbarProgress = 0;
                ApplyTaskbarVisual(prepareTaskbar: true);
            }
        }
        finally
        {
            try
            {
                if (IsVisible) Hide();
                if (hwnd != IntPtr.Zero && IsWindow(hwnd))
                {
                    try { NativeWindowBounds.ClearLayeredPixels(hwnd); }
                    finally { NativeWindowBounds.ClipToPolygon(hwnd, null); }
                }
            }
            finally
            {
                ResetTaskbarFace();
                TaskbarPreparing = false;
            }
        }
    }

    internal void RefreshTaskbarAnchor() => RefreshTaskbarAnchor(relayoutUnchanged: true);

    internal void TaskbarIconsChanged(uint[] registered)
    {
        if (!InTaskbarMode || TaskbarIconAnchor == null) return;
        // The panel can outlive its quota icon when switching to one icon.
        if (!registered.Contains(taskbarPanelUid)) taskbarPanelUid = TaskbarLayout.PrimaryUid;
        RefreshTaskbarAnchor(relayoutUnchanged: false);
    }

    private void RefreshTaskbarAnchor(bool relayoutUnchanged)
    {
        if (!InTaskbarMode || presentationStopped) return;
        var primary = ReadTaskbarAnchor();
        if (taskbarPrimaryAnchor is { } previousPrimary && (previousPrimary with { Icon = primary.Icon }) != primary)
        {
            CancelTaskbarPreparation();
            taskbarPreparedSize = null;
            taskbarPreparationNeeded = true;
        }
        taskbarPrimaryAnchor = primary;
        if (taskbarMotion != null) { taskbarAnchorRefreshPending = true; return; }
        taskbarAnchorRefreshPending = false;
        var previous = ActiveTaskbarAnchor;
        taskbarMonitor = primary.Monitor;
        if (TaskbarPanelOpen) taskbarPanelAnchor = taskbarPanelUid == TaskbarLayout.PrimaryUid ? primary : ReadTaskbarAnchor(taskbarPanelUid);
        if (ShowingAlert) taskbarAlertAnchor = primary;
        if (ActiveTaskbarAnchor is { } anchor && (relayoutUnchanged || anchor != previous)) Relayout();
        if (!TaskbarPreparing) occlusion?.Request();
        QueueTaskbarPreparation();
    }

    internal void ToggleTaskbarPanel(uint uid, TaskbarAnchor anchor, long clickAt, bool fromMenu = false)
    {
        if (!InTaskbarMode || presentationStopped || updateInputSuspended) return;
        bool consumed = !fromMenu && TaskbarPanelPlacement.ConsumesClick(taskbarDeactivationClose, clickAt);
        taskbarDeactivationClose = null;
        if (TaskbarPanelOpen) { SetPinned(false); SetExpanded(false); }
        else if (!consumed) OpenTaskbarPanel(uid, anchor);
        else if (TaskbarPreparing) CancelTaskbarPreparation();
    }

    private void OpenTaskbarPanel(uint uid, TaskbarAnchor anchor)
    {
        if (TaskbarPanelOpen) { Activate(); return; }
        CancelTaskbarPreparation();
        taskbarDeactivationClose = null;
        // A reversal keeps the visible panel over its current icon.
        if (taskbarCanvas is { Face: MotionRest.Panel } canvas) taskbarPanelAnchor = canvas.Anchor;
        else { taskbarPanelUid = uid; taskbarPanelAnchor = anchor; }
        SetExpanded(true);
        if (!IsVisible) return;
        Activate(); if (!IsKeyboardFocusWithin) Focus();
    }

    internal void TaskbarDeactivated(long when)
    {
        if (!TaskbarPanelOpen || pinned || presentationStopped || MoreButton.ContextMenu.IsOpen) return;
        taskbarDeactivationClose = when;
        SetExpanded(false);
    }

    private void SwitchTaskbarMode()
    {
        CancelTaskbarPreparation();
        taskbarPrimaryAnchor = null;
        taskbarPreparedSize = null;
        taskbarPreparationNeeded = InTaskbarMode;
        CancelMove(); ClearAlertHoverArea(); CancelHiddenHover(); collapse.Stop(); StopRendering(); FinishPageTransition();
        DismissAlert(layoutNow: false); ClearAlertViews(); MoreButton.ContextMenu.IsOpen = false;
        taskbarPanelAnchor = taskbarAlertAnchor = null; taskbarDeactivationClose = null;
        expansionAnchor = null; pointerDown = null;
        ResetTaskbarFace();
        if (InTaskbarMode)
        {
            if (panelDirty) taskbarRebuildRows = true;
            islandBeforeTaskbar = (expanded, pinned, foregroundBeforeBarClick);
            SetPinned(false); SetExpanded(false);
            ApplyFullscreenVisibility();
            Header.Visibility = HeaderBand.Visibility = Strip.Visibility = HiddenAction.Visibility = Visibility.Collapsed;
            RefreshTaskbarAnchor();
        }
        else
        {
            UpdateTaskbarActivation();
            HeaderBand.Visibility = Visibility.Visible;
            SetPinned(islandBeforeTaskbar.Pinned);
            SetExpanded(islandBeforeTaskbar.Expanded, snap: true);
            foregroundBeforeBarClick = compactPreferences.IslandExpandMode == "click" ? islandBeforeTaskbar.Foreground : null;
        }
    }

    private void MoveTaskbarFaceTo(double target)
    {
        if (taskbarMotion?.To == target) return;
        var previousFrameInterval = taskbarMotion?.FrameInterval;
        StopTaskbarMotion();
        if (taskbarProgress == target) return;
        bool hold = taskbarProgress == 0 && target == 1;
        var frameInterval = previousFrameInterval ?? TaskbarFrameInterval();
        var duration = TimeSpan.FromSeconds((target == 1 ? .200 : .140) * Math.Abs(target - taskbarProgress));
        double now = Clock();
        taskbarMotion = new(taskbarProgress, target, duration, now, hold ? null : now, frameInterval);
        if (ManualTaskbarFrameInterval == null) CompositionTarget.Rendering += OnTaskbarRender;
    }

    private TimeSpan TaskbarFrameInterval() => ManualTaskbarFrameInterval ?? WindowsDisplayTopology.FrameInterval(
        displays.Current.FirstOrDefault(display => display.Bounds == taskbarCanvas?.Anchor.Monitor)?.DeviceName);

    private void OnTaskbarRender(object? sender, EventArgs args)
    {
        if (args is RenderingEventArgs frame) AdvanceTaskbarMotion(frame.RenderingTime);
    }

    internal void AdvanceTaskbarMotion(TimeSpan renderingTime)
    {
        if (taskbarRenderCallback || taskbarMotion is not { } motion) return;
        var interval = renderingTime - taskbarLastRender;
        double now = Clock();
        bool duplicate = interval < motion.FrameInterval * .5;
        var cadenceLimit = motion.FrameInterval * 1.5;
        if (motion.Start is not double start)
        {
            bool timedOut = now - motion.RequestedAt >= TaskbarStartTimeout;
            // Keep the previous frame as the baseline for short duplicate ticks.
            if (duplicate && !timedOut) return;
            taskbarLastRender = renderingTime;
            var normalLimit = TimeSpan.FromMilliseconds(Math.Max(cadenceLimit.TotalMilliseconds, 25));
            int normalIntervals = !duplicate && interval <= normalLimit ? motion.NormalIntervals + 1 : 0;
            taskbarMotion = motion with { NormalIntervals = normalIntervals, Start = timedOut || normalIntervals >= 2 ? now : null };
            return;
        }
        if (duplicate) return;
        taskbarLastRender = renderingTime;
        // A reversal has no rendering timestamp yet. Its first step starts at
        // the time of the reversal, then subsequent steps use rendering ticks.
        var step = interval ?? TimeSpan.FromTicks((long)Math.Round(Math.Max(0, now - start) * TimeSpan.TicksPerSecond));
        var stepLimit = TimeSpan.FromSeconds(Math.Max(cadenceLimit.TotalSeconds, 1d / 60));
        var elapsed = motion.Elapsed + (step < stepLimit ? step : stepLimit);
        taskbarMotion = motion with { Elapsed = elapsed };
        taskbarRenderCallback = true;
        try { ApplyTaskbarMotion(motion.From, motion.To, elapsed >= motion.Duration ? 1 : elapsed / motion.Duration); }
        finally { taskbarRenderCallback = false; }
    }

    private void ApplyTaskbarMotion(double from, double to, double elapsedFraction)
    {
        double fraction = Math.Clamp(elapsedFraction, 0, 1);
        double previous = taskbarProgress;
        taskbarProgress = fraction >= 1 ? to : from + (to - from) * (1 - Math.Pow(1 - fraction, 3));
        bool finished = fraction >= 1;
        bool refreshAnchor = finished && taskbarAnchorRefreshPending;
        if (finished) StopTaskbarMotion();
        if (taskbarProgress != previous)
        {
            if (taskbarProgress == 0 && !TaskbarPanelOpen && !ShowingAlert) ApplyFullscreenVisibility();
            else ApplyTaskbarVisual(prepareTaskbar: TaskbarPreparing);
        }
        if (refreshAnchor || finished && TaskbarPanelSettled)
            _ = Dispatcher.BeginInvoke(() =>
            {
                if (refreshAnchor) RefreshTaskbarAnchor(relayoutUnchanged: false);
                if (!presentationStopped && TaskbarPanelSettled)
                {
                    RefreshRowMotion();
                    RefreshPanelRotations();
                }
            }, DispatcherPriority.Background);
    }

    private void StopTaskbarMotion()
    {
        if (taskbarMotion == null) return;
        if (ManualTaskbarFrameInterval == null) CompositionTarget.Rendering -= OnTaskbarRender;
        taskbarMotion = null;
        taskbarLastRender = null;
    }

    private void ResetTaskbarFace()
    {
        StopTaskbarMotion();
        taskbarProgress = 0; taskbarCanvas = null; taskbarAnchorRefreshPending = false; Shell.Opacity = 1;
        taskbarContour = null;
        ClearTaskbarRegion();
    }

    private void CloseTaskbarFace()
    {
        if (taskbarCanvas != null)
        {
            if (IsMouseCaptureWithin) Mouse.Capture(null);
            Expanded.IsHitTestVisible = false; Expanded.SetAccessible(false);
            KeyboardNavigation.SetTabNavigation(Expanded, KeyboardNavigationMode.None);
            if (!SurfaceDecision.Glass) ClearTaskbarRegion();
            MoveTaskbarFaceTo(0);
        }
        ApplyFullscreenVisibility();
        if (!IsVisible && taskbarCanvas != null) ResetTaskbarFace();
    }

    private void OffsetTaskbarFace(MotionBounds drawing)
    {
        if (taskbarCanvas is not { } canvas) return;
        var anchor = canvas.Anchor;
        var side = anchor.TowardTaskbar;
        double slide = AnimationsEnabled ? anchor.SlidePixels / anchor.Scale * (1 - taskbarProgress) : 0;
        ShellOffset.X = drawing.X - canvas.Pixels.X / anchor.Scale + side.X * slide;
        ShellOffset.Y = drawing.Y - canvas.Pixels.Y / anchor.Scale + side.Y * slide;
    }

    private void ApplyTaskbarVisual(bool prepareTaskbar = false)
    {
        if (taskbarCanvas == null || TaskbarPreparing && !prepareTaskbar) return;
        Shell.Opacity = taskbarProgress;
        OffsetTaskbarFace(lastFrame.Drawing);
        SyncBackdrop(prepareTaskbar: prepareTaskbar);
    }

    private void LayoutTaskbarFace(TaskbarAnchor anchor, double width, double height)
    {
        bool preparing = TaskbarPreparing;
        bool isAlert = !expanded && ShowingAlert;
        var rest = isAlert ? MotionRest.Alert : MotionRest.Panel;
        if (taskbarCanvas is not { } canvas || canvas.Anchor != anchor || canvas.Face != rest)
        {
            if (taskbarCanvas is { } previous && previous.Face != rest && IsVisible)
            {
                // The old layered bitmap can otherwise follow the HWND to the new anchor.
                replacingTaskbarFace = true;
                try { Hide(); }
                finally { replacingTaskbarFace = false; }
            }
            canvas = (anchor, rest, anchor.Canvas(width), width);
            taskbarCanvas = canvas;
            new WindowInteropHelper(this).EnsureHandle();
            NativeWindowBounds.ApplyPixels(this, canvas.Pixels); TaskbarBoundsApplications++;
            if (preparing && !TaskbarPreparing) return;
        }
        var pixels = anchor.Frame(canvas.Width, height);
        double scale = anchor.Scale;
        var target = new MotionBounds(pixels.X / scale, pixels.Y / scale, pixels.Width / scale, pixels.Height / scale);
        if (isAlert)
        {
            alertPlacement = new(target, 0, default, false);
            alertWorkArea = new(anchor.WorkArea.Left / scale, anchor.WorkArea.Top / scale,
                (anchor.WorkArea.Right - anchor.WorkArea.Left) / scale, (anchor.WorkArea.Bottom - anchor.WorkArea.Top) / scale);
        }
        Expanded.Width = Math.Max(1, target.Width - 12); Expanded.Height = target.Height;
        Expanded.Margin = new Thickness(6, 0, 6, 0);
        Expanded.HorizontalAlignment = HorizontalAlignment.Center; Expanded.VerticalAlignment = VerticalAlignment.Top;
        StopRendering(); destination = surfaceBounds = target; destinationRest = rest; DestinationAnchor = 0;
        // A hidden face starts a new entrance even when its geometry was prepared.
        // Only a relayout of a visible face keeps the current fade and slide.
        if (!IsVisible)
        {
            StopTaskbarMotion();
            taskbarProgress = 0;
        }
        else if (taskbarMotion is { Start: null })
        {
            // A relayout at zero needs another clean interval, within the original timeout.
            taskbarLastRender = null;
        }
        Shell.Opacity = preparing ? 1 : taskbarProgress;
        if (!preparing) Shell.IsEnabled = true;
        double content = expanded || preparing ? 1 : 0;
        ApplyMotion(new(target, target, content, content, 0, true,
            0, 0, 0, 0, 0, 0, 0, 0, 0, isAlert ? TaskAlertView.SettledFace : default));
        if (preparing) return;
        ApplyFullscreenVisibility();
        if (IsVisible && (TaskbarPanelOpen || ShowingAlert)) MoveTaskbarFaceTo(1);
    }
}
