using System;
using System.Diagnostics;
using System.Windows;
using System.Windows.Automation.Peers;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Effects;
using System.Windows.Shapes;
using System.Windows.Threading;

namespace CodexPacer.Windows;

internal sealed class CollapseExpandPreview : Viewbox, IDisposable
{
    private const double SceneWidth = 640, SceneHeight = 190, Period = 8;
    private static readonly string EngineDirectory = System.IO.Path.Combine(AppContext.BaseDirectory, "Engine");
    private static readonly MotionBounds Bar = Centered(300, 32), Panel = Centered(404, 174);
    private readonly MotionFrame bar, line, alert;
    private readonly NativeMotion.Radius alertRadius;
    private readonly Grid island = new() { Name = "PreviewIsland" };
    private readonly Border surface = new(), handle = new();
    private readonly Grid header = new() { Name = "PreviewHeader", Width = Bar.Width, Height = Bar.Height };
    private readonly BlurEffect headerBlur = new();
    // The welcome picture is quarter size. Three times its content gives the 75% panel.
    private readonly Viewbox rows = new() { Width = 303, Height = 174 };
    private readonly Canvas layers = new();
    private readonly FrameworkElement pointer = GuideArt.Pointer(42);
    private readonly Ellipse pulse = new() { Stroke = Brushes.White, StrokeThickness = 2 };
    private readonly DispatcherTimer timer = new() { Interval = TimeSpan.FromSeconds(1.0 / 30) };
    private readonly Stopwatch clock = new();
    private long cycle;
    private bool visible, animations, disposed, click, light, attached;
    private bool? contentLight;
    private Point over;
    private MotionFrame rest;
    private MotionFrame? drawn;
    private NativeMotion? openAlert, closeAlert, openPanel, closePanel;
    private EngineTaskAlert? sample;
    private EngineAlertPalette? palette;
    private TaskAlertView? alertView;
    private (string Hide, bool CanHide, bool Popups, string Expand, string Material)? preferences;
    internal bool Running => timer.IsEnabled;
    protected override AutomationPeer OnCreateAutomationPeer() => new DecorativePeer(this);

    internal CollapseExpandPreview()
    {
        Name = "CollapseExpandPreview"; IsHitTestVisible = false; Stretch = Stretch.Uniform;
        var desk = GuideArt.Desktop(SceneWidth, SceneHeight, Bar.Height); Child = desk;
        GuideArt.Place(desk, island, 0, 0); GuideArt.Place(desk, pulse, 0, 0); GuideArt.Place(desk, pointer, 0, 0);
        pointer.Visibility = pulse.Visibility = Visibility.Collapsed;
        handle.SetResourceReference(Border.BackgroundProperty, "SettingsSecondary");
        island.Children.Add(surface); island.Children.Add(handle); island.Children.Add(layers);
        header.Children.Add(HeaderMark(26, .55, HorizontalAlignment.Left)); header.Children.Add(HeaderMark(34, .38, HorizontalAlignment.Right));
        GuideArt.Place(layers, header, 0, 0); GuideArt.Place(layers, rows, 0, 0);
        using var barMotion = new NativeMotion(EngineDirectory, Bar);
        bar = barMotion.At(0); alertRadius = barMotion.AlertRadius;
        barMotion.RetargetTo(Centered(barMotion.AlertWidth, barMotion.AlertHeight), MotionRest.Alert, 0, reduceMotion: true);
        alert = barMotion.SettledAt(0);
        var hidden = new NativeLayout(EngineDirectory).HiddenFrame(Bar, edge: null, feedback: false)!.Value;
        using var lineMotion = new NativeMotion(EngineDirectory, hidden, MotionRest.Hidden);
        line = lineMotion.At(0);
        timer.Tick += Tick;
    }
    private static MotionBounds Centered(double width, double height) => new((SceneWidth - width) / 2, 0, width, height);
    private static Border HeaderMark(double width, double opacity, HorizontalAlignment side) => new()
    {
        Width = width, Height = 5, Margin = new Thickness(14, 0, 14, 0), CornerRadius = new CornerRadius(2.5),
        HorizontalAlignment = side, VerticalAlignment = VerticalAlignment.Center, Opacity = opacity
    };

    internal void Refresh(DesktopPreferences value, bool canHide)
    {
        var next = (Hide: value.IslandHideMode, CanHide: canHide, Popups: value.IslandAlertPopups,
            Expand: value.IslandExpandMode, Material: value.IslandAppearance);
        if (preferences == next) return;
        preferences = next;
        if (visible && !Running) Restart();
    }
    internal void SetSample(EngineTaskAlert value, EngineAlertPalette colors)
    {
        sample = value; palette = colors;
        if (visible && !animations) Restart();
    }
    internal void SetMotion(bool shown, bool animate)
    {
        if (disposed || (visible == shown && animations == animate)) return;
        visible = shown; animations = animate; Restart();
    }
    private void Restart()
    {
        timer.Stop(); clock.Reset(); ReleaseMotions();
        if (!visible || preferences == null) return;
        BeginCycle();
        if (animations) { cycle = 0; clock.Start(); timer.Start(); }
    }
    private void BeginCycle()
    {
        var p = preferences!.Value;
        bool hidden = p.CanHide && p.Hide != "never", nextLight = p.Material == "liquidGlassLight";
        attached = p.CanHide; rest = hidden ? line : bar; click = p.Expand == "click";
        over = hidden ? new(SceneWidth / 2 + 12, line.Bounds.Height / 2) : new(SceneWidth / 2 + 40, 8);
        surface.Background = GuideArt.IslandFill(p.Material);
        var content = p.Popups ? sample : null;
        if (alertView?.Alert != content || light != nextLight)
        {
            if (alertView != null) layers.Children.Remove(alertView);
            alertView = content == null ? null : new TaskAlertView(content, palette!, nextLight, alert.Bounds.Width) { Height = alert.Bounds.Height };
            if (alertView != null) layers.Children.Add(alertView);
        }
        light = nextLight; drawn = null;
        if (animations)
        {
            var kind = hidden ? MotionRest.Hidden : MotionRest.Bar;
            if (alertView != null)
            {
                openAlert = Segment(rest.Bounds, kind, alert.Bounds, MotionRest.Alert, 1.2);
                closeAlert = Segment(alert.Bounds, MotionRest.Alert, rest.Bounds, kind, 3.6);
            }
            openPanel = Segment(rest.Bounds, kind, Panel, MotionRest.Panel, 4.8);
            closePanel = Segment(Panel, MotionRest.Panel, rest.Bounds, kind, 7);
        }
        Draw(!animations && alertView != null ? alert : rest); DrawPointer(0);
    }
    // The bridge's default position (0) is top center and its default black header is off.
    private static NativeMotion Segment(MotionBounds from, MotionRest fromRest, MotionBounds to, MotionRest toRest, double start)
    {
        var motion = new NativeMotion(EngineDirectory, from, fromRest);
        motion.RetargetTo(to, toRest, start); return motion;
    }
    private void Tick(object? sender, EventArgs args)
    {
        double elapsed = clock.Elapsed.TotalSeconds, t = elapsed % Period;
        long next = (long)(elapsed / Period);
        if (next != cycle) { cycle = next; ReleaseMotions(); BeginCycle(); }
        Draw(t switch
        {
            >= 1.2 and < 3.6 when openAlert != null => openAlert.At(t),
            >= 3.6 and < 4 when closeAlert != null => closeAlert.At(t),
            >= 4.8 and < 7 => openPanel!.At(t),
            >= 7 and < 7.4 => closePanel!.At(7 + (t - 7) * 1.25),
            _ => rest
        });
        DrawPointer(t);
    }
    private void Draw(MotionFrame frame)
    {
        if (drawn == frame) return;
        drawn = frame;
        var b = frame.Drawing; island.Width = b.Width; island.Height = b.Height;
        Canvas.SetLeft(island, b.X); Canvas.SetTop(island, b.Y);
        double collapsed = CompactMetrics.Standard.Radius;
        double radius = collapsed + (27 - collapsed) * frame.Expansion + (line.Bounds.Height / 2 - collapsed) * frame.Hidden;
        if (frame.Alert.HasAlert) radius += (alertRadius(b.Height) - radius) * frame.Alert.Shape;
        radius = Math.Clamp(radius, 0, Math.Min(b.Width / 2, attached ? b.Height : b.Height / 2));
        // As on the island, an attached line also rounds its top corners; an attached alert keeps a flat top.
        double top = attached ? Math.Min(radius, line.Bounds.Height / 2 * frame.Hidden * (frame.Alert.HasAlert ? 1 - frame.Alert.Shape : 1)) : radius;
        island.Clip = IslandWindow.ClipShape(b.Width, b.Height, new CornerRadius(top, top, radius, radius));
        double opacity = frame.Alert.HasAlert ? frame.Alert.SurfaceOpacity : 1;
        surface.Opacity = (1 - frame.HandleOpacity) * opacity; handle.Opacity = frame.HandleOpacity * opacity;
        bool nextLight = light && frame.BlackOpacity < .5;
        if (contentLight != nextLight)
        {
            contentLight = nextLight; rows.Child = WelcomeGestureScene.PanelContent(nextLight);
            foreach (Border mark in header.Children) mark.Background = nextLight ? Brushes.Black : Brushes.White;
        }
        header.Visibility = frame.Header > 0 && frame.Content < 1 ? Visibility.Visible : Visibility.Collapsed;
        if (header.Visibility == Visibility.Visible)
        {
            Canvas.SetLeft(header, (b.Width - Bar.Width) / 2); header.Opacity = frame.Header * (1 - frame.Content);
            headerBlur.Radius = frame.Alert.HasAlert ? frame.Alert.HeaderBlur : 0;
            header.Effect = headerBlur.Radius > 0 ? headerBlur : null;
        }
        Canvas.SetLeft(rows, (b.Width - rows.Width) / 2); rows.Opacity = frame.Content;
        if (alertView == null) return;
        alertView.Visibility = frame.Alert.HasAlert ? Visibility.Visible : Visibility.Collapsed;
        if (!frame.Alert.HasAlert) return;
        Canvas.SetLeft(alertView, (b.Width - alertView.Width) / 2); Canvas.SetTop(alertView, 0);
        alertView.Apply(frame.Alert);
    }
    private void DrawPointer(double t)
    {
        bool pointing = t is >= 4 and < 7, pressing = click && t is >= 4.7 and < 5;
        pointer.Visibility = pointing ? Visibility.Visible : Visibility.Collapsed;
        pulse.Visibility = pressing ? Visibility.Visible : Visibility.Collapsed;
        if (!pointing) return;
        double reach = Smooth((t - 4) / .6) * (1 - Smooth((t - 6.6) / .4));
        Point away = new(.82 * SceneWidth, SceneHeight), tip = away + (over - away) * reach;
        Canvas.SetLeft(pointer, tip.X); Canvas.SetTop(pointer, tip.Y);
        if (!pressing) return;
        double p = (t - 4.7) / .3, size = 10 + 26 * Smooth(p);
        pulse.Width = pulse.Height = size; pulse.Opacity = .9 * (1 - p);
        Canvas.SetLeft(pulse, over.X - size / 2); Canvas.SetTop(pulse, over.Y - size / 2);
    }
    private static double Smooth(double x) { x = Math.Clamp(x, 0, 1); return x * x * (3 - 2 * x); }
    private void ReleaseMotions()
    {
        openAlert?.Dispose(); closeAlert?.Dispose(); openPanel?.Dispose(); closePanel?.Dispose();
        openAlert = closeAlert = openPanel = closePanel = null;
    }
    public void Dispose()
    {
        disposed = true; visible = false; timer.Stop(); timer.Tick -= Tick; clock.Stop(); ReleaseMotions();
    }
}
