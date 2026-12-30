using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Windows;
using System.Windows.Automation.Peers;
using System.Windows.Controls;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Shapes;
using System.Windows.Media.Effects;

namespace CodexPacer.Windows;

/// The island's shoulders and shadow, kept out of its own window so they never
/// take a click: concave fillets where an attached island meets the screen
/// edge, and a soft shadow under a floating one. A layered tool window that
/// passes every click to the window below, owned by the island so it shows,
/// hides and stays above with it.
internal sealed class IslandDecorationWindow : Window
{
    private readonly Canvas canvas = new() { IsHitTestVisible = false };
    private readonly ShadowPaint shadow = new();
    private readonly Path shoulders = new() { IsHitTestVisible = false };
    private readonly Path shoulderRim = new() { IsHitTestVisible = false, StrokeLineJoin = PenLineJoin.Round };
    private readonly Canvas alertDepth = new() { Visibility = Visibility.Collapsed, IsHitTestVisible = false };
    private readonly DropShadowEffect alertShadow = new() { Direction = 270, ShadowDepth = 14, BlurRadius = 34, Color = Colors.Black };
    private readonly Path alertShape = new() { Fill = Brushes.Black };
    private readonly Ellipse glow = new() { Height = 18, Effect = new BlurEffect { Radius = 18 } };
    private readonly Canvas glowArea = new();
    private Rect alertRegion;
    private (Rect Shell, CornerRadius Corners, Rect Clip, DpiScale Dpi)? alertClip;
    private (Rect Shell, CornerRadius Corners, Rect Clip, FlatSides Flat, double Depth, double Glow, Color Tint)? depthFrame;
    private MotionBounds? placed;
    private (Rect Shell, CornerRadius Corners, string Side, Color? Fill, Color? Rim, double Width, double Radius, bool Shadow)? drawn;
    /// The screen side the shoulders meet, or empty; read by the presentation checks.
    internal string ShoulderSide { get; private set; } = "";
    internal bool ShowsShadow => shadow.Visibility == Visibility.Visible;
    protected override AutomationPeer OnCreateAutomationPeer() => new DecorationPeer(this);

    // Windows includes owned HWNDs in the island's automation tree. Only the island has controls.
    private sealed class DecorationPeer(IslandDecorationWindow owner) : WindowAutomationPeer(owner)
    {
        protected override bool IsControlElementCore() => false;
        protected override bool IsContentElementCore() => false;
        protected override List<AutomationPeer>? GetChildrenCore() => null;
    }

    internal IslandDecorationWindow(Window owner)
    {
        AllowsTransparency = true; WindowStyle = WindowStyle.None; ResizeMode = ResizeMode.NoResize;
        ShowInTaskbar = false; ShowActivated = false; Topmost = true; Focusable = false;
        Background = Brushes.Transparent; Content = canvas; IsHitTestVisible = false; Owner = owner;
        SourceInitialized += (_, _) => NativeWindowBounds.MakeInputTransparent(this);
        // Crossing a DPI boundary makes WPF apply its own size; place the window again.
        DpiChanged += (_, _) => { placed = null; depthFrame = null; };
        alertShape.Effect = alertShadow;
        alertDepth.Children.Add(alertShape); glowArea.Children.Add(glow); alertDepth.Children.Add(glowArea);
        canvas.Children.Add(alertDepth);
        canvas.Children.Add(shadow); canvas.Children.Add(shoulders); canvas.Children.Add(shoulderRim);
    }
    /// `bounds` is this window in screen points and `shell` the island inside it;
    /// `side` names the screen edge for shoulders, empty for none.
    internal void Present(MotionBounds bounds, Rect shell, CornerRadius corners, string side, Brush fill, Brush? rim, double rimWidth,
        double radius, bool castShadow)
    {
        if (PresentationTestDisplay.Current is { } display) bounds = display.ClipCanvas(bounds);
        Place(bounds);
        if (alertClip != null)
        {
            try { NativeWindowBounds.ClipToPolygon(new WindowInteropHelper(this).Handle, null); }
            catch (Win32Exception) { Conceal(); return; }
            alertClip = null;
        }
        alertDepth.Visibility = Visibility.Collapsed; depthFrame = null;
        var local = new Rect(shell.X - bounds.X, shell.Y - bounds.Y, shell.Width, shell.Height);
        PaintDecoration(local, corners, side, fill, rim, rimWidth, radius, castShadow, bounds);
    }
    private void Place(MotionBounds bounds)
    {
        if (!IsVisible)
        {
            Left = bounds.X; Top = bounds.Y; Width = bounds.Width; Height = bounds.Height;
            Show(); placed = null;
        }
        if (placed != bounds) { NativeWindowBounds.Apply(this, bounds); placed = bounds; drawn = null; }
        canvas.Width = bounds.Width; canvas.Height = bounds.Height;
    }
    internal void PresentAlert(MotionBounds bounds, MotionBounds shell, Geometry outline, CornerRadius corners, AlertFace face,
        Color tint, FlatSides flat, MotionBounds work)
    {
        if (PresentationTestDisplay.Current is { } display) bounds = display.ClipCanvas(bounds);
        Place(bounds);
        drawn = null; ShoulderSide = "";
        shoulders.Visibility = shoulderRim.Visibility = shadow.Visibility = Visibility.Collapsed;
        alertDepth.Visibility = Visibility.Visible;
        var local = new Rect(shell.X - bounds.X, shell.Y - bounds.Y, shell.Width, shell.Height);
        var left = (flat & FlatSides.Left) != 0 ? local.Left : 0;
        var right = (flat & FlatSides.Right) != 0 ? local.Right : bounds.Width;
        var top = (flat & FlatSides.Top) != 0 ? local.Top : 0;
        bool bottomDock = (flat & FlatSides.Bottom) != 0;
        var bottom = bottomDock ? local.Bottom : bounds.Height;
        var clip = Rect.Intersect(new Rect(new Point(left, top), new Point(right, bottom)),
            new Rect(work.X - bounds.X, work.Y - bounds.Y, work.Width, work.Height));
        var key = (local, corners, clip, flat, face.Depth, face.Glow, tint);
        if (depthFrame == key) return;
        depthFrame = key;
        var shape = outline.Clone(); shape.Transform = new TranslateTransform(local.X, local.Y); shape.Freeze();
        alertShape.Data = shape; alertShadow.Opacity = .32 * face.Depth;
        alertShadow.Direction = bottomDock ? 90 : 270;
        alertDepth.Width = bounds.Width; alertDepth.Height = bounds.Height;
        // The owned shadow window sits above the text. Keep its native region
        // off the text even if Windows paints the transparent pixels opaque.
        var region = (local, corners, clip, Dpi: VisualTreeHelper.GetDpi(this));
        if (alertClip?.Equals(region) != true)
        {
            alertDepth.Clip = new CombinedGeometry(GeometryCombineMode.Exclude, new RectangleGeometry(clip), shape);
            var outside = new CombinedGeometry(GeometryCombineMode.Exclude, new RectangleGeometry(clip),
                InnerFace(local, corners, 1 / region.Dpi.DpiScaleX));
            try { NativeWindowBounds.ClipDecoration(new WindowInteropHelper(this).Handle, outside, region.Dpi); }
            catch (Win32Exception) { depthFrame = null; Conceal(); return; }
            alertClip = region;
        }
        glowArea.Width = bounds.Width; glowArea.Height = bounds.Height;
        glowArea.Clip = new RectangleGeometry(bottomDock ? new Rect(0, 0, bounds.Width, Math.Max(0, local.Top))
            : new Rect(0, local.Bottom, bounds.Width, Math.Max(0, bounds.Height - local.Bottom)));
        glow.Width = .62 * local.Width; Canvas.SetLeft(glow, local.Left + .19 * local.Width);
        Canvas.SetTop(glow, bottomDock ? local.Top + 6 - glow.Height : local.Bottom - 6);
        glow.Opacity = face.Glow; glow.Fill = DesktopAppearance.Ink(tint);
        alertRegion = local; alertRegion.Inflate(68, 68);
        alertRegion.Intersect(clip);
    }
    /// The alert face without its outermost pixel. A native region has hard edges;
    /// the face's own edge is smooth and blends with the shadow below it.
    private static Geometry InnerFace(Rect face, CornerRadius corners, double pixel)
    {
        double Inner(double radius) => Math.Max(0, radius - pixel);
        var inner = IslandWindow.ClipShape(Math.Max(0, face.Width - 2 * pixel), Math.Max(0, face.Height - 2 * pixel),
            new(Inner(corners.TopLeft), Inner(corners.TopRight), Inner(corners.BottomRight), Inner(corners.BottomLeft))).Clone();
        inner.Transform = new TranslateTransform(face.X + pixel, face.Y + pixel);
        return inner;
    }
    private void PaintDecoration(Rect local, CornerRadius corners, string side, Brush fill, Brush? rim, double rimWidth,
        double radius, bool castShadow, MotionBounds bounds)
    {
        // An unchanged frame keeps its geometry, so a settled island draws nothing new.
        var next = (local, corners, side, (fill as SolidColorBrush)?.Color, (rim as SolidColorBrush)?.Color, rimWidth, radius, castShadow);
        if (drawn == next) return;
        drawn = next;
        ShoulderSide = side;
        if (side.Length == 1 && radius > 0)
        {
            var (fills, curves) = Shoulders(local, side[0], radius);
            shoulders.Data = fills; shoulders.Fill = fill; shoulders.Visibility = Visibility.Visible;
            shoulderRim.Data = curves; shoulderRim.Stroke = rim; shoulderRim.StrokeThickness = rimWidth;
            shoulderRim.Visibility = rim == null ? Visibility.Collapsed : Visibility.Visible;
        }
        else { shoulders.Visibility = shoulderRim.Visibility = Visibility.Collapsed; shoulders.Data = shoulderRim.Data = null; }
        shadow.Visibility = castShadow ? Visibility.Visible : Visibility.Collapsed;
        if (castShadow) shadow.Set(local, Math.Min(corners.TopLeft, Math.Min(local.Width, local.Height) / 2), bounds.Width, bounds.Height);
    }
    internal void Conceal() { if (IsVisible) Hide(); placed = null; drawn = null; }
    /// The outer bounds of what this window draws, in screen points: the
    /// shoulders and the shadow, each empty when not drawn. Read by the overlay probe.
    internal (Rect Shoulders, Rect Shadow) Regions
    {
        get
        {
            if (!IsVisible || placed is not { } at) return (Rect.Empty, Rect.Empty);
            Rect Screen(Rect local) => local.IsEmpty ? local : new(local.X + at.X, local.Y + at.Y, local.Width, local.Height);
            if (alertDepth.Visibility == Visibility.Visible) return (Rect.Empty, Screen(alertRegion));
            if (drawn is not { } frame) return (Rect.Empty, Rect.Empty);
            var fills = shoulders.Visibility == Visibility.Visible && shoulders.Data != null ? shoulders.Data.Bounds : Rect.Empty;
            return (Screen(fills), Screen(ShowsShadow ? ShadowPaint.Extent(frame.Shell) : Rect.Empty));
        }
    }
    /// Two fillets at the island's ends against `side`, each a quarter circle
    /// of `radius` that flares the island into the screen edge, with a sliver
    /// reaching into the island so no seam shows between them.
    internal static (Geometry Fills, Geometry Curves) Shoulders(Rect shell, char side, double radius)
    {
        double r = radius, seam = 1.5;
        var fills = new StreamGeometry(); var curves = new StreamGeometry();
        using (var fill = fills.Open())
        using (var curve = curves.Open())
        {
            void Fillet(Point corner, Point outer, Point inner, SweepDirection sweep, Rect overlap)
            {
                fill.BeginFigure(corner, true, true); fill.LineTo(outer, false, false);
                fill.ArcTo(inner, new Size(r, r), 0, false, sweep, false, false);
                fill.BeginFigure(overlap.TopLeft, true, true); fill.LineTo(overlap.TopRight, false, false);
                fill.LineTo(overlap.BottomRight, false, false); fill.LineTo(overlap.BottomLeft, false, false);
                curve.BeginFigure(outer, false, false); curve.ArcTo(inner, new Size(r, r), 0, false, sweep, true, false);
            }
            switch (side)
            {
                case 't':
                    Fillet(shell.TopLeft, new(shell.Left - r, shell.Top), new(shell.Left, shell.Top + r), SweepDirection.Clockwise, new(shell.Left, shell.Top, seam, r));
                    Fillet(shell.TopRight, new(shell.Right + r, shell.Top), new(shell.Right, shell.Top + r), SweepDirection.Counterclockwise, new(shell.Right - seam, shell.Top, seam, r));
                    break;
                case 'b':
                    Fillet(shell.BottomLeft, new(shell.Left - r, shell.Bottom), new(shell.Left, shell.Bottom - r), SweepDirection.Counterclockwise, new(shell.Left, shell.Bottom - r, seam, r));
                    Fillet(shell.BottomRight, new(shell.Right + r, shell.Bottom), new(shell.Right, shell.Bottom - r), SweepDirection.Clockwise, new(shell.Right - seam, shell.Bottom - r, seam, r));
                    break;
                case 'l':
                    Fillet(shell.TopLeft, new(shell.Left, shell.Top - r), new(shell.Left + r, shell.Top), SweepDirection.Counterclockwise, new(shell.Left, shell.Top, r, seam));
                    Fillet(shell.BottomLeft, new(shell.Left, shell.Bottom + r), new(shell.Left + r, shell.Bottom), SweepDirection.Clockwise, new(shell.Left, shell.Bottom - seam, r, seam));
                    break;
                case 'r':
                    Fillet(shell.TopRight, new(shell.Right, shell.Top - r), new(shell.Right - r, shell.Top), SweepDirection.Clockwise, new(shell.Right - r, shell.Top, r, seam));
                    Fillet(shell.BottomRight, new(shell.Right, shell.Bottom + r), new(shell.Right - r, shell.Bottom), SweepDirection.Counterclockwise, new(shell.Right - r, shell.Bottom - seam, r, seam));
                    break;
            }
        }
        fills.Freeze(); curves.Freeze(); return (fills, curves);
    }

    /// A soft shadow below a floating island, built from rings that fade with
    /// distance. The island's own area stays clear, so nothing darkens its surface.
    private sealed class ShadowPaint : FrameworkElement
    {
        private const double Blur = 18, Fall = 6;
        private const int Steps = 10;
        private Rect shell;
        private double radius;
        internal ShadowPaint() { IsHitTestVisible = false; }
        /// The outermost ring, which contains every smaller one.
        internal static Rect Extent(Rect shell) => new(shell.X - Blur, shell.Y - Blur + Fall, shell.Width + 2 * Blur, shell.Height + 2 * Blur);
        internal void Set(Rect value, double corner, double width, double height)
        {
            if (shell == value && radius == corner && Width == width && Height == height) return;
            shell = value; radius = corner; Width = width; Height = height; InvalidateVisual();
        }
        protected override void OnRender(DrawingContext drawing)
        {
            if (shell.Width <= 0 || shell.Height <= 0) return;
            var island = new RectangleGeometry(shell, radius, radius); island.Freeze();
            for (int step = Steps; step >= 1; step--)
            {
                double t = step / (double)Steps, grow = Blur * t;
                var area = new Rect(shell.X - grow, shell.Y - grow + Fall * t, shell.Width + 2 * grow, shell.Height + 2 * grow);
                var ring = new CombinedGeometry(GeometryCombineMode.Exclude, new RectangleGeometry(area, radius + grow, radius + grow), island);
                ring.Freeze();
                var ink = new SolidColorBrush(Color.FromArgb((byte)Math.Round(255 * 0.05 * (1 - t * 0.6)), 0, 0, 0)); ink.Freeze();
                drawing.DrawGeometry(ink, null, ring);
            }
        }
    }
}
