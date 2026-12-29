using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;

namespace CodexPacer.Windows;

internal sealed partial class SettingsWindow
{
    private CheckBox? deepseekEnabled, deepseekTurnCost, deepseekProgress;
    private TextBlock? deepseekProgressState;
    private Button? deepseekProgressRetry;
    private FrameworkElement? deepseekProgressStatus;
    private Button? deepseekAutomatic, deepseekSignIn, deepseekRingLink;
    private TextBlock? deepseekDetection, deepseekBalance, deepseekRunway, deepseekDailyReference, deepseekWeeklyReference, deepseekBudgetIssue, deepseekRingHint;
    private StackPanel? deepseekSections, deepseekBudgetRows;
    private Border? deepseekOff;
    private TextBlock? deepseekModeNote;
    private FrameworkElement? deepseekBalanceRow;
    private DeepSeekAmountEditor? deepseekDaily, deepseekWeekly;
    private Button? deepseekPriceList;
    private TextBlock? deepseekPricingNote;
    private DeepSeekPriceClock? deepseekClock;
    private DeepSeekPricingTimeline? deepseekPricing;
    private TextBlock? deepseekConnection;
    private FrameworkElement? deepseekAccountHelp, deepseekConnectionDot;
    private readonly Dictionary<string, RadioButton> deepseekChoices = new();

    private void ClearDeepSeek()
    {
        ClearDeepSeekConnection();
        deepseekEnabled = deepseekTurnCost = deepseekProgress = null; deepseekAutomatic = deepseekSignIn = deepseekRingLink = null; deepseekConnection = null;
        deepseekProgressState = null; deepseekProgressRetry = null; deepseekProgressStatus = null;
        deepseekDetection = deepseekBalance = deepseekRunway = deepseekDailyReference = deepseekWeeklyReference = deepseekBudgetIssue = deepseekRingHint = null;
        deepseekSections = deepseekBudgetRows = null;
        deepseekDaily = deepseekWeekly = null; deepseekOff = null; deepseekModeNote = null; deepseekBalanceRow = null; deepseekClock = null; deepseekPricing = null;
        deepseekPriceList = null; deepseekPricingNote = null; deepseekChoices.Clear();
        deepseekAccountHelp = deepseekConnectionDot = null;
    }
    /// As every module page: the header holds the module switch, then Status
    /// (task monitoring, account, usage), Display, Usage Settings (the dial's
    /// mode, budgets and prices) and the folded sessions folder.
    private void BuildDeepSeek()
    {
        SetPaneHeader(ProviderHeader("deepseek", out var detection, out var module, out var automatic));
        deepseekDetection = detection; deepseekEnabled = module; deepseekAutomatic = automatic;
        Identify(deepseekEnabled, "settings.deepseek.enabled", "DeepSeek"); editors.Add(deepseekEnabled);
        BindToggle(deepseekEnabled, (p, value) => p with { ProviderModes = new(p.ProviderModes) { ["deepseek"] = value ? "enabled" : "disabled" } });
        Identify(deepseekAutomatic, "settings.deepseek.automatic", ui.Text("provider.restore_automatic")); editors.Add(deepseekAutomatic);
        deepseekAutomatic.Click += async (_, _) => await Change(p => p with { ProviderModes = new(p.ProviderModes) { ["deepseek"] = "automatic" } });
        deepseekOff = ModuleOffCard(); form.Children.Add(deepseekOff);
        deepseekSections = new StackPanel(); form.Children.Add(deepseekSections);

        var amount = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        // The amount, its runway and the trend, as on the Mac (the price clock lives on the island).
        deepseekClock = new DeepSeekPriceClock();
        deepseekBalance = Label("", 15, FontWeights.SemiBold); amount.Children.Add(deepseekBalance);
        deepseekRunway = Label("", 12); deepseekRunway.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary");
        deepseekRunway.Margin = new Thickness(8, 0, 0, 0); deepseekRunway.VerticalAlignment = VerticalAlignment.Center; amount.Children.Add(deepseekRunway);
        var trend = new Button { Content = ui.Text("main.quota.trend"), Style = (Style)FindResource("SettingsLink"), FontSize = 12.5, Margin = new Thickness(10, 0, 0, 0), VerticalAlignment = VerticalAlignment.Center };
        Identify(trend, "settings.deepseek.trend", ui.Text("main.quota.trend")); trend.Click += async (_, _) => await OpenQuotaAsync("deepseek"); amount.Children.Add(trend);
        deepseekBalanceRow = InfoRow(ui.Text("provider.usage"), amount);
        deepseekSections.Children.Add(SectionTitle(ui.Text("main.section.status"), 0));
        deepseekSections.Children.Add(Card(ModuleStatusRow("deepseek.monitoring", ui.Text("provider.monitoring")), BuildDeepSeekConnection(), deepseekBalanceRow));

        var mode = DeepSeekSegments("mode", new[] { ("balance", "deepseek.mode.balance"), ("budget", "deepseek.mode.budget") }, async value =>
        {
            await sourceReady;
            var wallet = engine?.LatestSnapshot?.Wallet;
            var suggestion = wallet?.Settings;
            if (value == "budget" && suggestion == null) { ShowIssue("windows.settings.apply_failed"); RefreshValues(); return; }
            bool usd = wallet?.UsesUSD == true;
            await Change(p =>
            {
                if (value == "budget" && suggestion != null && p.DeepSeekBudgets(usd) is (null, null))
                    p = p.WithDeepSeekBudgets(usd, suggestion.SuggestedDaily, suggestion.SuggestedWeekly);
                return p with { DeepSeekMode = value };
            });
        });
        deepseekBudgetRows = new StackPanel();
        deepseekBudgetRows.Children.Add(DeepSeekBudgetField(true)); deepseekBudgetRows.Children.Add(Hairline(14)); deepseekBudgetRows.Children.Add(DeepSeekBudgetField(false));
        deepseekRingHint = Label(""); deepseekRingHint.TextWrapping = TextWrapping.Wrap; Identify(deepseekRingHint, "settings.deepseek.ring_hint", "");
        deepseekRingLink = new Button { Style = (Style)FindResource("SettingsLink"), FontSize = 12.5, VerticalAlignment = VerticalAlignment.Center };
        Identify(deepseekRingLink, "settings.deepseek.ring_link", ""); deepseekRingLink.Click += async (_, _) => await NavigateToQuotaAsync();
        deepseekBudgetRows.Children.Add(Hairline(14)); deepseekBudgetRows.Children.Add(Row(deepseekRingHint, deepseekRingLink));
        deepseekBudgetIssue = Detail(""); deepseekBudgetIssue.Margin = new Thickness(14, 0, 14, 10); deepseekBudgetIssue.Visibility = Visibility.Collapsed; Identify(deepseekBudgetIssue, "settings.deepseek.budget.issue", ""); deepseekBudgetRows.Children.Add(deepseekBudgetIssue);
        deepseekBudgetIssue.SetResourceReference(TextBlock.ForegroundProperty, "SettingsWarning");
        deepseekModeNote = CardFooter("");

        var speed = InfoRow(ui.Text("main.deepseek.speed_basis"), DeepSeekSegments("speed", new[] { ("local", "windows.deepseek.speed_source.local"), ("account", "deepseek.speed_source.account") }, value => ChangeDeepSeek(p => p with { DeepSeekSpeedSource = value })),
            ui.Text("windows.deepseek.speed_basis_help"), id: "settings.deepseek.speed");
        var costs = Toggle("provider.turn_usage", "deepseek.turn_cost_help", "settings.deepseek.turn_cost", out var cost);
        deepseekTurnCost = cost; editors.Add(cost); BindToggle(cost, (p, value) => p with { DeepSeekShowsTurnCost = value });
        deepseekProgress = new CheckBox { Style = (Style)FindResource("SettingsSwitch"), VerticalAlignment = VerticalAlignment.Center };
        Identify(deepseekProgress, "settings.deepseek.progress_ring", ui.Text("main.claude.ring")); editors.Add(deepseekProgress);
        BindToggle(deepseekProgress, (p, value) => p with { DeepSeekProgressRing = value });
        deepseekProgressState = Detail(""); Identify(deepseekProgressState, "settings.deepseek.progress_state", "");
        deepseekProgressRetry = new Button { Content = ui.Text("connections.retry"), Margin = new Thickness(0, 0, 8, 0), VerticalAlignment = VerticalAlignment.Center };
        Identify(deepseekProgressRetry, "settings.deepseek.progress_retry", ui.Text("connections.retry"));
        deepseekProgressRetry.Click += async (sender, _) =>
        {
            if (sourceClosed || !ReferenceEquals(sender, deepseekProgressRetry) || engine == null || !deepseekProgressRetry.IsEnabled) return;
            try { await engine.SendAsync("retryDeepSeekProgressSetup"); }
            catch (Exception error) when (DeepSeekLoginWindow.Recoverable(error) || error is EngineCommandException)
            {
                if (!sourceClosed && ReferenceEquals(sender, deepseekProgressRetry))
                    deepseekProgressState?.SetCurrentValue(TextBlock.TextProperty, ui.Text(
                        (session.Current.DeepSeekProgressRing ? "deepseek.progress_setup." : "deepseek.progress_cleanup.") + "failed"));
            }
        };
        var progressEnd = new StackPanel { Orientation = Orientation.Horizontal }; progressEnd.Children.Add(deepseekProgressRetry); progressEnd.Children.Add(deepseekProgress);
        var progress = InfoRow(ui.Text("main.claude.ring"), progressEnd, ui.Text("deepseek.progress_ring_help"), deepseekProgressState, "settings.deepseek.progress_ring");
        deepseekProgressStatus = deepseekProgressState;
        deepseekSections.Children.Add(SectionTitle(ui.Text("main.section.display")));
        deepseekSections.Children.Add(Card(progress, costs, speed)); deepseekSections.Children.Add(CardFooter(ui.Text("main.deepseek.estimate_note")));

        var pricing = new Button { Content = ui.Text("deepseek.price_list"), Style = (Style)FindResource("SettingsLink"), FontSize = 12.5, VerticalAlignment = VerticalAlignment.Center };
        Identify(pricing, "settings.deepseek.pricing", ui.Text("deepseek.price_list"));
        pricing.Click += (_, _) =>
        {
            if (!SettingsPagePolicy.OpenPricing(ui.Language, guideLinkLauncher)) ShowIssue("windows.pages.open_failed");
        };
        deepseekPricing = new DeepSeekPricingTimeline(ui) { Margin = new Thickness(14, 12, 14, 12) };
        var info = InfoBox(""); deepseekPricingNote = (TextBlock)info.Child; deepseekPriceList = pricing;
        // The dial's mode and budgets, then prices: what the usage is measured against.
        deepseekSections.Children.Add(SectionTitle(ui.Text("provider.usage_settings")));
        deepseekSections.Children.Add(Card(Row(Label(ui.Text("deepseek.mode")), mode), deepseekBudgetRows, deepseekPricing,
            InfoRow(ui, ui.Text("main.deepseek.estimate"), pricing, id: "settings.deepseek.estimate", infoBox: info)));
        deepseekSections.Children.Add(deepseekModeNote);

        deepseekSections.Children.Add(Card(ProviderHomeEditor("deepseek")));
    }
    private Task ChangeDeepSeek(Func<DesktopPreferences, DesktopPreferences> edit) => Change(edit);
    private TextBlock DeepSeekCaption(string value)
    { var text = Detail(value); text.Margin = new Thickness(10, 10, 10, 10); text.LineHeight = 14; return text; }
    private Border DeepSeekSegments(string group, (string Value, string Key)[] options, Func<string, Task> change)
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        foreach (var option in options)
        {
            var choice = new RadioButton { Style = (Style)FindResource("SettingsSegmentChoice"), GroupName = "deepseek." + group, Content = ui.Text(option.Key) };
            string id = group + "." + option.Value; Identify(choice, "settings.deepseek." + id, ui.Text(option.Key));
            choice.Checked += async (_, _) => { if (!synchronizing) await change(option.Value); };
            deepseekChoices[id] = choice; row.Children.Add(choice); editors.Add(choice);
        }
        var border = new Border { Child = row, Padding = new Thickness(2), CornerRadius = new CornerRadius(8), VerticalAlignment = VerticalAlignment.Center }; border.SetResourceReference(Border.BackgroundProperty, "SettingsFill"); return border;
    }
    // Keep drafts through ordinary snapshots, but never carry one into another wallet currency.
    private sealed class DeepSeekAmountEditor(TextBox input, TextBlock symbol)
    {
        internal TextBox Field { get; } = input;
        internal bool USD { get; private set; }
        internal string? Pending;
        private double? saved;

        internal void Update(EngineWallet? wallet, double? value, TextBlock issue)
        {
            bool usd = wallet?.UsesUSD == true;
            symbol.Text = wallet?.CurrencySymbol ?? EngineWallet.DefaultSymbol;
            if (USD == usd && saved == value) return;
            bool changed = USD != usd;
            USD = usd; saved = value; Field.Text = DeepSeekBudgetText(value);
            if (!changed) return;
            Pending = null; issue.Visibility = Visibility.Collapsed;
            Field.IsUndoEnabled = false; Field.IsUndoEnabled = true;
        }
    }

    private Grid DeepSeekBudgetField(bool daily)
    {
        string key = daily ? "deepseek.budget.daily" : "deepseek.budget.weekly";
        var field = new TextBox { Width = 72, MaxLength = 320, TextAlignment = TextAlignment.Right, Tag = ui.Text("deepseek.budget.off"), VerticalAlignment = VerticalAlignment.Center };
        Identify(field, "settings.deepseek.budget." + (daily ? "daily" : "weekly"), ui.Text(key)); editors.Add(field);
        var content = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        var reference = Detail(""); reference.Margin = new Thickness(0, 0, 10, 0); reference.VerticalAlignment = VerticalAlignment.Center; content.Children.Add(reference);
        var currency = Label(""); currency.Margin = new Thickness(0, 0, 4, 0); currency.SetResourceReference(TextBlock.ForegroundProperty, "SettingsSecondary"); content.Children.Add(currency); content.Children.Add(field);
        var editor = new DeepSeekAmountEditor(field, currency);
        field.KeyDown += async (_, e) => { if (e.Key == Key.Enter && !composing) { e.Handled = true; await CommitDeepSeekBudget(daily, editor); } };
        field.LostKeyboardFocus += async (_, _) => { if (!composing) await CommitDeepSeekBudget(daily, editor); };
        if (daily) { deepseekDaily = editor; deepseekDailyReference = reference; } else { deepseekWeekly = editor; deepseekWeeklyReference = reference; }
        return Row(Label(ui.Text(key)), content);
    }
    private async Task CommitDeepSeekBudget(bool daily, DeepSeekAmountEditor editor)
    {
        if (synchronizing || sourceClosed || activePane != "deepseek" || editor != (daily ? deepseekDaily : deepseekWeekly)) return;
        bool usd = editor.USD;
        string text = editor.Field.Text.Trim();
        if (editor.Pending == text) return;
        double? value = null;
        if (text.Length > 0)
        {
            if (!SettingsPagePolicy.TryParseDeepSeekAmount(text, CultureInfo.CurrentCulture, out double parsed))
            { if (deepseekBudgetIssue != null) { deepseekBudgetIssue.Text = ui.Text("windows.deepseek.invalid_budget"); AutomationProperties.SetName(deepseekBudgetIssue, deepseekBudgetIssue.Text); deepseekBudgetIssue.Visibility = Visibility.Visible; AutomationProperties.SetLiveSetting(deepseekBudgetIssue, AutomationLiveSetting.Assertive); } return; }
            if (parsed > 0) value = parsed;
        }
        if (deepseekBudgetIssue != null) deepseekBudgetIssue.Visibility = Visibility.Collapsed;
        double? Current() => daily ? session.Current.DeepSeekBudgets(usd).Daily : session.Current.DeepSeekBudgets(usd).Weekly;
        if (value == Current()) return;
        editor.Pending = text;
        try
        {
            var result = await Change(p =>
            {
                var budgets = p.DeepSeekBudgets(usd);
                return p.WithDeepSeekBudgets(usd, daily ? value : budgets.Daily, daily ? budgets.Weekly : value);
            });
            if (!sourceClosed && editor.USD == usd && editor == (daily ? deepseekDaily : deepseekWeekly) && result != PreferencesApplyResult.Applied)
                editor.Field.Text = DeepSeekBudgetText(Current());
        }
        finally { if (editor.USD == usd && editor.Pending == text) editor.Pending = null; }
    }
    private static string DeepSeekBudgetText(double? amount) => amount?.ToString("0.##", CultureInfo.CurrentCulture) ?? "";
    private void RefreshDeepSeek()
    {
        if (deepseekEnabled == null || engine == null || deepseekSections == null) return;
        var snapshot = engine.LatestSnapshot; var settings = session.Current;
        var module = snapshot?.Modules?.FirstOrDefault(value => value.Provider == "deepseek"); string mode = settings.ProviderModes["deepseek"];
        bool enabled = module?.Enabled ?? (mode != "disabled" && snapshot?.QuotaDashboard?.Providers.Any(value => value.Provider == "deepseek") == true);
        bool connected = !providerConnectionClosed && !engine.IsConnectionClosed;
        deepseekEnabled.IsChecked = enabled; deepseekEnabled.IsEnabled = !busy && !session.RequiresRestart && connected && snapshot != null;
        deepseekDetection!.Text = ui.Text(module?.Installed == false ? "windows.provider.not_detected" : module?.Installed == true ? "windows.provider.detected" : "provider.state.searching") + (mode == "automatic" ? " · " + ui.Text("provider.automatic") : "");
        deepseekAutomatic!.Visibility = mode == "automatic" ? Visibility.Collapsed : Visibility.Visible;
        deepseekSections.Visibility = enabled ? Visibility.Visible : Visibility.Collapsed;
        if (deepseekOff != null) deepseekOff.Visibility = enabled ? Visibility.Collapsed : Visibility.Visible;
        if (!enabled) deepseekKeyInput?.Clear();
        var wallet = connected ? snapshot?.Wallet : null; var reading = wallet?.Settings;
        deepseekClock!.Update(wallet); deepseekBalance!.Text = reading?.BalanceText ?? ""; deepseekRunway!.Text = reading?.RunwayText ?? "";
        deepseekPricing!.Update(reading?.PricingSpans);
        deepseekPricingNote!.Text = reading?.PricingNote ?? ui.Text("deepseek.peak_hours_help");
        AutomationProperties.SetHelpText(deepseekPriceList!, deepseekPricingNote.Text);
        RefreshDeepSeekConnection(connected, wallet);
        foreach (var choice in deepseekChoices)
        {
            string[] parts = choice.Key.Split('.'); string selected = parts[0] switch { "mode" => settings.DeepSeekMode, "panel" => settings.DeepSeekPanelStyle, _ => settings.DeepSeekSpeedSource };
            choice.Value.IsChecked = parts[1] == selected; choice.Value.IsEnabled = !busy && !session.RequiresRestart && connected && reading != null;
        }
        bool budget = settings.DeepSeekMode == "budget";
        deepseekBudgetRows!.Visibility = budget ? Visibility.Visible : Visibility.Collapsed;
        deepseekModeNote!.Text = ui.Text(budget ? "main.deepseek.budget_note" : "main.deepseek.balance_note");
        deepseekBalanceRow!.Visibility = deepseekBalance.Text.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        var compact = ReadCompact(session.Current.TaskbarMode);
        deepseekRingHint!.Text = ui.Text("layout.quota_component");
        deepseekRingLink!.Content = ui.Text(compact.DeepSeekRing == null ? "deepseek.ring_hint.choose" : "deepseek.ring_hint.change");
        AutomationProperties.SetName(deepseekRingLink, (string)deepseekRingLink.Content);
        deepseekRingLink.IsEnabled = !busy && !session.RequiresRestart && connected;
        var budgets = settings.DeepSeekBudgets(snapshot?.Wallet?.UsesUSD == true);
        deepseekDaily!.Update(snapshot?.Wallet, budgets.Daily, deepseekBudgetIssue!);
        deepseekWeekly!.Update(snapshot?.Wallet, budgets.Weekly, deepseekBudgetIssue!);
        deepseekDailyReference!.Text = reading?.DailyReference ?? ""; deepseekWeeklyReference!.Text = reading?.WeeklyReference ?? "";
        deepseekTurnCost!.IsChecked = settings.DeepSeekShowsTurnCost;
        deepseekProgress!.IsChecked = settings.DeepSeekProgressRing;
        deepseekProgress.IsEnabled = !busy && !session.RequiresRestart && connected && snapshot != null;
        var setup = snapshot?.DeepSeekProgressSetup;
        bool setupFailed = setup is "failed" or "conflict";
        // A failed removal stays visible after the switch is off, with Retry.
        deepseekProgressStatus!.Visibility = !demo && setup != null && (settings.DeepSeekProgressRing || setupFailed) ? Visibility.Visible : Visibility.Collapsed;
        deepseekProgressState!.Text = setup == null ? "" : ui.Text((settings.DeepSeekProgressRing ? "deepseek.progress_setup." : "deepseek.progress_cleanup.") + setup);
        AutomationProperties.SetName(deepseekProgressState, deepseekProgressState.Text);
        deepseekProgressRetry!.Visibility = setupFailed ? Visibility.Visible : Visibility.Collapsed;
        deepseekProgressRetry.IsEnabled = deepseekProgress.IsEnabled;
        deepseekDaily.Field.IsEnabled = deepseekWeekly.Field.IsEnabled = deepseekTurnCost.IsEnabled = !busy && !session.RequiresRestart && connected && reading != null;
        deepseekAutomatic.IsEnabled = !busy && !session.RequiresRestart && connected && snapshot != null;
        RefreshModuleStatusRow("deepseek.monitoring", module?.Monitoring);
        if (providerHomeLocations != null && session.Current.DeepseekHome.Length == 0)
            providerHomeLocations.Tag = ui.Text(module?.Monitoring?.State == "on" ? "provider.state.found" : "provider.state.no_home");
    }
}
