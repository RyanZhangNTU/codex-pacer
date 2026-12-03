using System;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Media.Animation;
using System.Windows.Threading;

namespace CodexPacer.Windows;

internal sealed class SettingsScrollBar : ScrollBar
{
    // The template draws the optional fade between the content and the interactive track.
    public static readonly DependencyProperty BottomFadeProperty = DependencyProperty.RegisterAttached(
        "BottomFade", typeof(UIElement), typeof(SettingsScrollBar));
    public static UIElement? GetBottomFade(DependencyObject viewer) => (UIElement?)viewer.GetValue(BottomFadeProperty);
    public static void SetBottomFade(DependencyObject viewer, UIElement fade) => viewer.SetValue(BottomFadeProperty, fade);

    public static readonly DependencyProperty IndicatorWidthProperty = DependencyProperty.Register(
        nameof(IndicatorWidth), typeof(double), typeof(SettingsScrollBar), new PropertyMetadata(3d));
    public double IndicatorWidth
    {
        get => (double)GetValue(IndicatorWidthProperty);
        private set => SetValue(IndicatorWidthProperty, value);
    }

    private readonly DispatcherTimer hide = new() { Interval = TimeSpan.FromSeconds(1) };
    private ScrollViewer? viewer;
    private ISystemAppearanceSource? appearance;
    private bool ownsAppearance, overEdge, dragging;
    private AnimationLease? fade;
    internal bool HideScheduled => hide.IsEnabled;

    public SettingsScrollBar()
    {
        Loaded += (_, _) =>
        {
            viewer = (ScrollViewer)TemplatedParent;
            viewer.ScrollChanged += Scrolled;
            overEdge = IsMouseOver;
            RefreshAvailability();
        };
        Unloaded += (_, _) =>
        {
            if (viewer != null) viewer.ScrollChanged -= Scrolled;
            viewer = null;
            overEdge = dragging = false;
            RefreshAvailability();
        };
        IsVisibleChanged += (_, _) => RefreshAvailability();
        MouseEnter += (_, _) => { overEdge = true; Update(); };
        MouseLeave += (_, _) => { overEdge = false; Flash(); };
        AddHandler(Thumb.DragStartedEvent, new DragStartedEventHandler((_, _) => { dragging = true; Update(); }));
        AddHandler(Thumb.DragCompletedEvent, new DragCompletedEventHandler((_, _) => { dragging = false; Flash(); }));
        hide.Tick += (_, _) => EndHold();
    }

    internal static SettingsScrollBar? For(ScrollViewer viewer) =>
        viewer.Template?.FindName("PART_VerticalScrollBar", viewer) as SettingsScrollBar;

    private void Scrolled(object sender, ScrollChangedEventArgs args)
    {
        if (viewer == null || args.OriginalSource != viewer) return;
        bool resized = args.ExtentHeightChange != 0 || args.ViewportHeightChange != 0;
        if (resized) RefreshAvailability();
        // A shorter page can clamp its old offset during layout.
        if (args.VerticalChange != 0 && (!resized
            || args.VerticalOffset != Math.Clamp(args.VerticalOffset - args.VerticalChange, 0, viewer.ScrollableHeight)))
            Flash();
    }

    private void RefreshAvailability()
    {
        bool available = viewer != null && IsVisible && viewer.ScrollableHeight > 0;
        IsHitTestVisible = available;
        if (available && appearance == null)
        {
            appearance = TryFindResource(typeof(ISystemAppearanceSource)) as ISystemAppearanceSource;
            ownsAppearance = appearance == null;
            appearance ??= new SystemAppearanceSource(action => Dispatcher.BeginInvoke(action));
            appearance.Changed += Update;
        }
        else if (!available && appearance != null)
        {
            appearance.Changed -= Update;
            if (ownsAppearance) appearance.Dispose();
            appearance = null;
        }
        Update();
    }

    // A hover or thumb capture owns the wide bar until both end.
    internal void Flash()
    {
        if (appearance == null) RefreshAvailability();
        if (appearance != null && !Wide)
        {
            hide.Stop();
            hide.Start();
        }
        Update();
    }

    private bool Wide => appearance?.Current.AlwaysShowScrollBars == true || overEdge || dragging;

    internal void EndHold()
    {
        hide.Stop();
        Update();
    }

    private void Update()
    {
        bool wide = appearance != null && Wide;
        if (appearance == null || wide) hide.Stop();
        IndicatorWidth = wide ? 8 : 3;
        bool visible = wide || hide.IsEnabled;
        SetOpacity(this, visible, !visible && appearance?.Current.Animations == true, ref fade);
    }

    internal static void SetOpacity(UIElement element, bool visible, bool animate, ref AnimationLease? fade)
    {
        double target = visible ? 1 : 0;
        if ((double)element.GetAnimationBaseValue(OpacityProperty) == target && (animate || fade?.IsActive != true)) return;
        double from = element.Opacity;
        fade?.Dispose(); fade = null;
        element.Opacity = target;
        if (animate && from != target)
            fade = new AnimationLease(new DoubleAnimation(from, target, TimeSpan.FromSeconds(0.2)),
                clock => element.ApplyAnimationClock(OpacityProperty, clock));
    }
}
