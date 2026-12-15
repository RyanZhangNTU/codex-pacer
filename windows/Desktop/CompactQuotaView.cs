using System;
using System.Linq;
using System.Windows;
using System.Windows.Controls;

namespace CodexPacer.Windows;

internal sealed class CompactQuotaView : StackPanel
{
    internal CompactQuotaGlyph Ring { get; } = new();
    internal AlternatingQuotaText Numbers { get; } = new() { SharedPhase = true };
    private readonly bool strip;
    private readonly TextBlock sharedUnit = CompactInk.Text(9, FontWeights.Medium, CompactInk.Unit);

    internal CompactQuotaView(bool strip)
    {
        this.strip = strip;
        Orientation = strip ? Orientation.Vertical : Orientation.Horizontal;
        HorizontalAlignment = HorizontalAlignment.Center;
        VerticalAlignment = VerticalAlignment.Center;
        Numbers.Vertical = strip;
        Children.Add(Ring);
        Children.Add(Numbers);
        if (strip) Children.Add(sharedUnit);
    }

    internal void Update(CompactComponent component, CompactMetrics sizes, bool animate)
    {
        var drawing = component.Quota!;
        bool hasRing = drawing.Rings.Length > 0;
        Ring.Visibility = hasRing ? Visibility.Visible : Visibility.Collapsed;
        Numbers.Visibility = component.Entries.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        Numbers.FontSize = strip ? sizes.StripValue : sizes.Value;
        Numbers.UnitSize = strip ? sizes.StripUnit : sizes.Unit;
        Numbers.MaximumDisplayWidth = strip ? Math.Max(16, sizes.StripWidth - 6) : double.PositiveInfinity;
        double gap = hasRing ? (strip ? 2 : sizes.Gap) : 0;
        Numbers.Margin = strip ? new Thickness(0, gap, 0, 0) : new Thickness(gap, 0, 0, 0);
        Numbers.Update(component.Entries.Select(entry => new AlternatingQuotaText.Item(entry.Provider,
            strip ? entry.StripText : entry.Text, entry.Dimmed, entry.Low == true, strip && component.StripUnit == null ? entry.StripUnit : null)).ToArray(), animate);
        if (strip)
        {
            sharedUnit.Text = component.StripUnit ?? "";
            sharedUnit.FontSize = sizes.StripUnit;
            sharedUnit.Foreground = CompactInk.Unit;
            sharedUnit.Visibility = component.Entries.Length > 0 && component.StripUnit != null ? Visibility.Visible : Visibility.Collapsed;
        }
        Ring.Update(drawing, sizes.Gauge, Numbers);
    }
}
