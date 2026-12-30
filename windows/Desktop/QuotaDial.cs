using System;
using System.Globalization;
using System.Linq;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Automation.Peers;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Data;

namespace CodexPacer.Windows;

internal static class RingDrawing
{
    internal static void Arc(DrawingContext drawing, Point centre, double radius, double start, double sweep,
        Brush ink, double thickness, bool round = true, bool dashed = false)
    {
        if (sweep <= 0 || radius <= 0) return;
        var path = new StreamGeometry();
        Point At(double angle) => new(centre.X + radius * Math.Cos(angle * Math.PI / 180), centre.Y + radius * Math.Sin(angle * Math.PI / 180));
        using (var geometry = path.Open())
        {
            geometry.BeginFigure(At(start), false, false);
            // Full circles need at least two arcs, since start and end coincide.
            int pieces = Math.Max(1, (int)Math.Ceiling(sweep / 179.9));
            for (int part = 1; part <= pieces; part++)
                geometry.ArcTo(At(start + sweep * part / pieces), new Size(radius, radius), 0, false, SweepDirection.Clockwise, true, false);
        }
        path.Freeze();
        drawing.DrawGeometry(null, DrawingCache.Pen(ink, thickness, round ? PenLineCap.Round : PenLineCap.Flat, dashed), path);
    }
}

/// The colors a credits dial draws with: the island's own by default, or a Settings
/// page's in its theme (the Mac's CreditsDial switches to system colors off the island).
internal sealed record QuotaDialInk(Brush Primary, Brush Secondary, Brush Attention, Brush Hairline, Brush Surface, Brush? Tint = null)
{
    internal static QuotaDialInk Island => new(PacerPalette.Primary, PacerPalette.Secondary, PacerPalette.Attention, PacerPalette.Hairline, PacerPalette.Surface);
}

/// <summary>The original quota geometry, with independently missing values and clocks.</summary>
internal sealed class QuotaDial : FrameworkElement
{
    private readonly string provider, classicPeriod;
    private readonly EngineWallet? wallet;
    private readonly bool classic;
    private readonly DashboardProvider? dashboard;
    private readonly double? dialSize;
    private readonly PanelGauge? gauge;
    private readonly bool paceTick;
    private readonly HarnessCreditsDial? credits;
    private readonly UiText? creditsText;
    private readonly bool creditsStale;
    private readonly QuotaDialInk? ink;
    private QuotaDialInk Ink => ink ?? QuotaDialInk.Island;
    /// The figure's color, for checks that a page's dial follows its theme.
    internal Brush FigureInk => Ink.Primary;
    /// <param name="gauge">Core's choice of window for the panel's chosen periods; without it 5 hours splits the ring when reported.</param>
    /// <param name="paceTick">The white tick where an even pace would be.</param>
    internal QuotaDial(string provider, EngineQuota? quota, EngineWallet? wallet, bool classic = false,
        DashboardProvider? dashboard = null, string classicPeriod = "7d", double? dialSize = null, PanelGauge? gauge = null, bool paceTick = true,
        HarnessCreditsDial? credits = null, UiText? creditsText = null, bool creditsStale = false, QuotaDialInk? ink = null)
    {
        this.provider = provider; this.wallet = wallet; this.classic = classic; this.dashboard = dashboard;
        this.classicPeriod = classicPeriod; this.dialSize = dialSize; this.gauge = gauge; this.paceTick = paceTick;
        this.credits = credits; this.creditsText = creditsText; this.creditsStale = creditsStale; this.ink = ink;
        _ = quota; // Raw transport data cannot replace a shared display projection.
    }
    private readonly Typeface regular = new(PacerFonts.Interface, FontStyles.Normal, FontWeights.Medium, FontStretches.Normal);
    private readonly Typeface semibold = new(PacerFonts.Interface, FontStyles.Normal, FontWeights.SemiBold, FontStretches.Normal);
    internal Typeface DetailTypeface => regular;
    internal Typeface ValueTypeface => semibold;
    private double Side => dialSize ?? (classic ? 88 : 104);
    private QuotaWindow? Short => dashboard == null ? null : Projected(dashboard.FiveHour);
    internal bool Split => !classic && (gauge?.Split ?? Short != null);
    /// The window a ring without the split draws: the week, or 5 hours when only that is chosen.
    internal bool ShortGauge => !classic && !Split && gauge?.Period == "5h";
    internal QuotaWindow? Weekly => dashboard == null ? null : Projected(dashboard.Weekly);
    /// The single ring's reading; the week unless the panel chose 5 hours alone.
    internal DashboardReading? GaugeReading => ShortGauge ? dashboard?.FiveHour : dashboard?.Weekly;
    internal QuotaWindow? GaugeWindow => ShortGauge ? Short : Weekly;
    private DashboardReading? ClassicReading => classicPeriod == "5h" ? dashboard?.FiveHour : dashboard?.Weekly;
    internal QuotaWindow? Selected => classic ? classicPeriod == "5h" ? Short : Weekly : GaugeWindow;
    internal string AccessibleName => creditsText != null ? credits?.AccessibilityLabel ?? creditsText.Text("harness.account.sign_in")
        : provider == "deepseek" ? wallet?.Dial?.AccessibilityLabel ?? provider
        : classic && ClassicReading != null ? ClassicReading.ClassicAccessibilityLabel
        : dashboard != null ? string.Join("\n", Split ? new[] { dashboard.FiveHour.AccessibilityLabel, dashboard.Weekly.AccessibilityLabel } : new[] { GaugeReading!.AccessibilityLabel })
        : provider;
    private static QuotaWindow? Projected(DashboardReading value) => value.WindowID == null ? null : new(value.WindowID, value.Period,
        value.RemainingPercent, value.RemainingTimePercent, value.PacePercent, value.DurationMinutes, value.ResetsAt,
        value.ResetsAt == null ? null : value.Countdown, value.Verdict, value.VerdictText, value.Pressing, value.ValueText);
    private double ReadingOpacity(bool shortPeriod = false) => (dashboard != null && (shortPeriod ? dashboard.FiveHour : dashboard.Weekly).Availability == "stale") ? 0.55 : 1;
    protected override AutomationPeer OnCreateAutomationPeer() => new DialPeer(this);
    private sealed class DialPeer(QuotaDial owner) : FrameworkElementAutomationPeer(owner)
    {
        protected override AutomationControlType GetAutomationControlTypeCore() => AutomationControlType.Text;
        protected override string GetClassNameCore() => "PacerQuotaDial";
        protected override string GetNameCore() => owner.AccessibleName;
    }
    protected override Size MeasureOverride(Size availableSize) => new(Side, Side);
    protected override void OnRender(DrawingContext drawing)
    {
        base.OnRender(drawing);
        if (creditsText != null) { DrawCredits(drawing); return; }
        if (provider == "deepseek") { DrawWallet(drawing); return; }
        if (dashboard == null || (classic ? ClassicReading?.Availability == "unavailable" : GaugeReading?.Availability == "unavailable" && !Split))
        {
            DrawDisconnected(drawing);
            return;
        }
        if (classic)
        {
            drawing.PushOpacity(ReadingOpacity(classicPeriod == "5h"));
            if (ClassicReading?.Availability == "proOnly") DrawPro(drawing);
            else
            {
                Gauge(drawing, Selected, -90, 360, false);
                Value(drawing, Selected, 24, Selected?.Countdown == null ? 53.5 : 46, null, 11);
            }
            drawing.Pop();
        }
        else if (Split)
        {
            var shortWindow = Short!;
            drawing.PushOpacity(ReadingOpacity(true));
            Gauge(drawing, shortWindow, 204, 132, true);
            Value(drawing, shortWindow, 18, 32, "5h");
            drawing.Pop();
            drawing.PushOpacity(ReadingOpacity());
            Gauge(drawing, Weekly, 348, 204, false);
            Value(drawing, Weekly, 22, 72, "7d");
            drawing.Pop();
        }
        else
        {
            var window = GaugeWindow;
            drawing.PushOpacity(ReadingOpacity(ShortGauge));
            Gauge(drawing, window, 125, 290, ShortGauge);
            Value(drawing, window, 24, 52, null);
            Centre(drawing, ShortGauge ? "5h" : "7d", 10, 90, window?.Pressing == true ? PacerPalette.Attention : PacerPalette.Secondary, true);
            drawing.Pop();
        }
    }
    private void DrawPro(DrawingContext drawing)
    {
        var centre = new Point(44, 44);
        drawing.DrawEllipse(null, new Pen(PacerPalette.Ink(219, 224, 232, 77), 1), centre, 44, 44);
        drawing.DrawEllipse(null, new Pen(PacerPalette.Ink(219, 224, 232, 31), 1), centre, 34, 34);
        // The original subscription mark has 2.5-point tracking. Draw the
        // localized glyphs individually rather than stretching the word.
        string title = UiText.For(Language.IetfLanguageTag.StartsWith("zh", StringComparison.OrdinalIgnoreCase)).Text("dashboard.pro");
        var glyphs = System.Globalization.StringInfo.GetTextElementEnumerator(title);
        var parts = new System.Collections.Generic.List<FormattedText>();
        while (glyphs.MoveNext()) parts.Add(Text(glyphs.GetTextElement(), 14, PacerPalette.Ink(219, 224, 232), true));
        double width = parts.Sum(part => part.WidthIncludingTrailingWhitespace) + Math.Max(0, parts.Count - 1) * 2.5;
        double x = (Side - width) / 2;
        foreach (var part in parts) { drawing.DrawText(part, new Point(x, (Side - part.Height) / 2)); x += part.WidthIncludingTrailingWhitespace + 2.5; }
    }
    private void Gauge(DrawingContext drawing, QuotaWindow? window, double start, double sweep, bool shortPeriod)
    {
        DrawGauge(drawing, window?.RemainingPercent is double percent ? percent / 100 : null, start, sweep,
            shortPeriod && window?.Pressing == true ? PacerPalette.Attention : PacerPalette.Provider(provider));
        double radius = Side / 2;
        if (paceTick && window?.RemainingTimePercent is double time)
        {
            drawing.PushTransform(new RotateTransform(start + sweep * Math.Clamp(time / 100, 0, 1) + 90, radius, radius));
            drawing.DrawRoundedRectangle(Brushes.White, new Pen(PacerPalette.Ink(0, 0, 0, 115), 0.5), new Rect(radius - 1.25, -6, 2.5, 12), 1.25, 1.25);
            drawing.Pop();
        }
    }
    private void DrawGauge(DrawingContext drawing, double? fraction, double start, double sweep, Brush tint)
    {
        double radius = Side / 2;
        var centre = new Point(radius, radius);
        RingDrawing.Arc(drawing, centre, radius, start, sweep, Ink.Hairline, 6, dashed: fraction == null);
        if (fraction > 0) RingDrawing.Arc(drawing, centre, radius, start, sweep * Math.Min(fraction.Value, 1), tint, 6);
    }

    private void DrawDisconnected(DrawingContext drawing)
    {
        double centre = Side / 2;
        drawing.DrawEllipse(null, DrawingCache.Pen(Ink.Hairline, 1.5), new Point(centre, centre), centre, centre);
        if (ProviderIcon.Source(provider) is { } icon)
            drawing.DrawImage(icon, new Rect(centre - 12, centre - 12, 24, 24));
    }

    /// The ring is what is left of the month's credits; the days left sit above
    /// the chosen figure; the gap holds the extra credits, or "This month".
    private void DrawCredits(DrawingContext drawing)
    {
        if (credits == null) { DrawDisconnected(drawing); return; }
        double side = Side;
        Brush tint = Ink.Tint ?? PacerPalette.Provider(provider);
        drawing.PushOpacity(creditsStale ? 0.55 : 1);
        if (credits.Fraction is double fraction) DrawGauge(drawing, fraction, classic ? -90 : 125, classic ? 360 : 290, tint);
        else drawing.DrawEllipse(null, DrawingCache.Pen(Ink.Hairline, 1.5), new Point(side / 2, side / 2), side / 2, side / 2);
        // The line above the figure fits inside the ring at its height, 3 px
        // clear of the 6 px stroke: the closed classic ring is narrower there.
        if (credits.Top is string top)
        {
            double inner = side / 2 - 6, rise = side / 2 - side * 0.23;
            Fit(drawing, Text(top, side * 0.085, credits.TopWarns ? Ink.Attention : Ink.Secondary, credits.TopWarns), side * 0.23,
                Math.Min(side * 0.72, 2 * Math.Sqrt(Math.Max(0, inner * inner - rise * rise))));
        }
        var value = Text(credits.Center, side * 0.2, Ink.Primary, true);
        double scale = Math.Min(1, side * 0.72 / Math.Max(1, value.WidthIncludingTrailingWhitespace));
        Fit(drawing, value, side / 2 - value.Height * scale / 2 + side * 0.02, side * 0.72);
        if (credits.Badge is string badge) DrawBadge(drawing, badge, credits.BadgeTone, tint, side * 0.088, classic ? side * 0.66 : side - side * 0.165);
        else if (credits.GapLabel is string label) Centre(drawing, label, side * 0.09, classic ? side * 0.66 : side - side * 0.15, Ink.Secondary);
        drawing.Pop();
    }
    /// Draws a line centered and shrunk to fit the ring's inner width.
    private void Fit(DrawingContext drawing, FormattedText text, double top, double width)
    {
        double scale = Math.Min(1, width / Math.Max(1, text.WidthIncludingTrailingWhitespace));
        drawing.PushTransform(new TranslateTransform((Side - text.WidthIncludingTrailingWhitespace * scale) / 2, top));
        drawing.PushTransform(new ScaleTransform(scale, scale));
        drawing.DrawText(text, new Point()); drawing.Pop(); drawing.Pop();
    }
    /// Extra credits as a capsule: the service's tint, orange when some lapse soon, solid once the month is spent.
    private void DrawBadge(DrawingContext drawing, string badge, string tone, Brush tint, double size, double top)
    {
        Color Of(Brush brush) => brush is SolidColorBrush solid ? solid.Color : Colors.Gray;
        Color shade = Of(tone == "warning" ? Ink.Attention : tint);
        Brush ink = tone == "solid" ? Ink.Surface : tone == "warning" ? Ink.Attention : tint;
        Brush fill = tone == "solid" ? new SolidColorBrush(shade) : new SolidColorBrush(Color.FromArgb(tone == "warning" ? (byte)66 : (byte)56, shade.R, shade.G, shade.B));
        var text = Text(badge, size, ink, true);
        double width = Math.Min(Side * 0.6, text.WidthIncludingTrailingWhitespace + size * 1.4), height = size * 1.7;
        drawing.DrawRoundedRectangle(fill, null, new Rect((Side - width) / 2, top, width, height), height / 2, height / 2);
        Fit(drawing, text, top + (height - text.Height) / 2, width - size * 0.8);
    }
    private void Value(DrawingContext drawing, QuotaWindow? window, double size, double baseline, string? period, double percentSize = 9)
    {
        bool known = window?.RemainingPercent != null;
        Brush color = !known ? PacerPalette.Tertiary : !classic && window?.Pressing == true ? PacerPalette.Attention : PacerPalette.Primary;
        var number = Text(window?.ValueText ?? "—", size, color, true);
        var unit = Text(known ? "%" : "", percentSize, PacerPalette.Secondary, true);
        var label = Text(period ?? "", 9, window?.Pressing == true ? PacerPalette.Attention : PacerPalette.Tertiary);
        double labelGap = period == null ? 0 : 3;
        double width = number.WidthIncludingTrailingWhitespace + (known ? 1 : 0) + unit.WidthIncludingTrailingWhitespace + label.WidthIncludingTrailingWhitespace + labelGap;
        double x = (Side - width) / 2;
        if (period != null) { drawing.DrawText(label, new Point(x, baseline - label.Baseline)); x += label.WidthIncludingTrailingWhitespace + labelGap; }
        drawing.DrawText(number, new Point(x, baseline - number.Baseline));
        if (known) drawing.DrawText(unit, new Point(x + number.WidthIncludingTrailingWhitespace + 1, baseline - unit.Baseline));
        if (window?.Countdown != null) Centre(drawing, window.Countdown, classic ? 10 : 9, baseline + 4, PacerPalette.Tertiary);
    }
    private void DrawWallet(DrawingContext drawing)
    {
        double k = Side / 108, radius = Side / 2 - 9 * k, centre = Side / 2;
        var point = new Point(centre, centre);
        if (wallet?.Dial == null) { drawing.DrawEllipse(null, new Pen(PacerPalette.Hairline, 1.5), point, radius, radius); return; }
        var presentation = wallet.Dial;
        drawing.PushOpacity(presentation.DimmedFace ? 0.55 : 1);
        double largest = Math.Max(0.01, wallet.Hourly.Count == 0 ? 0 : wallet.Hourly.Max());
        int currentHour = (int)(wallet.Angle / 15);
        for (int hour = 0; hour < 24; hour++)
        {
            double start = hour * 15 + 1.6, end = hour * 15 + 13.4;
            RingDrawing.Arc(drawing, point, radius, start - 90, end - start, PacerPalette.Hairline, 2.2 * k);
            double spent = hour < wallet.Hourly.Count ? wallet.Hourly[hour] : 0;
            if (spent < 0.0005 || hour > currentHour) continue;
            double stop = hour == currentHour ? Math.Min(end, Math.Max(start + 1, wallet.Angle)) : end;
            RingDrawing.Arc(drawing, point, radius, start - 90, stop - start,
                WalletInk(presentation.SegmentTone), (2.4 + 4.2 * spent / largest) * k, false);
        }
        foreach (var peak in wallet.Peak.Where(p => p.End - p.Start > 1.6))
            RingDrawing.Arc(drawing, point, radius + 6.2 * k, peak.Start + 0.8 - 90, peak.End - peak.Start - 1.6,
                PacerPalette.Ink(255, 189, 97, 217), 1.5 * k);
        double radians = (wallet.Angle - 90) * Math.PI / 180;
        var a = new Point(centre + (radius - 5 * k) * Math.Cos(radians), centre + (radius - 5 * k) * Math.Sin(radians));
        var b = new Point(centre + (radius + 5 * k) * Math.Cos(radians), centre + (radius + 5 * k) * Math.Sin(radians));
        drawing.DrawLine(new Pen(PacerPalette.Ink(0, 0, 0, 115), Math.Max(1.2, 2.4 * k)) { StartLineCap = PenLineCap.Round, EndLineCap = PenLineCap.Round }, a, b);
        drawing.DrawLine(new Pen(PacerPalette.Tick, Math.Max(1, 1.7 * k)) { StartLineCap = PenLineCap.Round, EndLineCap = PenLineCap.Round }, a, b);
        drawing.Pop();
        DrawWalletCentre(drawing, presentation);
    }
    internal static Brush WalletInk(string tone) => tone switch
    {
        "secondary" => PacerPalette.Secondary, "tertiary" => PacerPalette.Tertiary,
        "attention" => PacerPalette.Attention, "danger" => PacerPalette.Danger,
        "provider" => PacerPalette.DeepSeek, "staleSegment" => PacerPalette.Ink(92, 92, 92), _ => PacerPalette.Primary
    };
    internal double ConnectButtonTop
    {
        get { double k = Side / 108, dashHeight = Text("—", 18 * k, PacerPalette.Tertiary, true).Height; return (Side - dashHeight - 5 * k - 22) / 2 + dashHeight + 5 * k; }
    }
    private void DrawWalletCentre(DrawingContext drawing, DeepSeekDialPresentation presentation)
    {
        double k = Side / 108, maxWidth = Side * 0.68;
        var subtitle = Text(presentation.Subtitle, Math.Max(9, 8.6 * k), WalletInk(presentation.SubtitleTone));
        if (wallet?.Balance == null)
        {
            var dash = Text("—", 18 * k, PacerPalette.Tertiary, true);
            double height = dash.Height + 5 * k + (presentation.ConnectTitle != null ? 22 : subtitle.Height), top = (Side - height) / 2;
            drawing.DrawText(dash, new Point((Side - dash.WidthIncludingTrailingWhitespace) / 2, top));
            if (presentation.ConnectTitle == null) WalletSubtitle(drawing, subtitle, top + dash.Height + 5 * k, Side * 0.72);
            return;
        }
        var currency = Text(wallet.CurrencySymbol, 10 * k, PacerPalette.Secondary, true);
        var whole = Text(wallet.Whole, 21 * k, WalletInk(presentation.BalanceTone), true);
        var cents = Text(wallet.Cents, 9 * k, PacerPalette.Secondary, true);
        double width = currency.WidthIncludingTrailingWhitespace + whole.WidthIncludingTrailingWhitespace + cents.WidthIncludingTrailingWhitespace;
        double scale = Math.Max(0.6, Math.Min(1, maxWidth / Math.Max(1, width)));
        double rowHeight = whole.Height * scale, y = (Side - rowHeight - 2 * k - subtitle.Height) / 2;
        double baseline = whole.Baseline, x = 0;
        drawing.PushTransform(new TranslateTransform((Side - width * scale) / 2, y)); drawing.PushTransform(new ScaleTransform(scale, scale));
        drawing.DrawText(currency, new Point(x, baseline - currency.Baseline)); x += currency.WidthIncludingTrailingWhitespace;
        drawing.DrawText(whole, new Point(x, 0)); x += whole.WidthIncludingTrailingWhitespace;
        drawing.DrawText(cents, new Point(x, baseline - cents.Baseline)); drawing.Pop(); drawing.Pop();
        WalletSubtitle(drawing, subtitle, y + rowHeight + 2 * k, maxWidth);
    }
    private void WalletSubtitle(DrawingContext drawing, FormattedText text, double top, double maxWidth)
    {
        double scale = Math.Max(0.8, Math.Min(1, maxWidth / Math.Max(1, text.WidthIncludingTrailingWhitespace)));
        text.MaxTextWidth = maxWidth / scale; text.MaxLineCount = 1; text.Trimming = TextTrimming.CharacterEllipsis;
        drawing.PushTransform(new TranslateTransform((Side - text.WidthIncludingTrailingWhitespace * scale) / 2, top));
        drawing.PushTransform(new ScaleTransform(scale, scale)); drawing.DrawText(text, new Point()); drawing.Pop(); drawing.Pop();
    }
    private FormattedText Text(string value, double size, Brush ink, bool bold = false) => new(value, PacerFonts.Culture(this),
        FlowDirection.LeftToRight, bold ? semibold : regular, size, ink, VisualTreeHelper.GetDpi(this).PixelsPerDip);
    private void Centre(DrawingContext drawing, string value, double size, double top, Brush ink, bool bold = false)
    {
        var text = Text(value, size, ink, bold);
        drawing.DrawText(text, new Point((Side - text.WidthIncludingTrailingWhitespace) / 2, top));
    }
}

internal sealed class QuotaCell : StackPanel
{
    /// <param name="below">Shown under the caption and status, centered in the column, e.g. Codex's reset capsule.</param>
    internal QuotaCell(string provider, EngineQuota? quota, EngineWallet? wallet, string? help = null, DashboardProvider? dashboard = null, FrameworkElement? status = null,
        PanelGauge? gauge = null, bool paceTick = true, FrameworkElement? below = null)
    {
        HorizontalAlignment = HorizontalAlignment.Stretch;
        var dial = new QuotaDial(provider, quota, wallet, dashboard: dashboard, gauge: gauge, paceTick: paceTick) { Width = 104, Height = 104, HorizontalAlignment = HorizontalAlignment.Center };
        Children.Add(dial);
        var caption = new StackPanel { Orientation = Orientation.Horizontal, Height = 15, Margin = new Thickness(0, 8, 0, 6), HorizontalAlignment = HorizontalAlignment.Center };
        caption.Children.Add(ProviderIcon.Caption(provider));
        caption.Children.Add(new TextBlock { Text = provider switch { "codex" => "Codex", "claude" => "Claude", "deepseek" => "DeepSeek", _ => char.ToUpperInvariant(provider[0]) + provider.Substring(1) },
            FontSize = 11, FontWeight = FontWeights.SemiBold, VerticalAlignment = VerticalAlignment.Center });
        var shown = dial.GaugeWindow;
        string? verdict = dial.Split ? null : shown?.VerdictText;
        if (provider == "deepseek" && wallet?.PeakNow == true) verdict = "×2";
        if (verdict != null)
        {
            Brush ink = provider == "deepseek" || shown?.Verdict == "fast" ? PacerPalette.Attention : PacerPalette.Primary;
            caption.Children.Add(new Border { CornerRadius = new CornerRadius(7.5), Height = 15, Padding = new Thickness(5, 0, 5, 0), Margin = new Thickness(5, 0, 0, 0),
                Background = provider == "deepseek" || shown?.Verdict == "fast" ? PacerPalette.Ink(255, 189, 97, 36) : PacerPalette.Overlay(36),
                Child = new TextBlock { Text = verdict, FontSize = 10, FontWeight = FontWeights.SemiBold, Foreground = ink, VerticalAlignment = VerticalAlignment.Center } });
        }
        Children.Add(caption);
        if (status != null) Children.Add(status);
        if (below != null) Children.Add(below);
        string details = string.Join("\n\n", new[] { provider != "deepseek" && dial.Split ? dashboard?.FiveHour.SplitHelp : null,
            provider != "deepseek" ? dial.GaugeReading?.SplitHelp : null, provider != "deepseek" ? dashboard?.Weekly.SourceText : null, help }.Where(value => !string.IsNullOrWhiteSpace(value)));
        if (!string.IsNullOrWhiteSpace(details)) AutomationProperties.SetHelpText(this, details);
        AutomationProperties.SetName(this, dial.AccessibleName);
    }
}

/// Collapsed quota rings use an open arc and a white tick for the remaining time.
public sealed class CompactQuotaGlyph : FrameworkElement
{
    internal bool? PreviewLight { get; init; }
    internal TaskbarInk? Taskbar { get; init; }
    private Brush Shade(string provider) => Taskbar?.Provider(provider) ?? (PreviewLight is bool light ? PacerPalette.ProviderShade(provider, light) : PacerPalette.Provider(provider));
    private const double Start = 125, Sweep = 290;
    private CompactRing[] rings = [];
    private string? layout;
    private double size = 20;
    internal int RingCount => rings.Length;
    internal string? Arrangement => layout;
    private (string, bool)? tone;

    private static readonly DependencyProperty FirstOpacity = Emphasis("FirstEmphasis");
    private static readonly DependencyProperty SecondOpacity = Emphasis("SecondEmphasis");
    private static DependencyProperty Emphasis(string name) => DependencyProperty.Register(name, typeof(double), typeof(CompactQuotaGlyph),
        new FrameworkPropertyMetadata(1.0, FrameworkPropertyMetadataOptions.AffectsRender));

    internal void Update(CompactQuotaDrawing quota, double gaugeSize, AlternatingQuotaText? numbers = null)
    {
        if (!rings.SequenceEqual(quota.Rings) || layout != quota.RingStyle || Width != gaugeSize || tone != (PacerPalette.Accent, PacerPalette.Light))
        {
            rings = quota.Rings; layout = quota.RingStyle; Width = Height = size = gaugeSize;
            tone = (PacerPalette.Accent, PacerPalette.Light);
            InvalidateVisual();
        }
        for (int index = 0; index < 2; index++)
        {
            var property = index == 0 ? FirstOpacity : SecondOpacity;
            var order = index < rings.Length ? quota.DimOrder : null;
            int slot = order == null ? -1 : Array.FindIndex(order, id => id == rings[index].Reading);
            if (numbers?.Layer(slot) is { } layer)
            {
                if (BindingOperations.GetBinding(this, property)?.Source != layer)
                    SetBinding(property, new Binding(nameof(Opacity)) { Source = layer, Mode = BindingMode.OneWay });
            }
            else SetValue(property, order is { Length: > 1 } && numbers != null ? 0.0 : 1.0);
        }
    }
    protected override void OnRender(DrawingContext drawing)
    {
        double unit = size / 20;
        drawing.PushTransform(new ScaleTransform(unit, unit));
        var centre = new Point(10, 10);
        switch (Arrangement)
        {
            case "single":
                Gauge(drawing, rings[0], centre, 8.5, 3);
                break;
            case "concentric":
                Gauge(drawing, rings[0], centre, 8.75, 2.1);
                Gauge(drawing, rings[1], centre, 5.45, 2.1);
                break;
            case "split":
                // As on the Mac: keep the panel's break centers (198° and 342°), and leave 2 of clear space between the
                // round caps, so the endpoint chord is one stroke plus 2. The tick ends at the square's edge.
                const double radius = 8, stroke = 2.1;
                double inset = SplitHalfGap(radius, stroke) - (348 - (204 + 132)) / 2.0;
                Gauge(drawing, rings[0], centre, radius, stroke, 204 + inset, 132 - 2 * inset, 1.4);
                Gauge(drawing, rings[1], centre, radius, stroke, 348 + inset, 204 - 2 * inset, 1.4);
                break;
        }
        drawing.Pop();
    }
    /// Half of each break in the compact split ring, in degrees, for 2 of clear space between round caps.
    internal static double SplitHalfGap(double radius, double stroke) => Math.Asin((stroke + 2) / (2 * radius)) * 180 / Math.PI;
    [ThreadStatic] private static System.Collections.Generic.Dictionary<(Brush, double), Brush>? tracks;
    private Brush Track(CompactRing ring)
        => ring.Exhausted == true ? Faded(Taskbar?.Danger ?? PacerPalette.Danger, 0.4) : Taskbar?.Track ?? Faded(Shade(ring.Provider), 0.26);
    /// One frozen copy per palette brush and strength, so each ring keeps its pen.
    private static Brush Faded(Brush source, double opacity)
    {
        var cache = tracks ??= new();
        if (cache.TryGetValue((source, opacity), out var brush)) return brush;
        if (cache.Count >= 64) cache.Clear();
        brush = source.Clone(); brush.Opacity = opacity; brush.Freeze();
        return cache[(source, opacity)] = brush;
    }
    private Brush Fill(CompactRing ring) => ring.Low == true ? Taskbar?.Attention ?? PacerPalette.Attention : Shade(ring.Provider);
    private void Gauge(DrawingContext drawing, CompactRing ring, Point centre, double radius, double stroke,
        double start = Start, double span = Sweep, double tickHalfLength = 2)
    {
        bool faded = ring.Dimmed || ring.Remaining == null;
        double emphasis = (double)GetValue(ReferenceEquals(ring, rings[0]) ? FirstOpacity : SecondOpacity);
        drawing.PushOpacity((faded ? 0.5 : 1) * (.42 + .58 * emphasis));
        // Round track ends, as on the Mac: they close the split ring's gaps and soften the end past the reading.
        RingDrawing.Arc(drawing, centre, radius, start, span, Track(ring), stroke, true, faded);
        if (ring.Exhausted != true && ring.Remaining is double percent && percent > 0)
            RingDrawing.Arc(drawing, centre, radius, start, span * Math.Clamp(percent / 100, 0, 1), Fill(ring), stroke);
        if (ring.Time is double time && !faded)
            Tick(drawing, centre, start + span * Math.Clamp(time, 0, 1), radius - tickHalfLength, radius + tickHalfLength);
        drawing.Pop();
    }
    private void Tick(DrawingContext drawing, Point centre, double angle, double inner, double outer)
    {
        double radians = angle * Math.PI / 180;
        drawing.DrawLine(new Pen(Taskbar?.Neutral ?? (PreviewLight is bool light ? (light ? Brushes.Black : Brushes.White) : PacerPalette.Tick), 1.2) { StartLineCap = PenLineCap.Round, EndLineCap = PenLineCap.Round },
            new Point(centre.X + inner * Math.Cos(radians), centre.Y + inner * Math.Sin(radians)),
            new Point(centre.X + outer * Math.Cos(radians), centre.Y + outer * Math.Sin(radians)));
    }
}

/// Original PriceClockGlyph geometry, used in Settings. It draws current
/// wallet inputs rather than an icon. The collapsed bar uses `Compact`: the
/// quota rings' drawing, with peak hours outside and today's hourly spend inside.
internal sealed class DeepSeekPriceClock : FrameworkElement
{
    private EngineWallet? wallet;
    private (string, bool)? tone;
    internal bool Compact { get; init; }
    internal void Update(EngineWallet? value)
    {
        if (SameDrawing(wallet, value) && tone == (PacerPalette.Accent, PacerPalette.Light)) return;
        tone = (PacerPalette.Accent, PacerPalette.Light); wallet = value; InvalidateVisual();
    }
    /// Whether two wallets draw the same clock: the hand, today's hours, the peaks and the state.
    internal static bool SameDrawing(EngineWallet? a, EngineWallet? b) => ReferenceEquals(a, b) || a != null && b != null
        && a.State == b.State && a.Angle == b.Angle && a.PeakNow == b.PeakNow && a.Hourly.SequenceEqual(b.Hourly) && a.Peak.SequenceEqual(b.Peak);
    protected override void OnRender(DrawingContext drawing)
    {
        if (wallet == null) return;
        if (Compact) DrawCompact(drawing, wallet, Math.Min(ActualWidth, ActualHeight)); else Draw(drawing, wallet, Math.Min(ActualWidth, ActualHeight));
    }
    /// The bar's clock: a faint dial with peak hours in amber outside, today's
    /// spend per hour in blue inside, and a hand that turns amber during a peak.
    internal static void DrawCompact(DrawingContext drawing, EngineWallet value, double side)
    {
        double scale = side / 20;
        var centre = new Point(10, 10);
        drawing.PushTransform(new ScaleTransform(scale, scale));
        drawing.PushOpacity(value.State is "stale" or "disconnected" ? .45 : 1);
        var faint = new Pen(CompactInk.Faint, 2.2);
        drawing.DrawEllipse(null, faint, centre, 8.75, 8.75); drawing.DrawEllipse(null, faint, centre, 5.45, 5.45);
        foreach (var span in value.Peak.Where(span => span.End - span.Start > 4))
            RingDrawing.Arc(drawing, centre, 8.75, span.Start + 2 - 90, span.End - span.Start - 4, PacerPalette.Attention, 2.2);
        int hourNow = (int)(value.Angle / 15);
        for (int hour = 0; hour < Math.Min(24, value.Hourly.Count); hour++)
        {
            if (value.Hourly[hour] < .0005 || hour > hourNow) continue;
            double start = hour * 15, end = hour == hourNow ? Math.Max(start + 4, value.Angle) : start + 15;
            RingDrawing.Arc(drawing, centre, 5.45, start - 90, end - start, PacerPalette.DeepSeek, 2.2, false);
        }
        double angle = (value.Angle - 90) * Math.PI / 180;
        var hand = new Pen(value.PeakNow ? PacerPalette.Attention : PacerPalette.Tick, 1.6) { StartLineCap = PenLineCap.Round, EndLineCap = PenLineCap.Round };
        drawing.DrawLine(hand, new Point(10 + 2.4 * Math.Cos(angle), 10 + 2.4 * Math.Sin(angle)), new Point(10 + 9.6 * Math.Cos(angle), 10 + 9.6 * Math.Sin(angle)));
        drawing.Pop(); drawing.Pop();
    }
    internal static void Draw(DrawingContext drawing, EngineWallet value, double side)
    {
        double scale = side / 108, centre = side / 2;
        drawing.PushOpacity(value.State is "stale" or "disconnected" ? .45 : 1);
        drawing.DrawEllipse(null, new Pen(PacerPalette.Overlay(41), 11 * scale), new Point(centre, centre), 38 * scale, 38 * scale);
        int hourNow = (int)(value.Angle / 15);
        for (int hour = 0; hour < Math.Min(24, value.Hourly.Count); hour++)
        {
            if (value.Hourly[hour] < .0005 || hour > hourNow) continue;
            double start = hour * 15, end = hour == hourNow ? Math.Max(start + 4, value.Angle) : start + 15;
            RingDrawing.Arc(drawing, new Point(centre, centre), 38 * scale, start - 90, end - start, PacerPalette.DeepSeek, 11 * scale, false);
        }
        foreach (var span in value.Peak.Where(span => span.End - span.Start > 4))
            RingDrawing.Arc(drawing, new Point(centre, centre), 50 * scale, span.Start + 2 - 90, span.End - span.Start - 4, PacerPalette.Attention, 6 * scale);
        double angle = (value.Angle - 90) * Math.PI / 180;
        var from = new Point(centre + 26 * scale * Math.Cos(angle), centre + 26 * scale * Math.Sin(angle));
        var to = new Point(centre + 51 * scale * Math.Cos(angle), centre + 51 * scale * Math.Sin(angle));
        drawing.DrawLine(new Pen(PacerPalette.Ink(0, 0, 0, 204), 13 * scale) { StartLineCap = PenLineCap.Round, EndLineCap = PenLineCap.Round }, from, to);
        drawing.DrawLine(new Pen(Brushes.White, 7 * scale) { StartLineCap = PenLineCap.Round, EndLineCap = PenLineCap.Round }, from, to); drawing.Pop();
    }
}
