using System;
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
            : alertView?.Alert.Layout == "wings" ? SurfaceBlack : GlassVisible ? SurfaceInput : MaterialFill();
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
    private static double MaterialOpacity(MotionFrame frame) =>
        (1 - frame.HandleOpacity) * (frame.Alert.HasAlert ? frame.Alert.SurfaceOpacity : 1);
    private void SyncBackdrop(bool force = false)
    {
        if (backdrop == null || presentationStopped) return;
        if (!IsVisible) { backdrop.Hide(); return; }
        if (!Shell.IsLoaded || Shell.ActualWidth <= 0 || Shell.ActualHeight <= 0) return;
        var clip = Shell.Clip ?? ClipShape(Shell.ActualWidth, Shell.ActualHeight, Shell.CornerRadius);
        var face = lastFrame.Alert;
        var frame = NativeCompositionBackdrop.Frame(this, Shell, clip, MaterialOpacity(lastFrame));
        backdrop.Apply(frame with { AlertShape = face.HasAlert ? face.Shape : null }, force); RefreshSurface();
    }
    private IntPtr BackdropMessage(IntPtr hwnd, int message, IntPtr wparam, IntPtr lparam, ref bool handled)
    {
        if (message == 0x0021 && !TaskbarPanelOpen) { handled = true; return new IntPtr(3); }
        if (message == 0x02E0) QueueMoveDpiRefresh();
        if (message is 0x02E0 or 0x007E or 0x0047) QueueDisplayRefresh();
        if (message is 0x007E or 0x031E) backdrop?.GraphicsChanged();
        if (message is 0x001A or 0x031A && appearance is SystemAppearanceSource source) source.Refresh();
        return IntPtr.Zero;
    }
    private void UpdateTaskbarActivation()
    {
        var hwnd = new WindowInteropHelper(this).Handle;
        if (hwnd == IntPtr.Zero) return;
        const long noActivate = 0x08000000;
        long style = GetWindowLongPtr(hwnd, -20).ToInt64();
        long next = TaskbarPanelOpen ? style & ~noActivate : style | noActivate;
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
