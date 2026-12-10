using System;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Media.Animation;

namespace CodexPacer.Windows;

public partial class IslandWindow
{
    private bool InTaskbarMode => compactPreferences.TaskbarMode;
    private TaskbarAnchor? taskbarPanelAnchor, taskbarAlertAnchor;
    private ScreenRectangle taskbarMonitor;
    private uint taskbarPanelUid;
    private long? taskbarDeactivationClose;
    private AnimationLease? taskbarFade;
    private (bool Expanded, bool Pinned, IntPtr? Foreground) islandBeforeTaskbar;
    private TaskbarAnchor? ActiveTaskbarAnchor => expanded ? taskbarPanelAnchor : taskbarAlertAnchor;
    internal Func<uint, TaskbarAnchor>? TaskbarIconAnchor { get; set; }
    internal bool TaskbarPanelOpen => InTaskbarMode && expanded;

    internal void StartTaskbarPresentation()
    {
        // Instance activation and fullscreen observation need an HWND even if no panel has opened.
        new WindowInteropHelper(this).EnsureHandle();
        visibleRequested = true;
        RefreshTaskbarAnchor();
    }

    private TaskbarAnchor ReadTaskbarAnchor(uint uid = TaskbarLayout.PrimaryUid) => TaskbarIconAnchor?.Invoke(uid) ?? TrayScreen.Read();

    internal void RefreshTaskbarAnchor()
    {
        if (!InTaskbarMode || presentationStopped) return;
        var primary = ReadTaskbarAnchor();
        taskbarMonitor = primary.Monitor;
        if (TaskbarPanelOpen) taskbarPanelAnchor = taskbarPanelUid == TaskbarLayout.PrimaryUid ? primary : ReadTaskbarAnchor(taskbarPanelUid);
        if (ShowingAlert) taskbarAlertAnchor = primary;
        if (ActiveTaskbarAnchor.HasValue) Relayout();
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
        taskbarPanelUid = uid; taskbarPanelAnchor = anchor;
        SetExpanded(true);
        if (!IsVisible) return;
        Activate(); if (!IsKeyboardFocusWithin) Focus();
        FadeTaskbarFace();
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
        StopTaskbarFade();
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

    private void FadeTaskbarFace()
    {
        StopTaskbarFade();
        if (AnimationsEnabled)
            taskbarFade = new(new DoubleAnimation(0, 1, TimeSpan.FromMilliseconds(120)),
                clock => Shell.ApplyAnimationClock(OpacityProperty, clock), () => taskbarFade = null);
    }

    private void StopTaskbarFade() { taskbarFade?.Dispose(); taskbarFade = null; }

    private void LayoutTaskbarFace(TaskbarAnchor anchor, double width, double height)
    {
        var pixels = anchor.Frame(width, height);
        double scale = anchor.Scale;
        var target = new MotionBounds(pixels.X / scale, pixels.Y / scale, pixels.Width / scale, pixels.Height / scale);
        bool isAlert = !expanded && ShowingAlert;
        var rest = isAlert ? MotionRest.Alert : MotionRest.Panel;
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
        new WindowInteropHelper(this).EnsureHandle();
        NativeWindowBounds.ApplyPixels(this, pixels);
        ApplyMotion(new(target, target, expanded ? 1 : 0, expanded ? 1 : 0, 0, true,
            0, 0, 0, 0, 0, 0, 0, 0, 0, isAlert ? TaskAlertView.SettledFace : default));
        ApplyFullscreenVisibility();
        if (IsVisible) NativeWindowBounds.ApplyPixels(this, pixels);
    }
}
