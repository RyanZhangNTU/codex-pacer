using System;
using System.Collections.Generic;
using System.Linq;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Media;

namespace CodexPacer.Windows;

internal enum TaskGuidePart { Progress, Context, Status, Speed, Time, Model }

internal sealed partial class GuideContent
{
    private bool pickedPart;
    internal TaskGuidePart? GuideFocus { get; private set; }

    private void WelcomeReadTask(WelcomeSamples samples)
    {
        var parts = Enum.GetValues<TaskGuidePart>();
        if (!pickedPart) GuideFocus = null;
        var row = new TaskRow(samples.Tasks.Single(sample => sample.State == "estimated").Row, settled: true, ui: ui)
        {
            Width = 392, LayoutTransform = new ScaleTransform(1.55, 1.55), IsHitTestVisible = false
        };
        row.UseGuidePalette();
        var preview = new Grid();
        var summary = new SampleSummary { Child = row, Padding = new Thickness(14, 22, 14, 22), CornerRadius = new CornerRadius(18),
            Background = PacerPalette.Ink(14, 14, 14), BorderBrush = PacerPalette.Ink(255, 255, 255, 31), BorderThickness = new Thickness(0.5) };
        Identify(summary, "welcome.task.sample", ((TaskRowState)row.DataContext).AccessibleName); preview.Children.Add(summary);
        var pins = new Canvas(); preview.Children.Add(pins); Children.Add(preview);

        var legend = new UniformGrid { Columns = 3, Rows = 2, Margin = new Thickness(0, 16, 0, 0) }; Children.Add(legend);
        var highlights = new List<(TaskGuidePart Part, Border Pin, Border Number, Border Card, Button Marker, Button Legend)>();
        foreach (var part in parts)
        {
            string number = ((int)part + 1).ToString(System.Globalization.CultureInfo.InvariantCulture);
            string key = "welcome.task." + part.ToString().ToLowerInvariant(), name = number + ". " + ui.Text(key);
            var pin = PartButton("welcome.pin." + part, name, part);
            pin.Width = pin.Height = 22;
            pin.Content = Number(number, true, out var pinActive); pins.Children.Add(pin);

            var explanation = PartButton("welcome.legend." + part, name, part);
            explanation.Margin = (int)part < legend.Columns ? new Thickness(0, 0, 0, 6.5) : new Thickness(0, 6.5, 0, 0);
            AutomationProperties.SetHelpText(explanation, ui.Text(key + "_detail"));
            var surface = new Grid();
            var fill = new Border { CornerRadius = new CornerRadius(10) }; fill.SetResourceReference(Border.BackgroundProperty, "SettingsFill");
            surface.Children.Add(fill);
            var line = new DockPanel { Margin = new Thickness(8, 7, 8, 7) };
            var dot = Number(number, false, out var active);
            dot.Margin = new Thickness(0, 0, 8, 0); dot.VerticalAlignment = VerticalAlignment.Top; line.Children.Add(dot);
            var words = new StackPanel(); words.Children.Add(Text(ui.Text(key), 13, true));
            var detail = Text(ui.Text(key + "_detail"), 11.5); detail.Margin = new Thickness(0, 2, 0, 0); words.Children.Add(detail);
            line.Children.Add(words); surface.Children.Add(line); explanation.Content = surface; legend.Children.Add(explanation);
            highlights.Add((part, pinActive, active, fill, pin, explanation));
        }

        void PlacePins()
        {
            if (!row.IsLoaded || !row.IsArrangeValid || row.Readings.ActualWidth == 0) return;
            foreach (var part in parts)
            {
                FrameworkElement anchor = part switch { TaskGuidePart.Progress or TaskGuidePart.Context => row.StatusIcon,
                    TaskGuidePart.Status => row.TitleLine, TaskGuidePart.Model => row.ModelLine, TaskGuidePart.Speed => row.SpeedReading, _ => row.TimeReading };
                var bounds = anchor.TransformToVisual(pins).TransformBounds(new Rect(anchor.RenderSize));
                double x = part is TaskGuidePart.Time or TaskGuidePart.Model ? bounds.Right + 2 : bounds.Left;
                double y = part is TaskGuidePart.Context or TaskGuidePart.Model ? bounds.Bottom + 5 : bounds.Top - 6;
                var pin = pins.Children[(int)part];
                Canvas.SetLeft(pin, x - 11); Canvas.SetTop(pin, y - 11);
            }
        }
        preview.LayoutUpdated += (_, _) => PlacePins();

        Children.Add(SectionHeading("welcome.task.states", top: 20));
        var states = new UniformGrid { Columns = samples.Tasks.Count }; Children.Add(states);
        var icons = new List<(TaskStatusIcon Icon, EngineTaskRow Row)>();
        foreach (var sample in samples.Tasks)
        {
            var icon = new TaskStatusIcon { LayoutTransform = new ScaleTransform(30.0 / 28, 30.0 / 28) };
            var column = new StackPanel();
            column.Children.Add(new DecorativeBorder { Child = icon });
            var label = Text(ui.Text("welcome.task.state." + sample.State), 11.5); label.TextAlignment = TextAlignment.Center;
            label.Margin = new Thickness(2, 6, 2, 0); column.Children.Add(label); states.Children.Add(column);
            icons.Add((icon, sample.Row with { Id = sample.Row.Id + "-state" }));
        }

        void Highlight(bool animate)
        {
            row.FocusGuidePart(GuideFocus, animate);
            foreach (var (part, pin, number, card, marker, explanation) in highlights)
            {
                bool selected = GuideFocus == part;
                string status = selected ? ui.Text("main.panel.selected") : "";
                AutomationProperties.SetItemStatus(marker, status); AutomationProperties.SetItemStatus(explanation, status);
                GuideArt.SetOpacity(pin, GuideFocus == null || selected ? 1 : 0, animate);
                GuideArt.SetOpacity(number, selected ? 1 : 0, animate); GuideArt.SetOpacity(card, selected ? 1 : 0, animate);
            }
        }
        void Draw(bool animate)
        {
            row.SetAnimations(welcomeMotion);
            foreach (var (icon, state) in icons)
            {
                var color = state.Phase == "waitingForInput" ? (welcomeDark ? Color.FromRgb(255, 189, 97) : Color.FromRgb(178, 106, 0))
                    : ((SolidColorBrush)PacerPalette.ProviderShade(state.Provider, !welcomeDark)).Color;
                icon.Ring.SetPreviewTrack(!welcomeDark);
                icon.Show(state, color, welcomeMotion);
            }
            Highlight(animate);
        }
        drawWelcome = Draw; Draw(false);
        row.Loaded += (_, _) => Highlight(false);
        if (!pickedPart) StartCarousel(2.4, () =>
        {
            int index = GuideFocus is { } focus ? (int)focus + 1 : 0;
            GuideFocus = index < parts.Length ? parts[index] : null;
            Highlight(true);
        });

        Button PartButton(string id, string name, TaskGuidePart part)
        {
            var button = new Button { Style = (Style)FindResource("SettingsSidebarButton"), Height = double.NaN,
                Padding = new Thickness(0), Margin = new Thickness(0), VerticalContentAlignment = VerticalAlignment.Top };
            Identify(button, id, name);
            button.Click += (_, _) =>
            {
                carousel?.Stop(); carousel = null;
                GuideFocus = pickedPart && GuideFocus == part ? null : part;
                pickedPart = true; Highlight(welcomeMotion);
            };
            return button;
        }
    }

    private static Grid Number(string text, bool pin, out Border active)
    {
        var face = new Grid { Width = 18, Height = 18 };
        var idle = new Border { CornerRadius = new CornerRadius(9) };
        if (pin) idle.Background = PacerPalette.Ink(61, 61, 65);
        else idle.SetResourceReference(Border.BackgroundProperty, "SettingsButton");
        active = new Border { CornerRadius = idle.CornerRadius }; active.SetResourceReference(Border.BackgroundProperty, "SettingsAccent");
        face.Children.Add(idle); face.Children.Add(active);
        TextBlock Digit() => new() { Text = text, FontSize = 11, FontWeight = FontWeights.Bold,
            HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
        var digit = Digit();
        if (pin) digit.Foreground = Brushes.White; else digit.SetResourceReference(TextBlock.ForegroundProperty, "SettingsPrimary");
        idle.Child = digit;
        var lit = Digit(); lit.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSelectionText"); active.Child = lit;
        return face;
    }
}
