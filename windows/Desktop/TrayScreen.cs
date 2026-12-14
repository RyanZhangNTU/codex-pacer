using System;
using System.Runtime.InteropServices;
using System.Windows;

namespace CodexPacer.Windows;

internal static class TrayScreen
{
    internal static TaskbarAnchor Read(ScreenRectangle icon = default, Point? click = null)
    {
        IntPtr primary = FindWindowExW(IntPtr.Zero, IntPtr.Zero, "Shell_TrayWnd", null);
        IntPtr primaryMonitor = primary == IntPtr.Zero ? IntPtr.Zero : MonitorFromWindow(primary, 2);
        IntPtr monitor = icon.Valid ? MonitorFromRect(ref icon, 2) : click is Point point
            ? MonitorFromPoint(new((int)point.X, (int)point.Y), 2) : primaryMonitor;
        if (monitor == IntPtr.Zero) monitor = MonitorFromPoint(default, 1);
        var info = new MonitorInfo { Size = Marshal.SizeOf<MonitorInfo>() };
        if (!GetMonitorInfoW(monitor, ref info))
        {
            var screen = SystemParameters.WorkArea;
            info.Screen = info.Work = new((int)screen.Left, (int)screen.Top, (int)screen.Right, (int)screen.Bottom);
        }
        var bar = new AppBarData { Size = (uint)Marshal.SizeOf<AppBarData>(), Window = primary };
        IslandEdge edge;
        ScreenRectangle taskbar;
        if (monitor == primaryMonitor && SHAppBarMessage(5 /* ABM_GETTASKBARPOS */, ref bar) != UIntPtr.Zero && bar.Bounds.Valid)
        {
            edge = bar.Edge switch { 0 => IslandEdge.Left, 1 => IslandEdge.Top, 2 => IslandEdge.Right, _ => IslandEdge.Bottom };
            taskbar = bar.Bounds;
        }
        else
        {
            var screen = info.Screen; var work = info.Work;
            // A secondary taskbar may auto-hide, so its work area can fill the monitor.
            taskbar = SecondaryBar(monitor);
            if (taskbar.Valid)
                edge = taskbar.Right - taskbar.Left >= taskbar.Bottom - taskbar.Top
                    ? (taskbar.Top + taskbar.Bottom < screen.Top + screen.Bottom ? IslandEdge.Top : IslandEdge.Bottom)
                    : (taskbar.Left + taskbar.Right < screen.Left + screen.Right ? IslandEdge.Left : IslandEdge.Right);
            else
                (edge, taskbar) = new (IslandEdge, ScreenRectangle)[]
                {
                    (IslandEdge.Bottom, new(screen.Left, work.Bottom, screen.Right, screen.Bottom)),
                    (IslandEdge.Top, new(screen.Left, screen.Top, screen.Right, work.Top)),
                    (IslandEdge.Left, new(screen.Left, screen.Top, work.Left, screen.Bottom)),
                    (IslandEdge.Right, new(work.Right, screen.Top, screen.Right, screen.Bottom))
                }.FirstValid();
        }
        uint dpi = GetDpiForMonitor(monitor, 0, out uint xDpi, out _) == 0 && xDpi > 0 ? xDpi : 96;
        var target = icon.Valid ? Bounds(icon) : click is Point cursor ? new(cursor.X, cursor.Y, 0, 0)
            : new MotionBounds(taskbar.Right - 24, taskbar.Bottom - 12, 0, 0);
        return new(target, edge, Bounds(taskbar), info.Screen, info.Work, dpi);
    }

    private static (IslandEdge, ScreenRectangle) FirstValid(this (IslandEdge Edge, ScreenRectangle Bounds)[] sides)
    {
        foreach (var side in sides) if (side.Bounds.Valid) return side;
        return sides[0];
    }

    private static ScreenRectangle SecondaryBar(IntPtr monitor)
    {
        IntPtr next = IntPtr.Zero;
        while ((next = FindWindowExW(IntPtr.Zero, next, "Shell_SecondaryTrayWnd", null)) != IntPtr.Zero)
            if (MonitorFromWindow(next, 2) == monitor && GetWindowRect(next, out var bounds)) return bounds;
        return default;
    }

    private static MotionBounds Bounds(ScreenRectangle rect) => new(rect.Left, rect.Top, rect.Right - rect.Left, rect.Bottom - rect.Top);
    [StructLayout(LayoutKind.Sequential)] private readonly record struct PixelPoint(int X, int Y);
    [StructLayout(LayoutKind.Sequential)] private struct MonitorInfo { internal int Size; internal ScreenRectangle Screen, Work; internal uint Flags; }
    [StructLayout(LayoutKind.Sequential)] private struct AppBarData
    { internal uint Size; internal IntPtr Window; internal uint Callback, Edge; internal ScreenRectangle Bounds; internal IntPtr Parameter; }
    [DllImport("user32.dll", ExactSpelling = true, CharSet = CharSet.Unicode)]
    private static extern IntPtr FindWindowExW(IntPtr parent, IntPtr after, string className, string? title);
    [DllImport("user32.dll")] private static extern IntPtr MonitorFromWindow(IntPtr window, uint flags);
    [DllImport("user32.dll")] private static extern IntPtr MonitorFromRect(ref ScreenRectangle rect, uint flags);
    [DllImport("user32.dll")] private static extern IntPtr MonitorFromPoint(PixelPoint point, uint flags);
    [DllImport("user32.dll", ExactSpelling = true)] private static extern bool GetMonitorInfoW(IntPtr monitor, ref MonitorInfo info);
    [DllImport("user32.dll")] private static extern bool GetWindowRect(IntPtr window, out ScreenRectangle rect);
    [DllImport("shell32.dll")] private static extern UIntPtr SHAppBarMessage(uint message, ref AppBarData data);
    [DllImport("shcore.dll")] private static extern int GetDpiForMonitor(IntPtr monitor, int type, out uint x, out uint y);
}
