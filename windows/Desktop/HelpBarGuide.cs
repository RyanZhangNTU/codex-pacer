using System;
using System.Collections.Generic;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Shapes;

namespace CodexPacer.Windows;

internal sealed partial class GuideContent
{
    private int barFocus = -1;
    private bool pickedBarPart;

    private void BarGuide(Panel pane, EngineHeader running, HelpSamples samples, bool taskbar)
    {
        var pins = taskbar ? null : new Canvas();
        var drawPicture = pins == null ? TaskbarPicture(pane, running) : IslandPicture(pane, pins, running, samples);
        var legend = GuideLegend(10); pane.Children.Add(legend);
        string[] keys = ["tasks", "needs_you", "ended", "speed", "quota", "warning"];
        Point[] points = [new(66, 90), new(66, 155), new(130, 90), new(150, 47), new(436, 84), new(434, 47)];
        var parts = new List<GuidePart>();
        for (int i = 0; i < keys.Length; i++)
        {
            int index = i;
            string key = "help.bar." + keys[i];
            string? detail = taskbar && (keys[i] is "speed" or "warning") ? "windows." + key + "_detail" : null;
            var part = AddGuidePart(legend, pins, i, key, "help.pin." + keys[i], "help.legend." + keys[i], true, () =>
            {
                carousel?.Stop(); carousel = null;
                barFocus = pickedBarPart && barFocus == index ? -1 : index;
                pickedBarPart = true; Draw(guideMotion);
            }, detail);
            if (part.Marker is { } marker)
            {
                Canvas.SetLeft(marker, points[i].X - 11); Canvas.SetTop(marker, points[i].Y - 11);
            }
            parts.Add(part);
        }
        void Draw(bool animate)
        {
            drawPicture(barFocus switch { 1 => samples.Attention, 2 => samples.Ended, _ => running }, animate);
            for (int i = 0; i < parts.Count; i++) HighlightPart(parts[i], barFocus == i, barFocus < 0, animate);
        }
        drawGuide = Draw; Draw(false);
        if (!pickedBarPart) StartCarousel(2.4, () => { barFocus = (barFocus + 1) % keys.Length; Draw(true); });
    }

    private Action<EngineHeader, bool> TaskbarPicture(Panel pane, EngineHeader running)
    {
        var intro = Text(ui.Text("windows.help.bar.taskbar"));
        intro.TextAlignment = TextAlignment.Center; intro.Margin = new Thickness(0, 6, 0, 10);
        Identify(intro, "help.bar.taskbar", intro.Text); pane.Children.Add(intro);
        var examples = new Grid();
        examples.ColumnDefinitions.Add(new ColumnDefinition()); examples.ColumnDefinitions.Add(new ColumnDefinition());
        pane.Children.Add(examples);
        var separate = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Center };
        var activity = GuideArt.TaskbarBadge(running, 32, warning: true);
        var quota = GuideArt.TaskbarQuota(32); quota.Margin = new Thickness(12, 0, 0, 0);
        separate.Children.Add(activity); separate.Children.Add(quota);
        var single = new Grid();
        var busy = GuideArt.TaskbarBadge(running, 32, warning: true);
        var idle = GuideArt.TaskbarQuota(32);
        single.Children.Add(busy); single.Children.Add(idle);
        Example(0, "separate", "windows.taskbar_icons_separate_detail", separate);
        Example(1, "single", "layout.icons.single_detail", single);

        void Example(int column, string mode, string detailKey, FrameworkElement icons)
        {
            var example = new StackPanel { Margin = column == 0 ? new Thickness(0, 0, 7, 0) : new Thickness(7, 0, 0, 0) };
            var strip = new DecorativeBorder { Height = 58, CornerRadius = new CornerRadius(10), Background = GuideArt.DarkTaskbar.Background, Child = icons };
            AutomationProperties.SetAutomationId(strip, "help.bar." + mode);
            var title = Text(ui.Text("layout.icons." + mode), 13, true);
            title.TextAlignment = TextAlignment.Center; title.Margin = new Thickness(0, 6, 0, 4);
            var detail = Text(ui.Text(detailKey), 12); detail.TextAlignment = TextAlignment.Center;
            detail.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary");
            example.Children.Add(strip); example.Children.Add(title); example.Children.Add(detail);
            Grid.SetColumn(example, column); examples.Children.Add(example);
        }
        return (header, animate) =>
        {
            foreach (var icon in new[] { activity, busy })
            {
                var badge = icon.Badge!;
                badge.Update(header, false);
                GuideArt.SetOpacity(badge, barFocus < 3 ? 1 : 0.2, animate);
                GuideArt.SetOpacity(icon.WarningDot!, barFocus is -1 or 5 ? 1 : 0.2, animate);
            }
            GuideArt.SetOpacity(quota, barFocus is -1 or 4 ? 1 : 0.2, animate);
            busy.Visibility = barFocus == 4 ? Visibility.Collapsed : Visibility.Visible;
            idle.Visibility = barFocus == 4 ? Visibility.Visible : Visibility.Collapsed;
        };
    }

    private Action<EngineHeader, bool> IslandPicture(Panel pane, Canvas pins, EngineHeader running, HelpSamples samples)
    {
        var desk = GuideArt.Desktop(607, 180, 28);
        foreach (var (x, width) in new[] { (12, 10), (30, 17), (561, 10), (578, 18) })
            GuideArt.Place(desk, new Border { Width = width, Height = 5, CornerRadius = new CornerRadius(2.5),
                Background = PacerPalette.Ink(255, 255, 255, 133) }, x, 11);
        var badge = GuideArt.Badge(running, 20);
        var enlarged = GuideArt.Badge(running, 56);
        var bar = new Canvas { Width = 396, Height = 32 };
        var speed = BarSpeed();
        var quota = BarQuota(20);
        var percent = BarPercent();
        GuideArt.Place(bar, badge, 14, 6); GuideArt.Place(bar, speed, 44, 7);
        GuideArt.Place(bar, quota, 325, 6); GuideArt.Place(bar, percent, 350, 7);
        var warning = samples.Warning is { } alert ? new WarningMark(alert) : null;
        if (warning != null) GuideArt.Place(bar, warning, 290, 8.5);

        var badgeBeam = Beam(85, 33, 98, 124, 76); var quotaBeam = Beam(475, 34, 470, 118, 88);
        desk.Children.Add(badgeBeam); desk.Children.Add(quotaBeam);
        GuideArt.Place(desk, new Border { Background = Brushes.Black, CornerRadius = new CornerRadius(0, 0, 13, 13),
            Child = bar, LayoutTransform = new ScaleTransform(1.25, 1.25) }, 56, 0);
        var badgeSource = Source(85); var quotaSource = Source(475);
        var badgeLens = Lens(enlarged, 84); var quotaLens = Lens(BarQuota(78), 92);
        GuideArt.Place(desk, badgeLens, 56, 80); GuideArt.Place(desk, quotaLens, 424, 72);
        var picture = new Grid { Width = 607, Height = 180 };
        var summary = new SampleSummary { Child = desk }; Identify(summary, "help.bar.picture", ui.Text("help.bar.picture"));
        picture.Children.Add(summary);
        picture.Children.Add(pins);
        pane.Children.Add(new Viewbox { Height = 180, StretchDirection = StretchDirection.DownOnly, Child = picture });
        return (header, animate) =>
        {
            badge.Update(header, false); enlarged.Update(header, false);
            double badgeOpacity = barFocus < 3 ? 1 : 0.2, quotaOpacity = barFocus is -1 or 4 ? 1 : 0.2;
            foreach (var part in new UIElement[] { badge, badgeSource, badgeBeam, badgeLens })
                GuideArt.SetOpacity(part, badgeOpacity, animate);
            foreach (var part in new UIElement[] { quota, percent, quotaSource, quotaBeam, quotaLens })
                GuideArt.SetOpacity(part, quotaOpacity, animate);
            GuideArt.SetOpacity(speed, barFocus is -1 or 3 ? 1 : 0.2, animate);
            if (warning != null) warning.Visibility = barFocus == 5 ? Visibility.Visible : Visibility.Hidden;
        };

        Ellipse Source(double x)
        {
            var ring = new Ellipse { Width = 30, Height = 30, Stroke = PacerPalette.Ink(255, 255, 255, 179) };
            GuideArt.Place(desk, ring, x - 15, 5); return ring;
        }
        static Polygon Beam(double x, double top, double center, double bottom, double width) => new()
        {
            Points = [new(x - 9, top), new(x + 9, top), new(center + width / 2, bottom), new(center - width / 2, bottom)],
            Fill = PacerPalette.Ink(255, 255, 255, 20)
        };
    }
}
