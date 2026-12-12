using System;
using System.Collections.Generic;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Media;
using System.Windows.Media.Effects;
using System.Windows.Shapes;

namespace CodexPacer.Windows;

internal sealed class TaskAlertView : Grid
{
    internal static AlertFace SettledFace { get; } = new(true, 1, 1, 0, true, true,
        new(1, 1, 1, 1, 1, 1, 1), default, default, new(1, 1, 1, 1, 1, 1, 1),
        1, 1, 1, 0, 0, 0, 0);
    internal EngineTaskAlert Alert { get; }
    internal Color Tint => tint.Color;
    private readonly EngineAlertTone tone;
    private readonly SolidColorBrush tint;
    private readonly StatusIcon icon;
    private readonly List<(UIElement Part, int Index, double X, double Y)> reveals = [];
    private readonly Brush primary, secondary, tertiary;
    private Border? summaryRow;
    private IReadOnlyList<EngineAlertGroup> summary = [];

    internal TaskAlertView(EngineTaskAlert alert, EngineAlertPalette palette, bool light, double width)
    {
        Alert = alert;
        Width = width;
        IsHitTestVisible = false;
        light &= alert.Layout != "wings";
        tone = light ? palette.Light : palette.Dark;
        primary = Ink(tone.Primary); secondary = Ink(tone.Secondary); tertiary = Ink(tone.Tertiary);
        tint = Ink(tone.Tints[alert.Kind]);
        icon = new(alert.Kind, tint) { Width = 18, Height = 18 };
        Children.Add(Header());
        var columns = new Grid { Name = "AlertColumns", Height = 42, VerticalAlignment = VerticalAlignment.Top,
            Margin = new Thickness(12, 36, 12, 0) };
        Children.Add(columns);
        for (int i = 0; i < alert.Columns.Count; ++i)
        {
            columns.ColumnDefinitions.Add(new ColumnDefinition());
            var cell = new Grid();
            Grid.SetColumn(cell, i);
            columns.Children.Add(cell);
            var content = Column(alert.Columns[i], light);
            content.HorizontalAlignment = HorizontalAlignment.Center;
            content.Margin = new Thickness(6, 0, 6, 0);
            cell.Children.Add(content);
            if (i > 0) cell.Children.Add(new Border { Width = 1, HorizontalAlignment = HorizontalAlignment.Left,
                Background = Ink(tone.ColumnRule.Rgb), Opacity = tone.ColumnRule.Opacity });
            reveals.Add((cell, 2 + i, 0, -6));
        }
    }

    private static SolidColorBrush Ink(int rgb) => PacerPalette.Ink((byte)(rgb >> 16), (byte)(rgb >> 8), (byte)rgb);
    private static TextBlock Label(string text, double size, FontWeight weight, Brush ink) => new()
    {
        Text = text, FontSize = size, FontWeight = weight, Foreground = ink,
        TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center
    };

    private Grid Header()
    {
        var header = new Grid { Name = "AlertHeader", Height = 32, VerticalAlignment = VerticalAlignment.Top };
        var app = ProviderIcon.Create(Alert.App, 20);
        var module = Label(Alert.Module, 13.5, FontWeights.Medium, Alert.Layout == "wings" ? Ink(tone.Wing) : secondary);
        var task = Label(Alert.Name, 13.5, FontWeights.SemiBold, primary);
        if (Alert.Layout == "wings")
        {
            header.Margin = new Thickness(16, 0, 16, 0);
            header.ColumnDefinitions.Add(new());
            header.ColumnDefinitions.Add(new() { Width = new GridLength(Alert.NotchWidth + 16) });
            header.ColumnDefinitions.Add(new());
            header.Children.Add(task);
            var right = new DockPanel { HorizontalAlignment = HorizontalAlignment.Right };
            app.Margin = new Thickness(0, 0, 8, 0);
            right.Children.Add(app); right.Children.Add(module);
            Grid.SetColumn(right, 2); header.Children.Add(right);
            reveals.Add((task, 0, 16, 0));
            reveals.Add((right, 1, -16, 0));
        }
        else
        {
            header.Margin = new Thickness(24, 0, 24, 0);
            var line = new DockPanel { HorizontalAlignment = HorizontalAlignment.Center };
            app.Margin = new Thickness(0, 0, 8, 0);
            var dot = Label("·", 13.5, FontWeights.Medium, Ink(tone.Quaternary));
            dot.Margin = new Thickness(6, 0, 6, 0);
            line.Children.Add(app); line.Children.Add(module); line.Children.Add(dot); line.Children.Add(task);
            header.Children.Add(line);
            reveals.Add((line, 0, 0, -6));
        }
        return header;
    }

    private FrameworkElement Column(EngineAlertColumn column, bool light)
    {
        switch (column.Kind)
        {
            case "status":
                var status = new DockPanel();
                icon.Margin = new Thickness(0, 0, 7, 0);
                status.Children.Add(icon);
                status.Children.Add(Label(Alert.Status, 16, FontWeights.SemiBold, tint));
                return status;
            case "model":
                var shade = PacerPalette.ProviderShade(Alert.App, light);
                var model = new DockPanel();
                if (column.Effort is { } effort)
                {
                    var label = Label(effort, 16, FontWeights.Normal, shade);
                    label.Opacity = .62; label.Margin = new Thickness(6, 0, 0, 0);
                    DockPanel.SetDock(label, Dock.Right); model.Children.Add(label);
                }
                model.Children.Add(Label(column.Text ?? "", 16, FontWeights.SemiBold, shade));
                return model;
            case "speed":
                var speed = Label("", 13, FontWeights.Normal, tertiary);
                speed.Inlines.Add(Figure(column.Text ?? "", 22, primary));
                speed.Inlines.Add(new Run(" t/s"));
                return speed;
            case "time":
                return Digits(column.Text ?? "", 13, tertiary, 22, primary);
            default:
                return new Grid();
        }
    }

    private static Run Figure(string text, double size, Brush ink)
    {
        var run = new Run(text) { FontSize = size, FontWeight = FontWeights.SemiBold, Foreground = ink };
        Typography.SetNumeralAlignment(run, FontNumeralAlignment.Tabular);
        return run;
    }

    private static TextBlock Digits(string text, double unitSize, Brush unitInk, double digitSize, Brush digitInk)
    {
        var label = Label("", unitSize, FontWeights.Normal, unitInk);
        for (int start = 0; start < text.Length;)
        {
            bool digits = char.IsAsciiDigit(text[start]);
            int end = start + 1;
            while (end < text.Length && char.IsAsciiDigit(text[end]) == digits) ++end;
            string part = text[start..end];
            label.Inlines.Add(digits ? Figure(part, digitSize, digitInk) : new Run(part));
            start = end;
        }
        return label;
    }

    internal void SetSummary(IReadOnlyList<EngineAlertGroup> groups, string prefix, double height)
    {
        Height = height;
        if (summary.SequenceEqual(groups)) return;
        summary = groups;
        if (summaryRow != null)
        {
            Children.Remove(summaryRow);
            reveals.RemoveAll(value => value.Part == summaryRow);
            summaryRow = null;
        }
        if (groups.Count == 0) return;
        var line = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(0, 2, 0, 0) };
        line.Children.Add(Label(prefix, 12, FontWeights.Normal, secondary));
        foreach (var group in groups)
        {
            var ink = Ink(tone.Tints[group.Kind]);
            line.Children.Add(new Ellipse { Width = 6, Height = 6, Fill = ink, Margin = new Thickness(12, 0, 5, 0) });
            line.Children.Add(Digits(group.Text, 12, secondary, 12, ink));
        }
        var rule = Ink(tone.SummaryRule.Rgb).Clone();
        rule.Opacity = tone.SummaryRule.Opacity; rule.Freeze();
        summaryRow = new Border { Name = "AlertSummary", Height = 24, VerticalAlignment = VerticalAlignment.Top,
            Margin = new Thickness(16, 84, 16, 0), BorderThickness = new Thickness(0, 1, 0, 0), BorderBrush = rule, Child = line };
        Children.Add(summaryRow);
        reveals.Add((summaryRow, 2 + Alert.Columns.Count, 0, -6));
    }

    internal void Apply(AlertFace face)
    {
        foreach (var (part, index, x, y) in reveals)
        {
            part.Opacity = face.Reveal[index];
            double blur = face.Blur[index], scale = face.Scale[index], offset = face.Offset[index];
            part.Effect = blur > 0 ? new BlurEffect { Radius = blur } : null;
            part.RenderTransformOrigin = new Point(.5, .5);
            part.RenderTransform = new MatrixTransform(scale, 0, 0, scale, x * offset, y * offset);
        }
        icon.Face = face; icon.InvalidateVisual();
    }

    private sealed class StatusIcon(string kind, Brush ink) : FrameworkElement
    {
        internal AlertFace Face;
        protected override void OnRender(DrawingContext dc)
        {
            Point center = new(9, 9);
            if (Face.HaloOpacity > 0)
            {
                dc.PushOpacity(Face.HaloOpacity);
                dc.DrawEllipse(null, new Pen(ink, 1.2), center, 8.4 * Face.HaloScale, 8.4 * Face.HaloScale);
                dc.Pop();
            }
            dc.PushOpacity(.18);
            dc.DrawEllipse(ink, null, center, 9 * Face.Badge, 9 * Face.Badge);
            dc.Pop();
            if (Face.Mark <= 0) return;
            (Point a, Point b, Point c, Point d) = kind switch
            {
                "completed" => (new Point(6.4, 9.3), new Point(8.3, 11.1), new Point(8.3, 11.1), new Point(11.8, 7.2)),
                "interrupted" => (new Point(7, 7), new Point(11, 11), new Point(11, 7), new Point(7, 11)),
                _ => (new Point(9, 6.6), new Point(9, 9.6), new Point(9, 11.4), new Point(9, 11.5))
            };
            double first = (b - a).Length, second = (d - c).Length, length = Face.Mark * (first + second);
            var pen = new Pen(ink, 2) { StartLineCap = PenLineCap.Round, EndLineCap = PenLineCap.Round };
            dc.DrawLine(pen, a, a + (b - a) * Math.Min(1, length / first));
            if (length > first) dc.DrawLine(pen, c, c + (d - c) * ((length - first) / second));
        }
    }
}
