using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Shapes;

namespace CodexPacer.Windows;

/// The main window's sidebar, as on the Mac: search, then Overview, Tasks, Stats and Quota,
/// the services and the preferences, with Help & Updates and Support & Feedback
/// in the footer. Selection is a neutral fill; color only marks a service.
internal sealed partial class SettingsWindow
{
    /// Every page in the Mac's order; search lists matches in this order.
    internal static readonly string[] Panes = ["overview", "tasks", "stats", "quota", "codex", "claude", "deepseek", "modules", "collaboration", "remote", "appearance", "position", "layout", "notifications", "general", "about", "support"];
    private static readonly string[][] PaneGroups = [["overview", "tasks", "stats", "quota"], ["codex", "claude", "deepseek", "modules", "collaboration", "remote"], ["appearance", "position", "layout", "notifications", "general"]];
    private TextBlock? modulesMoreCount;
    private readonly Dictionary<string, TextBlock> moduleOff = new();
    private readonly Dictionary<string, Ellipse> attentionDots = new();
    private readonly StackPanel paneGroups = new(), searchResults = new() { Visibility = Visibility.Collapsed };
    private readonly ScrollViewer sidebarScroller = new()
    {
        VerticalScrollBarVisibility = ScrollBarVisibility.Auto, HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled, Focusable = false
    };
    private readonly StackPanel harnessRows = new();
    private (string Provider, string Title, string Symbol)[] harnessPages = [];
    private TextBox? search;
    private TextBlock? searchPlaceholder, aboutDetail;
    private Button? searchClear;
    private Ellipse? updateDot;

    /// Earlier stored pages open where their content moved.
    internal static string CanonicalPane(string value) => value switch
    {
        "reminders" => "notifications",
        "connections" => "remote",
        "whatsNew" or "help" => "about",
        _ => DesktopPreferences.SettingsPage(value)
    };
    /// Nothing waits for a later step any more; kept so a page can be held back again.
    private static bool PendingPane(string pane) => false;
    private static bool EnginePane(string pane) => pane is "codex" or "claude" or "deepseek" or "modules" or "notifications" or "remote" or "collaboration";
    private bool PaneAvailable(string pane) => !PendingPane(pane) && ResolvePane(pane) == pane;
    private bool ProviderPane(string pane) => DesktopPreferences.IsLegacyProvider(pane) || HarnessPane(pane);
    private bool HarnessPane(string pane) => Array.Exists(harnessPages, page => page.Provider == pane);
    private EngineModule? HarnessModule(string provider) => engine?.LatestSnapshot?.Modules?.FirstOrDefault(module => module.Provider == provider);

    private bool SyncHarnessNavigation()
    {
        var pages = (engine?.LatestSnapshot?.Modules ?? [])
            .Where(module => module.DisplayName is { Length: > 0 and <= 64 } && DesktopPreferences.ValidProviderId(module.Provider)
                && !Panes.Contains(module.Provider) && CanonicalPane(module.Provider) == module.Provider)
            .Select(module => (module.Provider, ui.Has("module." + module.Provider + ".title") ? ui.Text("module." + module.Provider + ".title") : module.DisplayName!,
                GuideArt.Symbol(module.Symbol ?? "circle.circle")))
            .DistinctBy(page => page.Provider).ToArray();
        if (harnessPages.SequenceEqual(pages)) return false;
        foreach (var page in harnessPages)
        {
            PageAccessibility.Retire(navigation[page.Provider]);
            navigation.Remove(page.Provider);
            moduleOff.Remove(page.Provider);
            attentionDots.Remove(page.Provider);
        }
        harnessRows.Children.Clear();
        harnessPages = pages;
        foreach (var page in pages) harnessRows.Children.Add(SidebarRow(page.Provider));
        return true;
    }

    private string PaneTitle(string pane) => pane switch
    {
        "codex" => "Codex",
        "claude" => "Claude",
        "deepseek" => "DeepSeek",
        "tasks" => ui.Text("history.tasks"),
        "quota" => ui.Text("history.quota"),
        "overview" or "stats" or "remote" or "notifications" or "about" or "support" or "modules" or "collaboration" => ui.Text("main.pane." + pane),
        "position" => ui.Text("main.pane.position_expand"),
        "layout" => ui.Text("layout.arrangement"),
        "collapsedBar" => ui.Text("settings.pane.collapsed"),
        "expandedPanel" => ui.Text("settings.pane.expanded_panel"),
        _ => harnessPages.FirstOrDefault(page => page.Provider == pane).Title ?? ModuleTitle(pane)
    };
    // A module can be named before the sidebar lists it, or while it is not found.
    private string ModuleTitle(string provider) => ui.Has("module." + provider + ".title") ? ui.Text("module." + provider + ".title")
        : HarnessModule(provider)?.DisplayName is { Length: > 0 and <= 64 } name ? name
        : ui.Has("settings.pane." + provider) ? ui.Text("settings.pane." + provider) : provider;
    private string PaneSymbol(string pane) => pane switch
    {
        "overview" => "square.grid.2x2",
        "tasks" => "checklist",
        "stats" => "chart.xyaxis.line",
        "quota" => "gauge.with.dots.needle.50percent",
        "codex" or "claude" or "deepseek" => GuideArt.ProviderSymbol(pane),
        "remote" => "server.rack",
        "modules" => "square.on.square",
        "collaboration" => "arrow.triangle.branch",
        "appearance" => "circle.lefthalf.filled",
        "position" => "macwindow.and.cursorarrow",
        "layout" => "rectangle.split.1x2",
        "collapsedBar" => "rectangle.topthird.inset.filled",
        "expandedPanel" => "rectangle.tophalf.inset.filled",
        "notifications" => "bell",
        "general" => "gearshape",
        "support" => "heart",
        _ => harnessPages.FirstOrDefault(page => page.Provider == pane).Symbol ?? "info.circle"
    };

    private UIElement BuildSidebar()
    {
        var surface = new Border(); surface.SetResourceReference(Border.BackgroundProperty, "SettingsSidebar");
        var dock = new DockPanel { Margin = new Thickness(10, 12, 10, 10), LastChildFill = true }; surface.Child = dock;
        var field = BuildSearchField(); DockPanel.SetDock(field, Dock.Top); dock.Children.Add(field);
        var footer = BuildSidebarFooter(); DockPanel.SetDock(footer, Dock.Bottom); dock.Children.Add(footer);
        for (int index = 0; index < PaneGroups.Length; index++)
        {
            if (index > 0)
            {
                var title = Label(ui.Text(index == 1 ? "main.group.services" : "main.group.preferences"), 11, FontWeights.SemiBold);
                title.Margin = new Thickness(8, 12, 8, 3); title.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary");
                AutomationProperties.SetHeadingLevel(title, AutomationHeadingLevel.Level2);
                paneGroups.Children.Add(title);
            }
            foreach (string pane in PaneGroups[index])
            {
                if (pane == "modules") paneGroups.Children.Add(harnessRows);
                paneGroups.Children.Add(SidebarRow(pane));
            }
        }
        SyncHarnessNavigation();
        var lists = new StackPanel(); lists.Children.Add(paneGroups); lists.Children.Add(searchResults);
        // Let the scrollbar gutter reach the sidebar seam past the dock's right margin.
        sidebarScroller.Content = lists;
        sidebarScroller.Margin = new Thickness(0, 0, -dock.Margin.Right, 0);
        Identify(sidebarScroller, "settings.sidebar", ui.Text("common.settings"));
        AddBottomFade(sidebarScroller, "SettingsSidebar");
        dock.Children.Add(sidebarScroller);
        return surface;
    }

    private UIElement BuildSearchField()
    {
        var box = new Border { CornerRadius = new CornerRadius(7), Height = 28, Padding = new Thickness(8, 0, 2, 0), Margin = new Thickness(0, 0, 0, 12) };
        box.SetResourceReference(Border.BackgroundProperty, "SettingsSearchFill");
        var grid = new Grid(); box.Child = grid;
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition());
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var glyph = new IconGlyph { Symbol = "magnifyingglass", Width = 13, Height = 13, Margin = new Thickness(0, 0, 6, 0), VerticalAlignment = VerticalAlignment.Center };
        glyph.SetResourceReference(IconGlyph.InkProperty, "SettingsSecondary"); grid.Children.Add(glyph);
        searchPlaceholder = Label(ui.Text("main.search")); searchPlaceholder.IsHitTestVisible = false; searchPlaceholder.Margin = new Thickness(2, 0, 0, 0);
        searchPlaceholder.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary"); Grid.SetColumn(searchPlaceholder, 1); grid.Children.Add(searchPlaceholder);
        search = new TextBox { Style = (Style)FindResource("SettingsSearchInput"), VerticalAlignment = VerticalAlignment.Stretch };
        Identify(search, "settings.search", ui.Text("main.search")); Grid.SetColumn(search, 1); grid.Children.Add(search);
        searchClear = new Button { Style = (Style)FindResource("SettingsSidebarButton"), Width = 22, Height = 22, Padding = new Thickness(0), Visibility = Visibility.Collapsed, VerticalAlignment = VerticalAlignment.Center };
        var clearGlyph = new IconGlyph { Symbol = "xmark.circle.fill", Width = 13, Height = 13 }; clearGlyph.SetResourceReference(IconGlyph.InkProperty, "SettingsSecondary");
        searchClear.Content = clearGlyph; Identify(searchClear, "settings.search.clear", ui.Text("main.search_clear"));
        searchClear.Click += (_, _) => { if (search != null) { search.Clear(); search.Focus(); } };
        Grid.SetColumn(searchClear, 2); grid.Children.Add(searchClear);
        search.TextChanged += (_, _) => ApplySearch();
        // Return opens the first match; Escape clears a query before it can close the window.
        search.PreviewKeyDown += (_, e) =>
        {
            if (e.Key == Key.Enter && SearchMatches().FirstOrDefault() is { } first) { ChooseFromSearch(first); e.Handled = true; }
            else if (e.Key == Key.Escape && search.Text.Length > 0) { search.Clear(); e.Handled = true; }
        };
        return box;
    }

    /// Pages whose title or search words contain the query, among those that can open now.
    internal IReadOnlyList<string> SearchMatches()
    {
        string needle = search?.Text.Trim() ?? "";
        if (needle.Length == 0) return [];
        var exact = new List<string>(); var partial = new List<string>();
        foreach (string pane in Panes.TakeWhile(page => page != "modules").Concat(harnessPages.Select(page => page.Provider))
            .Concat(Panes.SkipWhile(page => page != "modules")).Where(PaneAvailable))
        {
            foreach (string destination in pane == "layout" ? new[] { pane, "collapsedBar", "expandedPanel" } : [pane])
            {
                var labels = SearchLabels(destination).Prepend(PaneTitle(destination));
                if (labels.Contains(needle, StringComparer.CurrentCultureIgnoreCase)) exact.Add(destination);
                else if (labels.Any(label => label.Contains(needle, StringComparison.CurrentCultureIgnoreCase))) partial.Add(destination);
            }
        }
        exact.AddRange(partial); return exact;
    }

    private IEnumerable<string> SearchLabels(string pane)
    {
        string[] keys = pane switch
        {
            "collapsedBar" => ["main.search.collapsedBar", "common.restore_defaults", "main.collapsed.components",
                "windows.taskbar", "layout.icons", "layout.icons.single", "layout.icons.separate",
                "main.collapsed.selected", "layout.option.single_core", "layout.option.multi_ring",
                "layout.option.multi_core", "layout.option.end_mark", "layout.option.status_show",
                "layout.option.status_width", "layout.option.rate_measure", "layout.option.first_output",
                "layout.option.pace_tick", "layout.option.low_color", "layout.option.clock_show",
                "layout.option.warning_style", "layout.option.warning_limit", "main.collapsed.warnings_choose",
                "layout.quota_component", "layout.quota_component.track", "layout.quota_component.outer", "layout.quota_component.inner",
                "layout.quota_component.number", "layout.quota_component.source", "settings.remaining_quota", "quota.pace",
                "layout.component.activity", "layout.component.firstOutput", "layout.component.priceClock",
                "layout.component.status", "layout.component.tps", "layout.component.warnings",
                "layout.group.balance", "layout.group.budget", "layout.group.performance",
                "layout.group.quota", "layout.group.quota_balance", "layout.group.tasks", "layout.group.warnings",
                "layout.lane.leading", "layout.lane.strip_bottom", "layout.lane.strip_top", "layout.lane.trailing"],
            "expandedPanel" => ["main.search.expandedPanel", "main.panel.restore", "main.panel.blocks", "main.panel.selected",
                "panel.group.panel", "panel.block.actions", "main.panel.page_size", "main.panel.row_style",
                "main.panel.fields", "main.panel.context_level", "settings.hide_projects", "main.panel.dial",
                "main.panel.peak", "main.panel.budget_link", "main.panel.spend_tasks", "main.panel.elsewhere",
                "main.panel.week_line", "credits.option.center", "harness.account.connection", "panel.action.apps",
                "panel.action.markRead", "panel.action.pin", "panel.action.recenter", "panel.action.settings",
                "main.panel.periods", "main.panel.pace_tick", "main.panel.codex_resets", "main.panel.style",
                "main.panel.arrange", "main.panel.details", "panel.block.antigravity", "panel.block.claude",
                "panel.block.codex", "panel.block.deepseek", "panel.block.deepseekSpend", "panel.block.deepseekWeek",
                "panel.block.tasks", "panel.block.workbuddy", "panel.block.workbuddy-ai", "panel.block.opencode", "panel.chip.cost",
                "panel.chip.model", "panel.chip.rate", "panel.chip.source", "panel.chip.subagents", "panel.chip.turnTime",
                "panel.field.cost", "panel.field.model", "panel.field.rate", "panel.field.source",
                "panel.field.subagents", "panel.field.turnTime", "panel.group.deepseek", "panel.group.quota",
                "panel.group.tasks"],
            "appearance" => ["main.search.appearance_look", "appearance.theme", "appearance.material", "appearance.glass_transparency",
                "appearance.accent", "appearance.bar_size"],
            "position" => ["main.search.position", "appearance.free_move", "appearance.free_move_detail", "settings.main_display", "settings.follow_pointer",
                "settings.notch", "windows.taskbar", "appearance.position_reset", "settings.display_picker",
                "appearance.position_per_display", "settings.fullscreen", "show_expand.collapse_expand", "show_expand.hide",
                "main.panel.expand", "show_expand.never", "show_expand.idle", "show_expand.always",
                "main.panel.expand.hover", "main.panel.expand.click"],
            "notifications" => ["main.search.notifications", "main.notify.group.task_events", "show_expand.popups",
                "settings.system_notifications", "main.notify.alert_sound", "main.notify.sound", "reminders.retention",
                "main.notify.reset_expiry", "main.notify.reset_lead", "main.notify.low_balance", "main.notify.spike",
                "main.notify.budget", "credits.reminder.low", "credits.reminder.expiry_title", "main.notify.low_credits",
                "warning.fiveHour", "warning.quotaDelay", "warning.ssh"],
            "general" => ["main.search.general", "settings.open_at_login", "settings.login_item_approval", "language.label",
                "language.restart_hint", "settings.hide_projects", "history.record",
                ui.Has("windows.history.importTitle") ? "windows.history.importTitle" : "history.importTitle", "history.keep", "history.remove"],
            "layout" => [],
            _ => [HarnessPane(pane) && !ui.Has("main.search." + pane) ? "main.search.local_harness" : "main.search." + pane]
        };
        foreach (string key in keys)
            if (ui.Has(key)) yield return ui.Text(key);
    }

    private void ApplySearch()
    {
        if (search == null) return;
        bool empty = search.Text.Length == 0;
        if (searchPlaceholder != null) searchPlaceholder.Visibility = empty ? Visibility.Visible : Visibility.Collapsed;
        if (searchClear != null) searchClear.Visibility = empty ? Visibility.Collapsed : Visibility.Visible;
        foreach (UIElement child in searchResults.Children) PageAccessibility.Retire(child);
        searchResults.Children.Clear();
        bool searching = search.Text.Trim().Length > 0;
        // A new list starts at its top, where the best match is, instead of reviving an older scroll target.
        if (searching || searchResults.Visibility == Visibility.Visible) sidebarScroller.ScrollToTop();
        paneGroups.Visibility = searching ? Visibility.Collapsed : Visibility.Visible;
        searchResults.Visibility = searching ? Visibility.Visible : Visibility.Collapsed;
        if (!searching) return;
        var matches = SearchMatches();
        if (matches.Count == 0)
        {
            var none = Label(ui.Text("main.search_empty"), 12); none.Margin = new Thickness(8, 6, 8, 6);
            none.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary");
            Identify(none, "settings.search.empty", none.Text); AutomationProperties.SetLiveSetting(none, AutomationLiveSetting.Polite);
            searchResults.Children.Add(none); return;
        }
        foreach (string pane in matches)
        {
            var result = new Button { Style = (Style)FindResource("SettingsSidebarButton"), Margin = new Thickness(0, 0, 0, 2) };
            result.SetResourceReference(ForegroundProperty, "SettingsPrimary");
            // A result is the row it leads to: its Off label, its attention dot and, for the open page, the selection.
            var end = new StackPanel { Orientation = Orientation.Horizontal };
            if (BetaPane(pane)) end.Children.Add(BetaBadge("search." + pane));
            if (moduleOff.TryGetValue(pane, out var off) && off.Visibility == Visibility.Visible)
            { var copy = Label(off.Text, 11); copy.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary"); end.Children.Add(copy); }
            if (attentionDots.TryGetValue(pane, out var dot) && dot.Visibility == Visibility.Visible)
                end.Children.Add(new Ellipse { Width = 7, Height = 7, Fill = PacerPalette.Attention, VerticalAlignment = VerticalAlignment.Center });
            if (pane == activePane || activePane == "layout" && pane == layoutTab) result.SetResourceReference(BackgroundProperty, "SettingsSidebarSelection");
            result.Content = RowContent(pane, result, end);
            Identify(result, "settings.search.result." + pane, PaneTitle(pane));
            result.Click += (_, _) => ChooseFromSearch(pane);
            searchResults.Children.Add(result);
        }
    }

    private void ChooseFromSearch(string pane)
    {
        search?.Clear();
        if (pane == activePane) { BackFromTask(); navigation[pane].Focus(); }
        else _ = NavigateAsync(pane);
    }

    private RadioButton SidebarRow(string pane)
    {
        string title = PaneTitle(pane);
        var button = new RadioButton { Style = (Style)FindResource("SettingsSidebarChoice"), GroupName = "settings.panes", Margin = new Thickness(0, 0, 0, 2), IsEnabled = PaneAvailable(pane) };
        var end = new StackPanel { Orientation = Orientation.Horizontal };
        if (ProviderPane(pane))
        {
            var off = Label(ui.Text("settings.module_off"), 11); off.Visibility = Visibility.Collapsed;
            off.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary"); moduleOff[pane] = off; end.Children.Add(off);
        }
        if (pane == "modules")
        {
            // How many services wait in the library, as the Mac's row.
            modulesMoreCount = Label("", 11); modulesMoreCount.Visibility = Visibility.Collapsed;
            modulesMoreCount.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary"); end.Children.Add(modulesMoreCount);
        }
        if (BetaPane(pane)) end.Children.Add(BetaBadge(pane));
        if (pane is "claude" or "codex" or "remote" || HarnessPane(pane))
        {
            // Amber only says that something needs the user.
            var dot = new Ellipse { Width = 7, Height = 7, Visibility = Visibility.Collapsed, VerticalAlignment = VerticalAlignment.Center };
            dot.Fill = PacerPalette.Attention; AutomationProperties.SetName(dot, ui.Text("main.needs_attention"));
            AutomationProperties.SetAutomationId(dot, "settings.pane." + pane + ".attention"); attentionDots[pane] = dot; end.Children.Add(dot);
        }
        button.Content = RowContent(pane, button, end);
        Identify(button, "settings.pane." + pane, title);
        if (BetaPane(pane)) AutomationProperties.SetItemStatus(button, ui.Text("main.beta"));
        string? tip = PendingPane(pane) ? "windows.main.pane_later" : EnginePane(pane) && engine == null ? "windows.settings.pane_pending" : null;
        if (tip != null) { button.ToolTip = ui.Text(tip); ToolTipService.SetShowOnDisabled(button, true); }
        button.Checked += async (_, _) => { if (!synchronizing && button.IsChecked == true) await NavigateAsync(pane); };
        button.Click += (_, _) => { if (activePane == pane) BackFromTask(); };
        navigation[pane] = button; return button;
    }

    /// Pages still in beta: Collaboration, Pacer 5.0's companion feature.
    private static bool BetaPane(string pane) => pane == "collaboration";
    /// A small violet-to-blue capsule with white type, the same in both themes.
    private Border BetaBadge(string id)
    {
        var text = new TextBlock { Text = ui.Text("main.beta"), FontSize = 10, FontWeight = FontWeights.SemiBold, Foreground = Brushes.White,
            VerticalAlignment = VerticalAlignment.Center, HorizontalAlignment = HorizontalAlignment.Center };
        var badge = new Border { Child = text, Height = 16, CornerRadius = new CornerRadius(8), Padding = new Thickness(7, 0, 7, 0), VerticalAlignment = VerticalAlignment.Center,
            Background = new LinearGradientBrush(Color.FromRgb(124, 58, 237), Color.FromRgb(37, 99, 235), new Point(0, 0.5), new Point(1, 0.5)) };
        Identify(badge, "settings.pane." + id + ".beta", ui.Text("main.beta"));
        return badge;
    }

    /// Icon, title and an optional trailing note; the title follows the row's text color.
    private Grid RowContent(string pane, Control row, UIElement? trailing)
    {
        var grid = new Grid();
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition());
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        FrameworkElement icon;
        if (ProviderPane(pane))
        {
            // Service tiles keep their tinted gradient, so color in the sidebar only says which service a row is.
            icon = ProviderIcon.Tile(pane, 22, PaneSymbol(pane));
        }
        else if (pane is "tasks" or "quota")
        {
            var glyph = new Path
            {
                Width = 15, Height = 15, Stretch = Stretch.Uniform, StrokeThickness = 1.15,
                StrokeStartLineCap = PenLineCap.Round, StrokeEndLineCap = PenLineCap.Round, StrokeLineJoin = PenLineJoin.Round,
                Data = Geometry.Parse(PaneSymbol(pane) == "checklist"
                    ? "M2,5 L4,7 7,3 M10,5 H22 M2,12 L4,14 7,10 M10,12 H22 M2,19 L4,21 7,17 M10,19 H22"
                    : "M4,19 A10,10 0 1 1 20,19 M12,15 V6 M6,12 h0.6 M7.5,8.5 h0.6 M16,8.5 h0.6 M17.5,12 h0.6 M10.5,15 A1.5,1.5 0 1 0 13.5,15 A1.5,1.5 0 1 0 10.5,15")
            };
            glyph.SetResourceReference(Shape.StrokeProperty, "SettingsSecondary");
            icon = new Border { Width = 22, Height = 22, Child = glyph };
        }
        else
        {
            var glyph = new IconGlyph { Symbol = PaneSymbol(pane), Width = 15, Height = 15 };
            if (pane == "support") glyph.Ink = new SolidColorBrush(Color.FromRgb(245, 92, 107));
            else glyph.SetResourceReference(IconGlyph.InkProperty, "SettingsSecondary");
            icon = new Border { Width = 22, Height = 22, Child = glyph };
        }
        icon.Margin = new Thickness(0, 0, 9, 0); icon.VerticalAlignment = VerticalAlignment.Center; grid.Children.Add(icon);
        var label = Label(PaneTitle(pane)); label.TextTrimming = TextTrimming.CharacterEllipsis;
        label.SetBinding(TextBlock.ForegroundProperty, new System.Windows.Data.Binding(nameof(Foreground)) { Source = row });
        Grid.SetColumn(label, 1); grid.Children.Add(label);
        if (trailing is FrameworkElement end) { end.Margin = new Thickness(4, 0, 0, 0); end.VerticalAlignment = VerticalAlignment.Center; Grid.SetColumn(end, 2); grid.Children.Add(end); }
        return grid;
    }

    /// Help & Updates shows the installed version, or a found one in the accent color;
    /// Support follows; Quit stays here because Windows has no app menu.
    private UIElement BuildSidebarFooter()
    {
        var footer = new StackPanel();
        var line = new Border { Height = 1, Margin = new Thickness(0, 8, 0, 8) }; line.SetResourceReference(Border.BackgroundProperty, "SettingsSeparator"); footer.Children.Add(line);
        var about = new RadioButton { Style = (Style)FindResource("SettingsSidebarChoice"), GroupName = "settings.panes", Margin = new Thickness(0, 0, 0, 2), Height = double.NaN, MinHeight = 40, Padding = new Thickness(8, 4, 8, 4) };
        var grid = new Grid();
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition());
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var icon = AppIcon(22); icon.Margin = new Thickness(0, 0, 9, 0); icon.VerticalAlignment = VerticalAlignment.Center; grid.Children.Add(icon);
        var names = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        var title = Label(PaneTitle("about")); title.SetBinding(TextBlock.ForegroundProperty, new System.Windows.Data.Binding(nameof(Foreground)) { Source = about });
        names.Children.Add(title);
        aboutDetail = Label("", 11); AutomationProperties.SetAutomationId(aboutDetail, "settings.about.version"); names.Children.Add(aboutDetail);
        Grid.SetColumn(names, 1); grid.Children.Add(names);
        updateDot = new Ellipse { Width = 7, Height = 7, Visibility = Visibility.Collapsed, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(4, 0, 0, 0) };
        updateDot.SetResourceReference(Shape.FillProperty, "SettingsAccent"); Grid.SetColumn(updateDot, 2); grid.Children.Add(updateDot);
        about.Content = grid; Identify(about, "settings.pane.about", PaneTitle("about"));
        about.Checked += async (_, _) => { if (!synchronizing && about.IsChecked == true) await NavigateAsync("about"); };
        navigation["about"] = about; footer.Children.Add(about);
        footer.Children.Add(SidebarRow("support"));
        var quit = new Button { Style = (Style)FindResource("SettingsSidebarButton"), Height = 26, Margin = new Thickness(0, 4, 0, 0) };
        var quitLabel = new StackPanel { Orientation = Orientation.Horizontal };
        var power = new IconGlyph { Symbol = "power", Width = 14, Height = 14, Margin = new Thickness(0, 0, 8, 0) };
        power.SetResourceReference(IconGlyph.InkProperty, "SettingsSecondary"); quitLabel.Children.Add(power);
        var quitText = Label(ui.Text("common.quit"), 12); quitText.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary"); quitLabel.Children.Add(quitText);
        quit.Content = quitLabel; Identify(quit, "settings.quit", ui.Text("common.quit")); quit.Click += (_, _) => QuitRequested?.Invoke(); footer.Children.Add(quit);
        RefreshSidebar();
        return footer;
    }

    private void RefreshProviderPages()
    {
        bool changed = SyncHarnessNavigation();
        if (changed && !ReadOnlyGuidePane(activePane))
        {
            string stored = session.Current.LastSettingsPane;
            if (ResolvePane(stored) != activePane || HarnessPane(activePane)) RebuildPane(stored);
        }
        RefreshHarnessPage();
        RefreshModules();
        RefreshSidebar();
        if (changed) ApplySearch();
    }

    /// Off services say so, and a found update replaces the installed version.
    private void RefreshSidebar()
    {
        EnsureCodexCheck();
        var needs = AttentionItems().Select(value => value.Id).ToHashSet();
        foreach (var item in attentionDots)
        {
            item.Value.Visibility = needs.Contains(item.Key) ? Visibility.Visible : Visibility.Collapsed;
            if (navigation.TryGetValue(item.Key, out var row))
                AutomationProperties.SetItemStatus(row, needs.Contains(item.Key) ? ui.Text("main.needs_attention") : "");
        }
        var modules = engine?.LatestSnapshot?.Modules;
        foreach (var item in moduleOff)
        {
            var module = modules?.FirstOrDefault(value => value.Provider == item.Key);
            bool off = engine != null && (module != null
                ? !module.Enabled : session.Current.ProviderModes.TryGetValue(item.Key, out string? mode) && mode == "disabled");
            item.Value.Visibility = off ? Visibility.Visible : Visibility.Collapsed;
            // A service not found here, and not turned on, waits in the module library.
            if (navigation.TryGetValue(item.Key, out var row))
                row.Visibility = module?.IsProminent == false && item.Key != activePane ? Visibility.Collapsed : Visibility.Visible;
        }
        int waiting = modules?.Count(value => !value.IsProminent) ?? 0;
        if (modulesMoreCount != null)
        {
            modulesMoreCount.Text = waiting > 0 ? ui.Text("modules.sidebar_more").Replace("%ld", waiting.ToString(CultureInfo.CurrentCulture), StringComparison.Ordinal) : "";
            modulesMoreCount.Visibility = waiting > 0 ? Visibility.Visible : Visibility.Collapsed;
        }
        if (aboutDetail == null) return;
        string? found = updater?.CurrentOffer?.Version;
        if (found != null)
        {
            aboutDetail.Text = ui.Text("main.update.sidebar").Replace("%@", found, StringComparison.Ordinal);
            aboutDetail.FontWeight = FontWeights.Medium; aboutDetail.SetResourceReference(TextBlock.ForegroundProperty, "SettingsLinkText");
        }
        else if (updater?.CheckFailed == true && updater.Status.Available)
        {
            // A failed check, scheduled or not, says so here until one succeeds.
            aboutDetail.Text = ui.Text("update.failure.sidebar");
            aboutDetail.FontWeight = FontWeights.Medium; aboutDetail.SetResourceReference(TextBlock.ForegroundProperty, "SettingsWarning");
        }
        else
        {
            aboutDetail.Text = Version.Length > 0 ? Version : ui.Text("build.development");
            aboutDetail.FontWeight = FontWeights.Normal; aboutDetail.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary");
        }
        AutomationProperties.SetName(aboutDetail, aboutDetail.Text);
        bool failed = found == null && updater?.CheckFailed == true && updater.Status.Available;
        if (updateDot != null)
        {
            updateDot.Visibility = found != null || failed ? Visibility.Visible : Visibility.Collapsed;
            updateDot.SetResourceReference(Shape.FillProperty, failed ? "SettingsWarning" : "SettingsAccent");
        }
    }
}
