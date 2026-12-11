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
    private readonly record struct TaskbarMotion(double From, double To, double Duration, double RequestedAt, double? Start, TimeSpan CadenceLimit);
    private const double TaskbarStartTimeout = .120;
    private TaskbarMotion? taskbarMotion;
    private TimeSpan? taskbarLastRender;
    private bool taskbarRenderCallback;
    private double taskbarProgress;
    private bool replacingTaskbarFace, taskbarAnchorRefreshPending;
    private (bool Expanded, bool Pinned, IntPtr? Foreground) islandBeforeTaskbar;
    private TaskbarAnchor? ActiveTaskbarAnchor => expanded ? taskbarPanelAnchor : taskbarAlertAnchor;
    private bool TaskbarFaceVisible => taskbarCanvas != null && (TaskbarPanelOpen || ShowingAlert || taskbarProgress > 0);
    private bool TaskbarPanelSettled => TaskbarPanelOpen && taskbarProgress == 1;
    internal Func<uint, TaskbarAnchor>? TaskbarIconAnchor { get; set; }
    internal TimeSpan? ManualTaskbarFrameInterval { get; init; }
    internal bool TaskbarPanelOpen => InTaskbarMode && expanded;
    internal int TaskbarBoundsApplications { get; private set; }

    internal void StartTaskbarPresentation()
    {
        // Instance activation and fullscreen observation need an HWND even if no panel has opened.
        new WindowInteropHelper(this).EnsureHandle();
        visibleRequested = true;
        RefreshTaskbarAnchor();
    }

    private TaskbarAnchor ReadTaskbarAnchor(uint uid = TaskbarLayout.PrimaryUid) => TaskbarIconAnchor?.Invoke(uid) ?? TrayScreen.Read();

    internal void RefreshTaskbarAnchor() => RefreshTaskbarAnchor(relayoutUnchanged: true);

    private void RefreshTaskbarAnchor(bool relayoutUnchanged)
    {
        if (!InTaskbarMode || presentationStopped) return;
        if (taskbarMotion != null) { taskbarAnchorRefreshPending = true; return; }
        taskbarAnchorRefreshPending = false;
        var previous = ActiveTaskbarAnchor;
        var primary = ReadTaskbarAnchor();
        taskbarMonitor = primary.Monitor;
        if (TaskbarPanelOpen) taskbarPanelAnchor = taskbarPanelUid == TaskbarLayout.PrimaryUid ? primary : ReadTaskbarAnchor(taskbarPanelUid);
        if (ShowingAlert) taskbarAlertAnchor = primary;
        if (ActiveTaskbarAnchor is { } anchor && (relayoutUnchanged || anchor != previous)) Relayout();
        occlusion?.Request();
    }

    internal void ToggleTaskbarPanel(uint uid, TaskbarAnchor anchor, long clickAt, bool fromMenu = false)
    {
        if (!InTaskbarMode || presentationStopped || updateInputSuspended) return;
        bool consumed = !fromMenu && TaskbarPanelPlacement.ConsumesClick(taskbarDeactivationClose, clickAt);
        taskbarDeactivationClose = null;
        if (TaskbarPanelOpen) { SetPinned(false); SetExpanded(false); }
        else if (!consumed) OpenTaskbarPanel(uid, anchor);
    }

    private void OpenTaskbarPanel(uint uid, TaskbarAnchor anchor)
    {
        if (TaskbarPanelOpen) { Activate(); return; }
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
        CancelMove(); ClearAlertHoverArea(); CancelHiddenHover(); collapse.Stop(); StopRendering(); FinishPageTransition();
        DismissAlert(layoutNow: false); ClearAlertViews(); MoreButton.ContextMenu.IsOpen = false;
        taskbarPanelAnchor = taskbarAlertAnchor = null; taskbarDeactivationClose = null;
        expansionAnchor = null; pointerDown = null;
        ResetTaskbarFace();
        if (InTaskbarMode)
        {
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
        StopTaskbarMotion();
        if (taskbarProgress == target) return;
        bool hold = taskbarProgress == 0 && target == 1;
        var cadenceLimit = TimeSpan.Zero;
        if (hold)
        {
            string? device = displays.Current.FirstOrDefault(display => display.Bounds == taskbarCanvas?.Anchor.Monitor)?.DeviceName;
            cadenceLimit = (ManualTaskbarFrameInterval ?? WindowsDisplayTopology.FrameInterval(device)) * 1.5;
        }
        double duration = (target == 1 ? .200 : .140) * Math.Abs(target - taskbarProgress);
        double now = Clock();
        taskbarMotion = new(taskbarProgress, target, duration, now, hold ? null : now, cadenceLimit);
        if (ManualTaskbarFrameInterval == null) CompositionTarget.Rendering += OnTaskbarRender;
    }

    private void OnTaskbarRender(object? sender, EventArgs args)
    {
        if (args is RenderingEventArgs frame) AdvanceTaskbarMotion(frame.RenderingTime);
    }

    internal void AdvanceTaskbarMotion(TimeSpan renderingTime)
    {
        if (taskbarRenderCallback || taskbarMotion is not { } motion) return;
        var interval = renderingTime - taskbarLastRender;
        taskbarLastRender = renderingTime;
        double now = Clock();
        if (motion.Start is not double start)
        {
            // Start at zero on the tick that clears the hold. The previous
            // slow frames contribute no time to the fade.
            if ((interval is not { } elapsed || elapsed <= TimeSpan.Zero || elapsed >= motion.CadenceLimit)
                && now - motion.RequestedAt < TaskbarStartTimeout) return;
            taskbarMotion = motion with { Start = now };
            return;
        }
        if (interval == TimeSpan.Zero) return;
        taskbarRenderCallback = true;
        try { ApplyTaskbarMotion(motion, (now - start) / motion.Duration); }
        finally { taskbarRenderCallback = false; }
    }

    private void ApplyTaskbarMotion(TaskbarMotion motion, double elapsedFraction)
    {
        double fraction = Math.Clamp(elapsedFraction, 0, 1);
        double previous = taskbarProgress;
        taskbarProgress = fraction >= 1 ? motion.To : motion.From + (motion.To - motion.From) * (1 - Math.Pow(1 - fraction, 3));
        bool finished = fraction >= 1;
        bool refreshAnchor = finished && taskbarAnchorRefreshPending;
        if (finished) StopTaskbarMotion();
        if (taskbarProgress != previous)
        {
            if (taskbarProgress == 0 && !TaskbarPanelOpen && !ShowingAlert) ApplyFullscreenVisibility();
            else ApplyTaskbarVisual();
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

    private void ApplyTaskbarVisual()
    {
        if (taskbarCanvas == null) return;
        Shell.Opacity = taskbarProgress;
        OffsetTaskbarFace(lastFrame.Drawing);
        SyncBackdrop();
    }

    private void LayoutTaskbarFace(TaskbarAnchor anchor, double width, double height)
    {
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
        if (taskbarMotion is { Start: null })
        {
            // A relayout at zero needs another clean interval, within the original timeout.
            taskbarLastRender = null;
        }
        Shell.Opacity = taskbarProgress;
        Shell.IsEnabled = true;
        ApplyMotion(new(target, target, expanded ? 1 : 0, expanded ? 1 : 0, 0, true,
            0, 0, 0, 0, 0, 0, 0, 0, 0, isAlert ? TaskAlertView.SettledFace : default));
        ApplyFullscreenVisibility();
        if (IsVisible && (TaskbarPanelOpen || ShowingAlert)) MoveTaskbarFaceTo(1);
    }
}
