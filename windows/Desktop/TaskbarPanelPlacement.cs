using System;

namespace CodexPacer.Windows;

internal readonly record struct TaskbarAnchor(MotionBounds Icon, IslandEdge Edge, MotionBounds Taskbar,
    ScreenRectangle Monitor, ScreenRectangle WorkArea, uint Dpi)
{
    internal double Scale => Dpi / 96.0;
    internal MotionBounds Frame(double width, double height) =>
        TaskbarPanelPlacement.Frame(Icon, Edge, Taskbar, WorkArea, width, height, Scale);
}

internal static class TaskbarPanelPlacement
{
    // The anchor, work area and result use physical pixels. The desired size is in WPF points.
    internal static MotionBounds Frame(MotionBounds icon, IslandEdge edge, MotionBounds taskbar, ScreenRectangle workArea,
        double panelWidth, double panelHeight, double dpiScale)
    {
        const double gap = 12;
        double left = workArea.Left + gap, top = workArea.Top + gap;
        double right = workArea.Right - gap, bottom = workArea.Bottom - gap;
        switch (edge)
        {
            case IslandEdge.Top: top = Math.Max(top, taskbar.Y + taskbar.Height + gap); break;
            case IslandEdge.Bottom: bottom = Math.Min(bottom, taskbar.Y - gap); break;
            case IslandEdge.Left: left = Math.Max(left, taskbar.X + taskbar.Width + gap); break;
            case IslandEdge.Right: right = Math.Min(right, taskbar.X - gap); break;
        }
        double width = Math.Clamp(Math.Round(panelWidth * dpiScale), 1, Math.Max(1, right - left));
        double height = Math.Clamp(Math.Round(panelHeight * dpiScale), 1, Math.Max(1, bottom - top));
        double x = edge == IslandEdge.Left ? left : edge == IslandEdge.Right ? right - width : icon.X + (icon.Width - width) / 2;
        double y = edge == IslandEdge.Top ? top : edge == IslandEdge.Bottom ? bottom - height : icon.Y + (icon.Height - height) / 2;
        return new(Math.Clamp(Math.Round(x), left, Math.Max(left, right - width)),
            Math.Clamp(Math.Round(y), top, Math.Max(top, bottom - height)), width, height);
    }

    internal static bool ConsumesClick(long? deactivationCloseAt, long clickAt) =>
        deactivationCloseAt is long closedAt && clickAt >= closedAt && clickAt - closedAt <= 400;
}
