using System;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Threading;

namespace CodexPacer.Windows;

public partial class IslandWindow
{
    internal bool IsMinimalNotch { get; private set; }
    internal ScreenRectangle NormalCollapsedBounds { get; private set; }
    private bool ShouldShowMinimalNotch => !expanded && !pinned && (move == null || move.Capture == MinimalLine && !move.Active)
        && !MoreButton.ContextMenu.IsOpen
        && latest?.Presentation?.Header.Attention == null
        && (compactPreferences.MinimalNotch || (compactPreferences.AutoAvoidApps && fullscreen.AvoidingApp));

    private Brush MinimalInk => appearance.Current.HighContrast ? SystemColors.WindowTextBrush : SystemColors.GrayTextBrush;

    private void SetMinimalLineVisibility()
    {
        // WPF releases capture if a drag's original element leaves the visual tree.
        MinimalLine.Visibility = IsMinimalNotch || move?.Capture == MinimalLine ? Visibility.Visible : Visibility.Collapsed;
    }

    internal static MotionBounds MinimalNotchFrame(IslandLayout collapsed)
    {
        var bar = collapsed.Target;
        const double length = 44, thickness = 4.5;
        bool side = collapsed.Position != 0;
        double width = side ? thickness : length, height = side ? length : thickness;
        double x = bar.X + (bar.Width - width) / 2, y = bar.Y + (bar.Height - height) / 2;
        if (side) x = collapsed.Position is 1 or 2 ? bar.X : bar.X + bar.Width - width;
        else if (collapsed.Attached || collapsed.Dock == IslandEdge.Top) y = bar.Y;
        else if (collapsed.Dock == IslandEdge.Bottom) y = bar.Y + bar.Height - height;
        return new(x, y, width, height);
    }

    private void RememberCollapsedBounds(MotionBounds bar)
    {
        var dpi = VisualTreeHelper.GetDpi(this);
        var pixels = new ScreenRectangle((int)Math.Floor(bar.X * dpi.DpiScaleX), (int)Math.Floor(bar.Y * dpi.DpiScaleY),
            (int)Math.Ceiling((bar.X + bar.Width) * dpi.DpiScaleX), (int)Math.Ceiling((bar.Y + bar.Height) * dpi.DpiScaleY));
        if (NormalCollapsedBounds == pixels) return;
        NormalCollapsedBounds = pixels;
        if (compactPreferences.AutoAvoidApps) occlusion?.Request();
    }

    // The hover line lets Windows deliver clicks to the original application.
    // That also means WPF receives no pointer events until the panel opens.
    private readonly DispatcherTimer notchHover = new() { Interval = TimeSpan.FromMilliseconds(70) };
    private double? notchEntered;
    private bool notchTransparent;
    private void SyncNotchInput()
    {
        bool passive = IsMinimalNotch && compactPreferences.IslandExpandMode == "hover" && !presentationStopped && IsVisible;
        var hwnd = new WindowInteropHelper(this).Handle;
        if (hwnd != IntPtr.Zero && passive != notchTransparent)
        {
            const int extendedStyle = -20;
            const long transparent = 0x20;
            long style = GetWindowLongPtr(hwnd, extendedStyle).ToInt64();
            SetWindowLongPtr(hwnd, extendedStyle, new IntPtr(passive ? style | transparent : style & ~transparent));
            notchTransparent = passive;
        }
        bool sample = passive && hwnd != IntPtr.Zero && presence.Present && !decorationsOccluded && !updateInputSuspended;
        if (sample && !notchHover.IsEnabled) notchHover.Start();
        else if (!sample) { notchHover.Stop(); notchEntered = null; }
    }

    private void SampleNotchPointer(object? sender, EventArgs args)
    {
        if (!IsMinimalNotch || !IsVisible || updateInputSuspended || presentationStopped) { SyncNotchInput(); return; }
        if (System.Windows.Forms.Control.MouseButtons != System.Windows.Forms.MouseButtons.None
            || !VisibleScreenBounds.Contains(PointerPixels()))
        { notchEntered = null; return; }
        double now = Clock();
        notchEntered ??= now;
        if (now - notchEntered.Value >= 0.4) SetExpanded(true);
    }
}
