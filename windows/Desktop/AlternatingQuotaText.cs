using System;
using System.Collections.Generic;
using System.Linq;
using System.Diagnostics;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Automation;
using System.Windows.Automation.Peers;
using System.Windows.Documents;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Threading;

namespace CodexPacer.Windows;

/// <summary>Uses the original four-second slots and 350 ms key times; the
/// outgoing value slides up as the next one rises into place. Each value is a
/// number with its unit, in its service's colour or amber when low.</summary>
public sealed class AlternatingQuotaText : Grid
{
    internal const int FadeFrameRate = 15;
    /// Unit, on the strip, is drawn under its own number and moves with it. Ink names a theme
    /// brush that replaces the service's colour, e.g. the panel's reset capsule.
    internal readonly record struct Item(string Provider, string Text, bool Dimmed, bool Low = false, string? Unit = null, string? Ink = null);
    /// A value never shrinks below this share of its size to fit the strip, as on the Mac.
    internal const double MinimumScale = 0.6;
    private readonly List<FrameworkElement> layers = [];
    private readonly List<TranslateTransform> offsets = [];
    private Item[] items = [];
    private bool lastVertical;
    private double lastUnit;
    /// Unit size; NaN follows the value at 10/13 of its size.
    public double UnitSize { get; set; } = double.NaN;
    /// The strip stacks each number above its unit.
    internal bool Vertical { get; set; }
    /// Centers a shorter value in the slot, as the strip does, without the strip's units.
    internal bool Centered { get; set; }
    /// The values' weight; the panel's capsules use the capsule title's.
    internal FontWeight ValueWeight { get; set; } = FontWeights.SemiBold;
    /// Takes turns on one clock shared by every rotation that opts in, as the Mac's all share one
    /// start, so a rotation rebuilt with its panel picks up the turn in progress instead of
    /// starting over. The panel redraws its quota with each reading, often within four seconds.
    internal bool SharedPhase { get; set; }
    private static readonly Stopwatch SharedEpoch = Stopwatch.StartNew();
    /// The value a rotation shows between turns, or before it runs: the shared turn, else the first.
    private int RestingIndex
    {
        get
        {
            if (!SharedPhase || !animates || layers.Count < 2) return 0;
            var frame = QuotaAlternationSchedule.At(SharedEpoch.Elapsed.TotalSeconds, layers.Count);
            return frame.NextOpacity > 0.5 ? frame.Next : frame.Current;
        }
    }
    internal string? ShownText => items.Length == 0 ? null : items[Math.Clamp(ShownIndex, 0, items.Length - 1)].Text;
    /// Starts or stops the turns with the same values, e.g. while the island is covered.
    internal void SetAnimates(bool animate) { if (animate != animates) Update(items.ToArray(), animate); }
    internal string[] ShownTexts => items.Select(item => item.Text).ToArray();
    /// Builds the values again on the next update, in the island's current tone.
    internal void Repaint() => items = [];
    private bool animates = true;
    // Rotations share one dispatcher deadline. WPF runs the finite fades between deadlines.
    [ThreadStatic] private static Deadlines? dispatcherDeadlines;
    private static Deadlines Wake => dispatcherDeadlines ??= new();
    private sealed class Deadlines
    {
        private readonly Dictionary<AlternatingQuotaText, double> waiting = new();
        private readonly DispatcherTimer timer = new(DispatcherPriority.Background);
        private double armed = double.PositiveInfinity;
        internal Deadlines()
        {
            timer.Tick += (_, _) =>
            {
                timer.Stop();
                double reached = Math.Max(armed, SharedEpoch.Elapsed.TotalSeconds);
                armed = double.PositiveInfinity;
                foreach (var owner in waiting.Where(pair => pair.Value <= reached).Select(pair => pair.Key).ToArray())
                {
                    if (!waiting.Remove(owner)) continue;
                    owner.wakeups++;
                    owner.Step(owner.nextFade);
                }
                Arm();
            };
        }
        internal bool Contains(AlternatingQuotaText owner) => waiting.ContainsKey(owner);
        internal void Set(AlternatingQuotaText owner, double deadline)
        {
            waiting[owner] = deadline;
            Arm();
        }
        internal void Remove(AlternatingQuotaText owner) { if (waiting.Remove(owner)) Arm(); }
        private void Arm()
        {
            double next = waiting.Count == 0 ? double.PositiveInfinity : waiting.Values.Min();
            if (next == armed) return;
            timer.Stop();
            armed = next;
            if (waiting.Count == 0) return;
            timer.Interval = TimeSpan.FromSeconds(Math.Max(.001, next - SharedEpoch.Elapsed.TotalSeconds));
            timer.Start();
        }
    }
    internal FrameworkElement? Layer(int index) => index >= 0 && index < layers.Count ? layers[index] : null;
    private readonly List<AnimationLease> fades = [];
    private Stopwatch? cycle;
    private double lastSize, lastMaximum;
    private string? lastFamily;
    private FontWeight lastWeight = FontWeights.SemiBold;
    private long wakeups;
    private long completedCycles, settledSlot;
    private double nextFade;
    private readonly QuotaCycleCompletion completedCycle = new();
    internal (bool Scheduled, int Clocks, long Wakes) Scheduling => (Wake.Contains(this), fades.Count, wakeups);
    internal string CycleDiagnostics => $"visible={IsVisible}, animate={animates}, entries={layers.Count}, elapsed={cycle?.Elapsed.TotalSeconds:0.000}, completed={completedCycles}, slot={settledSlot}, deadline={nextFade:0.000}";
    internal Task WaitForNextCycleAsync(TimeSpan timeout, CancellationToken cancellation = default)
        => completedCycle.AfterAsync(completedCycles, timeout, cancellation);
    internal event Action<TimeSpan>? FadeStartedForAutomation;
    internal void SeekFadeForAutomation(TimeSpan position)
    { foreach (var fade in fades.ToArray()) fade.Seek(position); }
    public double FontSize { get; set; } = 12;
    public FontFamily FontFamily { get; set; } = PacerFonts.Interface;
    internal double MaximumDisplayWidth { get; set; } = double.PositiveInfinity;
    public AlternatingQuotaText()
    {
        IsHitTestVisible = false;
        IsVisibleChanged += (_, _) => Refresh();
        Unloaded += (_, _) => Stop();
    }
    internal void Update(IReadOnlyList<(string Provider, string Text)> entries, bool animate, IReadOnlyList<bool>? dimmed = null)
        => Update(entries.Select((entry, index) => new Item(entry.Provider, entry.Text, dimmed?.ElementAtOrDefault(index) == true)).ToArray(), animate);
    internal void Update(IReadOnlyList<Item> entries, bool animate)
    {
        if (items.SequenceEqual(entries) && animate == animates && Vertical == lastVertical && UnitSize.Equals(lastUnit)
            && FontSize == lastSize && MaximumDisplayWidth == lastMaximum && FontFamily.Source == lastFamily && ValueWeight == lastWeight) return;
        bool restart = layers.Count != entries.Count || animate != animates
            || !items.Select(value => value.Provider).SequenceEqual(entries.Select(value => value.Provider));
        if (restart) Stop();
        animates = animate;
        items = entries.ToArray(); lastVertical = Vertical; lastUnit = UnitSize;
        lastSize = FontSize; lastMaximum = MaximumDisplayWidth; lastFamily = FontFamily.Source; lastWeight = ValueWeight;
        AutomationProperties.SetName(this, string.Join(", ", entries.Select(entry => entry.Provider + " " + entry.Text)));
        UIElementAutomationPeer.FromElement(this)?.InvalidatePeer();
        Children.Clear(); layers.Clear(); offsets.Clear();
        double width = 0, height = 0;
        for (int index = 0; index < items.Length; index++)
        {
            var layer = Build(items[index]);
            // A live label can be measured while its ancestor is clipped or
            // hidden. Measure the layer before it joins the tree.
            layer.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity));
            // Each value shrinks on its own to fit, down to the floor.
            double scale = Math.Clamp(MaximumDisplayWidth / Math.Max(1, layer.DesiredSize.Width), MinimumScale, 1);
            if (scale < 1) { layer.LayoutTransform = new ScaleTransform(scale, scale); layer.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity)); }
            var offset = new TranslateTransform(); layer.RenderTransform = offset;
            layers.Add(layer); offsets.Add(offset); Children.Add(layer);
            double w = layer.DesiredSize.Width, h = layer.DesiredSize.Height;
            width = Math.Max(width, w); height = Math.Max(height, h);
        }
        Width = Math.Min(MaximumDisplayWidth, Math.Ceiling(width)); Height = Math.Ceiling(height);
        // Taking turns, the values move a whole line inside this slot, so two never overlap.
        ClipToBounds = true;
        int resting = RestingIndex;
        for (int index = 0; index < layers.Count; index++) layers[index].Opacity = index == resting ? 1 : 0;
        // Rebuilt values take the running rotation's frame at once, mid-slide
        // included; left to the next turn, a new reading would show two values
        // in one place until then.
        if (restart || cycle == null) Refresh(); else Step();
    }
    private int ShownIndex { get { for (int index = 0; index < layers.Count; index++) if (layers[index].Opacity >= 0.5) return index; return 0; } }
    private FrameworkElement Build(Item item)
    {
        Brush ink = item.Low ? PacerPalette.Attention : PacerPalette.Provider(item.Provider);
        if (item.Dimmed) { ink = ink.Clone(); ink.Opacity = .45; ink.Freeze(); }
        double unitSize = double.IsNaN(UnitSize) ? Math.Round(FontSize * 10 / 13 * 2) / 2 : UnitSize;
        TextBlock Text(string text, double size, FontWeight weight, Brush brush)
        {
            var value = new TextBlock { Text = text, FontFamily = FontFamily, FontSize = size, FontWeight = weight, Foreground = brush,
                VerticalAlignment = VerticalAlignment.Bottom, HorizontalAlignment = HorizontalAlignment.Center, TextTrimming = TextTrimming.None };
            Typography.SetNumeralAlignment(value, FontNumeralAlignment.Tabular); return value;
        }
        // On the strip a value with its own unit is two lines, the unit under the number.
        bool stacked = Vertical && !string.IsNullOrEmpty(item.Unit);
        // In the bar a shorter value keeps its place inside the slot; the strip centres it.
        var panel = new StackPanel { Orientation = stacked ? Orientation.Vertical : Orientation.Horizontal,
            HorizontalAlignment = Vertical || Centered ? HorizontalAlignment.Center : HorizontalAlignment.Left,
            VerticalAlignment = VerticalAlignment.Center, IsHitTestVisible = false };
        bool percent = !Vertical && item.Text.Length > 1 && item.Text.EndsWith('%');
        var number = Text(percent ? item.Text[..^1] : item.Text, FontSize, ValueWeight, ink);
        // A named theme brush follows light and dark like the rest of the panel.
        if (item.Ink != null && !item.Low && !item.Dimmed) number.SetResourceReference(TextBlock.ForegroundProperty, item.Ink);
        panel.Children.Add(number);
        if (stacked) { panel.Children.Add(Text(item.Unit!, unitSize, FontWeights.Medium, CompactInk.Unit)); return panel; }
        if (percent)
        {
            var unit = Text("%", unitSize, FontWeights.Medium, CompactInk.Unit);
            unit.Margin = new Thickness(Math.Max(1, FontSize * 1.5 / 13), 0, 0, Math.Max(0, (FontSize - unitSize) * 0.12));
            panel.Children.Add(unit);
        }
        return panel;
    }
    internal void Stop()
    {
        Wake.Remove(this); cycle = null; settledSlot = 0; ClearFades();
        int resting = RestingIndex;
        for (int index = 0; index < layers.Count; index++)
        {
            layers[index].BeginAnimation(OpacityProperty, null);
            layers[index].Opacity = index == resting ? 1 : 0;
            offsets[index].BeginAnimation(TranslateTransform.YProperty, null); offsets[index].Y = 0;
        }
    }
    private void Refresh()
    {
        if (!IsVisible || !animates || layers.Count < 2) { Stop(); return; }
        if (cycle != null) return;
        cycle = SharedPhase ? SharedEpoch : Stopwatch.StartNew(); Step();
    }
    private void ClearFades()
    {
        foreach (var fade in fades.ToArray()) fade.Dispose(); fades.Clear();
    }
    private void Step(double reached = 0)
    {
        if (cycle == null || !IsVisible || !animates || layers.Count < 2) { Stop(); return; }
        ClearFades();
        double elapsed = cycle.Elapsed.TotalSeconds;
        var plan = QuotaAlternationSchedule.AtDeadline(elapsed, layers.Count, reached);
        var frame = plan.Frame;
        // The old value leaves through the top as the next enters from below, one line apart.
        double rise = Math.Max(1, double.IsNaN(Height) ? Math.Ceiling(FontSize * 1.35) : Height);
        if (frame.FadeRemaining <= 0)
        {
            for (int index = 0; index < layers.Count; index++)
            {
                layers[index].Opacity = index == frame.Current ? 1 : 0;
                offsets[index].BeginAnimation(TranslateTransform.YProperty, null); offsets[index].Y = 0;
            }
            nextFade = frame.NextFade;
            Wake.Set(this, SharedPhase ? nextFade : SharedEpoch.Elapsed.TotalSeconds + plan.NextWakeAfter);
            if (plan.Slot > settledSlot)
            {
                settledSlot = plan.Slot;
                completedCycle.Notify(++completedCycles);
            }
            return;
        }
        Wake.Remove(this);
        for (int index = 0; index < layers.Count; index++)
        {
            var text = layers[index];
            bool incoming = index == frame.Next, outgoing = index == frame.Current;
            double from = incoming ? frame.NextOpacity : outgoing ? 1 - frame.NextOpacity : 0;
            double target = incoming ? 1 : 0;
            text.Opacity = from;
            if (!incoming && !outgoing) continue;
            var animation = new DoubleAnimation(from, target, TimeSpan.FromSeconds(frame.FadeRemaining))
                { BeginTime = TimeSpan.FromSeconds(plan.WaitBeforeFade), FillBehavior = FillBehavior.Stop };
            // Each frame repaints the layered island; 15 fps keeps the 350 ms swap
            // smooth enough at half the cost of a swap every four seconds.
            Timeline.SetDesiredFrameRate(animation, FadeFrameRate);
            fades.Add(new(animation, clock => text.ApplyAnimationClock(OpacityProperty, clock), incoming ? () => Step(plan.EndsAt) : null));
            // The old value leaves upward while the next one rises into its place.
            var offset = offsets[index];
            double start = incoming ? rise * (1 - frame.NextOpacity) : -rise * frame.NextOpacity, end = incoming ? 0 : -rise;
            offset.Y = start;
            var slide = new DoubleAnimation(start, end, TimeSpan.FromSeconds(frame.FadeRemaining))
                { BeginTime = TimeSpan.FromSeconds(plan.WaitBeforeFade), FillBehavior = FillBehavior.Stop, EasingFunction = new CubicEase { EasingMode = EasingMode.EaseOut } };
            Timeline.SetDesiredFrameRate(slide, FadeFrameRate);
            fades.Add(new(slide, clock => offset.ApplyAnimationClock(TranslateTransform.YProperty, clock)));
        }
        FadeStartedForAutomation?.Invoke(TimeSpan.FromSeconds(plan.WaitBeforeFade + frame.FadeRemaining));
    }
    protected override AutomationPeer OnCreateAutomationPeer() => new ValuePeer(this);
    private sealed class ValuePeer(AlternatingQuotaText owner) : FrameworkElementAutomationPeer(owner)
    {
        protected override AutomationControlType GetAutomationControlTypeCore() => AutomationControlType.Text;
        protected override string GetClassNameCore() => "PacerQuotaValues";
        protected override List<AutomationPeer>? GetChildrenCore() => [];
    }
}
