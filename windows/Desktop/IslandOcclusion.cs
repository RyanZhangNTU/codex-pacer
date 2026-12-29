using System;
using System.Collections.Generic;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Threading;

namespace CodexPacer.Windows;

public partial class IslandWindow
{
    private FullscreenOcclusionObserver? occlusion;
    private HwndSource? occlusionSource;
    private bool decorationsOccluded;
    private FullscreenObservation fullscreen;
    private bool visibleRequested, applyingPolicyVisibility;
    private bool FullscreenOnTarget => fullscreen.HasApplication && fullscreen.Monitor == TargetMonitorBounds();
    internal bool FullscreenSuppressed => visibleRequested && (!IsVisible || TaskbarPreparing) && FullscreenOnTarget;
    internal bool FullscreenRaiseFailed { get; private set; }
    private const int TopmostRepairLimit = 3;
    private const double RepairWindowSeconds = 10;
    private readonly Queue<double> topmostAttempts = new(TopmostRepairLimit);
    private readonly Queue<double> fullscreenAttempts = new(TopmostRepairLimit);
    private readonly DispatcherTimer topmostRepairRetry = new(DispatcherPriority.ContextIdle);
    private readonly DispatcherTimer fullscreenRaiseRetry = new(DispatcherPriority.ContextIdle);
    internal int FullscreenRaiseAttempts { get; private set; }
    internal double LastFullscreenRaiseAt { get; private set; }
    internal int TopmostChecks { get; private set; }
    internal int TopmostRaiseAttempts { get; private set; }
    internal bool TopmostRepairPending => topmostRepairRetry.IsEnabled;
    private bool DecorationsAnimate => IsVisible && AnimationsEnabled && !decorationsOccluded && presence.Present
        && (!InTaskbarMode || TaskbarPanelSettled);
    internal bool DecorationsOccluded => decorationsOccluded;
    private DisplayPresence presence = null!;
    private bool ownsPresence;
    private bool displayWasOff;
    /// Whether the session's desktop can be seen; the engine wiring can share it.
    internal DisplayPresence Presence => presence;
    private void InitializePresence(DisplayPresence? shared)
    {
        ownsPresence = shared == null;
        presence = shared ?? new DisplayPresence();
        presence.Changed += PresenceChanged;
    }
    /// A locked session or a dark display stops every decoration loop, as a
    /// fullscreen cover does; they resume on the shared clock.
    private void PresenceChanged()
    {
        if (presentationStopped) return;
        if (!presence.Present) { CancelTaskbarPreparation(); topmostRepairRetry.Stop(); fullscreenRaiseRetry.Stop(); DismissAlert(); FinishPageTransition(); }
        else { ResetTopmostRepairs(); ResetFullscreenRaises(); occlusion?.Request(followPointer: displayWasOff); QueueTaskbarPreparation(); }
        displayWasOff = presence.DisplayOff;
        UpdateCompactBar(); RefreshRowMotion(); RefreshPanelRotations();
        Badge.SetAnimations(DecorationsAnimate); StripBadge.SetAnimations(DecorationsAnimate);
    }
    /// The badge's loops run at full rate only while the panel is open.
    private void PaceBadges()
    { Badge.FrameRate = StripBadge.FrameRate = expanded ? ActivityBadge.OpenFrameRate : ActivityBadge.CollapsedFrameRate; }
    private void DisposePresence()
    {
        presence.Changed -= PresenceChanged;
        if (ownsPresence) presence.Dispose();
    }
    private void InitializeOcclusion()
    {
        topmostRepairRetry.Tick += RetryTopmostRepair;
        fullscreenRaiseRetry.Tick += RetryFullscreenRaise;
        SourceInitialized += (_, _) =>
        {
            if (presentationStopped) return;
            IntPtr hwnd = new WindowInteropHelper(this).Handle;
            occlusion = new(hwnd, () =>
            {
                var bounds = VisibleScreenBounds;
                return bounds.IsEmpty ? default : new((int)Math.Floor(bounds.Left), (int)Math.Floor(bounds.Top),
                    (int)Math.Ceiling(bounds.Right), (int)Math.Ceiling(bounds.Bottom));
            }, TargetMonitorBounds, value =>
            {
                if (value.Application != fullscreen.Application || value.Monitor != fullscreen.Monitor) ResetFullscreenRaises();
                fullscreen = value; decorationsOccluded = value.Occluded;
                if (value.Occluded) FinishPageTransition();
                ApplyFullscreenVisibility(); UpdateCompactBar();
                if (!InTaskbarMode || TaskbarPanelSettled) { RefreshRowMotion(); RefreshPanelRotations(); }
            }, () => BackdropWindowHandle, coveringGlass => { CheckFullscreenOrder(); CheckTopmost(hwnd, coveringGlass); }, Dispatcher, FollowPointer);
            occlusionSource = HwndSource.FromHwnd(hwnd); occlusionSource?.AddHook(OcclusionMessage);
        };
        Loaded += (_, _) => { if (!TaskbarPreparing) occlusion?.Request(); };
        IsVisibleChanged += (_, _) =>
        {
            if (TaskbarPreparing) return;
            if (!applyingPolicyVisibility && !InTaskbarMode) { visibleRequested = IsVisible; ApplyFullscreenVisibility(); }
            occlusion?.Request();
        };
    }
    private void RequestIslandVisibility() { visibleRequested = true; ApplyFullscreenVisibility(); }
    private bool ShouldShowIsland(bool fullscreenOnTarget)
        => FullscreenDisplayPolicy.Visible(visibleRequested, compactPreferences.ShowInFullscreen, fullscreenOnTarget);
    private void ApplyFullscreenVisibility()
    {
        if (presentationStopped || applyingPolicyVisibility || TaskbarPreparing) return;
        bool present = FullscreenOnTarget;
        if (InTaskbarMode && ShowingAlert && present && !compactPreferences.ShowInFullscreen)
        {
            DismissAlert();
            return;
        }
        bool visible = InTaskbarMode ? TaskbarFaceVisible : ShouldShowIsland(present);
        if (InTaskbarMode) UpdateTaskbarActivation();
        if (visible != IsVisible)
        {
            applyingPolicyVisibility = true;
            try { if (visible) Show(); else Hide(); }
            finally { applyingPolicyVisibility = false; }
        }
        if (!visible || !present || !AllowsFullscreen) ResetFullscreenRaises();
    }
    private bool AllowsFullscreen => TaskbarPanelOpen || compactPreferences.ShowInFullscreen;
    private void ResetFullscreenRaises()
    {
        fullscreenRaiseRetry.Stop();
        fullscreenAttempts.Clear(); FullscreenRaiseFailed = false;
    }
    private void RetryFullscreenRaise(object? sender, EventArgs args)
    {
        fullscreenRaiseRetry.Stop();
        occlusion?.Request();
    }
    private void CheckFullscreenOrder()
    {
        if (TaskbarPreparing) return;
        if (!fullscreen.AboveContent) FullscreenRaiseFailed = false;
        if (!fullscreen.AboveContent || presentationStopped || !presence.Present || !(InTaskbarMode || visibleRequested) || !IsVisible
            || WindowState == WindowState.Minimized || !AllowsFullscreen || !FullscreenOnTarget)
        {
            fullscreenRaiseRetry.Stop();
            return;
        }

        double now = Clock();
        while (fullscreenAttempts.TryPeek(out double oldest) && now - oldest >= RepairWindowSeconds) fullscreenAttempts.Dequeue();
        if (fullscreenAttempts.Count == TopmostRepairLimit)
        {
            // Reorders during back-off must leave the first retry deadline in place.
            if (!fullscreenRaiseRetry.IsEnabled)
            {
                double remaining = RepairWindowSeconds - (now - fullscreenAttempts.Peek());
                fullscreenRaiseRetry.Interval = TimeSpan.FromMilliseconds(Math.Ceiling(remaining * 1000));
                fullscreenRaiseRetry.Start();
            }
            return;
        }
        fullscreenRaiseRetry.Stop();
        fullscreenAttempts.Enqueue(now); FullscreenRaiseAttempts++; LastFullscreenRaiseAt = now;
        FullscreenRaiseFailed = !NativeWindowBounds.RaiseWithoutActivation(this);
        SyncBackdrop(force: true);
        // A failed SetWindowPos may produce no WinEvent.
        occlusion?.Request();
    }
    private void ResetTopmostRepairs()
    {
        topmostRepairRetry.Stop();
        topmostAttempts.Clear();
    }
    private void RetryTopmostRepair(object? sender, EventArgs args)
    {
        topmostRepairRetry.Stop();
        occlusion?.Request();
    }
    private void CheckTopmost(IntPtr hwnd, IntPtr coveringGlass)
    {
        if (TaskbarPreparing) return;
        TopmostChecks++;
        // Both windows can still be topmost while the glass hides the entire face.
        bool? topmost = NativeWindowBounds.IsTopmost(hwnd);
        bool repairGlass = topmost == true && coveringGlass != IntPtr.Zero && coveringGlass == BackdropWindowHandle && GlassVisible;
        if (presentationStopped || !presence.Present || !IsVisible
            || WindowState == WindowState.Minimized || (!InTaskbarMode && !ShouldShowIsland(FullscreenOnTarget))
            || (topmost != false && !repairGlass) || !NativeWindowBounds.IsShown(hwnd))
        {
            topmostRepairRetry.Stop();
            return;
        }

        // Allow at most three repairs in any ten seconds. If the island is still down,
        // retry when the oldest attempt expires. A healthy island needs no timer.
        double now = Clock();
        while (topmostAttempts.TryPeek(out double oldest) && now - oldest >= RepairWindowSeconds) topmostAttempts.Dequeue();
        if (topmostAttempts.Count == TopmostRepairLimit)
        {
            if (!topmostRepairRetry.IsEnabled)
            {
                double remaining = RepairWindowSeconds - (now - topmostAttempts.Peek());
                topmostRepairRetry.Interval = TimeSpan.FromMilliseconds(Math.Ceiling(remaining * 1000));
                topmostRepairRetry.Start();
            }
            return;
        }
        topmostRepairRetry.Stop();
        topmostAttempts.Enqueue(now);
        if (repairGlass)
        {
            SyncBackdrop(force: true);
            return;
        }
        TopmostRaiseAttempts++;
        if (!NativeWindowBounds.RestoreTopmost(hwnd)) { occlusion?.Request(); return; }
        NativeWindowBounds.RaiseOwnedSurface(hwnd, Badge.RotationScheduling.Window);
        NativeWindowBounds.RaiseOwnedSurface(hwnd, StripBadge.RotationScheduling.Window);
        NativeWindowBounds.RaiseOwnedSurface(hwnd, DecorationWindowHandle);
        SyncBackdrop(force: true);
    }
    private IntPtr OcclusionMessage(IntPtr hwnd, int message, IntPtr wparam, IntPtr lparam, ref bool handled)
    {
        if (!TaskbarPreparing && message is (0x0047 or 0x02E0 or 0x007E)) occlusion?.Request();
        if (message == 0x0218 && wparam.ToInt64() is 0x06 or 0x07 or 0x12) occlusion?.Request(followPointer: true); // power resume
        if (message is 0x007E or 0x001A) displays.Refresh();
        return IntPtr.Zero;
    }
    private void DisposeOcclusion()
    {
        ResetTopmostRepairs(); topmostRepairRetry.Tick -= RetryTopmostRepair;
        ResetFullscreenRaises(); fullscreenRaiseRetry.Tick -= RetryFullscreenRaise;
        occlusion?.Dispose(); occlusion = null;
        if (occlusionSource is { IsDisposed: false }) occlusionSource.RemoveHook(OcclusionMessage);
        occlusionSource = null;
    }
}
