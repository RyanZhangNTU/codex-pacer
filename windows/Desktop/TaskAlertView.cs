using System;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Media;
using System.Windows.Media.Effects;

namespace CodexPacer.Windows;

internal sealed class TaskAlertView : Grid
{
    internal const double ShellWidth = 372, ShellHeight = 72;
    internal readonly TaskAlert Alert;
    internal readonly Color Tint;
    private readonly StatusIcon icon;
    private readonly TextBlock title, subtitle, trailing;

    internal TaskAlertView(TaskAlert alert, bool light)
    {
        Alert = alert; Tint = alert.Tint(light);
        Width = ShellWidth; Height = ShellHeight; IsHitTestVisible = false;
        var grid = new Grid { Margin = new Thickness(20, 0, 20, 0) };
        grid.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new());
        grid.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        Children.Add(grid);
        var ink = DesktopAppearance.Ink(Tint);
        icon = new(alert.Latest.Kind, ink) { Width = 40, Height = 40 };
        grid.Children.Add(icon);
        var labels = new StackPanel { VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(12, 0, 12, 0) };
        Grid.SetColumn(labels, 1); grid.Children.Add(labels);
        title = Label(alert.Title, 15, FontWeights.SemiBold, light ? Brushes.Black : Brushes.White);
        labels.Children.Add(title);
        subtitle = Label("", 12, FontWeights.Normal, light ? PacerPalette.Ink(0, 0, 0, 166) : PacerPalette.Ink(255, 255, 255, 171));
        subtitle.Margin = new Thickness(0, 4, 0, 0);
        if (alert.Model.Length > 0) subtitle.Inlines.Add(new Run(alert.Model) { Foreground = PacerPalette.Provider(alert.Latest.Row.Provider) });
        if (alert.Detail.Length > 0) subtitle.Inlines.Add(new Run((alert.Model.Length > 0 ? " · " : "") + alert.Detail));
        labels.Children.Add(subtitle);
        trailing = Label(alert.Trailing, 17, FontWeights.Bold, ink);
        Grid.SetColumn(trailing, 2); grid.Children.Add(trailing);
    }

    private static TextBlock Label(string text, double size, FontWeight weight, Brush ink) => new()
    {
        Text = text, FontSize = size, FontWeight = weight, Foreground = ink,
        TextWrapping = TextWrapping.NoWrap, TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center
    };

    internal void Apply(AlertFace face)
    {
        void Reveal(UIElement part, double opacity, double offset, double blur, double scale)
        {
            part.Opacity = opacity;
            part.Effect = blur > 0 ? new BlurEffect { Radius = blur } : null;
            part.RenderTransformOrigin = new Point(.5, .5);
            part.RenderTransform = new MatrixTransform(scale, 0, 0, scale, 0, offset);
        }
        Reveal(icon, face.Reveal.Icon, face.Offset.Icon, face.Blur.Icon, face.Scale.Icon);
        Reveal(title, face.Reveal.Title, face.Offset.Title, face.Blur.Title, face.Scale.Title);
        Reveal(subtitle, face.Reveal.Detail, face.Offset.Detail, face.Blur.Detail, face.Scale.Detail);
        Reveal(trailing, face.Reveal.Trailing, face.Offset.Trailing, face.Blur.Trailing, face.Scale.Trailing);
        icon.Face = face; icon.InvalidateVisual();
    }

    private sealed class StatusIcon(string kind, Brush ink) : FrameworkElement
    {
        internal AlertFace Face;
        protected override void OnRender(DrawingContext dc)
        {
            Point center = new(20, 20);
            if (Face.HaloOpacity > 0)
            {
                dc.PushOpacity(Face.HaloOpacity);
                dc.PushTransform(new ScaleTransform(Face.HaloScale, Face.HaloScale, 20, 20));
                dc.DrawEllipse(null, new Pen(ink, 1.5), center, 20, 20);
                dc.Pop(); dc.Pop();
            }
            dc.PushOpacity(.16);
            dc.DrawEllipse(ink, null, center, 20 * Face.Badge, 20 * Face.Badge);
            dc.Pop();
            if (kind == "waiting")
            {
                dc.PushTransform(new ScaleTransform(Face.Badge, Face.Badge, 20, 20));
                dc.PushTransform(new RotateTransform(Face.Wave, 20, 28.5));
                dc.PushTransform(new TranslateTransform(11.5, 11.5));
                IconGlyph.Draw(dc, "hand.raised.fill", ink, 17, 17);
                dc.Pop(); dc.Pop(); dc.Pop();
                return;
            }
            if (Face.Mark <= 0) return;
            bool check = kind == "completed";
            Point a = check ? new(10.5, 20) : new(12.5, 12.5), b = check ? new(17.34, 27.5) : new(27.5, 27.5);
            Point c = check ? b : new(27.5, 12.5), d = check ? new(29.5, 12.5) : new(12.5, 27.5);
            double first = (b - a).Length, second = (d - c).Length, length = Face.Mark * (first + second);
            var pen = new Pen(ink, 3) { StartLineCap = PenLineCap.Round, EndLineCap = PenLineCap.Round };
            dc.DrawLine(pen, a, a + (b - a) * Math.Min(1, length / first));
            if (length > first) dc.DrawLine(pen, c, c + (d - c) * ((length - first) / second));
        }
    }
}
