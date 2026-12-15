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

    private void BarGuide(Panel pane, EngineHeader running, HelpSamples samples)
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
        var pins = new Canvas(); picture.Children.Add(pins);
        // Leave room for the taskbar explanation below the legend at the default window height.
        pane.Children.Add(new Viewbox { Height = 144, StretchDirection = StretchDirection.DownOnly, Child = picture });
        var legend = GuideLegend(10); pane.Children.Add(legend);
        string[] keys = ["tasks", "needs_you", "ended", "speed", "quota", "warning"];
        Point[] points = [new(66, 90), new(66, 155), new(130, 90), new(150, 47), new(436, 84), new(434, 47)];
        var parts = new List<GuidePart>();
        for (int i = 0; i < keys.Length; i++)
        {
            int index = i;
            var part = AddGuidePart(legend, pins, i, "help.bar." + keys[i], "help.pin." + keys[i], "help.legend." + keys[i], true, () =>
            {
                carousel?.Stop(); carousel = null;
                barFocus = pickedBarPart && barFocus == index ? -1 : index;
                pickedBarPart = true; Draw(guideMotion);
            });
            Canvas.SetLeft(part.Marker, points[i].X - 11); Canvas.SetTop(part.Marker, points[i].Y - 11);
            parts.Add(part);
        }
        void Draw(bool animate)
        {
            var header = barFocus switch { 1 => samples.Attention, 2 => samples.Ended, _ => running };
            badge.Update(header, false); enlarged.Update(header, false);
            double badgeOpacity = barFocus < 3 ? 1 : 0.2, quotaOpacity = barFocus is -1 or 4 ? 1 : 0.2;
            foreach (var part in new UIElement[] { badge, badgeSource, badgeBeam, badgeLens })
                GuideArt.SetOpacity(part, badgeOpacity, animate);
            foreach (var part in new UIElement[] { quota, percent, quotaSource, quotaBeam, quotaLens })
                GuideArt.SetOpacity(part, quotaOpacity, animate);
            GuideArt.SetOpacity(speed, barFocus is -1 or 3 ? 1 : 0.2, animate);
            if (warning != null) warning.Visibility = barFocus == 5 ? Visibility.Visible : Visibility.Hidden;
            for (int i = 0; i < parts.Count; i++) HighlightPart(parts[i], barFocus == i, barFocus < 0, animate);
        }
        drawGuide = Draw; Draw(false);
        if (!pickedBarPart) StartCarousel(2.4, () => { barFocus = (barFocus + 1) % keys.Length; Draw(true); });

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
