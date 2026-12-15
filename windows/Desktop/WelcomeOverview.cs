using System;
using System.Linq;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Media;
using System.Windows.Shapes;
using System.Windows.Threading;

namespace CodexPacer.Windows;

internal sealed partial class GuideContent
{
    private DispatcherTimer? carousel;
    private Action<bool>? drawGuide;
    private bool guideMotion, guideDark;
    internal bool CarouselRunning => carousel?.IsEnabled == true;

    internal void SetGuideMotion(bool enabled, bool dark)
    {
        if (enabled == guideMotion && dark == guideDark) return;
        guideMotion = enabled; guideDark = dark;
        drawGuide?.Invoke(false);
        if (enabled) carousel?.Start(); else carousel?.Stop();
    }

    private void StartCarousel(double seconds, Action advance)
    {
        carousel = new DispatcherTimer { Interval = TimeSpan.FromSeconds(seconds) };
        carousel.Tick += (_, _) => advance();
        if (guideMotion) carousel.Start();
    }

    private void EndGuidePage()
    {
        carousel?.Stop(); carousel = null; drawGuide = null;
    }

    private TextBlock SectionHeading(string key, double top = 14)
    {
        var title = Text(ui.Text(key), 12, true); title.Margin = new Thickness(4, top, 0, 8);
        title.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary");
        AutomationProperties.SetHeadingLevel(title, AutomationHeadingLevel.Level2); return title;
    }

    private void WelcomeOverview(WelcomeSamples samples)
    {
        var desk = GuideArt.Desktop(640, 200, 32);
        void Place(FrameworkElement part, double x, double y) => GuideArt.Place(desk, part, x, y);
        void PlaceLabel(FrameworkElement part, double x, double y, bool alignLeft = false)
        {
            part.SizeChanged += (_, size) =>
            {
                Canvas.SetLeft(part, alignLeft ? x : x - size.NewSize.Width / 2); Canvas.SetTop(part, y - size.NewSize.Height / 2);
            };
            Place(part, x, y);
        }
        foreach (var (x, width) in new[] { (14, 12), (36, 26), (72, 22), (567, 14), (591, 34) })
            Place(new Border { Width = width, Height = 6, CornerRadius = new CornerRadius(3), Background = Brushes.White, Opacity = 0.52 }, x, 13);
        void Beam(double start, double end, double width)
        {
            desk.Children.Add(new Polygon { Points = [new(start - 11, 25), new(start + 11, 25), new(end + width / 2, 108), new(end - width / 2, 108)],
                Fill = PacerPalette.Ink(255, 255, 255, 24) });
        }
        Beam(146, 146, 76); Beam(457, 440, 92);
        const double barLeft = 122;
        Place(new Border { Width = 396, Height = 32, Background = Brushes.Black, CornerRadius = new CornerRadius(0, 0, 13, 13) }, barLeft, 0);
        Place(GuideArt.Badge(samples.Badge, 20), barLeft + 14, 6);
        PlaceLabel(BarSpeed(), barLeft + 44, 16, alignLeft: true);
        Place(BarQuota(20), barLeft + 325, 6);
        PlaceLabel(BarPercent(), barLeft + 369, 16);
        foreach (double x in new[] { 146.0, 457 })
            Place(new Ellipse { Width = 26, Height = 26, Stroke = Brushes.White, Opacity = 0.7 }, x - 13, 3);
        Place(new Line { X2 = 15, Y2 = 16, Stroke = Brushes.White, Opacity = 0.6 }, 192, 30);
        Place(new Ellipse { Width = 4, Height = 4, Fill = Brushes.White }, 190, 28);
        PlaceLabel(Caption(ui.Text("welcome.bar.speed")), 252, 58);
        Place(Lens(GuideArt.Badge(samples.Badge, 52), 76), 108, 72);
        Place(Caption(ui.Text("welcome.bar.tasks"), 248), 22, 152);

        var pace = new Grid();
        var onTrack = BarQuota(78);
        var fast = GuideArt.Quota("claude", 78, 30, 0.58);
        pace.Children.Add(onTrack); pace.Children.Add(fast); Place(Lens(pace, 92), 394, 56);
        var legend = new StackPanel();
        var arc = new Path { Data = Geometry.Parse("M 2 12 A 8 8 0 0 1 16 5"), Width = 20, Height = 15,
            Stroke = PacerPalette.ProviderShade("claude", false), StrokeThickness = 3, StrokeStartLineCap = PenLineCap.Round, StrokeEndLineCap = PenLineCap.Round };
        var tick = new Grid { Width = 20, Height = 15 };
        tick.Children.Add(new Border { Height = 3, Background = arc.Stroke, Opacity = 0.5, CornerRadius = new CornerRadius(2) });
        tick.Children.Add(new Border { Height = 13, Width = 2.6, Background = Brushes.White, CornerRadius = new CornerRadius(1) });
        foreach (var (key, mark) in new (string, FrameworkElement)[] { ("welcome.quota.arc", arc), ("welcome.quota.tick", tick) })
        {
            var line = new DockPanel { Margin = new Thickness(0, legend.Children.Count == 0 ? 0 : 6, 0, 0) };
            mark.Margin = new Thickness(0, 0, 7, 0); mark.VerticalAlignment = VerticalAlignment.Center; line.Children.Add(mark);
            var labels = new StackPanel(); labels.Children.Add(WhiteText(ui.Text(key), 12, true)); labels.Children.Add(WhiteText(ui.Text(key + "_detail"), 10.5));
            line.Children.Add(labels); legend.Children.Add(line);
        }
        Place(TagBox(legend, 134), 497, 55);
        var verdict = new Grid { Width = 274 };
        var steadyText = Verdict(false); var fastText = Verdict(true);
        verdict.Children.Add(steadyText); verdict.Children.Add(fastText); Place(verdict, 303, 160);
        var summary = new SampleSummary { Child = desk };
        Children.Add(summary); Children.Add(SectionHeading("welcome.customize.title"));

        var cards = new UniformGrid { Columns = 3 }; Children.Add(cards);
        var borders = new Border[3];
        var previews = new Grid[3];
        string[] keys = ["settings.pane.appearance", "main.pane.position_expand", "welcome.customize.content"];
        string[] details = ["welcome.customize.appearance", "welcome.customize.position_windows", "layout.quota_component.detail"];
        for (int index = 0; index < keys.Length; index++)
        {
            var preview = previews[index] = new Grid { Height = 70 };
            for (int variant = 0; variant < 4; variant++)
            {
                bool taskbar = index == 1 && variant == 3;
                var screen = GuideArt.Desktop(184, 70, taskbar ? 0 : 14);
                if (taskbar)
                {
                    var strip = new Canvas { Width = screen.Width, Height = 20, Background = GuideArt.DarkTaskbar.Background };
                    GuideArt.Place(strip, GuideArt.TaskbarBadge(samples.Badge, 14), strip.Width - 42, 3);
                    GuideArt.Place(strip, GuideArt.TaskbarQuota(14, new("codex", 58, false)), strip.Width - 22, 3);
                    GuideArt.Place(screen, strip, 0, screen.Height - strip.Height);
                }
                else if (index == 1 && variant == 1) GuideArt.Place(screen, GuideArt.Strip(12, 40), 173, 22);
                else
                {
                    var bar = GuideArt.MiniBar(samples.Badge, material: index == 0 ? variant : 0, content: index == 2 ? variant : 0,
                        attached: index != 1 || variant == 0, status: ui.Text("activity.thinking"));
                    bool floating = index == 1 && variant == 2;
                    GuideArt.Place(screen, bar, floating ? 14 : (184 - bar.Width) / 2, floating ? 38 : 0);
                }
                preview.Children.Add(new Viewbox { Child = screen, Stretch = Stretch.Fill });
            }
            var content = new StackPanel { Margin = new Thickness(10) };
            content.Children.Add(new DecorativeBorder { Child = preview });
            var title = Text(ui.Text(keys[index]), 13, true); title.Margin = new Thickness(0, 8, 0, 3); content.Children.Add(title);
            content.Children.Add(Text(ui.Text(details[index]), 11));
            var card = new Grid { Margin = new Thickness(index == 0 ? 0 : 6, 0, index == 2 ? 0 : 6, 0) };
            var surface = new Border { CornerRadius = new CornerRadius(14), BorderThickness = new Thickness(1), Child = content };
            surface.SetResourceReference(Border.BackgroundProperty, "SettingsCard"); surface.SetResourceReference(Border.BorderBrushProperty, "SettingsCardBorder");
            var highlight = borders[index] = new Border { CornerRadius = surface.CornerRadius, BorderThickness = new Thickness(2), IsHitTestVisible = false };
            AutomationProperties.SetAutomationId(highlight, "welcome.customize.highlight." + index);
            highlight.SetResourceReference(Border.BorderBrushProperty, "SettingsAccent");
            card.Children.Add(surface); card.Children.Add(highlight); cards.Children.Add(card);
        }

        int cycle = 0;
        void Draw(bool animate)
        {
            bool quick = cycle / 2 % 2 == 1;
            GuideArt.SetOpacity(onTrack, quick ? 0 : 1, animate); GuideArt.SetOpacity(fast, quick ? 1 : 0, animate);
            GuideArt.SetOpacity(steadyText, quick ? 0 : 1, animate); GuideArt.SetOpacity(fastText, quick ? 1 : 0, animate);
            Identify(summary, "welcome.bar", string.Join(". ", new[] { "welcome.bar.tasks", "welcome.bar.speed", "layout.quota_component.detail", "welcome.quota.arc",
                "welcome.quota.arc_detail", "welcome.quota.tick", "welcome.quota.tick_detail", quick ? "welcome.quota.fast" : "welcome.quota.on_track" }.Select(ui.Text)));
            for (int i = 0; i < borders.Length; i++)
            {
                GuideArt.SetOpacity(borders[i], cycle % 3 == i ? 1 : 0, animate);
                for (int j = 0; j < previews[i].Children.Count; j++)
                    GuideArt.SetOpacity(previews[i].Children[j], cycle % previews[i].Children.Count == j ? 1 : 0, animate);
            }
        }
        drawGuide = Draw; Draw(false);
        StartCarousel(2.2, () => { cycle = (cycle + 1) % 12; Draw(true); });
    }

    private static TextBlock WhiteText(string text, double size, bool bold = false) => new() { Text = text, FontSize = size,
        Foreground = Brushes.White, FontWeight = bold ? FontWeights.SemiBold : FontWeights.Normal, TextWrapping = TextWrapping.Wrap };

    private static TextBlock BarSpeed() => SampleValue("102", " t/s");
    private static TextBlock BarPercent() => SampleValue("64", "%", PacerPalette.ProviderShade("claude", false));
    private static CompactQuotaGlyph BarQuota(double size) => GuideArt.Quota("claude", size, 64, 0.40);

    private static TextBlock SampleValue(string number, string unit, Brush? ink = null)
    {
        var sizes = CompactMetrics.Standard;
        var text = CompactInk.Text(sizes.Value, FontWeights.SemiBold, ink ?? Brushes.White);
        text.Text = number;
        text.Inlines.Add(new System.Windows.Documents.Run(unit) { FontSize = sizes.Unit, FontWeight = FontWeights.Medium, Foreground = ink ?? Brushes.LightGray });
        return text;
    }

    private static Border Lens(UIElement child, double size) => new() { Width = size, Height = size, CornerRadius = new CornerRadius(size / 2),
        Background = PacerPalette.Ink(0, 0, 0, 221), BorderBrush = PacerPalette.Ink(255, 255, 255, 65), BorderThickness = new Thickness(1),
        Child = new Grid { HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center, Children = { child } } };

    private static Border TagBox(UIElement child, double width = double.NaN) => new() { Width = width, Child = child, Background = PacerPalette.Ink(0, 0, 0, 142),
        CornerRadius = new CornerRadius(8), Padding = new Thickness(8, 4, 8, 4) };

    private static Border Caption(string text, double width = double.NaN)
    {
        var label = WhiteText(text, 12, true); label.TextAlignment = TextAlignment.Center; return TagBox(label, width);
    }

    private Border Verdict(bool fast)
    {
        var line = new StackPanel { Orientation = Orientation.Horizontal };
        var symbol = new IconGlyph { Width = 9, Height = 9, Ink = Brushes.Black, Symbol = fast ? "exclamationmark" : "checkmark" };
        line.Children.Add(new Border { Width = 14, Height = 14, Background = fast ? Brushes.SandyBrown : Brushes.LightGreen,
            CornerRadius = new CornerRadius(7), Margin = new Thickness(0, 0, 6, 0), VerticalAlignment = VerticalAlignment.Center, Child = symbol });
        line.Children.Add(WhiteText(ui.Text(fast ? "welcome.quota.fast" : "welcome.quota.on_track"), 11.5, true));
        var box = TagBox(line); box.HorizontalAlignment = HorizontalAlignment.Center; return box;
    }
}
