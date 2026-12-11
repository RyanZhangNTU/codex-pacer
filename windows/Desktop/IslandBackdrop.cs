using System;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Threading;
using System.Runtime.InteropServices;

namespace CodexPacer.Windows;

public partial class IslandWindow
{
    private static readonly Brush SurfaceBlack = PacerPalette.Ink(0, 0, 0);
    // Alpha zero makes a layered HWND pass otherwise-empty areas to the next
    // window. One alpha step keeps the existing WPF controls' input surface.
    private static readonly Brush SurfaceInput = PacerPalette.Ink(0, 0, 0, 1);
    private BackdropController? backdrop;
    private HwndSource? backdropSource;
    private double[]? taskbarRegion;
    private PathGeometry? taskbarContour;
    private string islandAppearance = "classic";
    private bool destinationBlackHeader;
    private readonly Func<IBackdropSystemSource>? backdropSystemFactory;
    private readonly Func<Window, ICompositionBackdrop>? backdropFactory;
    private BackdropDecision? announcedSurface;
    private bool announcedGlass;
    internal event Action? SurfaceChanged;
    internal BackdropDecision SurfaceDecision => backdrop?.Decision ?? BackdropPolicy.Resolve(islandAppearance,
        new(Environment.OSVersion.Version.Build, true, SystemParameters.HighContrast));
    internal bool GlassVisible => backdrop?.Glass == true;
    internal IntPtr BackdropWindowHandle => backdrop?.WindowHandle ?? IntPtr.Zero;
    private void InitializeBackdrop()
    {
        SourceInitialized += (_, _) =>
        {
            if (presentationStopped) return;
            void Post(Action value) => Dispatcher.BeginInvoke(value, DispatcherPriority.ContextIdle);
            var system = backdropSystemFactory?.Invoke() ?? new AppearanceBackdropSource(appearance);
            backdrop = new(system, () => backdropFactory?.Invoke(this) ?? new NativeCompositionBackdrop(this, light: islandAppearance == "liquidGlassLight"), Post);
            backdrop.Changed += RefreshSurface;
            backdropSource = HwndSource.FromHwnd(new WindowInteropHelper(this).Handle);
            var hwnd = new WindowInteropHelper(this).Handle;
            SetWindowLongPtr(hwnd, -20, new IntPtr(GetWindowLongPtr(hwnd, -20).ToInt64() | 0x08000000L | 0x80));
            // Other apps can reorder WPF's ordinary hidden owner and pull the island out of the topmost band.
            // WS_EX_TOOLWINDOW already keeps the island off the taskbar and out of Alt+Tab.
            NativeWindowBounds.DetachOwner(hwnd);
            backdropSource?.AddHook(BackdropMessage);
            backdrop.Prefer(islandAppearance);
            RememberDisplay();
        };
        Loaded += (_, _) => SyncBackdrop();
    }
    private void PreferSurface(string value)
    {
        islandAppearance = value; backdrop?.Prefer(value); RefreshSurface();
    }
    private void RefreshSurface()
    {
        bool glass = GlassVisible && alertView?.Alert.Layout != "wings";
        var fill = appearance.Current.HighContrast ? DesktopAppearance.Ink(appearance.Current.Colors.Window)
            : alertView?.Alert.Layout == "wings" ? SurfaceBlack
            : glass && InTaskbarMode ? TaskbarGlassTint(islandAppearance == "liquidGlassLight", lastFrame.Alert.HasAlert ? lastFrame.Alert.Shape : null)
            : GlassVisible ? SurfaceInput : MaterialFill();
        double surface = lastFrame.Alert.HasAlert ? lastFrame.Alert.SurfaceOpacity : 1;
        if ((lastFrame.HandleOpacity > 0 || surface < 1) && !glass)
        {
            fill = fill.Clone();
            fill.Opacity = MaterialOpacity(lastFrame); fill.Freeze();
        }
        Shell.Background = fill;
        if (lastFrame.Window.Width > 0)
        {
            PaintHandle(lastFrame);
            UpdateRim(lastFrame.Drawing.Width, lastFrame.Drawing.Height, Shell.CornerRadius); UpdateDecoration(lastFrame);
        }
        double black = GlassVisible && !InTaskbarMode && layout.Attached ? Math.Clamp(lastFrame.BlackOpacity, 0, 1) : 0;
        HeaderBand.Opacity = surface;
        HeaderBand.Background = black > 0 ? PacerPalette.Ink(0, 0, 0, (byte)Math.Round(255 * black)) : Brushes.Transparent;
        var decision = SurfaceDecision;
        if (announcedSurface != decision || announcedGlass != GlassVisible)
        { announcedSurface = decision; announcedGlass = GlassVisible; SurfaceChanged?.Invoke(); }
    }
    // Match TintAlpha and Tone in the native backdrop. Shell.Opacity fades the
    // tint, rim and controls together in the layered window.
    private static Brush TaskbarGlassTint(bool light, double? alertShape)
    {
        var tint = new SolidColorBrush(light ? Color.FromRgb(246, 246, 248) : Color.FromRgb(11, 12, 14));
        tint.Opacity = alertShape is double shape
            ? light ? .62 + .18 * shape : .55 + .17 * shape
            : light ? .78 : .72;
        tint.Freeze();
        return tint;
    }
    private static double MaterialOpacity(MotionFrame frame) =>
        (1 - frame.HandleOpacity) * (frame.Alert.HasAlert ? frame.Alert.SurfaceOpacity : 1);
    private void SyncBackdrop(bool force = false, bool prepareTaskbar = false)
    {
        if (backdrop == null || presentationStopped || TaskbarPreparing && !prepareTaskbar) return;
        if (!IsVisible) { backdrop.Hide(); return; }
        if (!Shell.IsLoaded || Shell.ActualWidth <= 0 || Shell.ActualHeight <= 0) return;
        var clip = Shell.Clip ?? ClipShape(Shell.ActualWidth, Shell.ActualHeight, Shell.CornerRadius);
        var face = lastFrame.Alert;
        if (InTaskbarMode || prepareTaskbar)
        {
            if (taskbarCanvas == null) return;
            if (!backdrop.Decision.Glass && (taskbarProgress < 1 || !(TaskbarPanelOpen || ShowingAlert)))
            {
                // The transparent pixels pass input through while the solid face moves.
                if (!prepareTaskbar) ClearTaskbarRegion();
                return;
            }
            taskbarContour ??= clip.GetFlattenedPathGeometry(.1, ToleranceType.Absolute);
            var taskbarFrame = NativeCompositionBackdrop.FrameFromContour(this, Shell, taskbarContour, taskbarProgress);
            if (prepareTaskbar)
            {
                // Keep the content region empty and the underlay hidden while
                // applying the same contour and opacity as the real flyout.
                backdrop.PrepareFixedWindow(taskbarFrame);
                return;
            }
            if (taskbarRegion?.SequenceEqual(taskbarFrame.Polygon) != true)
            {
                NativeWindowBounds.ClipToPolygon(backdropSource!.Handle, taskbarFrame.Polygon);
                taskbarRegion = taskbarFrame.Polygon;
            }
            backdrop.Apply(taskbarFrame with { FixedWindow = true, AlertShape = face.HasAlert ? face.Shape : null }, force);
            return;
        }
        var frame = NativeCompositionBackdrop.Frame(this, Shell, clip, MaterialOpacity(lastFrame));
        backdrop.Apply(frame with { AlertShape = face.HasAlert ? face.Shape : null }, force); RefreshSurface();
    }
    private void ClearTaskbarRegion()
    {
        if (taskbarRegion == null) return;
        taskbarRegion = null;
        if (backdropSource is { IsDisposed: false } source) NativeWindowBounds.ClipToPolygon(source.Handle, null);
    }
    private IntPtr BackdropMessage(IntPtr hwnd, int message, IntPtr wparam, IntPtr lparam, ref bool handled)
    {
        if (message == 0x003D && TaskbarPreparing) { handled = true; return IntPtr.Zero; } // WM_GETOBJECT
        if (message == 0x0021 && !TaskbarPanelOpen) { handled = true; return new IntPtr(3); }
        if (message == 0x02E0) QueueMoveDpiRefresh();
        if (InTaskbarMode && message is (0x02E0 or 0x007E))
            Dispatcher.BeginInvoke(() => RefreshTaskbarAnchor(relayoutUnchanged: false), DispatcherPriority.Background);
        if (message is 0x02E0 or 0x007E or 0x0047) QueueDisplayRefresh();
        if (message is 0x007E or 0x031E) backdrop?.GraphicsChanged();
        if (message is 0x001A or 0x031A && appearance is SystemAppearanceSource source) source.Refresh();
        return IntPtr.Zero;
    }
    private void UpdateTaskbarActivation()
    {
        var hwnd = new WindowInteropHelper(this).Handle;
        if (hwnd == IntPtr.Zero) return;
        const long noActivate = 0x08000000, transparent = 0x20;
        long style = GetWindowLongPtr(hwnd, -20).ToInt64();
        long next = TaskbarPanelOpen ? style & ~noActivate : style | noActivate;
        next = InTaskbarMode && !TaskbarPanelOpen && !ShowingAlert ? next | transparent : next & ~transparent;
        if (next != style) SetWindowLongPtr(hwnd, -20, new IntPtr(next));
    }
    [DllImport("user32.dll", EntryPoint = "GetWindowLongPtrW")] private static extern IntPtr GetWindowLongPtr(IntPtr hwnd, int index);
    [DllImport("user32.dll", EntryPoint = "SetWindowLongPtrW")] private static extern IntPtr SetWindowLongPtr(IntPtr hwnd, int index, IntPtr value);
    private void DisposeBackdrop()
    {
        if (backdropSource is { IsDisposed: false }) backdropSource.RemoveHook(BackdropMessage);
        backdropSource = null;
        if (backdrop != null) { backdrop.Changed -= RefreshSurface; backdrop.Dispose(); backdrop = null; }
    }
}
