using System;
using System.Collections.Generic;
using System.Linq;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Automation.Peers;
using System.Windows.Automation.Provider;
using System.Windows.Input;
using System.Windows.Media;
using static CodexPacer.Windows.HistoryPalette;

namespace CodexPacer.Windows;

internal static class HistoryDrawing
{
    internal static Pen Stroke(Brush ink, double width = 1, DashStyle? dash = null)
    {
        var pen = new Pen(ink, width) { DashStyle = dash ?? DashStyles.Solid };
        pen.Freeze();
        return pen;
    }

    internal static void Hatch(DrawingContext dc, Rect box, SolidColorBrush color, double gap = 4.5)
    {
        dc.PushClip(new RectangleGeometry(box));
        dc.DrawRectangle(Fade(color, .16), null, box);
        var pen = Stroke(Fade(color, .8), 1.3);
        for (double x = box.X - box.Height; x < box.Right; x += gap)
            dc.DrawLine(pen, new(x, box.Bottom), new(x + box.Height, box.Top));
        dc.Pop();
    }

    internal static void Bar(DrawingContext dc, Rect box, Brush color, bool rounded = true)
    {
        if (box.Width <= 0 || box.Height <= 0) return;
        double r = rounded ? Math.Min(3.5, Math.Min(box.Width / 2, box.Height)) : 0;
        if (r == 0) { dc.DrawRectangle(color, null, box); return; }
        var path = new StreamGeometry();
        using (var g = path.Open())
        {
            g.BeginFigure(box.BottomLeft, true, true);
            g.LineTo(new(box.Left, box.Top + r), true, false);
            g.QuadraticBezierTo(box.TopLeft, new(box.Left + r, box.Top), true, false);
            g.LineTo(new(box.Right - r, box.Top), true, false);
            g.QuadraticBezierTo(box.TopRight, new(box.Right, box.Top + r), true, false);
            g.LineTo(box.BottomRight, true, false);
        }
        path.Freeze();
        dc.DrawGeometry(color, null, path);
    }
}

internal abstract class HistoryChart : HistorySurface
{
    protected static readonly DashStyle Dashed = new(new double[] { 4, 4 }, 0);
    private static readonly Typeface Regular = new(PacerFonts.Interface, FontStyles.Normal, FontWeights.Normal, FontStretches.Normal);
    private static readonly Typeface Bold = new(PacerFonts.Interface, FontStyles.Normal, FontWeights.SemiBold, FontStretches.Normal);
    private Action<int>? pick;
    protected HistoryFormat Format { get; }
    protected HistoryLabels Labels => Format.Labels;
    protected double Pixel => 1 / VisualTreeHelper.GetDpi(this).DpiScaleX;
    internal Rect Plot { get; private protected set; }
    internal int? FocusedIndex { get; private set; }
    // Grids use the original day or hour slot. Tracks index the visible requests, then agents.
    internal Action<int?>? FocusChanged { get; set; }
    internal Action<int>? Pick
    {
        get => pick;
        set { pick = value; Cursor = value == null ? null : Cursors.Hand; }
    }
    protected virtual bool Interactive => Pick != null;
    protected abstract int Count { get; }
    protected virtual int Index(int position) => position;
    protected virtual int Position(int index) => index;
    protected virtual bool CanPick(int index) => true;
    protected abstract string Reading(int index);
    protected virtual string Summary => "";
    internal string AccessibleValue => FocusedIndex is int i ? Reading(i) : Summary;

    protected HistoryChart(HistoryFormat format, string name, double height)
    {
        Format = format;
        Height = height;
        Language = PacerFonts.RenderingLanguage(format.Labels.Catalog);
        Focusable = true;
        ClipToBounds = true;
        AutomationProperties.SetName(this, name);
    }

    protected override AutomationPeer OnCreateAutomationPeer() => new ChartPeer(this);
    private sealed class ChartPeer(HistoryChart owner) : FrameworkElementAutomationPeer(owner), IValueProvider, IInvokeProvider
    {
        private HistoryChart Chart => (HistoryChart)Owner;
        protected override string GetClassNameCore() => Chart.GetType().Name;
        protected override AutomationControlType GetAutomationControlTypeCore() => AutomationControlType.Custom;
        public override object? GetPattern(PatternInterface patternInterface) => patternInterface switch
        {
            PatternInterface.Value => this, PatternInterface.Invoke when Chart.Interactive => this,
            _ => base.GetPattern(patternInterface)
        };
        public string Value => Chart.AccessibleValue;
        public bool IsReadOnly => true;
        public void SetValue(string value) => throw new InvalidOperationException("History values are read-only.");
        public void Invoke()
        {
            if (!Chart.IsEnabled) throw new ElementNotEnabledException();
            if (Chart.FocusedIndex == null && Chart.Count > 0) Chart.SetFocus(Chart.Index(0));
            Chart.Activate();
        }
    }

    internal void SetFocus(int? index)
    {
        if (index is int i && (uint)Position(i) >= Count) index = null;
        if (index == FocusedIndex) return;
        var peer = AutomationPeer.ListenerExists(AutomationEvents.PropertyChanged) ? UIElementAutomationPeer.FromElement(this) : null;
        string old = peer == null ? "" : AccessibleValue;
        FocusedIndex = index;
        InvalidateVisual();
        peer?.RaisePropertyChangedEvent(ValuePatternIdentifiers.ValueProperty, old, AccessibleValue);
        FocusChanged?.Invoke(index);
    }

    internal virtual int? Hit(Point point) => Count > 0 && Plot.Width > 0 && Plot.Contains(point)
        ? Index(Math.Min(Count - 1, (int)((point.X - Plot.Left) * Count / Plot.Width))) : null;
    internal void HoverAt(Point point)
    {
        var index = Hit(point);
        if (index != null || !IsKeyboardFocused) SetFocus(index);
    }
    protected override void OnMouseMove(MouseEventArgs e) { base.OnMouseMove(e); HoverAt(e.GetPosition(this)); }
    protected override void OnMouseLeave(MouseEventArgs e) { base.OnMouseLeave(e); if (!IsKeyboardFocused) SetFocus(null); }
    protected override void OnMouseLeftButtonDown(MouseButtonEventArgs e)
    {
        base.OnMouseLeftButtonDown(e);
        if (Hit(e.GetPosition(this)) is not int hit) return;
        SetFocus(hit);
        Focus();
        Activate();
        e.Handled = true;
    }
    protected override void OnGotKeyboardFocus(KeyboardFocusChangedEventArgs e)
    {
        base.OnGotKeyboardFocus(e);
        if (FocusedIndex == null && Count > 0) SetFocus(Index(0));
        InvalidateVisual();
    }
    protected override void OnLostKeyboardFocus(KeyboardFocusChangedEventArgs e)
    {
        base.OnLostKeyboardFocus(e);
        if (!IsMouseOver) SetFocus(null);
        InvalidateVisual();
    }
    protected virtual void Activate()
    {
        if (FocusedIndex is int i && CanPick(i)) Pick?.Invoke(i);
    }
    protected virtual int Move(int position, Key key) => key is Key.Left or Key.Up ? position - 1 : position + 1;
    internal bool HandleKey(Key key)
    {
        if (Count == 0) return false;
        if (key is Key.Enter or Key.Space) { Activate(); return true; }
        if (key is not (Key.Left or Key.Right or Key.Up or Key.Down or Key.Home or Key.End)) return false;
        int next = key switch
        {
            Key.Home => 0, Key.End => Count - 1,
            _ => FocusedIndex is int current ? Move(Position(current), key) : 0
        };
        SetFocus(Index(Math.Clamp(next, 0, Count - 1)));
        return true;
    }
    protected override void OnKeyDown(KeyEventArgs e)
    {
        if (HandleKey(e.Key)) e.Handled = true;
        else base.OnKeyDown(e);
    }

    protected sealed override void OnRender(DrawingContext dc)
    {
        base.OnRender(dc);
        if (ActualWidth < 2 || ActualHeight < 2) return;
        Plot = new Rect(RenderSize);
        dc.DrawRectangle(Brushes.Transparent, null, Plot);
        Draw(dc);
        if (IsKeyboardFocused) dc.DrawRoundedRectangle(null, HistoryDrawing.Stroke(Palette.Highlight, 1.5),
            new Rect(1, 1, ActualWidth - 2, ActualHeight - 2), 3, 3);
    }
    protected abstract void Draw(DrawingContext dc);
    protected FormattedText Text(string value, Brush? ink = null, bool bold = false) =>
        new(value, PacerFonts.Culture(this), FlowDirection.LeftToRight, bold ? Bold : Regular, 10,
            ink ?? Palette.Secondary, VisualTreeHelper.GetDpi(this).PixelsPerDip);

    protected void Label(DrawingContext dc, string value, double x, double y, TextAlignment align = TextAlignment.Center,
        Brush? ink = null, bool bold = false, double maxWidth = double.PositiveInfinity)
    {
        if (value.Length == 0 || maxWidth < 1) return;
        var text = Text(value, ink, bold);
        if (text.Width > maxWidth)
        {
            text.MaxLineCount = 1; text.MaxTextWidth = maxWidth; text.Trimming = TextTrimming.CharacterEllipsis;
        }
        double left = align == TextAlignment.Left ? x : align == TextAlignment.Right ? x - text.Width : x - text.Width / 2;
        dc.DrawText(text, new(Math.Clamp(left, 0, Math.Max(0, ActualWidth - text.Width)),
            Math.Clamp(y - text.Height / 2, 0, Math.Max(0, ActualHeight - text.Height))));
    }

    protected void Rule(DrawingContext dc, double x1, double y1, double x2, double y2, Brush ink, bool dashed = false)
    {
        double pixel = Pixel;
        double Snap(double v) => (Math.Floor(v / pixel) + .5) * pixel;
        if (!dashed && x1 == x2) x1 = x2 = Snap(x1);
        if (!dashed && y1 == y2) y1 = y2 = Snap(y1);
        dc.DrawLine(HistoryDrawing.Stroke(ink, dashed ? 1 : pixel, dashed ? Dashed : null), new(x1, y1), new(x2, y2));
    }

    protected void FocusBand(DrawingContext dc)
    {
        if (FocusedIndex is not int i || Count == 0) return;
        double step = Plot.Width / Count;
        dc.DrawRoundedRectangle(Fade(Palette.Primary, Palette.HighContrast ? .24 : .07), null,
            new(Plot.X + Position(i) * step, Plot.Top, Math.Max(3, step), Plot.Height), 5, 5);
    }

    protected double Center(int index) => Plot.X + Plot.Width * (index + .5) / Math.Max(1, Count);
    protected static double Y(Rect plot, double value, double low, double high) =>
        plot.Bottom - plot.Height * Math.Clamp((value - low) / Math.Max(1e-12, high - low), 0, 1);

    protected void Axes(DrawingContext dc, double[] ticks, Func<double, string> axis, double top = 8,
        double bottom = 21, double? axisWidth = null, double right = 0)
    {
        double left = (axisWidth ?? ticks.Select(t => Text(t == 0 ? "0" : axis(t)).Width).DefaultIfEmpty(0).Max()) + 6;
        Plot = new(left, top, Math.Max(0, ActualWidth - left - right), Math.Max(0, ActualHeight - top - bottom));
        FocusBand(dc);
        ValueAxis(dc, Plot, ticks, axis);
    }

    protected void ValueAxis(DrawingContext dc, Rect rect, double[] ticks, Func<double, string> axis)
    {
        if (ticks.Length < 2 || rect.Height <= 0) return;
        int every = Math.Max(1, (int)Math.Ceiling((ticks.Length - 1) * 14 / rect.Height));
        for (int i = 0; i < ticks.Length; i++)
        {
            if (i != 0 && i != ticks.Length - 1 && (i % every != 0 || ticks.Length - 1 - i < every)) continue;
            double y = Y(rect, ticks[i], ticks[0], ticks[^1]);
            Rule(dc, rect.X, y, rect.Right, y, ticks[i] == 0 ? Fade(Palette.Primary, Palette.HighContrast ? 1 : .2) : Palette.Grid);
            Label(dc, ticks[i] == 0 ? "0" : axis(ticks[i]), rect.Left - 6, y, TextAlignment.Right);
        }
    }

    protected void Dates(DrawingContext dc, string[] labels, IReadOnlySet<int>? labeled = null, int? current = null)
    {
        for (int i = 0; i < labels.Length; i++)
            if (labeled?.Contains(i) ?? i % Math.Max(1, labels.Length / 9) == 0)
                Label(dc, labels[i], Center(i), Plot.Bottom + 12, ink: i == current ? Palette.Primary : Palette.Secondary, bold: i == current);
    }
}

internal sealed record HistoryBar(int Index, string Key, HistoryInk Color, double Value, string Group = "");
internal sealed record HistorySegment(HistoryBar Bar, double Base, bool IsTop)
{
    internal double End => Base + Bar.Value;
}

internal class HistoryColumns : HistoryChart
{
    private readonly string[] labels;
    private readonly HistorySegment[] parts;
    private readonly Dictionary<string, int> groups;
    private readonly double[] ticks;
    private readonly Func<double, string> axis;
    protected override int Count => labels.Length;
    internal double? Average { get; init; }
    internal double? AxisLabelWidth { get; init; }
    internal IReadOnlySet<int>? Labeled { get; init; }
    internal int? Current { get; init; }
    internal double MaximumWidth { get; init; } = 30;
    internal Func<double, string>? ValueLabel { get; init; }

    internal HistoryColumns(HistoryFormat format, string name, string[] labels, HistoryBar[] bars,
        double[] ticks, Func<double, string> axis, double height = 176) : base(format, name, height)
    {
        this.labels = labels;
        this.ticks = ticks.Length < 2 ? [0, 1] : ticks;
        this.axis = axis;
        parts = Segments(bars.Where(b => (uint)b.Index < labels.Length), this.ticks[^1], height);
        groups = bars.Select(b => b.Group).Distinct().Select((g, i) => (g, i)).ToDictionary(x => x.g, x => x.i);
    }
    internal static double Maximum(IEnumerable<HistoryBar> bars) => bars.GroupBy(b => (b.Index, b.Group))
        .Select(g => g.Sum(b => Math.Max(0, b.Value))).DefaultIfEmpty().Max();

    internal static HistorySegment[] Segments(IEnumerable<HistoryBar> bars, double top, double height)
    {
        var result = new List<HistorySegment>();
        Dictionary<(int, string), (double End, int Top)> columns = [];
        foreach (var bar in bars)
        {
            if (bar.Value <= 0) continue;
            var key = (bar.Index, bar.Group);
            bool exists = columns.TryGetValue(key, out var column);
            bool exposed = !exists || bar.Value >= top / height;
            if (exists && exposed) result[column.Top] = result[column.Top] with { IsTop = false };
            columns[key] = (column.End + bar.Value, exposed ? result.Count : column.Top);
            result.Add(new(bar, column.End, exposed));
        }
        return result.ToArray();
    }

    protected override bool CanPick(int index) => parts.Any(s => s.Bar.Index == index);
    protected override string Reading(int index) => labels[index] + " " + string.Join(", ",
        parts.Where(s => s.Bar.Index == index).Select(s => s.Bar.Key + " " + (ValueLabel ?? axis)(s.Bar.Value)).DefaultIfEmpty("—"));

    protected override void Draw(DrawingContext dc)
    {
        Axes(dc, ticks, axis, axisWidth: AxisLabelWidth);
        Dates(dc, labels, Labeled, Current);
        if (parts.Length == 0 || Plot.Width <= 0) return;
        double step = Plot.Width / Count, slot = step / groups.Count, width = Math.Min(MaximumWidth, slot * .62);
        Dictionary<HistoryInk, SolidColorBrush> colors = [];
        foreach (var s in parts)
        {
            var bar = s.Bar;
            double x = Plot.X + step * bar.Index + slot * (groups[bar.Group] + .5);
            double y = Y(Plot, s.End, ticks[0], ticks[^1]);
            double h = Y(Plot, s.Base, ticks[0], ticks[^1]) - y;
            if (h <= 0) continue;
            double gap = s.Base > 0 ? Math.Min(1, h / 2) : 0;
            if (!colors.TryGetValue(bar.Color, out var color)) colors[bar.Color] = color = bar.Color(Palette);
            HistoryDrawing.Bar(dc, new(x - width / 2, Math.Min(Plot.Bottom - Pixel, y), width, Math.Max(Pixel, h - gap)), color, s.IsTop);
        }
        if (Average is double avg)
        {
            double y = Y(Plot, avg, ticks[0], ticks[^1]);
            Rule(dc, Plot.X, y, Plot.Right, y, Palette.Reference, true);
        }
    }
}

internal sealed class HistoryRangeChart : HistoryChart
{
    private readonly string[] labels;
    private readonly HistoryBand?[] bands;
    private readonly HistoryInk color;
    private readonly Func<double, string> axis;
    private readonly Func<HistoryBand, string> reading;
    private readonly double? reference;
    private readonly double[] ticks;
    internal IReadOnlySet<int>? Labeled { get; init; }
    internal int? Current { get; init; }
    protected override int Count => labels.Length;

    internal HistoryRangeChart(HistoryFormat format, string name, string[] labels, HistoryBand?[] bands, HistoryInk color,
        Func<double, string> axis, Func<HistoryBand, string> reading, double? reference = null, double height = 176) : base(format, name, height)
    {
        this.labels = labels; this.bands = bands; this.color = color; this.axis = axis;
        this.reading = reading; this.reference = reference; ticks = Ticks(bands, reference);
    }
    internal static double[] Ticks(HistoryBand?[] bands, double? reference = null)
    {
        var known = bands.OfType<HistoryBand>().ToArray();
        if (known.Length == 0) return [0, 1];
        double[] highs = known.Select(b => b.High).Order().ToArray();
        double usual = highs[(highs.Length - 1) / 2] * 1.5;
        double high = Math.Max(Math.Min(highs[^1], usual), Math.Max(known.Max(b => b.Median), reference ?? 0));
        return HistoryScale.Ticks(high, Math.Min(known.Min(b => b.Low), reference ?? double.PositiveInfinity));
    }
    protected override string Reading(int index) => labels[index] + " " + (bands.ElementAtOrDefault(index) is { } b ? reading(b) : "—");
    protected override void Draw(DrawingContext dc)
    {
        Axes(dc, ticks, axis);
        Dates(dc, labels, Labeled, Current);
        double width = Count > 24 ? 8 : Count > 12 ? 10 : 14;
        var ink = color(Palette);
        var fill = Fade(ink, .32);
        double At(double value) => Y(Plot, value, ticks[0], ticks[^1]);
        Point?[] points = new Point?[Count];
        for (int i = 0; i < Count; i++)
        {
            if (bands.ElementAtOrDefault(i) is not { } b) continue;
            double x = Center(i), top = At(b.High);
            dc.DrawRoundedRectangle(fill, null, new(x - width / 2, top, width, Math.Max(0, At(b.Low) - top)), width / 2, width / 2);
            points[i] = new Point(x, At(b.Median));
        }
        if (reference.HasValue) Rule(dc, Plot.Left, At(reference.Value), Plot.Right, At(reference.Value), Palette.Reference, true);
        var line = HistoryDrawing.Stroke(ink, 2);
        for (int i = 1; i < Count; i++)
            if (points[i - 1] is Point a && points[i] is Point b) dc.DrawLine(line, a, b);
        var rim = HistoryDrawing.Stroke(Palette.Card, 1.5);
        foreach (var point in points) if (point.HasValue) dc.DrawEllipse(ink, rim, point.Value, 4, 4);
    }
}

internal sealed class HistoryRangeBar(HistoryFormat format, string name, HistoryBand? band, double top, HistoryInk color)
    : HistoryChart(format, name, 10)
{
    protected override int Count => 1;
    protected override string Reading(int index) => band == null ? "—" : Format.Rate(band.Median) + ", " +
        Labels.Text("range", Format.Number(band.Low), Format.Rate(band.High));
    protected override string Summary => Reading(0);
    protected override void Draw(DrawingContext dc)
    {
        double mid = ActualHeight / 2;
        dc.DrawRoundedRectangle(Palette.Fill, null, new(0, mid - 1, ActualWidth, 2), 1, 1);
        if (band == null || top <= 0) return;
        double X(double value) => ActualWidth * Math.Clamp(value / top, 0, 1);
        double left = X(band.Low);
        var ink = color(Palette);
        dc.DrawRoundedRectangle(Fade(ink, .36), null, new(Math.Min(left, ActualWidth - 6), mid - 3, Math.Max(6, X(band.High) - left), 6), 3, 3);
        dc.DrawEllipse(ink, null, new(Math.Min(ActualWidth - 4, Math.Max(4, X(band.Median))), mid), 4, 4);
    }
}
