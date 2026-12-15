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

    private void TaskRowGuide(WelcomeSamples samples, Panel target, bool help)
    {
        var parts = Enum.GetValues<TaskGuidePart>();
        if (!pickedPart) GuideFocus = null;
        double scale = help ? 1.4 : 1.55, padding = help ? 16 : 22;
        var row = new TaskRow(samples.Tasks.Single(sample => sample.State == "estimated").Row, settled: true, ui: ui)
        {
            Width = 392, LayoutTransform = new ScaleTransform(scale, scale), IsHitTestVisible = false
        };
        row.UseGuidePalette();
        var preview = new Grid { HorizontalAlignment = help ? HorizontalAlignment.Center : HorizontalAlignment.Stretch };
        var summary = new SampleSummary { Child = row, Padding = new Thickness(14, padding, 14, padding), CornerRadius = new CornerRadius(18),
            Background = PacerPalette.Ink(14, 14, 14), BorderBrush = PacerPalette.Ink(255, 255, 255, 31), BorderThickness = new Thickness(0.5) };
        Identify(summary, "welcome.task.sample", ((TaskRowState)row.DataContext).AccessibleName); preview.Children.Add(summary);
        var pins = new Canvas(); preview.Children.Add(pins); target.Children.Add(preview);

        Panel legend = help ? GuideLegend(12) : new UniformGrid { Columns = 3, Rows = 2, Margin = new Thickness(0, 16, 0, 0) };
        target.Children.Add(legend);
        var highlights = new List<GuidePart>();
        foreach (var part in parts)
        {
            string key = "welcome.task." + part.ToString().ToLowerInvariant();
            highlights.Add(AddGuidePart(legend, pins, (int)part, key, "welcome.pin." + part, "welcome.legend." + part,
                help, () =>
                {
                    carousel?.Stop(); carousel = null;
                    GuideFocus = pickedPart && GuideFocus == part ? null : part;
                    pickedPart = true; Highlight(guideMotion);
                }));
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

        target.Children.Add(SectionHeading("welcome.task.states", top: help ? 12 : 20));
        var states = new UniformGrid { Columns = samples.Tasks.Count }; target.Children.Add(states);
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
            for (int i = 0; i < highlights.Count; i++)
                HighlightPart(highlights[i], GuideFocus == parts[i], GuideFocus == null, animate);
        }
        void Draw(bool animate)
        {
            row.SetAnimations(guideMotion);
            foreach (var (icon, state) in icons)
            {
                var color = state.Phase == "waitingForInput" ? (guideDark ? Color.FromRgb(255, 189, 97) : Color.FromRgb(178, 106, 0))
                    : ((SolidColorBrush)PacerPalette.ProviderShade(state.Provider, !guideDark)).Color;
                icon.Ring.SetPreviewTrack(!guideDark);
                icon.Show(state, color, guideMotion);
            }
            Highlight(animate);
        }
        drawGuide = Draw; Draw(false);
        row.Loaded += (_, _) => Highlight(false);
        if (!pickedPart) StartCarousel(2.4, () =>
        {
            int index = GuideFocus is { } focus ? (int)focus + 1 : 0;
            GuideFocus = index < parts.Length ? parts[index] : null;
            Highlight(true);
        });
    }

    private sealed record GuidePart(Button? Marker, Button Legend, Border? Pin, Border Number, Border Fill);

    private static Grid GuideLegend(double top)
    {
        var grid = new Grid { Margin = new Thickness(0, top, 0, 0) };
        for (int i = 0; i < 3; i++) grid.ColumnDefinitions.Add(new ColumnDefinition());
        for (int i = 0; i < 2; i++) grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        return grid;
    }

    private GuidePart AddGuidePart(Panel legend, Canvas? pins, int index, string key, string pinId, string legendId, bool compact, Action pick,
        string? detailKey = null)
    {
        string digit = (index + 1).ToString(System.Globalization.CultureInfo.InvariantCulture);
        string name = digit + ". " + ui.Text(key);
        Button Choice(string id)
        {
            var button = new Button { Style = (Style)FindResource("SettingsSidebarButton"), Height = double.NaN,
                Padding = new Thickness(0), Margin = new Thickness(0), VerticalAlignment = VerticalAlignment.Top };
            Identify(button, id, name);
            button.Click += (_, _) => pick();
            return button;
        }
        Button? marker = null;
        Border? pin = null;
        if (pins != null)
        {
            marker = Choice(pinId);
            marker.Width = marker.Height = 22;
            marker.Content = Number(digit, true, out pin); pins.Children.Add(marker);
        }

        var button = Choice(legendId);
        string explanation = ui.Text(detailKey ?? key + "_detail");
        AutomationProperties.SetHelpText(button, explanation);
        int column = index % 3;
        double padding = compact ? 6 : 7;
        button.Margin = compact ? new Thickness(column == 0 ? 0 : 4, index < 3 ? 0 : 4, column == 2 ? 0 : 4, 0)
            : new Thickness(0, index < 3 ? 0 : 6.5, 0, index < 3 ? 6.5 : 0);
        var surface = new Grid();
        var fill = new Border { CornerRadius = new CornerRadius(10) }; fill.SetResourceReference(Border.BackgroundProperty, "SettingsFill");
        surface.Children.Add(fill);
        var line = new DockPanel { Margin = new Thickness(8, padding, 8, padding) };
        var dot = Number(digit, false, out var active);
        dot.Margin = new Thickness(0, 0, 8, 0); dot.VerticalAlignment = VerticalAlignment.Top; line.Children.Add(dot);
        var words = new StackPanel(); words.Children.Add(Text(ui.Text(key), 13, true));
        var detail = Text(explanation, 11.5); detail.Margin = new Thickness(0, 2, 0, 0); words.Children.Add(detail);
        line.Children.Add(words); surface.Children.Add(line); button.Content = surface;
        Grid.SetColumn(button, column); Grid.SetRow(button, index / 3); legend.Children.Add(button);
        return new(marker, button, pin, active, fill);
    }

    private void HighlightPart(GuidePart part, bool selected, bool all, bool animate)
    {
        string status = selected ? ui.Text("main.panel.selected") : "";
        AutomationProperties.SetItemStatus(part.Legend, status);
        if (part.Marker != null) AutomationProperties.SetItemStatus(part.Marker, status);
        if (part.Pin != null) GuideArt.SetOpacity(part.Pin, all || selected ? 1 : 0, animate);
        GuideArt.SetOpacity(part.Number, selected ? 1 : 0, animate); GuideArt.SetOpacity(part.Fill, selected ? 1 : 0, animate);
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
