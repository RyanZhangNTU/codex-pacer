using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Automation.Peers;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Animation;

namespace CodexPacer.Windows;

public partial class IslandWindow
{
    private DesktopPreferences compactPreferences = new();
    private readonly Dictionary<string, Button> compactRow = new(), compactColumn = new();
    private readonly CompactStatusText compactStatus = new();
    private readonly CompactValueView compactRate = new(false), compactStripRate = new(true);
    private readonly CompactValueView compactFirst = new(false, CompactInk.Stopwatch, 11, 12), compactStripFirst = new(true);
    private readonly DeepSeekPriceClock compactClock = new() { Compact = true, Width = 20, Height = 20 }, compactStripClock = new() { Compact = true, Width = 20, Height = 20 };
    internal PreferencesSession? CompactSession { get; set; }
    private (EngineSnapshot? Snapshot, CompactProjection Row, string? Placeholder)? compactDisplay;
    private CompactMetrics compactSizes = CompactMetrics.Standard;
    private double measuredStripHeight = 135;
    private (double Header, double Strip)? laidOutCompactSize;
    /// The bar size's index in Core's `CompactBarSize.allCases`, for the native layout.
    private int CompactSizeIndex => Math.Max(0, Array.IndexOf(DesktopPreferences.BarSizes, compactPreferences.CompactBarSize));

    internal IEnumerable<CompactQuotaView> CompactQuotas(bool strip) =>
        (strip ? compactColumn : compactRow).Values.Select(button => button.Content).OfType<CompactQuotaView>();

    private void InitializeCompactBar()
    {
        HeaderLeading.Children.Clear(); HeaderTrailing.Children.Clear(); StripLeading.Children.Clear(); StripTrailing.Children.Clear();
        WarningGlyphs.Margin = StripWarnings.Margin = new Thickness(0);
        Add("activity", Badge, StripBadge); Add("status", compactStatus, new Border()); Add("tps", compactRate, compactStripRate);
        Add("firstOutput", compactFirst, compactStripFirst); Add("warnings", WarningGlyphs, StripWarnings);
        Add("priceClock", compactClock, compactStripClock);
        UpdateCompactBar();
        void Add(string id, FrameworkElement row, FrameworkElement column)
        {
            compactRow[id] = Host(id, row, false); compactColumn[id] = Host(id, column, true);
        }
    }
    private Button Host(string id, FrameworkElement content, bool vertical)
    {
        content.IsHitTestVisible = false;
        var host = new CompactComponentButton { Content = content, Style = (Style)FindResource("CompactComponentButton"),
            Padding = new Thickness(0, vertical ? 2 : 4, 0, vertical ? 2 : 4), VerticalAlignment = VerticalAlignment.Center,
            HorizontalAlignment = HorizontalAlignment.Center };
        AutomationProperties.SetAutomationId(host, "compact." + (vertical ? "strip." : "row.") + id);
        host.Click += (_, _) =>
        {
            if (presentationStopped || !host.IsVisible || !host.IsEnabled || host.Opacity < 0.05) return;
            BarClicked();
        };
        return host;
    }
    private bool UpdateCompactBar(bool projectionOnly = false)
    {
        if (InTaskbarMode || compactRow.Count == 0) return false;
        var providers = NativeCompactBar.Providers(compactPreferences, latest);
        // Source values change with every rate update. Until their projection
        // arrives, keep the bar as displayed: clearing it removed the badge,
        // restarting its rotation and retargeting the collapse motion.
        var horizontal = NativeCompactBar.Shared.Read(compactPreferences, ui.Language, providers, latest?.CompactContext, attached: displayMode == 1, session: CompactSession);
        bool pending = NativeCompactBar.Shared.LastPending;
        if (pending && compactDisplay is { Row.Components.Length: > 0 }) return false;
        string[] stripLeading = horizontal.StripLanes?.Leading ?? [];
        string[] stripTrailing = horizontal.StripLanes?.Trailing ?? [];
        string? placeholderText = horizontal.Components.Length > 0 ? null
            : ShellProjection.HasFailure("projectCompactBar") ? ui.Text("windows.connection.refresh_failed") : "…";
        if (projectionOnly && compactDisplay is { } shown && ReferenceEquals(shown.Row, horizontal)
            && ReferenceEquals(shown.Snapshot, latest) && shown.Placeholder == placeholderText) return false;
        compactDisplay = (latest, horizontal, placeholderText);
        var sizes = compactSizes = horizontal.Sizes;
        var choices = horizontal.Choices;
        Badge.SetSize(sizes.Badge); StripBadge.SetSize(sizes.Badge);
        if (latest?.Presentation?.Header is EngineHeader header)
        {
            if (horizontal.SingleTaskCount && header.ActiveCount == 1) header = header with { CoreSymbol = null };
            var badge = new BadgeOptions(horizontal.SingleTaskPercent == true, choices.MultiRing, choices.MultiCore, choices.EndMark);
            Badge.Update(header, DecorationsAnimate, badge); StripBadge.Update(header, DecorationsAnimate, badge);
        }
        UpdateValues(horizontal, false); UpdateValues(horizontal, true);
        foreach (var clock in new[] { compactClock, compactStripClock }) { clock.Width = clock.Height = sizes.Gauge; clock.Update(latest?.Wallet); }
        WarningGlyphs.Update(latest?.CompactWarnings, choices.WarningStyle, choices.WarningLimit, sizes.Warning, DecorationsAnimate);
        StripWarnings.Update(latest?.CompactWarnings, choices.WarningStyle, choices.WarningLimit, sizes.Warning, DecorationsAnimate);
        HeaderContent.Margin = new Thickness(sizes.Inset, 0, sizes.Inset, 0);
        HeaderDivider.Height = sizes.Divider; StripDivider.Width = sizes.Divider;
        StripLeading.Margin = new Thickness(0, sizes.StripInset, 0, 0); StripTrailing.Margin = new Thickness(0, 0, 0, sizes.StripInset);
        Fill(HeaderLeading, horizontal.Leading, compactRow, false, sizes.Gap);
        Fill(HeaderTrailing, horizontal.Trailing, compactRow, false, sizes.Gap);
        Fill(StripLeading, stripLeading, compactColumn, true, sizes.StripGap); Fill(StripTrailing, stripTrailing, compactColumn, true, sizes.StripGap);
        if (placeholderText != null)
        {
            var placeholder = new Button { Name = "enginePlaceholder", IsHitTestVisible = false, IsEnabled = false, Focusable = false, IsTabStop = false,
                Content = new TextBlock { Text = placeholderText,
                    Foreground = PacerPalette.Secondary, FontSize = 11, TextTrimming = TextTrimming.CharacterEllipsis, MaxWidth = 220 },
                Style = (Style)FindResource("CompactComponentButton") };
            HeaderLeading.Children.Add(placeholder);
        }
        return true;

        void UpdateValues(CompactProjection data, bool column)
        {
            var slots = column ? compactColumn : compactRow;
            foreach (string id in slots.Where(pair => pair.Value.Content is CompactQuotaView && !data.Components.Any(item => item.Id == pair.Key))
                .Select(pair => pair.Key).ToArray()) slots.Remove(id);
            if (data.Components.Length == 0) return;
            // Codex for Claude runs have no number on the badge, so its name says how many work.
            string? runs = latest?.Presentation?.Header?.DelegatedText;
            foreach (var item in data.Components)
            {
                if (item.Quota != null)
                {
                    if (!slots.ContainsKey(item.Id)) slots[item.Id] = Host(item.Id, new CompactQuotaView(column), column);
                    ((CompactQuotaView)slots[item.Id].Content).Update(item, data.Sizes, DecorationsAnimate);
                }
                if (!slots.TryGetValue(item.Id, out var slot)) continue;
                AutomationProperties.SetName(slot, item.Id == "activity" && runs != null ? item.Accessibility + " · " + runs : item.Accessibility);
                AutomationProperties.SetHelpText(slot, item.Help);
            }
            CompactComponent Item(string id) => data.Components.Single(value => value.Id == id);
            var metrics = data.Sizes;
            var rate = Item("tps");
            var rateView = column ? compactStripRate : compactRate;
            // A rate without a fresh measurement stays, in the secondary colour.
            rateView.Update(column ? rate.StripText : rate.Text, column ? rate.StripUnit : rate.Unit,
                latest?.RateIsFresh == true ? PacerPalette.Primary : PacerPalette.Secondary, metrics);
            var first = Item("firstOutput");
            (column ? compactStripFirst : compactFirst).Update(column ? first.StripText : first.Text, column ? first.StripUnit : first.Unit,
                PacerPalette.Primary, metrics);
            if (!column) { var status = Item("status"); compactStatus.Update(status.Text, status.Tone, status.MaxWidth ?? 108 * metrics.Scale, metrics.Status, DecorationsAnimate); }
        }
    }
    /// Sets a strip number at `size`, shrinking it only if it cannot fit `width`.
    internal static void FitStripNumber(TextBlock text, string? value, double size = 11.5, double width = 22)
    {
        string number = value ?? "—";
        double natural = Math.Max(CompactInk.Measure(number, size, FontWeights.SemiBold), NativeTypography.CompactWidth(number, size) ?? 0);
        text.Text = number; text.FontSize = size * Math.Min(1, width / Math.Max(1, natural));
        text.MaxWidth = width; text.TextTrimming = TextTrimming.None;
    }
    private static void Fill(StackPanel panel, string[] ids, Dictionary<string, Button> slots, bool vertical, double gap)
    {
        // A component this host does not draw (such as a retired one) is skipped.
        ids = ids.Where(slots.ContainsKey).ToArray();
        if (!panel.Children.Cast<Button>().Select(value => value.Tag as string).SequenceEqual(ids))
        {
            panel.Children.Clear();
            foreach (string id in ids)
            {
                var value = slots[id];
                if (value.Parent is Panel previous) previous.Children.Remove(value);
                value.Tag = id; panel.Children.Add(value);
            }
        }
        for (int index = 0; index < panel.Children.Count; index++)
            ((FrameworkElement)panel.Children[index]).Margin = vertical ? new Thickness(0, index == 0 ? 0 : gap, 0, 0) : new Thickness(index == 0 ? 0 : gap, 0, 0, 0);
    }
    private (double Header, double Strip) MeasureCompactBar()
    {
        // Updated values keep the same slots. A panel measured again with the
        // same constraint returns its cached size until the next layout pass.
        foreach (var lane in new[] { HeaderLeading, HeaderTrailing, StripLeading, StripTrailing }) InvalidateLayoutTree(lane);
        var open = new Size(double.PositiveInfinity, double.PositiveInfinity);
        HeaderLeading.Measure(open); HeaderTrailing.Measure(open); StripLeading.Measure(open); StripTrailing.Measure(open);
        var sizes = compactSizes;
        double top = StripLeading.Children.Count > 0 ? StripLeading.DesiredSize.Height - StripLeading.Margin.Top : 0;
        double bottom = StripTrailing.Children.Count > 0 ? StripTrailing.DesiredSize.Height - StripTrailing.Margin.Bottom : 0;
        bool divided = top > 0 && bottom > 0;
        StripDivider.Visibility = divided ? Visibility.Visible : Visibility.Collapsed;
        StripDivider.Margin = new Thickness(0, 0, 0, sizes.StripInset + bottom + sizes.LaneGap / 2);
        measuredStripHeight = 2 * sizes.StripInset + top + bottom + (divided ? sizes.LaneGap : 0);
        double left = HeaderLeading.DesiredSize.Width, right = HeaderTrailing.DesiredSize.Width;
        bool both = left > 0 && right > 0;
        // A hairline sits halfway between the two lanes.
        HeaderDivider.Visibility = both ? Visibility.Visible : Visibility.Collapsed;
        return (left + right + (both ? sizes.LaneGap : 0) + 2 * sizes.Inset, measuredStripHeight);
    }
    private static void InvalidateLayoutTree(DependencyObject element)
    {
        if (element is UIElement value) value.InvalidateMeasure();
        for (int index = 0; index < VisualTreeHelper.GetChildrenCount(element); index++) InvalidateLayoutTree(VisualTreeHelper.GetChild(element, index));
    }
    /// Redraws what the island built in its earlier tone: the bar's values,
    /// marks and drawn glyphs, then everything that renders itself.
    private void RepaintTone()
    {
        foreach (var view in CompactQuotas(false).Concat(CompactQuotas(true))) view.Numbers.Repaint();
        WarningGlyphs.Repaint(); StripWarnings.Repaint(); compactStatus.Repaint();
        UpdateCompactBar();
        static void Invalidate(DependencyObject node)
        {
            if (node is UIElement element) element.InvalidateVisual();
            for (int index = 0; index < VisualTreeHelper.GetChildrenCount(node); index++) Invalidate(VisualTreeHelper.GetChild(node, index));
        }
        Invalidate(this);
        RefreshSurface();
    }
    /// An attached bar keeps its free corners at the size's radius; a floating
    /// one is a full capsule and a docked strip rounds half its width.
    private double CollapsedRadius()
    {
        if (layout.Position != 0) return Math.Max(1, layout.StripWidth / 2);
        double half = Math.Max(1, layout.HeaderHeight / 2);
        return layout.Attached || layout.Dock is IslandEdge.Top or IslandEdge.Bottom ? Math.Min(compactSizes.Radius, layout.HeaderHeight) : half;
    }
    private sealed class CompactComponentButton : Button
    {
        protected override AutomationPeer OnCreateAutomationPeer() => new Peer(this);
        private sealed class Peer(CompactComponentButton owner) : ButtonAutomationPeer(owner)
        { protected override List<AutomationPeer>? GetChildrenCore() => null; }
    }
}
