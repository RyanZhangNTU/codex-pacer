using System;
using System.Collections.Concurrent;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Automation.Peers;
using System.Windows.Controls;
using System.Windows.Data;
using System.Windows.Documents;
using System.Windows.Media;

namespace CodexPacer.Windows;

internal static class HistorySpeedText
{
    internal static int Bolts(this HistorySpeed mode) => mode switch
    {
        HistorySpeed.Fast => 1, HistorySpeed.Ultrafast => 2, _ => 0
    };

    internal static string? Name(this HistorySpeed mode, UiText ui) => mode switch
    {
        HistorySpeed.Fast => ui.Text("collab.fast"), HistorySpeed.Ultrafast => ui.Text("model.ultrafast"), _ => null
    };
}

internal sealed class SpeedMark : HistorySurface
{
    private const double Gap = 4, Step = .52;
    private static readonly Point[] Bolt = [new(5, 0), new(0, 5.8), new(3, 5.8), new(2.4, 10), new(8, 3.9), new(4.7, 3.9)];
    private static readonly ConcurrentDictionary<(int Bolts, double Height), Geometry> Shapes = new();
    private static readonly DependencyProperty InkProperty = DependencyProperty.Register("Ink", typeof(Brush), typeof(SpeedMark),
        new FrameworkPropertyMetadata(Brushes.Black, FrameworkPropertyMetadataOptions.AffectsRender));
    private readonly HistoryInk? color;
    private readonly bool spoken;
    internal Geometry Shape { get; }

    private static Size SizeFor(HistorySpeed mode, double fontSize)
    {
        int bolts = mode.Bolts();
        if (bolts == 0) return new Size();
        double height = Math.Round(1.1 * fontSize, MidpointRounding.AwayFromZero);
        return new Size(height * (1 + Step * (bolts - 1)), height);
    }

    internal static double Advance(HistorySpeed mode, double fontSize) =>
        mode.Bolts() == 0 ? 0 : SizeFor(mode, fontSize).Width + Gap;

    internal SpeedMark(HistorySpeed mode, double fontSize, UiText ui, bool spoken = false, HistoryInk? color = null)
    {
        this.color = color;
        this.spoken = spoken;
        var size = SizeFor(mode, fontSize);
        Width = size.Width;
        Height = size.Height;
        UseLayoutRounding = SnapsToDevicePixels = IsHitTestVisible = false;
        Shape = mode.Bolts() == 0 ? Geometry.Empty : Shapes.GetOrAdd((mode.Bolts(), Height), key => Build(key.Bolts, size));
        if (Height > 0) TextBlock.SetBaselineOffset(this, Height - .2 * fontSize);
        AutomationProperties.SetName(this, mode.Name(ui) ?? "");
    }

    internal static void SetModel(TextBlock text, string name, HistorySpeed mode, UiText ui, bool spoken = false)
    {
        if (mode.Bolts() == 0) { text.Text = name; return; }
        text.Inlines.Clear();
        Append(text, mode, ui, spoken);
        text.Inlines.Add(name);
    }

    // Keeping the gap inside the inline makes it disappear with the model, including in narrow child lines.
    internal static void Append(TextBlock text, HistorySpeed mode, UiText ui, bool spoken = false,
        Brush? ink = null, HistoryInk? after = null)
    {
        if (mode.Bolts() == 0) return;
        var mark = new SpeedMark(mode, text.FontSize, ui, spoken, after)
        {
            Margin = after == null ? new(0, 0, Gap, 0) : new(7, 0, 0, 0)
        };
        if (ink != null) mark.SetValue(InkProperty, ink);
        else if (after == null) mark.SetBinding(InkProperty, new Binding(nameof(TextBlock.Foreground)) { Source = text });
        text.Inlines.Add(new InlineUIContainer(mark) { BaselineAlignment = BaselineAlignment.Baseline });
    }

    private static Geometry Build(int bolts, Size size)
    {
        double radius = .28 * size.Height, scale = .68 * size.Height / 10, step = Step * size.Height;
        double left = (size.Width - 8 * scale - (bolts - 1) * step) / 2, top = size.Height / 2 - 5 * scale;
        var shape = new GeometryGroup { FillRule = FillRule.EvenOdd };
        shape.Children.Add(new RectangleGeometry(new Rect(size), radius, radius));
        for (int i = 0; i < bolts; ++i)
        {
            var bolt = new StreamGeometry();
            using (var path = bolt.Open())
            {
                Point At(Point p) => new(left + i * step + p.X * scale, top + p.Y * scale);
                path.BeginFigure(At(Bolt[0]), true, true);
                for (int j = 1; j < Bolt.Length; ++j) path.LineTo(At(Bolt[j]), true, false);
            }
            shape.Children.Add(bolt);
        }
        shape.Freeze();
        return shape;
    }

    protected override void OnRender(DrawingContext dc) =>
        dc.DrawGeometry(color == null ? (Brush)GetValue(InkProperty) : color(Palette), null, Shape);

    protected override AutomationPeer OnCreateAutomationPeer() =>
        spoken || Width == 0 ? new DecorativePeer(this) : new MarkPeer(this);

    private sealed class MarkPeer(SpeedMark mark) : FrameworkElementAutomationPeer(mark)
    {
        protected override AutomationControlType GetAutomationControlTypeCore() => AutomationControlType.Text;
    }
}
