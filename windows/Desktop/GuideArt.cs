using System;
using System.Collections.Generic;
using System.Linq;
using System.Windows;
using System.Windows.Automation.Peers;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Media.Imaging;
using System.Windows.Shapes;

namespace CodexPacer.Windows;

/// Drawings for the guide windows, sized like the Mac welcome guide.
internal static class GuideArt
{
    internal static readonly Color CodexTile = Color.FromRgb(125, 214, 196), ClaudeTile = Color.FromRgb(242, 156, 107), DeepSeekTile = Color.FromRgb(123, 147, 255);
    /// Other modules use their registry color, which the engine sends with each snapshot.
    internal static Color ProviderTile(string provider) => provider switch
    {
        "codex" => CodexTile, "claude" => ClaudeTile, "deepseek" => DeepSeekTile,
        _ => PacerPalette.Brand(provider) is { } brand && brand.Dark is { Length: 7 } hex
            && uint.TryParse(hex.AsSpan(1), System.Globalization.NumberStyles.HexNumber, System.Globalization.CultureInfo.InvariantCulture, out uint rgb)
            ? Color.FromRgb((byte)(rgb >> 16), (byte)(rgb >> 8), (byte)rgb) : Color.FromRgb(161, 161, 166)
    };
    internal static string ProviderSymbol(string provider) => provider switch
    {
        "codex" => "chevron.left.forwardslash.chevron.right", "claude" => "asterisk", "deepseek" => "water.waves", "opencode" => "chevron.left.forwardslash.chevron.right", _ => "circle.circle"
    };

    /// Release highlights name Mac symbols; the nearest drawn glyph stands in.
    internal static string Symbol(string symbol) => IconGlyph.Has(symbol) ? symbol : symbol switch
    {
        "flame" => "flame.fill", "network" => "point.3.connected.trianglepath.dotted", "cpu" => "speedometer", "hand.wave" => "hand.raised",
        "macwindow" => "rectangle.topthird.inset.filled", "sidebar.left" or "list.bullet.rectangle" => "text.alignleft",
        "circle.dashed" => "circle.circle",
        _ => "sparkle"
    };

    /// The same tinted tile as the Settings sidebar, at any size.
    internal static Border Tile(string symbol, Color color, double size, bool darkGlyph = false)
    {
        Color lighter = Color.FromRgb((byte)Math.Min(255, color.R + 10), (byte)Math.Min(255, color.G + 10), (byte)Math.Min(255, color.B + 10));
        return new Border
        {
            Width = size, Height = size, CornerRadius = new CornerRadius(size * 0.26), Background = new LinearGradientBrush(lighter, color, 90),
            VerticalAlignment = VerticalAlignment.Center,
            Child = new IconGlyph { Symbol = symbol, Width = size * 0.68, Height = size * 0.68, Ink = darkGlyph ? new SolidColorBrush(Color.FromArgb(184, 0, 0, 0)) : Brushes.White }
        };
    }

    internal static Brush Wallpaper(double width, double height)
    {
        var group = new DrawingGroup();
        var bounds = new RectangleGeometry(new Rect(0, 0, width, height));
        double half = (width + height) / 4;
        group.Children.Add(new GeometryDrawing(new LinearGradientBrush(new GradientStopCollection
        {
            new(Color.FromRgb(0x3D, 0x4D, 0x78), 0), new(Color.FromRgb(0x73, 0x5F, 0x8F), 0.52), new(Color.FromRgb(0xDB, 0x94, 0x78), 1)
        }, new Point(width / 2 - half, height / 2 - half), new Point(width / 2 + half, height / 2 + half))
        { MappingMode = BrushMappingMode.Absolute }, null, bounds));
        AddGlow(Color.FromRgb(77, 140, 191), 0.85, 0.20, 0.52, 0.36);
        AddGlow(Color.FromRgb(250, 199, 140), 0.90, 0.76, 0.62, 0.34);
        var brush = new DrawingBrush(group) { Stretch = Stretch.Fill }; brush.Freeze(); return brush;

        void AddGlow(Color color, double opacity, double x, double y, double reach)
        {
            var center = new Point(x * width, y * height);
            double dx = Math.Max(center.X, width - center.X), dy = Math.Max(center.Y, height - center.Y);
            double radius = Math.Max(1, reach * Math.Sqrt(dx * dx + dy * dy));
            var glow = new RadialGradientBrush(color, Color.FromArgb(0, color.R, color.G, color.B))
            {
                Opacity = opacity, MappingMode = BrushMappingMode.Absolute, Center = center, GradientOrigin = center, RadiusX = radius, RadiusY = radius
            };
            group.Children.Add(new GeometryDrawing(glow, null, bounds));
        }
    }

    /// The standard arrow pointer, tip at the top-left corner.
    internal static Path Pointer(double height)
    {
        double scale = height / 19.5;
        var points = new[] { new Point(0, 0), new Point(0, 17), new Point(4, 13), new Point(7, 19.5), new Point(9.5, 18.5), new Point(6.7, 12.2), new Point(12, 12.2) };
        var figure = new PathFigure { StartPoint = points[0], IsClosed = true };
        foreach (var point in points.Skip(1)) figure.Segments.Add(new LineSegment(point, true));
        return new Path { Data = new PathGeometry(new[] { figure }) { Transform = new ScaleTransform(scale, scale) }, Fill = Brushes.White, Stroke = Brushes.Black, StrokeThickness = 1.2 / scale * 0.6 };
    }

    internal static DoubleAnimation Fade(double from, double to) => new(from, to, TimeSpan.FromSeconds(0.4))
    { EasingFunction = new SineEase { EasingMode = EasingMode.EaseInOut }, FillBehavior = FillBehavior.Stop };

    /// A finished fade holds its end: a current value set beneath an animation
    /// is lost when the animation stops, and bound opacities stay bound.
    internal static void SetOpacity(UIElement element, double target, bool animate)
    {
        double from = element.Opacity;
        if (from == target && !DependencyPropertyHelper.GetValueSource(element, UIElement.OpacityProperty).IsAnimated) return;
        if (!animate)
        {
            element.BeginAnimation(UIElement.OpacityProperty, null);
            element.SetCurrentValue(UIElement.OpacityProperty, target);
            return;
        }
        var fade = Fade(from, target); fade.FillBehavior = FillBehavior.HoldEnd;
        element.BeginAnimation(UIElement.OpacityProperty, fade);
    }

    internal static Canvas Desktop(double width, double height, double menu)
    {
        var desk = new Canvas { Width = width, Height = height, Background = Wallpaper(width, height),
            Clip = new RectangleGeometry(new Rect(0, 0, width, height), 8, 8) };
        Place(desk, new Border { Width = width, Height = menu, Background = PacerPalette.Ink(0, 0, 0, 56) }, 0, 0);
        return desk;
    }

    internal static void Place(Canvas desk, FrameworkElement part, double left, double top)
    {
        Canvas.SetLeft(part, left); Canvas.SetTop(part, top); desk.Children.Add(part);
    }

    internal static ActivityBadge Badge(EngineHeader header, double size, bool light = false)
    {
        var badge = new ActivityBadge { PreviewLight = light }; badge.Update(header, false); badge.SetSize(size); return badge;
    }

    internal static CompactQuotaGlyph Quota(string provider, double size, double remaining, double? time = null, bool light = false)
    {
        var ring = new CompactQuotaGlyph { PreviewLight = light };
        ring.Update(new([new(provider, remaining, false, time)], "single", null), size);
        return ring;
    }

    private static TextBlock Value(string text, Brush ink) => new() { Text = text, FontSize = 9,
        FontWeight = FontWeights.SemiBold, Foreground = ink, VerticalAlignment = VerticalAlignment.Center };

    internal static Brush IslandFill(string appearance) => appearance switch
    {
        "graphite" => PacerPalette.Ink(49, 49, 54), "liquidGlass" => PacerPalette.Ink(30, 30, 34, 195),
        "liquidGlassLight" => PacerPalette.Ink(247, 247, 250, 219), _ => Brushes.Black
    };

    internal static Border MiniBar(EngineHeader header, int material = 0, int content = 0, bool attached = true, string? status = null)
    {
        bool light = material == 3;
        var primary = light ? Brushes.Black : Brushes.White;
        var line = new DockPanel { LastChildFill = false, Margin = new Thickness(7, 0, 7, 0) };
        void Add(FrameworkElement item, Dock side)
        {
            item.VerticalAlignment = VerticalAlignment.Center; item.Margin = new Thickness(2, 0, 2, 0);
            DockPanel.SetDock(item, side); line.Children.Add(item);
        }
        if (content != 2) Add(Badge(content == 3 ? header with { ActiveCount = 1, ActiveCountText = "1", ProgressAverage = null }
            : header, 12, light), Dock.Left);
        if (content == 0 || content == 2) Add(Value("42 t/s", primary), Dock.Left);
        if (content == 3)
        {
            if (status != null) Add(Value(status, primary), Dock.Left);
            Add(Value("42 t/s", primary), Dock.Right);
        }
        else if (content == 1)
        {
            Add(Value("¥86", PacerPalette.ProviderShade("deepseek", light)), Dock.Right);
        }
        else
        {
            var (provider, percent) = content == 2 ? ("claude", "81%") : ("codex", "58%");
            Add(Value(percent, PacerPalette.ProviderShade(provider, light)), Dock.Right);
            if (content == 2) Add(Quota("claude", 10, 81, light: light), Dock.Right);
            Add(Quota("codex", 10, 58, light: light), Dock.Right);
        }
        return new Border { Width = content == 0 ? 121 : 145, Height = 18, Child = line,
            Background = IslandFill(material switch { 1 => "graphite", 2 => "liquidGlass", 3 => "liquidGlassLight", _ => "classic" }),
            CornerRadius = attached ? new CornerRadius(0, 0, 8, 8) : new CornerRadius(9) };
    }

    internal static Border Strip(double width, double height) => new() { Width = width, Height = height,
        Background = Brushes.Black, BorderBrush = PacerPalette.CodexShade(false), BorderThickness = new Thickness(1.5), CornerRadius = new CornerRadius(7, 0, 0, 7) };

    internal static FrameworkElement Placement(bool attached, EngineHeader? header = null)
    {
        var desk = Desktop(296, 124, 14);
        if (attached)
            Place(desk, new Border { Width = 92, Height = 14, Background = Brushes.Black, CornerRadius = new CornerRadius(0, 0, 7, 7) }, 102, 0);
        else
        {
            if (header != null) Place(desk, MiniBar(header, attached: false), 50, 56);
            Place(desk, new Line { X2 = 90, Stroke = Brushes.White, Opacity = 0.5, StrokeThickness = 2, StrokeDashArray = [1, 3] }, 184, 64);
            Place(desk, Strip(16, 52), 282, 40);
        }
        Place(desk, Pointer(18), attached ? 198 : 132, 67);
        return new DecorativeBorder { Height = 124, Child = new Viewbox { Child = desk, Stretch = Stretch.Fill } };
    }

    internal static readonly TaskbarInk DarkTaskbar = new(false, "multicolor");
    internal static TaskbarIconFace TaskbarBadge(EngineHeader header, double size, bool warning = false) =>
        new(TaskbarFaceKind.Activity, header, BadgeOptions.Default, null, warning, DarkTaskbar, size);
    internal static TaskbarIconFace TaskbarQuota(double size, CompactRing? ring = null) =>
        new(TaskbarFaceKind.Quota, null, BadgeOptions.Default, new([ring ?? new CompactRing("claude", 64, false, 0.40)], "single", null), false, DarkTaskbar, size);

    internal static FrameworkElement TaskbarScene(bool tall = false)
    {
        const double width = 296, taskbarHeight = 20;
        double height = tall ? width * 2 / 3 : 124;
        var desk = Desktop(width, height, 0);
        Place(desk, new Border { Width = width, Height = taskbarHeight, Background = DarkTaskbar.Background }, 0, height - taskbarHeight);
        Place(desk, new Border { Width = 101, Height = 58, CornerRadius = new CornerRadius(8), Background = Brushes.Black,
            Child = WelcomeGestureScene.PanelContent(false) }, width - 109, height - taskbarHeight - 63);
        var tasks = new EngineHeader(2, null, new Dictionary<string, int> { ["codex"] = 1, ["claude"] = 1 }, null, null, null, false, "2");
        Place(desk, TaskbarBadge(tasks, 15), width - 56, height - 18);
        Place(desk, TaskbarQuota(15), width - 36, height - 18);
        Place(desk, new IconGlyph { Symbol = "chevron.up", Width = 8, Height = 8, Ink = Brushes.White }, width - 72, height - 14);
        Place(desk, new Border { Width = 10, Height = 4, CornerRadius = new CornerRadius(2), Background = PacerPalette.Overlay(118) }, width - 16, height - 12);
        return new DecorativeBorder { Height = tall ? double.NaN : height, Child = new Viewbox { Child = desk, Stretch = Stretch.Fill } };
    }
}

internal sealed class GuideColumns : Grid
{
    private readonly FrameworkElement steps;

    internal GuideColumns(FrameworkElement picture, FrameworkElement steps)
    {
        this.steps = steps;
        ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto }); ColumnDefinitions.Add(new ColumnDefinition());
        RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto }); RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        Children.Add(picture); Children.Add(steps);
        SetColumn(steps, 1); steps.Margin = new Thickness(CollaborationIntro.Gap, 4, 0, 0);
    }

    protected override Size MeasureOverride(Size constraint)
    {
        bool wide = constraint.Width >= CollaborationIntro.SideBySide;
        if (wide != (GetColumn(steps) == 1))
        {
            SetColumn(steps, wide ? 1 : 0); SetRow(steps, wide ? 0 : 1);
            SetColumnSpan(steps, wide ? 1 : 2);
            steps.Margin = wide ? new Thickness(CollaborationIntro.Gap, 4, 0, 0) : new Thickness(0, 16, 0, 0);
        }
        return base.MeasureOverride(constraint);
    }
}

internal sealed class GuidePageTransition(Grid root, FrameworkElement page)
{
    private DecorativeImage? outgoing;

    internal void Finish()
    {
        page.BeginAnimation(UIElement.OpacityProperty, null);
        page.Opacity = 1;
        if (outgoing == null) return;
        outgoing.BeginAnimation(UIElement.OpacityProperty, null);
        root.Children.Remove(outgoing); outgoing = null;
    }

    internal void Begin(bool animate)
    {
        Finish();
        if (!animate || page.ActualWidth <= 0 || page.ActualHeight <= 0) return;
        var dpi = VisualTreeHelper.GetDpi(page);
        var bitmap = new RenderTargetBitmap((int)Math.Ceiling(page.ActualWidth * dpi.DpiScaleX),
            (int)Math.Ceiling(page.ActualHeight * dpi.DpiScaleY), dpi.PixelsPerInchX, dpi.PixelsPerInchY, PixelFormats.Pbgra32);
        bitmap.Render(page); bitmap.Freeze();
        var picture = new DecorativeImage { Source = bitmap, IsHitTestVisible = false, Stretch = Stretch.Fill,
            Width = page.ActualWidth, Height = page.ActualHeight, VerticalAlignment = VerticalAlignment.Top };
        outgoing = picture; Grid.SetRow(picture, Grid.GetRow(page)); root.Children.Add(picture);
        var fadeOutTime = TimeSpan.FromSeconds(0.16);
        var fadeOut = new DoubleAnimation(1, 0, fadeOutTime) { EasingFunction = new SineEase { EasingMode = EasingMode.EaseIn }, FillBehavior = FillBehavior.HoldEnd };
        fadeOut.Completed += (_, _) =>
        {
            if (outgoing != picture) return;
            root.Children.Remove(picture); outgoing = null;
        };
        picture.BeginAnimation(UIElement.OpacityProperty, fadeOut);
        page.Opacity = 0;
        page.BeginAnimation(UIElement.OpacityProperty, new DoubleAnimation(0, 1, TimeSpan.FromSeconds(0.24))
        {
            BeginTime = fadeOutTime, EasingFunction = new SineEase { EasingMode = EasingMode.EaseOut }, FillBehavior = FillBehavior.HoldEnd
        });
    }
}

/// Pictures beside text that already says the same thing stay out of the
/// accessibility tree.
internal sealed class DecorativePeer(FrameworkElement owner) : FrameworkElementAutomationPeer(owner)
{
    protected override bool IsControlElementCore() => false;
    protected override bool IsContentElementCore() => false;
    protected override List<AutomationPeer>? GetChildrenCore() => null;
}

internal sealed class SampleSummary : Border
{
    protected override AutomationPeer OnCreateAutomationPeer() => new SummaryPeer(this);
    private sealed class SummaryPeer(SampleSummary owner) : FrameworkElementAutomationPeer(owner)
    {
        protected override AutomationControlType GetAutomationControlTypeCore() => AutomationControlType.Text;
        protected override List<AutomationPeer>? GetChildrenCore() => null;
    }
}

internal sealed class DecorativeImage : Image
{
    protected override AutomationPeer OnCreateAutomationPeer() => new DecorativePeer(this);
}

/// A drawn picture made of controls, such as another app's card.
internal sealed class DecorativeBorder : Border
{
    protected override AutomationPeer OnCreateAutomationPeer() => new DecorativePeer(this);
}

/// The bar opened under a pointer, drawn at a quarter of its size. Motion
/// is left to the island itself; this is its resting open state.
internal sealed class WelcomeGestureScene : Grid
{
    protected override AutomationPeer OnCreateAutomationPeer() => new DecorativePeer(this);
    internal WelcomeGestureScene()
    {
        Width = 132; Height = 88; ClipToBounds = true; Clip = new RectangleGeometry(new Rect(0, 0, 132, 88), 8, 8);
        Children.Add(new Border { Background = GuideArt.Wallpaper(Width, Height) });
        Children.Add(new Border { Height = 8, VerticalAlignment = VerticalAlignment.Top, Background = new SolidColorBrush(Color.FromArgb(56, 0, 0, 0)) });
        var panel = new Border { Width = 101, Height = 58, VerticalAlignment = VerticalAlignment.Top, HorizontalAlignment = HorizontalAlignment.Center,
            Background = Brushes.Black, CornerRadius = new CornerRadius(0, 0, 9, 9), Child = PanelContent() };
        Children.Add(panel);
        var pointer = GuideArt.Pointer(16); pointer.HorizontalAlignment = HorizontalAlignment.Left; pointer.VerticalAlignment = VerticalAlignment.Top; pointer.Margin = new Thickness(76, 4, 0, 0);
        Children.Add(pointer);
    }
    internal static Grid PanelContent(bool? light = null)
    {
        var codex = light.HasValue ? PacerPalette.ProviderShade("codex", light.Value) : PacerPalette.Codex;
        var claude = light.HasValue ? PacerPalette.ProviderShade("claude", light.Value) : PacerPalette.Claude;
        byte ink = light == true ? (byte)0 : (byte)255;
        var primary = PacerPalette.Ink(ink, ink, ink, 178); var secondary = PacerPalette.Ink(ink, ink, ink, 77);
        var content = new StackPanel { Margin = new Thickness(8, 12, 8, 0) };
        foreach (var tint in new[] { codex, claude })
        {
            var row = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 0, 0, 4) };
            row.Children.Add(new Border { Width = 10, Height = 10, CornerRadius = new CornerRadius(2.5), Background = tint, Opacity = light.HasValue ? .35 : .45 });
            var lines = new StackPanel { Margin = new Thickness(4, 0, 0, 0), VerticalAlignment = VerticalAlignment.Center };
            lines.Children.Add(new Border { Width = 42, Height = 3, CornerRadius = new CornerRadius(1.5), Background = primary, Margin = new Thickness(0, 0, 0, 2) });
            lines.Children.Add(new Border { Width = 28, Height = 2, CornerRadius = new CornerRadius(1), Background = secondary, HorizontalAlignment = HorizontalAlignment.Left });
            row.Children.Add(lines); content.Children.Add(row);
        }
        var ringRow = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(18, 1, 0, 0) };
        foreach (var (tint, fraction) in new[] { (codex, 0.58), (claude, 0.81) }) ringRow.Children.Add(Ring(tint, fraction));
        content.Children.Add(ringRow);
        return new Grid { Width = 101, Height = 58, Children = { content } };
    }
    private static Path Ring(Brush tint, double fraction)
    {
        const double radius = 6; double angle = fraction * 2 * Math.PI - Math.PI / 2;
        var end = new Point(radius + radius * Math.Cos(angle), radius + radius * Math.Sin(angle));
        var figure = new PathFigure { StartPoint = new Point(radius, 0) };
        figure.Segments.Add(new ArcSegment(end, new Size(radius, radius), 0, fraction > 0.5, SweepDirection.Clockwise, true));
        return new Path { Data = new PathGeometry(new[] { figure }), Stroke = tint, StrokeThickness = 2.2, StrokeStartLineCap = PenLineCap.Round, StrokeEndLineCap = PenLineCap.Round,
            Width = 14, Height = 14, Margin = new Thickness(0, 0, 14, 0) };
    }
}

internal sealed class WelcomeMoveScene : Grid
{
    protected override AutomationPeer OnCreateAutomationPeer() => new DecorativePeer(this);
    /// <param name="tall">Settings' position tile: the same strip on a 1.5:1 desktop, as the Mac's tiles share one shape.</param>
    internal WelcomeMoveScene(bool tall = false)
    {
        Width = 132; Height = tall ? 88 : 46;
        if (tall) { Background = GuideArt.Wallpaper(Width, Height); Clip = new RectangleGeometry(new Rect(0, 0, 132, 88), 8, 8); }
        var art = new Canvas { Width = 132, Height = 46, Clip = tall ? null : new RectangleGeometry(new Rect(0, 0, 132, 46), 8, 8),
            Background = tall ? null : GuideArt.Wallpaper(Width, Height), VerticalAlignment = VerticalAlignment.Center };
        Add(new Border { Width = 39, Height = 11, CornerRadius = new CornerRadius(5.5), Background = Brushes.Black }, 22, 17);
        Add(new Path { Data = Geometry.Parse("M 0 4 L 34 4 M 29 0 L 34 4 L 29 8"), Stroke = Brushes.White, StrokeThickness = 1.5 }, 68, 19);
        Add(new Border { Width = 12, Height = 29, CornerRadius = new CornerRadius(5, 0, 0, 5), Background = Brushes.Black,
            BorderBrush = PacerPalette.Codex, BorderThickness = new Thickness(1) }, 120, 8);
        Add(GuideArt.Pointer(14), 52, 23);
        Children.Add(new Viewbox { Child = art });

        void Add(UIElement element, double x, double y)
        { Canvas.SetLeft(element, x); Canvas.SetTop(element, y); art.Children.Add(element); }
    }
}
