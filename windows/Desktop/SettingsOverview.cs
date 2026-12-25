using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Text.Json;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Shapes;

namespace CodexPacer.Windows;

internal sealed partial class SettingsWindow
{
    private const double WidePageWidth = 900;
    private string? overviewKey;
    private StackPanel? overviewBody;
    private TextBlock? overviewSubtitle;

    private void ClearOverview()
    {
        overviewBody = null; overviewSubtitle = null; overviewKey = null;
        ClearBanners();
    }

    internal static Border IslandCard(UIElement child, Thickness? padding = null)
    {
        // The overview shows the island's own views, so its cards take the island's tone.
        var card = new Border { Background = PacerPalette.Light ? PacerPalette.Ink(242, 242, 245) : new SolidColorBrush(Color.FromRgb(36, 36, 40)), BorderBrush = PacerPalette.Overlay(18),
            BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(14), Padding = padding ?? new Thickness(16, 14, 16, 14), Child = child, Margin = new Thickness(0, 0, 0, 12) };
        return card;
    }

    internal void BuildOverview()
    {
        var header = new Grid(); header.ColumnDefinitions.Add(new ColumnDefinition()); header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var names = new StackPanel();
        var title = Label(PaneTitle("overview"), 22, FontWeights.Bold); AutomationProperties.SetHeadingLevel(title, AutomationHeadingLevel.Level1); names.Children.Add(title);
        overviewSubtitle = Label("", 12.5); overviewSubtitle.Margin = new Thickness(0, 3, 0, 0); overviewSubtitle.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary");
        Identify(overviewSubtitle, "settings.overview.subtitle", ""); names.Children.Add(overviewSubtitle);
        header.Children.Add(names);
        var glyph = new IconGlyph { Symbol = "arrow.clockwise", Width = 13, Height = 13 }; glyph.SetResourceReference(IconGlyph.InkProperty, "SettingsPrimary");
        var refresh = new Button { Content = glyph, ContentTemplate = null, Width = 34, Height = 24, Padding = new Thickness(0), VerticalAlignment = VerticalAlignment.Center, ToolTip = ui.Text("common.refresh") };
        Identify(refresh, "settings.overview.refresh", ui.Text("common.refresh")); editors.Add(refresh);
        refresh.Click += async (_, _) =>
        {
            await sourceReady;
            try { if (!sourceClosed && engine != null) await engine.SendAsync("refresh", new { discover = true }); }
            catch (Exception error) when (ProviderLoginWindow.Recoverable(error) || error is EngineCommandException) { ShowIssue("windows.connection.refresh_failed"); }
        };
        Grid.SetColumn(refresh, 1); header.Children.Add(refresh);
        SetPaneHeader(header); Widen();
        form.Children.Add(OverviewBanners());
        overviewBody = new StackPanel(); Identify(overviewBody, "settings.overview", PaneTitle("overview")); form.Children.Add(overviewBody);
        RefreshOverview();
    }

    private void Widen() { form.MaxWidth = headerColumn.MaxWidth = WidePageWidth; }

    private void RefreshOverview()
    {
        RefreshOverviewBanners();
        if (overviewBody == null || overviewSubtitle == null) return;
        var snapshot = engine?.LatestSnapshot;
        bool closed = providerConnectionClosed || engine?.IsConnectionClosed != false;
        var rows = closed ? [] : snapshot?.Presentation?.Rows ?? [];
        var culture = CultureInfo.GetCultureInfo(ui.Language == "zh-Hans" ? "zh-CN" : "en-US");
        string date = DateTime.Now.ToString(ui.Language == "zh-Hans" ? "M月d日 dddd" : "dddd, MMMM d", culture);
        overviewSubtitle.Text = date + " · " + (rows.Count == 0 ? ui.Text("main.overview.no_tasks")
            : ui.Text(rows.Count == 1 ? "main.overview.tasks_one" : "main.overview.tasks").Replace("%ld", rows.Count.ToString(culture), StringComparison.Ordinal));
        AutomationProperties.SetName(overviewSubtitle, overviewSubtitle.Text);
        string key = JsonSerializer.Serialize(new { snapshot?.Presentation, snapshot?.QuotaDashboard, snapshot?.Wallet, snapshot?.Modules, snapshot?.ActivityLinks,
            credits = snapshot?.AccountCredits, creditsState = harnessAccounts?.All.Select(account => account.Provider + account.State + account.Busy),
            session.Current.ExpandedQuotaStyle, session.Current.AccentColor, closed });
        if (key == overviewKey) return;
        overviewKey = key;
        editors.RemoveAll(editor => editor.IsDescendantOf(overviewBody));
        foreach (UIElement child in overviewBody.Children) PageAccessibility.Retire(child);
        overviewBody.Children.Clear();
        var enabled = closed ? Array.Empty<string>() : EnabledProviders();
        if (snapshot?.Modules != null) enabled = DesktopPreferences.LegacyProviders.Intersect(enabled).ToArray();
        var harnesses = closed ? [] : (snapshot?.Modules ?? []).Where(module => module.Enabled && HarnessPane(module.Provider)).Select(module => module.Provider);
        var services = enabled.Concat(harnesses).ToArray();
        if (services.Length == 0)
        {
            var none = Label(closed ? ui.Text("windows.connection.closed") : ui.Text("provider.none_enabled")); none.TextWrapping = TextWrapping.Wrap; none.Margin = new Thickness(0, 12, 0, 12);
            overviewBody.Children.Add(Card(Row(none, new Border())));
        }
        else overviewBody.Children.Add(ServiceCards(snapshot!, services));
        overviewBody.Children.Add(TasksCard(snapshot, rows));
    }

    /// A service that shows both its 5-hour and weekly windows with details gets
    /// a row of its own; the others share rows two at a time above them, as on the Mac.
    private StackPanel ServiceCards(EngineSnapshot snapshot, string[] enabled)
    {
        var choices = snapshot.ExpandedPanel?.Options ?? PanelOptions.Default;
        bool Wide(string provider) => provider != "deepseek" && choices.QuotaDetails && choices.Periods(provider) == "both"
            && snapshot.QuotaDashboard?.Providers.FirstOrDefault(value => value.Provider == provider) is { } reading
            && reading.FiveHour.RemainingPercent != null && reading.Weekly.RemainingPercent != null;
        var wide = enabled.Where(Wide).ToArray(); var narrow = enabled.Except(wide).ToArray();
        var stack = new StackPanel { Margin = new Thickness(0, 0, 0, 10) };
        for (int index = 0; index < narrow.Length; index += 2)
        {
            var pair = new Grid();
            pair.ColumnDefinitions.Add(new ColumnDefinition()); pair.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(12) }); pair.ColumnDefinitions.Add(new ColumnDefinition());
            var first = ServiceCard(narrow[index], snapshot); pair.Children.Add(first);
            if (index + 1 < narrow.Length) { var second = ServiceCard(narrow[index + 1], snapshot); Grid.SetColumn(second, 2); pair.Children.Add(second); }
            // A card left alone fills its row, as on the Mac.
            else Grid.SetColumnSpan(first, 3);
            stack.Children.Add(pair);
        }
        foreach (string provider in wide) stack.Children.Add(ServiceCard(provider, snapshot));
        return stack;
    }

    private Border ServiceCard(string provider, EngineSnapshot snapshot)
    {
        var content = new StackPanel();
        var header = new Grid { Margin = new Thickness(0, 0, 0, 12) };
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto }); header.ColumnDefinitions.Add(new ColumnDefinition()); header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var tile = ProviderIcon.Tile(provider, 22, PaneSymbol(provider));
        tile.Margin = new Thickness(0, 0, 8, 0); header.Children.Add(tile);
        var name = new TextBlock { Text = PaneTitle(provider), FontSize = 13.5, FontWeight = FontWeights.SemiBold, Foreground = PacerPalette.Primary, VerticalAlignment = VerticalAlignment.Center };
        Grid.SetColumn(name, 1); header.Children.Add(name);
        var details = new Button { Content = ui.Text("main.overview.details"), Style = (Style)FindResource("SettingsLink"), FontSize = 12, VerticalAlignment = VerticalAlignment.Center };
        // The island's cards stay dark in either theme, as on the Mac, so their links keep the dark blue.
        details.SetResourceReference(ForegroundProperty, "SettingsIslandLink");
        Identify(details, "settings.overview.details." + provider, PaneTitle(provider) + " · " + ui.Text("main.overview.details"));
        details.Click += async (_, _) => await NavigateAsync(provider);
        Grid.SetColumn(details, 2); header.Children.Add(details);
        content.Children.Add(header);
        string connectUnavailable = ui.Text(demo ? "windows.deepseek.demo_web_help" : "windows.deepseek.runtime_required");
        // The cards draw as the panel's quota does: its style, windows, details,
        // pace tick and dial, but not its block order or which blocks show.
        var panel = snapshot.ExpandedPanel;
        var choices = panel?.Options ?? PanelOptions.Default;
        if (HarnessPane(provider) && HarnessModule(provider) is { Balance: not "quotaWindows" } module)
        {
            if (module.ReportsAccountCredits == true)
                content.Children.Add(HarnessAccountCard.Build(ui, provider, harnessAccounts?[provider],
                    snapshot.AccountCredits?.FirstOrDefault(value => value.Provider == provider), true, "settings.overview." + provider + ".account",
                    classic: session.Current.ExpandedQuotaStyle == "classic", details: choices.QuotaDetails,
                    openSettings: () => _ = NavigateAsync(provider)));
            // Like the other services, the card shows its balance; local task state appears only when it needs a look.
            // In the words of its page's Task Monitoring row.
            string status = module.Monitoring?.Text ?? HarnessStatus(module).Status;
            if (module.ReportsAccountCredits != true || module.Status != "ready")
                content.Children.Add(new TextBlock { Text = status, FontSize = 12, Foreground = PacerPalette.Secondary, TextWrapping = TextWrapping.Wrap });
        }
        else if (provider == "deepseek") content.Children.Add(DeepSeekOverview(snapshot.Wallet, connectUnavailable, panel?.BudgetDial ?? true));
        else if (snapshot.QuotaDashboard?.Providers.FirstOrDefault(value => value.Provider == provider) is { } reading)
        {
            var raw = snapshot.Quota.FirstOrDefault(value => value.Provider == provider);
            var help = snapshot.Sources.FirstOrDefault(source => source.Provider == provider && source.Transport == "app-server")?.Reason;
            FrameworkElement? status = reading.Status is { State: not "hidden" } connection
                ? new QuotaConnectionView(provider, connection, ui, () => engine!.SendAsync("retryQuota", new { provider }), () => _ = NavigateAsync(provider)) : null;
            status = QuotaConnectionView.WithGroup(reading, status);
            var gauge = panel?.Gauge(provider);
            FrameworkElement view = session.Current.ExpandedQuotaStyle == "classic" || !choices.QuotaDetails
                ? new QuotaCell(provider, raw, snapshot.Wallet, help, reading, status, gauge, choices.PaceTick) { HorizontalAlignment = HorizontalAlignment.Left }
                // The details take the rest of the card, so each value lines up at its right edge as on the Mac.
                : new SingleQuotaView(reading, raw, ui, help, status, gauge, choices.PaceTick);
            content.Children.Add(view);
        }
        else content.Children.Add(new TextBlock { Text = ui.Text("provider.state.searching"), FontSize = 12, Foreground = PacerPalette.Secondary });
        var card = IslandCard(content); Identify(card, "settings.overview.service." + provider, PaneTitle(provider)); return card;
    }

    /// The dial as the island draws it, without its name, then today or the budgets and the speed beside it, as on the Mac.
    private Grid DeepSeekOverview(EngineWallet? wallet, string connectUnavailable, bool budgetDial)
    {
        var grid = new Grid();
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(118) }); grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(18) }); grid.ColumnDefinitions.Add(new ColumnDefinition());
        grid.Children.Add(new DeepSeekQuotaCell(wallet, ui, 104, connectUnavailable: connectUnavailable, showsName: false, budgetDial: budgetDial) { HorizontalAlignment = HorizontalAlignment.Center });
        var right = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        var data = wallet?.Solo;
        if (budgetDial && data?.Budgets.Count > 0) right.Children.Add(new DeepSeekBudgetDetails(data.Budgets, ui));
        else if (data != null)
        {
            var label = DeepSeekElements.Text(data.TodayLabel, 11, PacerPalette.Tertiary, FontWeights.SemiBold); right.Children.Add(label);
            var today = DeepSeekElements.Text(data.TodayText, 20, PacerPalette.Primary, FontWeights.SemiBold); today.Margin = new Thickness(0, 2, 0, 0);
            AutomationProperties.SetHelpText(today, data.TodayHelp); AutomationProperties.SetAutomationId(today, "settings.overview.deepseek.today"); right.Children.Add(today);
        }
        if (data?.Speed != null) { var speed = new DeepSeekSpeedView(data.Speed, data.TodayLabel) { Margin = new Thickness(0, 12, 0, 0) }; right.Children.Add(speed); }
        Grid.SetColumn(right, 2); grid.Children.Add(right);
        return grid;
    }

    private Border TasksCard(EngineSnapshot? snapshot, IReadOnlyList<EngineTaskRow> rows)
    {
        var content = new StackPanel();
        var header = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(9, 0, 9, 6) };
        header.Children.Add(new TextBlock { Text = ui.Text("main.overview.running"), FontSize = 13.5, FontWeight = FontWeights.SemiBold, Foreground = PacerPalette.Primary });
        header.Children.Add(new TextBlock { Text = snapshot?.Presentation?.TaskCountText ?? "", FontSize = 12, Foreground = PacerPalette.Secondary, Margin = new Thickness(8, 1, 0, 0), VerticalAlignment = VerticalAlignment.Center });
        content.Children.Add(header);
        if (rows.Count == 0)
        {
            var empty = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(9, 8, 9, 8) };
            empty.Children.Add(new IconGlyph { Symbol = "moon", Ink = PacerPalette.Secondary, Width = 24, Height = 24 });
            empty.Children.Add(new TextBlock { Text = ui.Text("activity.no_tasks"), FontSize = 12, FontWeight = FontWeights.Medium, Foreground = PacerPalette.Secondary, Margin = new Thickness(10, 0, 0, 0), VerticalAlignment = VerticalAlignment.Center });
            content.Children.Add(empty);
        }
        int index = 0;
        // The rows move as the island's do, unless Windows turns animations off, as on the Mac.
        bool motion = appearance.Current.Animations;
        foreach (var value in rows.Take(8))
        {
            if (index++ > 0) content.Children.Add(new Border { Height = 1, Margin = new Thickness(9, 4, 9, 4), Background = PacerPalette.Overlay(15) });
            var row = new TaskRow(value, ui: ui) { Language = Language, Height = 54 };
            var state = (TaskRowState)row.DataContext;
            if (surfaceWindow?.CanOpenFromWindow(value) == true)
            {
                var island = surfaceWindow;
                row.SetOpenAction(() => _ = island.OpenFromWindowAsync(value), state.AccessibleName + "\n" + ui.Text("common.open_chat"), motion);
            }
            else row.SetOpenAction(null, ui.Text("activity.no_link"), motion);
            content.Children.Add(row);
        }
        var card = IslandCard(content, new Thickness(4, 14, 4, 14)); Identify(card, "settings.overview.tasks", ui.Text("main.overview.running")); return card;
    }
}
