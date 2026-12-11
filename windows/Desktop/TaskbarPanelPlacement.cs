using System;

namespace CodexPacer.Windows;

internal readonly record struct TaskbarAnchor(MotionBounds Icon, IslandEdge Edge, MotionBounds Taskbar,
    ScreenRectangle Monitor, ScreenRectangle WorkArea, uint Dpi)
{
    internal double Scale => Dpi / 96.0;
    internal MotionBounds Frame(double width, double height) =>
        TaskbarPanelPlacement.Frame(Icon, Edge, Taskbar, WorkArea, width, height, Scale);
    internal (double X, double Y) TowardTaskbar => Edge switch
    {
        IslandEdge.Top => (0, -1), IslandEdge.Bottom => (0, 1),
        IslandEdge.Left => (-1, 0), _ => (1, 0)
    };
    internal double SlidePixels => Math.Min(TaskbarPanelPlacement.Gap, Math.Ceiling(10 * Scale));
    internal MotionBounds Canvas(double width)
    {
        var side = TowardTaskbar;
        var frame = Frame(width, double.PositiveInfinity);
        return new(frame.X + Math.Min(0, side.X) * SlidePixels, frame.Y + Math.Min(0, side.Y) * SlidePixels,
            frame.Width + Math.Abs(side.X) * SlidePixels, frame.Height + Math.Abs(side.Y) * SlidePixels);
    }
}

internal static class TaskbarPanelPlacement
{
    internal const double Gap = 12;
    // The anchor, work area and result use physical pixels. The desired size is in WPF points.
    internal static MotionBounds Frame(MotionBounds icon, IslandEdge edge, MotionBounds taskbar, ScreenRectangle workArea,
        double panelWidth, double panelHeight, double dpiScale)
    {
        double left = workArea.Left + Gap, top = workArea.Top + Gap;
        double right = workArea.Right - Gap, bottom = workArea.Bottom - Gap;
        switch (edge)
        {
            case IslandEdge.Top: top = Math.Max(top, taskbar.Y + taskbar.Height + Gap); break;
            case IslandEdge.Bottom: bottom = Math.Min(bottom, taskbar.Y - Gap); break;
            case IslandEdge.Left: left = Math.Max(left, taskbar.X + taskbar.Width + Gap); break;
            case IslandEdge.Right: right = Math.Min(right, taskbar.X - Gap); break;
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
