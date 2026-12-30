using System;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Threading;

namespace CodexPacer.Windows;

internal static class IslandScreen
{
    [DllImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetCursorPos(out System.Drawing.Point point);
    internal static (double X, double Y)? Pointer() => GetCursorPos(out var point) ? (point.X, point.Y) : null;

    internal readonly record struct Context(IntPtr Monitor, MotionBounds Screen, MotionBounds Work, double Scale);
    internal static Context Read(Window window, DisplayMonitor? preferred = null)
    {
        var hwnd = new WindowInteropHelper(window).Handle;
        if (hwnd == IntPtr.Zero)
        {
            if (PresentationTestDisplay.Current is { } display)
            {
                var frame = (preferred ?? display.Monitor).AtScale(display.Scale);
                return new(display.Monitor.Handle, frame.Screen, frame.WorkArea, display.Scale);
            }
            var work = SystemParameters.WorkArea;
            return new(IntPtr.Zero, new(0, 0, SystemParameters.PrimaryScreenWidth, SystemParameters.PrimaryScreenHeight),
                new(work.X, work.Y, work.Width, work.Height), 1);
        }
        double scale = VisualTreeHelper.GetDpi(window).DpiScaleX;
        if (preferred != null)
        {
            var frame = preferred.AtScale(scale);
            return new(preferred.Handle, frame.Screen, frame.WorkArea, scale);
        }
        var monitor = MonitorFromWindow(hwnd, 2); var info = new MonitorInfo { Size = Marshal.SizeOf<MonitorInfo>() };
        if (!GetMonitorInfo(monitor, ref info))
        {
            var work = SystemParameters.WorkArea;
            return new(IntPtr.Zero, new(0, 0, SystemParameters.PrimaryScreenWidth, SystemParameters.PrimaryScreenHeight),
                new(work.X, work.Y, work.Width, work.Height), VisualTreeHelper.GetDpi(window).DpiScaleX);
        }
        MotionBounds Convert(Rectangle rect) => new(rect.Left / scale, rect.Top / scale, (rect.Right - rect.Left) / scale, (rect.Bottom - rect.Top) / scale);
        return new(monitor, Convert(info.Screen), Convert(info.Work), scale);
    }
    [StructLayout(LayoutKind.Sequential)] private struct Rectangle { internal int Left, Top, Right, Bottom; }
    [StructLayout(LayoutKind.Sequential)] private struct MonitorInfo { internal int Size; internal Rectangle Screen, Work; internal int Flags; }
    [DllImport("user32.dll")] private static extern IntPtr MonitorFromWindow(IntPtr hwnd, uint flags);
    [DllImport("user32.dll", EntryPoint = "GetMonitorInfoW", SetLastError = true)] [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetMonitorInfo(IntPtr monitor, ref MonitorInfo info);
}

public partial class IslandWindow
{
    private readonly IDisplayTopologySource displays;
    internal IDisplayTopologySource DisplayTopology => displays;
    internal DisplayResolution SelectedDisplay => DisplaySelection.Resolve(displays.Current, displayedPlacement ?? compactPreferences, pointerDisplay);
    internal Func<(double X, double Y)?> ReadPointer { get; init; } = IslandScreen.Pointer;
    private DisplayMonitor? pointerDisplay;
    private bool FollowsPointer => !InTaskbarMode && compactPreferences.DisplaySelection == "followPointer";
    private bool DisplayHeld => expanded || pinned || move?.Active == true || displayedPlacement != null || ShowingAlert;
    private IslandScreen.Context? currentDisplay;
    private bool displayRefreshPending, displayRefreshAgain, displayForce;
    private void DisplayTopologyChanged()
    {
        ResetTopmostRepairs(); ResetFullscreenRaises(); CancelMove();
        if (FollowsPointer) SelectPointerDisplay();
        QueueDisplayRefresh(force: true);
    }
    private bool SelectPointerDisplay()
    {
        var topology = displays.Current;
        var pointer = topology.Count > 1 && !DisplayHeld ? ReadPointer() : null;
        var target = DisplaySelection.Resolve(topology, compactPreferences, pointerDisplay, pointer, DisplayHeld).Display;
        if (target == pointerDisplay) return false;
        pointerDisplay = target;
        return true;
    }
    // Ordinary window messages, layout and occlusion checks keep the last target.
    internal void FollowPointer()
    {
        if (!FollowsPointer || presentationStopped || DisplayHeld || displays.Current.Count < 2 || !SelectPointerDisplay()) return;
        if (Shell.IsLoaded) RefreshDisplay(force: true);
    }
    /// The display whose place the island preferences hold, while each display keeps its own.
    private (string Key, string Name)? placeDisplay;
    internal string? PlaceDisplayKey => placeDisplay?.Key;
    /// Reaching another display gives the island the place that display
    /// remembers; a display without one keeps the current place.
    private void ArriveOnDisplay(DisplayMonitor? display)
    {
        if (!compactPreferences.IslandPositionPerDisplay) { placeDisplay = null; return; }
        if (display == null || SaveIslandPlacement is not { } save || displayedPlacement != null) return;
        string key = DisplaySelection.PlaceKey(display, displays.Current), name = display.Name;
        if (placeDisplay?.Key == key) return;
        placeDisplay = (key, name);
        // An alert needs the destination's placement before the asynchronous save returns.
        if (FollowsPointer && IslandScreenMemory.Load(compactPreferences.IslandDisplayPlaces).TryGetValue(key, out var saved)
            && saved.Place != IslandScreenMemory.Current(compactPreferences))
            ApplyPreferences(IslandScreenMemory.Apply(compactPreferences, saved.Place));
        var now = DateTimeOffset.UtcNow;
        _ = save(previous => previous.IslandPositionPerDisplay ? IslandScreenMemory.Arrive(previous, key, name, now) : previous);
    }
    /// A place chosen in Settings belongs to the display the island is on.
    private void RememberDisplayPlace(DesktopPreferences preferences, bool leavingTaskbar)
    {
        if (!preferences.IslandPositionPerDisplay) { placeDisplay = null; return; }
        // An explicit choice on leaving Taskbar wins over the place this display remembers.
        if (leavingTaskbar)
            placeDisplay = SelectedDisplay.Display is { } display ? (DisplaySelection.PlaceKey(display, displays.Current), display.Name) : null;
        if (placeDisplay is not { } shown || SaveIslandPlacement is not { } save || displayedPlacement != null) return;
        var now = DateTimeOffset.UtcNow;
        if (IslandScreenMemory.RememberCurrent(preferences, shown.Key, shown.Name, now) == preferences) return;
        _ = save(previous => previous.IslandPositionPerDisplay ? IslandScreenMemory.RememberCurrent(previous, shown.Key, shown.Name, now) : previous);
    }
    private void RememberDisplay() { if (screenGeometry == null) currentDisplay = IslandScreen.Read(this); }
    private void QueueDisplayRefresh(bool force = false)
    {
        if (presentationStopped || screenGeometry != null || move?.Active == true) return;
        if (InTaskbarMode)
        {
            // Moving the tray panel also sends WM_WINDOWPOSCHANGED. Only topology
            // changes need to resolve the icon again.
            if (force) RefreshTaskbarAnchor();
            return;
        }
        displayForce |= force;
        if (displayRefreshPending) { displayRefreshAgain = true; return; }
        displayRefreshPending = true;
        Dispatcher.BeginInvoke(() =>
        {
            try
            {
                if (presentationStopped || InTaskbarMode || !Shell.IsLoaded || move?.Active == true) return;
                bool requested = displayForce; displayForce = false;
                RefreshDisplay(requested);
            }
            finally
            {
                displayRefreshPending = false;
                if (displayRefreshAgain) { displayRefreshAgain = false; QueueDisplayRefresh(); }
            }
        }, DispatcherPriority.ContextIdle);
    }
    private void RefreshDisplay(bool force)
    {
        var selected = SelectedDisplay.Display;
        ArriveOnDisplay(selected);
        var actual = IslandScreen.Read(this);
        if (selected != null && selected.Handle != actual.Monitor) NativeWindowBounds.MoveToDisplay(this, selected.Bounds);
        var current = IslandScreen.Read(this, selected);
        if (currentDisplay != current || force)
        {
            currentDisplay = current;
            // Snap in the new DPI system, including while policy-hidden.
            Relayout(snap: true);
        }
        SyncBackdrop(); ApplyFullscreenVisibility(); occlusion?.Request();
    }
    private ScreenRectangle TargetMonitorBounds()
    {
        if (InTaskbarMode) return ActiveTaskbarAnchor?.Monitor ?? taskbarMonitor;
        if (SelectedDisplay.Display is { } selected) return selected.Bounds;
        var current = IslandScreen.Read(this);
        return new((int)Math.Round(current.Screen.X * current.Scale), (int)Math.Round(current.Screen.Y * current.Scale),
            (int)Math.Round((current.Screen.X + current.Screen.Width) * current.Scale), (int)Math.Round((current.Screen.Y + current.Screen.Height) * current.Scale));
    }
}
