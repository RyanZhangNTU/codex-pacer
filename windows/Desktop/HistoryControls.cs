using System;
using System.Collections.Generic;
using System.Linq;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Input;
using System.Windows.Media;
using static CodexPacer.Windows.HistoryPalette;

namespace CodexPacer.Windows;

internal sealed record HistoryNumber(string Name, string Value, string? Note = null, bool Faint = false);
/// <summary>Spoken is the entry's name without the one before it, for a screen reader.</summary>
internal sealed record HistoryLegendEntry(string Name, HistoryInk Color, string? Value, string? Spoken = null);
internal enum HistoryMark { Dot, Square, Bar, Outline, Hatch, Dash }

internal sealed class HistoryDecoration(Action<DrawingContext, HistoryPalette, Rect> paint) : HistorySurface
{
    protected override void OnRender(DrawingContext dc)
    {
        if (ActualWidth > 0 && ActualHeight > 0) paint(dc, Palette, new Rect(RenderSize));
    }
}

internal sealed class HistoryControls(HistoryFormat format)
{
    internal HistoryFormat Format => format;
    private HistoryLabels Labels => format.Labels;

    internal static TextBlock Text(string value, double size = 12.5, bool secondary = false, FontWeight? weight = null)
    {
        var block = new TextBlock
        {
            FontFamily = PacerFonts.Interface, FontSize = size, FontWeight = weight ?? FontWeights.Normal,
            Text = value, TextTrimming = TextTrimming.CharacterEllipsis, TextWrapping = TextWrapping.NoWrap,
            VerticalAlignment = VerticalAlignment.Center, UseLayoutRounding = true
        };
        Typography.SetNumeralAlignment(block, FontNumeralAlignment.Tabular);
        block.SetResourceReference(TextBlock.ForegroundProperty, secondary ? "SettingsSecondary" : "SettingsPrimary");
        return block;
    }

    internal static TextBlock Note(string value) => Text(value, 11.5, true);
    internal static TextBlock Value(string value, double size = 16, bool faint = false) => Text(value, size, faint, FontWeights.SemiBold);

    internal static StackPanel Stack(double gap, params FrameworkElement[] children)
    {
        var stack = new StackPanel { UseLayoutRounding = true, SnapsToDevicePixels = true };
        foreach (var child in children)
        {
            var m = child.Margin;
            if (stack.Children.Count != 0) child.Margin = new(m.Left, m.Top + gap, m.Right, m.Bottom);
            stack.Children.Add(child);
        }
        return stack;
    }

    // Reserve the fixed cells first. Only the flexible label gives way.
    internal static Grid Row(double gap, int flexible, params FrameworkElement[] children)
    {
        var row = new Grid { UseLayoutRounding = true, SnapsToDevicePixels = true };
        for (int i = 0; i < children.Length; i++)
        {
            var child = children[i];
            var m = child.Margin;
            if (i != 0) child.Margin = new(m.Left + gap, m.Top, m.Right, m.Bottom);
            row.ColumnDefinitions.Add(new() { Width = i == flexible ? new GridLength(1, GridUnitType.Star) : GridLength.Auto });
            Grid.SetColumn(child, i);
            row.Children.Add(child);
        }
        return row;
    }

    internal static Border Card(params FrameworkElement[] children) => Surface(Stack(12, children), new Thickness(18, 16, 18, 16));
    internal static Border Surface(FrameworkElement content, Thickness padding = default)
    {
        var card = new Border { Child = content, Padding = padding, CornerRadius = new(14),
            BorderThickness = new(1), SnapsToDevicePixels = true, UseLayoutRounding = true };
        card.SetResourceReference(Border.BackgroundProperty, "SettingsCard");
        card.SetResourceReference(Border.BorderBrushProperty, "SettingsCardBorder");
        return card;
    }

    internal StackPanel Section(string title, FrameworkElement content, string? note = null, FrameworkElement? trailing = null,
        string? info = null, Action? open = null, string? id = null, TextBlock? caption = null)
    {
        var label = Text(title, 12, true, FontWeights.SemiBold);
        AutomationProperties.SetHeadingLevel(label, AutomationHeadingLevel.Level2);
        FrameworkElement heading = label;
        if (open != null)
        {
            var button = Plain(title, Row(4, 0, label, Glyph("chevron.right", 12)), open, 20);
            button.MouseEnter += (_, _) => label.SetResourceReference(TextBlock.ForegroundProperty, "SettingsPrimary");
            button.MouseLeave += (_, _) => label.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary");
            heading = button;
        }
        List<FrameworkElement> items = [heading];
        Border? box = null;
        if (!string.IsNullOrEmpty(info))
        {
            box = SettingsWindow.InfoBox(info);
            box.Margin = new Thickness(4, 0, 4, 0);
            items.Add(SettingsWindow.InfoButton(Labels.Catalog, title, box, id));
        }
        int flexible = items.Count;
        items.Add(caption ?? Text(note ?? "", 12, true));
        if (trailing != null) items.Add(trailing);
        var header = Row(6, flexible, items.ToArray());
        header.Margin = new(4, 0, 4, 0);
        header.MinHeight = 18;
        return box == null ? Stack(8, header, content) : Stack(8, header, box, content);
    }

    internal static FrameworkElement Fact(string title, string value) => Stack(3, Note(title), Value(value));
    internal static FrameworkElement Number(string title, FrameworkElement value) => Stack(2, Text(title, 12, true), value);
    internal static FrameworkElement Numbers(params HistoryNumber[] items)
    {
        var row = new Grid { UseLayoutRounding = true };
        foreach (var item in items)
        {
            var value = Value(item.Value, faint: item.Faint);
            var cell = Number(item.Name, item.Note == null ? value : Row(5, 1, value, Note(item.Note)));
            if (row.Children.Count > 0) row.ColumnDefinitions.Add(new() { MinWidth = 10 });
            Grid.SetColumn(cell, row.ColumnDefinitions.Count);
            row.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
            row.Children.Add(cell);
        }
        return row;
    }
    internal FrameworkElement Line(string key, string value, bool divided = true, double size = 12.5)
    {
        var end = Text(value, size);
        end.TextWrapping = TextWrapping.Wrap;
        end.TextTrimming = TextTrimming.None;
        end.TextAlignment = TextAlignment.Right;
        var row = Row(8, 1, Text(Labels.Text(key), size), end);
        return divided ? Stack(8, RowDivider(0), row) : row;
    }

    internal static FrameworkElement Mark(HistoryInk ink, HistoryMark kind = HistoryMark.Dot)
    {
        (double w, double h) = kind switch
        {
            HistoryMark.Outline => (16, 10), HistoryMark.Bar => (10, 3), HistoryMark.Hatch => (10, 8),
            HistoryMark.Dash => (16, 8), HistoryMark.Square => (9, 9), _ => (7, 7)
        };
        return new HistoryDecoration((dc, palette, box) =>
        {
            var color = ink(palette);
            switch (kind)
            {
                case HistoryMark.Outline:
                    dc.DrawRoundedRectangle(null, HistoryDrawing.Stroke(color, 1, new DashStyle(new double[] { 3, 2 }, 0)),
                        Rect.Inflate(box, -.5, -.5), 2, 2);
                    break;
                case HistoryMark.Hatch: HistoryDrawing.Hatch(dc, box, color, 3); break;
                case HistoryMark.Dash:
                    dc.DrawLine(HistoryDrawing.Stroke(color, 1, new DashStyle(new double[] { 4, 4 }, 0)),
                        new(0, box.Height / 2), new(box.Width, box.Height / 2));
                    break;
                default:
                    double radius = kind == HistoryMark.Dot ? w / 2 : kind == HistoryMark.Bar ? 1 : 2.5;
                    dc.DrawRoundedRectangle(color, null, box, radius, radius);
                    break;
            }
        }) { Width = w, Height = h, VerticalAlignment = VerticalAlignment.Center, IsHitTestVisible = false };
    }

    internal static FrameworkElement LegendItem(string title, HistoryInk color, HistoryMark mark = HistoryMark.Dot) =>
        Row(5, 1, Mark(color, mark), Note(title));
    internal static FrameworkElement Legend(IEnumerable<HistoryLegendEntry> entries, double minimum = 150)
    {
        var grid = new HistoryLegendGrid(minimum);
        foreach (var e in entries)
        {
            var name = Note(e.Name);
            if (e.Spoken != null) AutomationProperties.SetName(name, e.Spoken);
            grid.Children.Add(Row(6, 1, Mark(e.Color, HistoryMark.Square), name, Text(e.Value ?? "—", 11.5, e.Value == null, FontWeights.Medium)));
        }
        return grid;
    }
    internal static FrameworkElement Readout(string title, string? value = null, string? note = null, bool dashed = false)
    {
        List<FrameworkElement> parts = [];
        if (dashed) parts.Add(Mark(p => p.Reference, HistoryMark.Dash));
        parts.Add(Text(title, 12, true));
        if (value != null) parts.Add(Value(value, 13));
        if (note != null) parts.Add(Note(note));
        return Row(7, parts.Count - 1, parts.ToArray());
    }

    internal FrameworkElement ShadeScale(IEnumerable<HistoryInk> shades)
    {
        List<FrameworkElement> parts = [Note(Labels.Text("less"))];
        foreach (var shade in shades)
        {
            var mark = Mark(shade, HistoryMark.Square);
            mark.Width = mark.Height = 11;
            parts.Add(mark);
        }
        parts.Add(Note(Labels.Text("more")));
        return Row(3, -1, parts.ToArray());
    }

    internal static IconGlyph Glyph(string symbol, double size)
    {
        var glyph = new IconGlyph { Width = size, Height = size, Symbol = symbol, VerticalAlignment = VerticalAlignment.Center };
        glyph.SetResourceReference(IconGlyph.InkProperty, "SettingsSecondary");
        return glyph;
    }
    private static Button Plain(string name, FrameworkElement content, Action click, double height)
    {
        var button = new Button { Height = height, Padding = new(0), Content = content, VerticalAlignment = VerticalAlignment.Center,
            Cursor = Cursors.Hand, UseLayoutRounding = true };
        button.SetResourceReference(FrameworkElement.StyleProperty, "SettingsSidebarButton");
        AutomationProperties.SetName(button, name);
        button.Click += (_, _) => click();
        return button;
    }
    internal Button Arrow(bool next, Action click)
    {
        var button = Plain(Labels.Text(next ? "next" : "prev"), Glyph(next ? "chevron.right" : "chevron.left", 16), click, 26);
        button.Width = 27;
        button.SetResourceReference(Control.BackgroundProperty, "SettingsButton");
        return button;
    }
    internal FrameworkElement FilterTag(string title, Action remove)
    {
        var button = Plain(Labels.Text("clearFilter") + " " + title, Glyph("xmark", 12), remove, 14);
        button.Width = 14;
        var tag = new Border { Child = Row(6, 0, Text(title), button), Height = 26, CornerRadius = new(7),
            Padding = new(10, 0, 6, 0), BorderThickness = new(1) };
        tag.SetResourceReference(Border.BorderBrushProperty, "SettingsPickerStroke");
        return tag;
    }
    internal Button Chip(string title, string? provider, bool selected, Action pick)
    {
        var surface = new Border { Height = 24, CornerRadius = new(12), BorderThickness = new(1), Padding = new(9, 0, 9, 0) };
        var button = Plain(title, surface, pick, 26);
        UpdateChip(button, title, provider, selected);
        return button;
    }
    internal void UpdateChip(Button button, string title, string? provider, bool selected)
    {
        var name = Text(title, 12);
        FrameworkElement content = name;
        if (provider != null)
        {
            var dot = Mark(p => p.Service(provider));
            dot.Width = dot.Height = 8;
            content = Row(6, 1, dot, name);
        }
        var surface = (Border)button.Content;
        surface.SetResourceReference(Border.BorderBrushProperty, selected ? "SettingsCardBorder" : "SettingsSeparator");
        if (selected)
        {
            surface.SetResourceReference(Border.BackgroundProperty, "SettingsSelectedFill");
            var outline = new HistoryDecoration((dc, p, bounds) =>
            {
                if (p.HighContrast) dc.DrawRoundedRectangle(null, HistoryDrawing.Stroke(p.Highlight, 2), bounds, 11, 11);
            }) { Margin = new(-9, 0, -9, 0), IsHitTestVisible = false };
            content = new Grid { Children = { outline, content } };
        }
        else surface.ClearValue(Border.BackgroundProperty);
        surface.Child = content;
        button.Tag = (title, selected);
        AutomationProperties.SetName(button, title);
        AutomationProperties.SetItemStatus(button, selected ? Labels.Catalog.Text("main.panel.selected") : "");
    }
    internal FrameworkElement Nothing(Action? clear = null)
    {
        var text = Text(Labels.Text(clear == null ? "empty" : "noMatch"), 13, true);
        var stack = Stack(12, text);
        stack.HorizontalAlignment = HorizontalAlignment.Center;
        stack.Margin = new(0, 56, 0, 56);
        if (clear != null)
        {
            var button = new Button { Content = Labels.Text("clearFilters"), Margin = new(0, 12, 0, 0), HorizontalAlignment = HorizontalAlignment.Center };
            button.Click += (_, _) => clear();
            stack.Children.Add(button);
        }
        return stack;
    }

    internal static FrameworkElement Meter(double? fraction, HistoryInk color, double height = 6) =>
        new HistoryDecoration((dc, p, rect) =>
        {
            if (!fraction.HasValue) return;
            dc.DrawRoundedRectangle(p.Fill, null, rect, height / 2, height / 2);
            if (fraction > 0)
            {
                rect.Width = Math.Min(rect.Width, Math.Max(height, rect.Width * Math.Min(1, fraction.Value)));
                dc.DrawRoundedRectangle(color(p), null, rect, height / 2, height / 2);
            }
        }) { Height = height, IsHitTestVisible = false };
    internal static FrameworkElement Hatch(HistoryInk color, double gap = 4.5) =>
        new HistoryDecoration((dc, p, box) => HistoryDrawing.Hatch(dc, box, color(p), gap));
    internal static FrameworkElement RowHighlight(FrameworkElement row, HistoryInk? tint = null)
    {
        var highlight = new HistoryDecoration((dc, p, box) =>
        {
            bool hover = row.IsMouseOver || row.IsKeyboardFocusWithin;
            if (!hover && tint == null) return;
            dc.DrawRoundedRectangle(tint == null ? Fade(p.Primary, .04) : Fade(tint(p), hover ? .13 : .09), null, box, 10, 10);
        }) { Margin = new(5), IsHitTestVisible = false };
        row.MouseEnter += (_, _) => highlight.InvalidateVisual();
        row.MouseLeave += (_, _) => highlight.InvalidateVisual();
        row.IsKeyboardFocusWithinChanged += (_, _) => highlight.InvalidateVisual();
        return new Grid { Children = { highlight, row } };
    }
    internal static Border RowDivider(double leading = HistoryTaskTable.Inset + HistoryTaskTable.Icon + HistoryTaskTable.Gap)
    {
        var line = new Border { Height = 1, Margin = new(leading, 0, 0, 0), UseLayoutRounding = true, SnapsToDevicePixels = true };
        line.SetResourceReference(Border.BackgroundProperty, "SettingsSeparator");
        return line;
    }

    internal static Border Segmented<T>(string name, (T Id, string Title)[] options, T selected, Action<T> pick)
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal };
        foreach (var option in options)
        {
            var choice = new RadioButton { Content = option.Title, IsChecked = EqualityComparer<T>.Default.Equals(option.Id, selected) };
            choice.SetResourceReference(FrameworkElement.StyleProperty, "SettingsSegmentChoice");
            AutomationProperties.SetName(choice, option.Title);
            choice.Checked += (_, _) => pick(option.Id);
            row.Children.Add(choice);
        }
        var track = new Border { Child = row, Padding = new(2, 1, 2, 1), CornerRadius = new(8), VerticalAlignment = VerticalAlignment.Center };
        track.SetResourceReference(Border.BackgroundProperty, "SettingsFill");
        AutomationProperties.SetName(track, name);
        return track;
    }
    internal static ComboBox Menu<T>(string name, (T Id, string Title)[] options, T selected, Action<T> pick)
    {
        var box = new ComboBox { ItemsSource = options.Select(o => o.Title).ToArray(), VerticalAlignment = VerticalAlignment.Center,
            SelectedIndex = Array.FindIndex(options, o => EqualityComparer<T>.Default.Equals(o.Id, selected)) };
        AutomationProperties.SetName(box, name);
        box.SelectionChanged += (_, _) => { if ((uint)box.SelectedIndex < options.Length) pick(options[box.SelectedIndex].Id); };
        return box;
    }
}

internal sealed class HistoryLegendGrid(double minimum) : Panel
{
    private const double Gap = 14, Vertical = 7;
    private double height;
    private int columns;

    protected override Size MeasureOverride(Size availableSize)
    {
        if (Children.Count == 0) return default;
        double width = double.IsInfinity(availableSize.Width) ? minimum * Children.Count + Gap * (Children.Count - 1) : availableSize.Width;
        columns = Math.Clamp((int)((width + Gap) / (minimum + Gap)), 1, Children.Count);
        double cell = (width - (columns - 1) * Gap) / columns;
        height = 0;
        foreach (UIElement child in Children)
        {
            child.Measure(new Size(cell, double.PositiveInfinity));
            height = Math.Max(height, child.DesiredSize.Height);
        }
        return new(width, (height + Vertical) * ((Children.Count + columns - 1) / columns) - Vertical);
    }
    protected override Size ArrangeOverride(Size finalSize)
    {
        if (columns == 0) return finalSize;
        double width = Math.Max(0, (finalSize.Width - (columns - 1) * Gap) / columns);
        for (int i = 0; i < Children.Count; i++)
            Children[i].Arrange(new Rect(i % columns * (width + Gap), i / columns * (height + Vertical), width, height));
        return finalSize;
    }
}
