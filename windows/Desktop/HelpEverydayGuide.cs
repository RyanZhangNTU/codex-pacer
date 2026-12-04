using System;
using System.Diagnostics;
using System.Globalization;
using System.Linq;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Shapes;

namespace CodexPacer.Windows;

internal sealed partial class GuideContent
{
    private void EverydayGuide(Panel pane, WelcomeSamples samples, HelpSamples help)
    {
        const double beat = 2.6;
        double[] stills = [1.8, 4.2, 6.9, 9.7];
        string[] keys = ["open", "back", "clear", "move"];
        var clock = new Stopwatch();
        double start = 0;
        int current = -1;
        var scene = new EverydayScene(ui, samples.Tasks.Single(task => task.State == "estimated").Row, help);
        var demo = new Border { Width = 300, Height = 260, CornerRadius = new CornerRadius(14), Padding = new Thickness(14),
            VerticalAlignment = VerticalAlignment.Top, HorizontalAlignment = HorizontalAlignment.Left };
        demo.SetResourceReference(Border.BackgroundProperty, "SettingsBackground");
        var art = new Grid(); demo.Child = art;
        var summary = new SampleSummary { Child = scene, VerticalAlignment = VerticalAlignment.Top };
        Identify(summary, "help.use.demo", ui.Text("help.use.demo")); art.Children.Add(summary);
        var footer = new DockPanel { VerticalAlignment = VerticalAlignment.Bottom, Height = 20 };
        art.Children.Add(footer);
        var steps = new StackPanel();
        pane.Children.Add(new GuideColumns(demo, steps));
        var numbers = new Border[keys.Length]; var dots = new Border[keys.Length];
        var stepButtons = new Button[keys.Length]; var dotButtons = new Button[keys.Length];
        var captions = new string[keys.Length];
        string DotName(int index) => ui.Text("collab.intro.demo.step")
            .Replace("%1$d", (index + 1).ToString(CultureInfo.InvariantCulture), StringComparison.Ordinal)
            .Replace("%2$@", captions[index], StringComparison.Ordinal);
        var caption = Text("", 12); caption.Margin = new Thickness(6, 0, 0, 0);
        caption.TextWrapping = TextWrapping.NoWrap; caption.TextTrimming = TextTrimming.CharacterEllipsis;
        for (int i = 0; i < keys.Length; i++)
        {
            int index = i;
            string key = "help.use." + keys[i], digit = (i + 1).ToString(CultureInfo.InvariantCulture);
            string name = ui.Text("help.use.show_step").Replace("%d", digit, StringComparison.Ordinal);
            captions[i] = ui.Text("help.use.caption." + digit);
            var line = new DockPanel { Margin = new Thickness(0, i == 0 ? 0 : 13, 0, 0) };
            var number = numbers[i] = new Border { Width = 22, Height = 22, BorderThickness = new Thickness(1.5), CornerRadius = new CornerRadius(11) };
            number.Child = new TextBlock { Text = digit, FontSize = 12, FontWeight = FontWeights.SemiBold,
                HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
            var step = stepButtons[i] = JumpButton(number, "help.use.step." + digit, name, index);
            step.Margin = new Thickness(0, 0, 10, 0); line.Children.Add(step);
            var words = new StackPanel(); var title = Text(ui.Text(key), 13.5, true);
            title.MinHeight = 20; AutomationProperties.SetHeadingLevel(title, AutomationHeadingLevel.Level2); words.Children.Add(title);
            var detail = Text(ui.Text(key + "_detail"), 12); detail.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary");
            detail.Margin = new Thickness(0, 2, 0, 0); words.Children.Add(detail);
            if (i is 0 or 3)
            {
                string destination = i == 0 ? "collapseExpand" : "position";
                var go = Button(ui.Text(key + ".button"), key + ".button", () => settings(destination));
                go.HorizontalAlignment = HorizontalAlignment.Left; go.Margin = new Thickness(0, 5, 0, 0); words.Children.Add(go);
            }
            line.Children.Add(words); steps.Children.Add(line);
            var dot = dots[i] = new Border { Height = 6, CornerRadius = new CornerRadius(3), Margin = new Thickness(3, 0, 3, 0) };
            var dotButton = dotButtons[i] = JumpButton(dot, "help.use.dot." + digit, DotName(i), index);
            dotButton.Height = 20; footer.Children.Add(dotButton);
            if (i == 0)
            {
                void RefreshOpenMode()
                {
                    bool click = Preferences.IslandExpandMode == "click";
                    if (scene.ClickToOpen == click) return;
                    scene.ClickToOpen = click;
                    string suffix = click ? ".click" : "";
                    detail.Text = ui.Text("help.use.open_detail" + suffix);
                    captions[0] = ui.Text("help.use.caption.1" + suffix);
                    AutomationProperties.SetName(dotButton, DotName(0));
                    if (current == 0)
                    {
                        caption.Text = captions[0];
                        if (!guideMotion) scene.Draw(stills[0], false);
                    }
                }
                RefreshOpenMode(); refresh.Add(RefreshOpenMode);
            }
        }
        footer.Children.Add(caption);

        void Frame(double time, bool moving)
        {
            scene.Draw(time, moving);
            int next = Math.Min(keys.Length - 1, (int)(time / beat));
            if (next == current) return;
            current = next; caption.Text = captions[next];
            for (int i = 0; i < keys.Length; i++)
            {
                bool selected = i == current; string status = selected ? ui.Text("main.panel.selected") : "";
                AutomationProperties.SetItemStatus(stepButtons[i], status); AutomationProperties.SetItemStatus(dotButtons[i], status);
                var number = numbers[i];
                number.Background = number.BorderBrush = Brushes.Transparent;
                number.SetResourceReference(selected ? Border.BorderBrushProperty : Border.BackgroundProperty, selected ? "SettingsAccent" : "SettingsFill");
                ((TextBlock)number.Child).SetResourceReference(TextBlock.ForegroundProperty, selected ? "SettingsAccent" : "SettingsSecondary");
                dots[i].Width = selected ? 18 : 6; dots[i].Opacity = selected ? 1 : 0.45;
                dots[i].SetResourceReference(Border.BackgroundProperty, selected ? "SettingsAccent" : "SettingsSecondary");
            }
        }
        void Jump(int index)
        {
            start = index * beat;
            clock.Reset(); if (guideMotion) clock.Start();
            Frame(guideMotion ? start : stills[index], guideMotion);
        }
        Button JumpButton(Border face, string id, string name, int index)
        {
            var button = new Button { Content = face, Style = (Style)FindResource("SettingsSidebarButton"), Padding = new Thickness(0),
                Height = double.NaN, VerticalAlignment = VerticalAlignment.Top };
            Identify(button, id, name); button.Click += (_, _) => Jump(index); return button;
        }
        drawGuide = _ =>
        {
            if (guideMotion == clock.IsRunning && current >= 0) return;
            Jump(Math.Max(0, current));
        };
        Jump(0);
        StartCarousel(1.0 / 30, () => Frame((start + clock.Elapsed.TotalSeconds) % (keys.Length * beat), true));
    }

    private sealed class EverydayScene : Canvas
    {
        private const double Scale = 244.0 / 392;
        private readonly Border panel = new() { Background = Brushes.Black, ClipToBounds = true };
        private readonly Canvas content = new() { Width = 392 };
        private readonly Canvas header = new() { Height = 34 };
        private readonly ActivityBadge badge;
        private readonly FrameworkElement quota, percent;
        private readonly TextBlock count;
        private readonly Border readHighlight, rowHighlight;
        private readonly TaskRow ended;
        private readonly Path pointer = GuideArt.Pointer(18);
        private readonly Ellipse ripple = new() { Width = 18, Height = 18, Stroke = Brushes.White, StrokeThickness = 1.5,
            RenderTransformOrigin = new Point(0.5, 0.5), RenderTransform = new ScaleTransform() };
        private readonly Line trail = new() { Y2 = 88, Stroke = Brushes.White, StrokeThickness = 2, StrokeDashArray = [0.5, 4] };
        private readonly HelpSamples samples;
        private bool? wasCleared;
        internal bool ClickToOpen { get; set; }

        internal EverydayScene(UiText ui, EngineTaskRow running, HelpSamples samples)
        {
            this.samples = samples;
            Width = 272; Height = 192; Clip = new RectangleGeometry(new Rect(0, 0, Width, Height), 10, 10);
            Children.Add(GuideArt.Desktop(Width, Height, 12));
            GuideArt.Place(this, trail, 136, 26);
            var layer = new Canvas { RenderTransform = new ScaleTransform(Scale, Scale) };
            panel.Child = layer; GuideArt.Place(this, panel, 0, 0);
            layer.Children.Add(header); GuideArt.Place(layer, content, 0, 34);
            badge = GuideArt.Badge(samples.BeforeRead, 20); GuideArt.Place(header, badge, 14, 7);
            GuideArt.Place(header, BarSpeed(), 44, 8);
            quota = BarQuota(20); GuideArt.Place(header, quota, 0, 7);
            percent = BarPercent(); GuideArt.Place(header, percent, 0, 8);
            var label = new StackPanel { Orientation = Orientation.Horizontal };
            label.Children.Add(WhiteText(ui.Text("layout.group.tasks"), 11, true));
            count = WhiteText("", 11); count.Margin = new Thickness(6, 0, 0, 0); label.Children.Add(count);
            GuideArt.Place(content, label, 12, 5);
            readHighlight = Highlight(26, 24); GuideArt.Place(content, readHighlight, 278, 1);
            string[] tools = ["checkmark.rectangle.stack", "pin", "gearshape", "ellipsis"];
            for (int i = 0; i < tools.Length; i++)
                GuideArt.Place(content, new IconGlyph { Symbol = tools[i], Width = 14, Height = 14, Ink = Brushes.LightGray }, 284 + 28 * i, 6);
            rowHighlight = Highlight(380, TaskRow.TwoLineHeight); GuideArt.Place(content, rowHighlight, 6, 26);
            AddRow(running, 26); ended = AddRow(samples.EndedTask, 26 + TaskRow.TwoLineHeight);
            Children.Add(ripple); Children.Add(pointer);

            TaskRow AddRow(EngineTaskRow value, double y)
            {
                var row = new TaskRow(value, settled: true, ui: ui) { Width = 392, IsHitTestVisible = false };
                row.UseGuidePalette(); row.SetAnimations(false); GuideArt.Place(content, row, 0, y); return row;
            }
            static Border Highlight(double width, double height) => new() { Width = width, Height = height,
                CornerRadius = new CornerRadius(12), Background = PacerPalette.Ink(255, 255, 255, 32) };
        }

        internal void Draw(double t, bool moving)
        {
            double Ease(double from, double to)
            {
                double x = Math.Clamp((t - from) / (to - from), 0, 1); return x * x * (3 - 2 * x);
            }
            double expansion = Ease(0.7, 1.3) * (1 - Ease(8.2, 8.7)), clear = Ease(5.9, 6.35), drag = Ease(8.8, 9.6);
            double opacity = moving ? Ease(0, 0.3) * (1 - Ease(10, 10.4)) : 1;
            panel.Width = 188 + (244 - 188) * expansion;
            panel.Height = 22 + ((66 + TaskRow.TwoLineHeight * (2 - clear)) * Scale - 22) * expansion;
            double radius = 7 + 3 * expansion;
            panel.CornerRadius = new CornerRadius(drag > 0 ? radius : 0, drag > 0 ? radius : 0, radius, radius);
            SetLeft(panel, (Width - panel.Width) / 2); SetTop(panel, 116 * drag); panel.Opacity = opacity;
            SetLeft(quota, panel.Width / Scale - 69); SetLeft(percent, panel.Width / Scale - 43);
            content.Opacity = Ease(1, 1.3) * (1 - Ease(8.2, 8.45)); ended.Opacity = 1 - Ease(5.9, 6.2);
            if (wasCleared != (clear == 1))
            {
                wasCleared = clear == 1; count.Text = clear == 1 ? "1" : "2";
                badge.Update(clear == 1 ? samples.AfterRead : samples.BeforeRead, false);
            }
            rowHighlight.Opacity = Ease(3.2, 3.4) * (1 - Ease(4.7, 4.9));
            readHighlight.Opacity = Ease(5.6, 5.75) * (1 - Ease(6.3, 6.5)); trail.Opacity = 0.55 * Ease(8.9, 9.2);
            Point bar = new(132, 12), task = new(100, 52), read = new(190, 29), grab = new(134, 11);
            Point tip = t switch
            {
                < 2.6 => Mix(new(150, 165), bar, Ease(0.1, 0.7)),
                < 5.2 => Mix(bar, task, Ease(2.6, 3.1)),
                < 7.8 => Mix(task, read, Ease(5.2, 5.7)),
                < 8.8 => Mix(read, grab, Ease(7.8, 8.2)),
                _ => new(grab.X, grab.Y + 116 * drag)
            };
            SetLeft(pointer, tip.X); SetTop(pointer, tip.Y); pointer.Opacity = opacity;
            bool openClick = ClickToOpen && t < 2.6;
            double clickTime = openClick ? 0.7 : t < 5.2 ? 3.2 : 5.75;
            double spread = openClick && !moving ? 0.45 : (t - clickTime) / 0.7;
            ripple.Opacity = spread is >= 0 and < 1 ? (1 - spread) * opacity : 0;
            if (ripple.Opacity > 0)
            {
                Point center = openClick ? bar : t < 5.2 ? task : read; SetLeft(ripple, center.X - 9); SetTop(ripple, center.Y - 9);
                var scale = (ScaleTransform)ripple.RenderTransform; scale.ScaleX = scale.ScaleY = 0.3 + 1.3 * spread;
            }
            static Point Mix(Point a, Point b, double f) => a + (b - a) * f;
        }
    }
}
