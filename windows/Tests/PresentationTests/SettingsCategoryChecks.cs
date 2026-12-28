using System;
using System.IO;
using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Threading;
using CodexPacer.Windows;

internal static partial class SettingsPresentationChecks
{
    private static async Task CheckCategories(SettingsWindow window, PreferencesSession session, UiText ui, EngineClient engine, string scenario, string output)
    {
        var appearance = Find<RadioButton>(window, "settings.pane.appearance");
        var pages = ((StackPanel)appearance.Parent).Children.OfType<RadioButton>().SkipWhile(row => row != appearance);
        Check(pages.Select(AutomationProperties.GetAutomationId).SequenceEqual(new[] { "appearance", "position", "layout", "notifications", "general" }
            .Select(id => "settings.pane." + id)), "The sidebar lists the five preference pages in order");
        Check(AutomationProperties.GetName(Find<RadioButton>(window, "settings.pane.position")) == ui.Text("main.pane.position_expand")
            && AutomationProperties.GetName(Find<RadioButton>(window, "settings.pane.notifications")) == ui.Text("main.pane.notifications"),
            "The sidebar uses the shared titles for Position & Expand and Alerts & Notifications");

        foreach (var (old, page, tab) in new[] { ("expandedPanel", "layout", "expandedPanel"), ("collapsed", "layout", "collapsedBar"),
            ("collapsedBar", "layout", "collapsedBar"),
            ("history", "tasks", ""), ("showExpand", "position", ""), ("collapseExpand", "position", ""), ("appearance.position", "position", "") })
        {
            await window.NavigateAsync(old);
            Check(SettingsWindow.CanonicalPane(old) == page && session.Current.LastSettingsPane == page
                && Find<RadioButton>(window, "settings.pane." + page).IsChecked == true,
                old + " opens " + page);
            if (tab.Length > 0) Check(Find<RadioButton>(window, "settings.layout.tab." + tab).IsChecked == true, old + " selects its editor");
        }
        void Capture(string id)
        {
            window.UpdateLayout();
            window.CapturePreview(Path.Combine(output, "settings-" + scenario + "-" + id + ".png"));
        }

        Capture("position");
        Select(Find<RadioButton>(window, "settings.position.free"));
        await Until(() => session.Current.DisplayMode == "floating", "Free Move is selected");
        window.UpdateLayout();
        const string prefix = "settings.position.";
        var ids = new[] { "hide", "expand" };
        var controls = ids.Select(id => Find<FrameworkElement>(window, prefix + id)).ToArray();
        var card = Find<Border>(window, prefix + "collapseExpand");
        var rows = ((StackPanel)card.Child).Children.OfType<Grid>().ToArray();
        Check(card.IsVisible && AutomationProperties.GetName(card) == ui.Text("show_expand.collapse_expand")
            && rows.Length == controls.Length && rows.Zip(controls).All(pair => pair.First.IsAncestorOf(pair.Second)),
            "The Collapse & Expand card contains only Hide and Expand in order");
        Check(!Descendants(window).OfType<TextBlock>().Any(label => label.Text == ui.Text("show_expand.popups") || label.Text == ui.Text("reminders.retention")),
            "Position & Expand leaves pop-ups and retention to Alerts & Notifications");
        bool DetailVisible() => Descendants(window).OfType<TextBlock>().Any(label => label.IsVisible && label.Text == ui.Text("show_expand.island_only"));
        Check(!controls[0].IsEnabled && DetailVisible(), "The floating center shows where hiding is available");
        // A display switch or a drag can change the place while this page stays open.
        await session.ChangeAsync(p => p with { DisplayMode = "notch" });
        Check(controls[0].IsEnabled && !DetailVisible(), "The open hide row follows a switch to Island mode");
        foreach (var edge in new[] { IslandEdge.Top, IslandEdge.Bottom, IslandEdge.Left, IslandEdge.Right })
        {
            await session.ChangeAsync(p => p with { DisplayMode = "floating", IslandPlacement = new(edge, .5, .5) });
            Check(controls[0].IsEnabled && !DetailVisible(), $"Docking at {edge} enables the open hide row");
            await session.ChangeAsync(p => p with { IslandPlacement = new(IslandEdge.Free, .5, .5) });
            Check(!controls[0].IsEnabled && DetailVisible(), $"Leaving {edge} disables the same row");
        }
        await session.ChangeAsync(p => p with { IslandPlacement = null, Position = "bottomRight" });
        Check(controls[0].IsEnabled && !DetailVisible(), "A saved corner enables hiding for its strip");
        await session.ChangeAsync(p => p with { Position = "center" });
        Select(Find<RadioButton>(window, "settings.position.island"));
        await Until(() => session.Current.DisplayMode == "notch", "Island is attached");
        Check(Find<FrameworkElement>(window, prefix + "hide").IsEnabled
            && !Descendants(window).OfType<TextBlock>().Any(label => label.IsVisible && label.Text == ui.Text("show_expand.island_only")),
            "Island enables the hide choices and removes the Free Move detail");
        Find<ScrollViewer>(window, "settings.content").ScrollToBottom();
        await Dispatcher.Yield(DispatcherPriority.ContextIdle);
        Capture("position-expand");
        Select(Find<RadioButton>(window, prefix + "hide.idle"));
        await Until(() => session.Current.IslandHideMode == "idle", "When idle saves");
        await window.NavigateAsync("notifications");
        var popups = Find<CheckBox>(window, "settings.reminders.popups");
        Toggle(popups);
        await Until(() => !session.Current.IslandAlertPopups && popups.IsEnabled, "Turning off pop-up alerts saves");

        var search = Find<TextBox>(window, "settings.search");
        foreach (var (key, destination) in new[] { ("appearance.material", "appearance"), ("settings.fullscreen", "position"),
            ("show_expand.idle", "position"), ("show_expand.collapse_expand", "position"), ("show_expand.hide", "position"),
            ("main.panel.expand.click", "position"), ("main.notify.group.task_events", "notifications"), ("show_expand.popups", "notifications"),
            ("main.notify.alert_sound", "notifications"), ("settings.system_notifications", "notifications"), ("reminders.retention", "notifications"),
            ("layout.arrangement", "layout"), ("settings.pane.expanded_panel", "expandedPanel"),
            ("settings.pane.collapsed", "collapsedBar") })
        {
            search.Text = ui.Text(key); window.UpdateLayout();
            Check(window.SearchMatches().First() == destination, "Exact match for " + key);
            Invoke(Find<Button>(window, "settings.search.result." + destination));
            await Until(() => search.Text == "" && Find<RadioButton>(window, "settings.pane." + SettingsWindow.CanonicalPane(destination)).IsChecked == true
                && (destination is not ("expandedPanel" or "collapsedBar") || session.Current.SettingsLayoutTab == destination), "Open search result " + destination);
        }

        bool Has(string id) => Descendants(window).OfType<FrameworkElement>().Any(node => AutomationProperties.GetAutomationId(node) == id && node.IsVisible);
        await Until(() => Has("compact.restore"), "The collapsed editor has loaded");
        Capture("layout-collapsedBar");
        var tabs = Find<Border>(window, "settings.layout.tabs");
        var start = tabs.PointToScreen(new Point());
        Find<ScrollViewer>(window, "settings.content").ScrollToBottom(); await Dispatcher.Yield(DispatcherPriority.ContextIdle);
        Check(tabs.PointToScreen(new Point()) == start, "The editor scrolls below its tabs");
        Select(Find<RadioButton>(window, "settings.layout.tab.expandedPanel"));
        await Until(() => session.Current.SettingsLayoutTab == "expandedPanel" && Has("panel.editor"), "The panel editor has loaded");
        Capture("layout-expandedPanel");
        Check(ReferenceEquals(tabs, Find<Border>(window, "settings.layout.tabs")) && tabs.PointToScreen(new Point()) == start,
            "Scrolling and switching editors leave the tab bar at the same screen position");

        var loaded = PreferencesCodec.Decode(PreferencesCodec.Encode(session.Current));
        var reopened = new SettingsWindow(ui, new PreferencesSession(loaded, _ => Task.CompletedTask, _ => true), new DemoStartupRegistration(),
            true, scenario.EndsWith("-dark", StringComparison.Ordinal), engine) { ShowActivated = false, IsHitTestVisible = false };
        try
        {
            reopened.Show(); await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            Check(Find<RadioButton>(reopened, "settings.pane.layout").IsChecked == true
                && Find<RadioButton>(reopened, "settings.layout.tab.expandedPanel").IsChecked == true, "Layout reopens on its saved tab");
            await reopened.NavigateAsync("position");
            Check(Find<RadioButton>(reopened, prefix + "hide.idle").IsChecked == true, "The hide mode survives a window rebuild");
            await reopened.NavigateAsync("notifications");
            Check(Find<CheckBox>(reopened, "settings.reminders.popups").IsChecked == false, "The alert switch survives a window rebuild");
        }
        finally { reopened.AllowClose = true; reopened.Close(); }
        await window.NavigateAsync("position");
        Select(Find<RadioButton>(window, "settings.position.free"));
        await Until(() => session.Current.DisplayMode == "floating", "Restore the position used by the reopening check");
    }
}
