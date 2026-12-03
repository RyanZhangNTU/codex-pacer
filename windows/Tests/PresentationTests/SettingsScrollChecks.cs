using System;
using System.Diagnostics;
using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Automation.Peers;
using System.Windows.Automation.Provider;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Shapes;
using System.Windows.Threading;
using CodexPacer.Windows;

internal static partial class SettingsPresentationChecks
{
    internal static async Task RunScrollCues()
    {
        using var system = new AppearanceFixture();
        system.Set(system.Current with { Animations = false });
        var session = new PreferencesSession(new() { LastSettingsPane = "appearance" }, _ => Task.CompletedTask, _ => true);
        SettingsWindow CreateWindow()
        {
            var fixture = new SettingsWindow(UiText.For(false), session, new StartupFixture(), true, appearanceSource: system)
                { ShowActivated = false, IsHitTestVisible = false };
            // Keep the real footer docked and give both fixtures the same small list viewport.
            var sidebar = Find<ScrollViewer>(fixture.ClientContent, "settings.sidebar");
            ((DockPanel)sidebar.Parent).MaxHeight = 280;
            return fixture;
        }
        var fitting = CreateWindow();
        try
        {
            var search = Find<TextBox>(fitting.ClientContent, "settings.search");
            search.Text = "␀";
            fitting.Show();
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            var list = Find<ScrollViewer>(fitting, "settings.sidebar");
            Check(list.ScrollableHeight == 0 && SettingsScrollBar.GetBottomFade(list)?.Opacity == 0
                && AtRest(SettingsScrollBar.For(list)!), "A sidebar that fits opens without a fade or indicator deadline");
            search.Clear();
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            Check(list.ScrollableHeight > 1 && SettingsScrollBar.GetBottomFade(list)?.Opacity == 1
                && AtRest(SettingsScrollBar.For(list)!), "Overflow that starts after first render shows the fade without a late opening flash");
        }
        finally { fitting.AllowClose = true; fitting.Close(); }

        var window = CreateWindow();
        try
        {
            window.Show();
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            var sidebar = Find<ScrollViewer>(window, "settings.sidebar");
            var page = Find<ScrollViewer>(window, "settings.content");
            var bar = SettingsScrollBar.For(page)!;
            var sidebarBar = SettingsScrollBar.For(sidebar)!;
            var track = (Track)bar.Template.FindName("PART_Track", bar);
            var thumb = track.Thumb;
            var ink = (Rectangle)thumb.Template.FindName("Indicator", thumb);
            bool Thin() => ink.ActualWidth == 3 && bar.Opacity == 1 && bar.HideScheduled;
            bool Hidden() => AtRest(bar);
            bool Wide() => ink.ActualWidth == 8 && bar.Opacity == 1 && !bar.HideScheduled;
            void Pointer(UIElement target, RoutedEvent routed) =>
                target.RaiseEvent(new MouseEventArgs(Mouse.PrimaryDevice, Environment.TickCount) { RoutedEvent = routed });

            Check(page.ScrollableHeight > 1 && Thin(), "An overflowing first page flashes at its rendered size");
            Check(sidebar.ScrollableHeight > 1 && sidebarBar is { IndicatorWidth: 3, Opacity: 1, HideScheduled: true },
                "An overflowing sidebar flashes its thin indicator at first render");
            var fade = VisibleFade(page, "SettingsBackground");
            var sidebarFade = VisibleFade(sidebar, "SettingsSidebar");
            var footer = (FrameworkElement)Find<Button>(window, "settings.quit").Parent;
            Check(Math.Abs(sidebarFade.TranslatePoint(new Point(0, sidebarFade.ActualHeight), footer).Y) < 0.01,
                "The sidebar fade ends where the docked footer begins");
            var light = ((SolidColorBrush)fade.Fill).Color;
            var sidebarLight = ((SolidColorBrush)sidebarFade.Fill).Color;
            system.Set(system.Current with { Dark = true });
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            Check(ReferenceEquals(fade.Fill, window.FindResource("SettingsBackground"))
                && ((SolidColorBrush)fade.Fill).Color != light, "The open page fade follows the theme");
            Check(ReferenceEquals(sidebarFade.Fill, window.FindResource("SettingsSidebar"))
                && ((SolidColorBrush)sidebarFade.Fill).Color != sidebarLight, "The sidebar fade takes the dark sidebar brush on a live theme change");
            Gutter(page, (FrameworkElement)page.Content);
            Gutter(sidebar, Find<RadioButton>(sidebar, "settings.pane.appearance"));
            window.IsHitTestVisible = true;
            var underFade = CheckFadeHitTesting(page);
            CheckFadeHitTesting(sidebar);
            var edge = page.InputHitTest(new Point(page.ActualWidth - 15, thumb.ActualHeight / 2)) as DependencyObject;
            Check(edge != null && (edge == thumb || thumb.IsAncestorOf(edge)), "The outer 16 DIPs reach the draggable thumb");
            window.IsHitTestVisible = false;
            Pointer(sidebarBar, Mouse.MouseLeaveEvent);
            await CheckSidebarSearch(window, sidebar, sidebarBar, sidebarFade);
            Pointer(bar, Mouse.MouseLeaveEvent);
            bar.EndHold();
            Pointer(page, Mouse.MouseEnterEvent);
            Check(Hidden(), "Moving over the page body leaves the indicator hidden");
            var wheel = new MouseWheelEventArgs(Mouse.PrimaryDevice, Environment.TickCount, -120) { RoutedEvent = Mouse.MouseWheelEvent };
            (underFade as UIElement ?? page).RaiseEvent(wheel);
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            Check(wheel.Handled && page.VerticalOffset > 0 && Thin(), "A wheel event beneath the fade scrolls the page and reveals the thumb");
            page.ScrollToTop();
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            bar.EndHold();

            var scroll = (IScrollProvider)new ScrollViewerAutomationPeer(page).GetPattern(PatternInterface.Scroll);
            scroll.SetScrollPercent(ScrollPatternIdentifiers.NoScroll, 100);
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            Check(page.VerticalOffset == page.ScrollableHeight && fade.Opacity == 0 && !fade.HasAnimatedProperties && Thin(),
                "UI Automation scrolls a hidden bar to the bottom and removes the cue immediately with motion off");
            page.ScrollToVerticalOffset(page.ScrollableHeight - 1);
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            Check(fade.Opacity == 0, "One DIP left below the viewport does not show the fade");
            page.ScrollToTop();
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            Check(fade.Opacity == 1, "Scrolling back up restores the bottom fade");

            Check(bar.ActualWidth == 16 && Math.Abs(bar.TranslatePoint(new Point(16, 0), page).X - page.ActualWidth) < 0.01,
                "The edge hover target occupies the last 16 DIPs of the scroller");
            Pointer(bar, Mouse.MouseEnterEvent); window.UpdateLayout();
            Check(Wide(), "Edge hover widens the thumb and cancels the deadline");
            Check(ScrollAccessibility.GetAction(thumb) == "position" && ScrollAccessibility.GetAction(track.DecreaseRepeatButton) == "pageUp"
                && ScrollAccessibility.GetAction(track.IncreaseRepeatButton) == "pageDown", "The track and thumb retain their accessible actions");
            thumb.RaiseEvent(new DragStartedEventArgs(0, 0) { RoutedEvent = Thumb.DragStartedEvent });
            Pointer(bar, Mouse.MouseLeaveEvent);
            thumb.RaiseEvent(new DragDeltaEventArgs(0, 20) { RoutedEvent = Thumb.DragDeltaEvent });
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            Check(page.VerticalOffset > 0 && Wide(), "Dragging outside the edge moves the page and keeps the thumb wide");
            thumb.RaiseEvent(new DragCompletedEventArgs(0, 20, false) { RoutedEvent = Thumb.DragCompletedEvent });
            window.UpdateLayout();
            Check(Thin(), "Releasing the thumb away from the edge restores the thin indicator");
            page.ScrollToTop();
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            ScrollBar.PageDownCommand.Execute(null, track.IncreaseRepeatButton);
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            Check(page.VerticalOffset > 0, "The lower track pages down");
            page.ScrollToBottom();
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            bar.EndHold();
            Check(Hidden(), "With motion off the deadline hides the thumb immediately");

            system.Set(system.Current with { Animations = true });
            bool animatedEdge = false, animatedSidebar = false;
            void ObserveFade(object sender, ScrollChangedEventArgs e) => animatedEdge |= fade.HasAnimatedProperties;
            void ObserveSidebarFade(object sender, ScrollChangedEventArgs e) => animatedSidebar |= sidebarFade.HasAnimatedProperties;
            page.ScrollChanged += ObserveFade;
            sidebar.ScrollChanged += ObserveSidebarFade;
            sidebar.ScrollToBottom();
            var elapsed = Stopwatch.StartNew();
            PresentationInput.KeyDown(page, Key.Up);
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            page.ScrollChanged -= ObserveFade;
            sidebar.ScrollChanged -= ObserveSidebarFade;
            Check(Thin() && animatedEdge, "Keyboard scrolling reveals the indicator and animates the bottom cue");
            Check(animatedSidebar, "Scrolling to the last sidebar row animates its fade with motion on");
            await Until(() => !bar.HideScheduled, "The scroll deadline must fire");
            Check(elapsed.Elapsed >= TimeSpan.FromMilliseconds(990), "The thumb stays visible for a second after the last scroll");
            await Until(Hidden, "The scroll deadline and its finite fade must both finish");
            Check(!fade.HasAnimatedProperties && fade.Opacity == 1 && !sidebarFade.HasAnimatedProperties && sidebarFade.Opacity == 0,
                "The page and sidebar release their fade clocks after scrolling");
            system.Set(system.Current with { AlwaysShowScrollBars = true });
            window.UpdateLayout();
            Check(Wide() && !bar.HasAnimatedProperties && sidebar.ScrollableHeight > 0
                && SettingsScrollBar.For(sidebar) is { IndicatorWidth: 8, Opacity: 1, HideScheduled: false },
                "Always show takes effect on the page and sidebar immediately and uses no timer or fade");
            system.Set(system.Current with { AlwaysShowScrollBars = false, Animations = false });
            Check(Hidden(), "Switching back to auto-hide with motion off hides the idle bar immediately");

            await window.NavigateAsync("general");
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            Check(page.ScrollableHeight == 0 && Hidden() && fade.Opacity == 0, "A page that fits has neither opening cue");
            Check(AtRest(sidebarBar), "Navigating to another page leaves the sidebar indicator at rest");
            system.Set(system.Current with { AlwaysShowScrollBars = true });
            Check(!bar.IsVisible && !bar.HideScheduled, "Always show still requires overflow");
            var picker = Find<ComboBox>(page, "settings.language");
            for (int i = 0; i < 20; i++) picker.Items.Add(new ComboBoxItem { Content = i.ToString() });
            picker.IsDropDownOpen = true;
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            var popup = (Popup)picker.Template.FindName("PART_Popup", picker);
            var menu = Descendants(popup.Child).OfType<ScrollViewer>().Single();
            var menuBar = SettingsScrollBar.For(menu)!;
            Check(menu.ScrollableHeight > 0 && menuBar.IndicatorWidth == 8 && menuBar.Opacity == 1 && !menuBar.HideScheduled && SettingsScrollBar.GetBottomFade(menu) == null,
                "The open drop-down uses the same always-show preference");
            Gutter(menu, (ComboBoxItem)picker.ItemContainerGenerator.ContainerFromIndex(0));
            Pointer(menuBar, Mouse.MouseLeaveEvent);
            system.Set(system.Current with { AlwaysShowScrollBars = false });
            Check(menuBar.Opacity == 0 && !menuBar.HideScheduled, "An open drop-down follows a live preference change");
            picker.IsDropDownOpen = false;

            // Leave room for the loading label, but make both populated editors overflow.
            page.MaxHeight = 180;
            await window.NavigateAsync("collapsedBar");
            await Until(() => page.ScrollableHeight > 0 && Thin(), "Opening Layout must flash its populated editor");
            Check(AtRest(sidebarBar), "Opening an overflowing page flashes only the page indicator");
            bar.EndHold();
            Select(Find<RadioButton>(window, "settings.layout.tab.expandedPanel"));
            await Until(() => session.Current.SelectedLayoutTab == "expandedPanel" && page.ScrollableHeight > 0 && Thin(),
                "Switching the Layout tab flashes the new editor");
            Check(AtRest(sidebarBar), "Switching Layout tabs leaves the sidebar indicator at rest");
            bar.EndHold();
            window.RefreshSystemState();
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            Check(Hidden(), "Refreshing the current editor does not flash the bar");

            await window.NavigateAsync("support");
            await Until(() => page.ScrollableHeight > 0 && Thin(), "Opening Support flashes after its content loads");
            bar.EndHold();
            // Support navigation rebuilds the same page, including its asynchronous guide.
            await window.NavigateAsync("support");
            await Until(() => page.ScrollableHeight > 0 && Descendants(page).OfType<GuideContent>().Any(),
                "Support must finish rebuilding in place");
            Check(Hidden(), "Rebuilding the current page does not restart the opening deadline");
        }
        finally { window.AllowClose = true; window.Close(); }
    }

    private static bool AtRest(SettingsScrollBar bar) => bar.Opacity == 0 && !bar.HideScheduled && !bar.HasAnimatedProperties;

    private static Rectangle VisibleFade(ScrollViewer viewer, string brush)
    {
        var fade = (Rectangle)SettingsScrollBar.GetBottomFade(viewer)!;
        Check(fade.Opacity == 1 && fade.ActualHeight == 36 && !fade.HasAnimatedProperties && ReferenceEquals(fade.Fill, viewer.FindResource(brush))
            && !fade.IsHitTestVisible && !fade.Focusable && UIElementAutomationPeer.CreatePeerForElement(fade) == null,
            $"The {brush} fade uses its surface brush and takes no input, focus or automation");
        Check(fade.ActualWidth == viewer.ActualWidth && Math.Abs(fade.TranslatePoint(new Point(0, fade.ActualHeight), viewer).Y - viewer.ActualHeight) < 0.01
            && fade.OpacityMask is LinearGradientBrush mask && mask.StartPoint.Y == 0 && mask.EndPoint.Y == 1
            && mask.GradientStops[0].Color.A == 0 && mask.GradientStops[^1].Color.A == 255,
            $"The {brush} fade spans the viewport and becomes opaque at its bottom edge");
        return fade;
    }

    private static IInputElement? CheckFadeHitTesting(ScrollViewer viewer)
    {
        var presenter = (ScrollContentPresenter)viewer.Template.FindName("PART_ScrollContentPresenter", viewer);
        var point = new Point(viewer.ActualWidth / 2, viewer.ActualHeight - 8);
        var underFade = presenter.InputHitTest(viewer.TranslatePoint(point, presenter));
        Check(viewer.InputHitTest(point) == (underFade ?? viewer), "Hit tests pass through the fade to the scrolled content");
        return underFade;
    }

    private static async Task CheckSidebarSearch(SettingsWindow window, ScrollViewer sidebar, SettingsScrollBar bar, Rectangle fade)
    {
        sidebar.ScrollToBottom();
        await Dispatcher.Yield(DispatcherPriority.ContextIdle);
        Check(sidebar.VerticalOffset == sidebar.ScrollableHeight && fade.Opacity == 0 && !fade.HasAnimatedProperties,
            "Reaching the last sidebar row removes the fade immediately with motion off");
        bar.EndHold();
        var search = Find<TextBox>(window, "settings.search");
        search.Text = "␀";
        await Dispatcher.Yield(DispatcherPriority.ContextIdle);
        Check(sidebar.ScrollableHeight == 0 && fade.Opacity == 0 && AtRest(bar), "Short search results have no scroll cues");
        search.Text = "a";
        await Dispatcher.Yield(DispatcherPriority.ContextIdle);
        Check(sidebar.ScrollableHeight > 1 && fade.Opacity == 1 && AtRest(bar), "Scrollable search results restore the fade without flashing");
        Gutter(sidebar, Find<Button>(sidebar, "settings.search.result.appearance"));
        search.Clear();
        await Dispatcher.Yield(DispatcherPriority.ContextIdle);
        Check(sidebar.ScrollableHeight > 1 && fade.Opacity == 1 && AtRest(bar), "Restoring the navigation list does not flash its indicator");
    }

    private static void Gutter(ScrollViewer viewer, FrameworkElement content)
    {
        double right = content.TranslatePoint(new Point(content.ActualWidth, 0), viewer).X;
        Check(content.ActualWidth > 0 && viewer.ActualWidth - right >= 15.99,
            "The right gutter must leave 16 DIPs clear beside " + content.GetType().Name);
    }
}
