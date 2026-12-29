using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Automation.Peers;
using System.Windows.Automation.Provider;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Threading;
using CodexPacer.Windows;

internal static class DeepSeekSettingsChecks
{
    internal static async Task Run(string language, bool dark, string output)
    {
        CultureInfo previous = CultureInfo.CurrentUICulture; CultureInfo.CurrentUICulture = CultureInfo.GetCultureInfo(language);
        await using var engine = new EngineClient(); bool reject = false; int configurations = 0;
        var preferences = new DesktopPreferences { IslandAppearance = "classic", LastSettingsPane = "deepseek", DeepSeekRingPeriod = "week", ProviderModes = new() { ["codex"] = "disabled", ["claude"] = "disabled", ["deepseek"] = "enabled" } };
        string root = Path.Combine(Path.GetTempPath(), "pacer-budget-ui-" + Guid.NewGuid().ToString("N")); Directory.CreateDirectory(root);
        string file = Path.Combine(root, "preferences.json"); var store = new PreferencesStore(file); _ = store.Load();
        Check(store.Save(preferences), "An isolated budget UI profile initializes");
        var session = new PreferencesSession(preferences, async value => { configurations++; await engine.SendAsync("configure", value); }, value => { if (reject) { reject = false; return false; } return store.Save(value); },
            value => PreferencesAcknowledgement.ValidateAsync(engine, value));
        var island = new IslandWindow(engine, true, language == "zh-Hans", animationOverride: false) { IsHitTestVisible = false, ShowActivated = false };
        session.Changed += island.ApplyPreferences;
        var window = new SettingsWindow(UiText.For(language == "zh-Hans"), session, new Startup(), true, dark, engine) { IsHitTestVisible = false, ShowActivated = false };
        string scenario = language + (dark ? "-dark" : "-light");
        try
        {
            window.Show(); island.Show();
            await engine.StartAsync(Path.Combine(AppContext.BaseDirectory, "Engine/PacerEngine.exe"), true, language, configuration: preferences.EngineConfiguration(), referenceFixture: true);
            await PresentationWait.UntilAsync(() => engine.LatestSnapshot?.Wallet?.Balance != null
                && engine.LatestSnapshot.DeepseekConnection?.Refreshing == false,
                "The settings fixture must receive the completed demo wallet before using its budget suggestions");
            island.Reveal(); await island.WaitForPresentationAsync(); await Pump();
            var module = Find<CheckBox>(window, "settings.deepseek.enabled"); var daily = Find<TextBox>(window, "settings.deepseek.budget.daily"); var weekly = Find<TextBox>(window, "settings.deepseek.budget.weekly");
            var progress = Find<CheckBox>(window, "settings.deepseek.progress_ring");
            var budget = Find<RadioButton>(window, "settings.deepseek.mode.budget"); var balance = Find<RadioButton>(window, "settings.deepseek.mode.balance");
            Check(Math.Abs(window.ClientContent.ActualWidth - SettingsWindow.DefaultWidth) < 0.5 && Math.Abs(window.ClientContent.ActualHeight - SettingsWindow.DefaultHeight) < 0.5 && module.IsChecked == true,
                "DeepSeek must retain the original settings canvas and acknowledged module state");
            Check(!Find<Button>(window, "settings.deepseek.sign_in").IsEnabled, "The page must keep the unsupported account connection action disabled");
            bool HasBarClocks() => new[] { "HeaderTrailing", "StripTrailing" }.All(lane =>
                ((StackPanel)island.FindName(lane)).Children.OfType<Button>().Any(button => button.Content is DeepSeekPriceClock { Compact: true }));
            Check(HasBarClocks() && island.CompactQuotas(false).All(q => q.Ring.RingCount == 0), "DeepSeek without budgets must show its actual price clock in the header and strip");
            Check(progress.IsChecked == true, "DeepSeek progress is on by default, as on the Mac");
            Toggle(progress); await Until(() => !session.Current.DeepSeekProgressRing && progress.IsEnabled);
            await island.WaitForPresentationAsync();
            Check(engine.LatestSnapshot?.Presentation?.Rows.All(row => row.ProgressMode == null) == true,
                "DeepSeek progress is off once the switch is turned off");
            Toggle(progress); await Until(() => session.Current.DeepSeekProgressRing && progress.IsEnabled);
            await island.WaitForPresentationAsync();
            Check(engine.LatestSnapshot?.Presentation?.Rows.Any(row => row.Provider == "deepseek" && row.ProgressState == "pending") == true,
                "The enabled setting reaches the shared ring projection for a DeepSeek task");
            Toggle(progress); await Until(() => !session.Current.DeepSeekProgressRing && progress.IsEnabled);
            window.CapturePreview(Path.Combine(output, "settings-" + scenario + "-deepseek.png"));
            var suggestion = engine.LatestSnapshot!.Wallet!.Settings!;
            Select(budget); await Until(() => session.Current.DeepSeekMode == "budget" && budget.IsEnabled);
            await island.WaitForPresentationAsync();
            Check(session.Current.DeepSeekDailyBudget == suggestion.SuggestedDaily && session.Current.DeepSeekWeeklyBudget == suggestion.SuggestedWeekly,
                "First switching to budgets must use the shared Core suggestion");
            Check(engine.LatestSnapshot!.Wallet!.Solo!.Budgets.Count == 2 && Descendants(island).OfType<DeepSeekBudgetDial>().Any(), "Saved amounts must drive the actual solo budget face");
            Check(HasBarClocks() && island.CompactQuotas(false).All(q => q.Ring.RingCount == 0), "The original automatic DeepSeek-only layout retains its clock even with budgets; a budget ring requires an explicit choice");
            var originalCulture = CultureInfo.CurrentCulture;
            try
            {
                CultureInfo.CurrentCulture = CultureInfo.GetCultureInfo("ro-RO");
                daily.Text = "12.50"; Enter(window, daily); await Until(() => session.Current.DeepSeekDailyBudget != suggestion.SuggestedDaily && daily.IsEnabled);
                Check(session.Current.DeepSeekDailyBudget == 12.5 && daily.Text == "12,5", "A decimal point in a comma locale must not multiply the budget by 100");
            }
            finally { CultureInfo.CurrentCulture = originalCulture; }
            weekly.Text = "75"; Enter(window, weekly); await Until(() => session.Current.DeepSeekWeeklyBudget == 75 && weekly.IsEnabled);
            Check(session.Current.DeepSeekDailyBudget == 12.5, "A weekly edit must preserve the independently acknowledged daily amount");
            int beforeInvalid = configurations; daily.Text = "NaN"; Enter(window, daily); await Pump();
            Check(configurations == beforeInvalid && session.Current.DeepSeekDailyBudget == 12.5 && Find<TextBlock>(window, "settings.deepseek.budget.issue").IsVisible,
                "A nonfinite amount must remain an input issue without changing engine or saved settings");
            daily.Text = "12.50"; Enter(window, daily);
            reject = true; daily.Text = "15"; Enter(window, daily); await Until(() => !reject && daily.IsEnabled);
            Check(session.Current.DeepSeekDailyBudget == 12.5 && daily.Text == 12.5.ToString("0.##", CultureInfo.CurrentCulture), "A rejected file write must restore the acknowledged amount in the editor");
            var savedBudget = engine.LatestSnapshot!.Wallet!.Solo!.Budgets.First(value => value.Kind == "day");
            Check(savedBudget.Exceeded || Math.Abs(savedBudget.Fraction * 12.5 + engine.LatestSnapshot.Wallet.Today + engine.LatestSnapshot.Wallet.Elsewhere - 12.5) < 1e-8,
                "Save rollback must restore the actual engine budget, not only the field text");
            // An upgraded profile keeps its budget period while the quota card edits the service.
            Check(!SelfAndDescendants(window).OfType<RadioButton>().Any(value => AutomationProperties.GetAutomationId(value).StartsWith("settings.deepseek.ring.", StringComparison.Ordinal)),
                "The DeepSeek page has no budget-period picker");
            Check(engine.LatestSnapshot!.Wallet!.Settings!.CompactBudgetKind == "week", "The ring period choice must reach the real collapsed budget reading");
            Select(balance); await Until(() => session.Current.DeepSeekMode == "balance" && balance.IsEnabled);
            Check(session.Current.DeepSeekDailyBudget == 12.5 && session.Current.DeepSeekWeeklyBudget == 75 && engine.LatestSnapshot!.Wallet!.Solo!.Budgets.Count == 0,
                "Balance mode must retain saved amounts while suspending their effect");
            Select(budget); await Until(() => session.Current.DeepSeekMode == "budget" && budget.IsEnabled);
            Check(session.Current.DeepSeekDailyBudget == 12.5 && session.Current.DeepSeekWeeklyBudget == 75, "Returning to budgets must restore saved amounts rather than replace them with a new suggestion");
            Select(Find<RadioButton>(window, "settings.deepseek.speed.account")); await Until(() => session.Current.DeepSeekSpeedSource == "account" && budget.IsEnabled);
            Check(new PreferencesStore(file).Load().Value.DeepSeekSpeedSource == "account", "The displayed account speed option survives a storage restart");
            Select(Find<RadioButton>(window, "settings.deepseek.speed.local")); await Until(() => session.Current.DeepSeekSpeedSource == "local" && budget.IsEnabled);
            Check(new PreferencesStore(file).Load().Value.DeepSeekSpeedSource == "local", "The displayed local speed option survives a storage restart");
            var ui = UiText.For(language == "zh-Hans");
            var original = session.Current;
            var defaultBar = await NativeCompactBar.Shared.ReadAsync(original, language, ["deepseek"]);
            string id = defaultBar.QuotaIds.Single();
            Check((string)Find<Button>(window, "settings.deepseek.ring_link").Content == ui.Text("deepseek.ring_hint.choose"),
                "A number-only wallet offers to choose a ring");
            await session.ChangeAsync(p => NativeCompactBar.Shared.EditAsync(p, language, ["deepseek"],
                new("quota", id, Field: "show", Value: "ringAndNumber")));
            await Until(() => (string)Find<Button>(window, "settings.deepseek.ring_link").Content == ui.Text("deepseek.ring_hint.change"));
            Check(Find<TextBlock>(window, "settings.deepseek.ring_hint").Text == ui.Text("layout.quota_component"),
                "The budget row links to the quota component");
            Invoke(Find<Button>(window, "settings.deepseek.ring_link"));
            await Until(() => Descendants(window).OfType<ComboBox>().Any(menu => menu.IsVisible &&
                AutomationProperties.GetAutomationId(menu) == "compact.quota.service.0" && Equals(menu.SelectedValue, "deepseek")));
            Check(!Descendants(window).OfType<ComboBox>().Any(menu => menu.IsVisible && AutomationProperties.GetAutomationId(menu).StartsWith("compact.quota.period."))
                && store.Load().Value.DeepSeekRingPeriod == "week", "The wallet card keeps the saved weekly budget period");
            var trayRing = TaskbarLayout.FilterConfiguration(session.Current.CompactBarConfiguration!);
            await session.ChangeAsync(p => p with { CompactBarConfiguration = original.CompactBarConfiguration });
            await window.NavigateAsync("deepseek"); await Pump();
            await session.ChangeAsync(p => p with { TaskbarMode = true, TaskbarConfiguration = trayRing });
            await Until(() => (string)Find<Button>(window, "settings.deepseek.ring_link").Content == ui.Text("deepseek.ring_hint.change"));
            Check(session.Current.TaskbarMode && session.Current.CompactBarConfiguration == original.CompactBarConfiguration,
                "The ring link offers Change for the Taskbar ring while the island keeps a number-only wallet");
            await session.ChangeAsync(p => p with { TaskbarMode = false, TaskbarConfiguration = null });
            daily = Find<TextBox>(window, "settings.deepseek.budget.daily"); weekly = Find<TextBox>(window, "settings.deepseek.budget.weekly");
            budget = Find<RadioButton>(window, "settings.deepseek.mode.budget"); balance = Find<RadioButton>(window, "settings.deepseek.mode.balance");
            // Where the money went and the week are blocks on the Expanded Panel page, as on the Mac.
            const string weekID = "panel.block.deepseekWeek.toggle", spendID = "panel.block.deepseekSpend.toggle", restoreID = "panel.restore";
            // Settings ignores a click while its previous save is pending, and the
            // saved preferences can arrive before that save finishes and the page redraws.
            bool Ready(string id) => Descendants(window).OfType<Button>().Any(value => value.IsVisible && value.IsEnabled && AutomationProperties.GetAutomationId(value) == id);
            await window.NavigateAsync("layout", "expandedPanel"); await Until(() => Ready(weekID) && Ready(spendID));
            var week = Find<Button>(window, weekID); var spend = Find<Button>(window, spendID);
            Check(Equals(week.Tag, "added") && Equals(spend.Tag, "added") && session.Current.ExpandedPanelLayout == null,
                "DeepSeek alone starts from the automatic layout with its charts, as the panel was before blocks");
            Invoke(week);
            await Until(() => session.Current.ExpandedPanelLayout is { } saved && !PresentationWait.Places(saved, "deepseekWeek")
                && Ready(spendID) && Equals(Find<Button>(window, weekID).Tag, "add"));
            Invoke(Find<Button>(window, spendID));
            await Until(() => session.Current.ExpandedPanelLayout is { } saved && !PresentationWait.Places(saved, "deepseekSpend")
                && Ready(restoreID) && Equals(Find<Button>(window, spendID).Tag, "add"));
            await Until(() => !Descendants(island).OfType<DeepSeekWeekView>().Any() && !Descendants(island).OfType<DeepSeekDistributionView>().Any());
            Check(Descendants(island).OfType<DeepSeekSoloView>().Count() == 1, "Removing the charts keeps the dial and what sits beside it");
            Invoke(Find<Button>(window, restoreID)); await Until(() => session.Current.ExpandedPanelLayout == null);
            await Until(() => Descendants(island).OfType<DeepSeekWeekView>().Any() && Descendants(island).OfType<DeepSeekDistributionView>().Any());
            await window.NavigateAsync("deepseek"); await Pump();
            daily = Find<TextBox>(window, "settings.deepseek.budget.daily"); weekly = Find<TextBox>(window, "settings.deepseek.budget.weekly");
            budget = Find<RadioButton>(window, "settings.deepseek.mode.budget"); balance = Find<RadioButton>(window, "settings.deepseek.mode.balance");
            module = Find<CheckBox>(window, "settings.deepseek.enabled");
            window.CapturePreview(Path.Combine(output, "settings-" + scenario + "-deepseek-budgets.png"));
            island.CapturePreview(Path.Combine(output, "deepseek-configured-" + scenario + ".png"));
            daily.Text = "0"; Enter(window, daily); await Until(() => session.Current.DeepSeekDailyBudget == null && daily.IsEnabled);
            Check(engine.LatestSnapshot!.Wallet!.Solo!.Budgets.Select(value => value.Kind).SequenceEqual(new[] { "week" }), "Zero must turn off only the daily budget");
            weekly.Text = ""; Enter(window, weekly); await Until(() => session.Current.DeepSeekWeeklyBudget == null && weekly.IsEnabled);
            await island.WaitForPresentationAsync();
            Check(engine.LatestSnapshot!.Wallet!.Solo!.Budgets.Count == 0 && HasBarClocks(), "Blank must turn off the last budget and restore the price clock");
            var cost = Find<CheckBox>(window, "settings.deepseek.turn_cost"); Toggle(cost); await Until(() => !session.Current.DeepSeekShowsTurnCost && cost.IsEnabled);
            Check(engine.LatestSnapshot!.Presentation!.Rows.Where(value => value.Provider == "deepseek").All(value => value.Cost == null), "The per-turn display choice must change shared row metadata");
            Toggle(module); await Until(() => session.Current.ProviderModes["deepseek"] == "disabled" && module.IsEnabled);
            Check(engine.LatestSnapshot!.Wallet == null, "A disabled module cannot keep publishing wallet data");
            Toggle(module); await Until(() => session.Current.ProviderModes["deepseek"] == "enabled" && module.IsEnabled);
            var automatic = Find<Button>(window, "settings.deepseek.automatic"); Invoke(automatic); await Until(() => session.Current.ProviderModes["deepseek"] == "automatic" && automatic.Visibility == Visibility.Collapsed);
            await engine.SendAsync("shutdown"); await Until(() => !budget.IsEnabled && !daily.IsEnabled && !module.IsEnabled);
            Check(Find<TextBlock>(window, "settings.deepseek.budget.issue").Visibility == Visibility.Collapsed, "Connection shutdown cannot leave an unrelated amount error");
            Console.WriteLine("PASS DeepSeek settings " + scenario + ": real engine budgets, Core suggestions, independent amount edits, rejection/rollback, period rings, host-only panel style, cost display, module restore and closed-connection controls");
        }
        finally { window.AllowClose = true; window.Close(); island.StopPresentation(); island.AllowClose = true; island.Close(); CultureInfo.CurrentUICulture = previous;
            foreach (string entry in Directory.EnumerateFiles(root)) File.Delete(entry); Directory.Delete(root); }
    }
    internal static async Task Dollars(SettingsWindow window, PreferencesSession session, EngineClient engine, Func<bool, Task> switchWallet)
    {
        var daily = Find<TextBox>(window, "settings.deepseek.budget.daily");
        var weekly = Find<TextBox>(window, "settings.deepseek.budget.weekly");
        var prices = Find<Button>(window, "settings.deepseek.pricing");
        var suggestion = engine.LatestSnapshot!.Wallet!.Settings!;
        Check(AutomationProperties.GetHelpText(prices).Contains("$0.75") && !AutomationProperties.GetHelpText(prices).Contains("%@"),
            "The price note includes the search price for the active wallet");
        Select(Find<RadioButton>(window, "settings.deepseek.mode.budget"));
        await Until(() => session.Current.DeepSeekMode == "budget" && daily.IsEnabled);
        Check(session.Current.DeepSeekBudgets(true) == (suggestion.SuggestedDaily, suggestion.SuggestedWeekly) &&
            session.Current.DeepSeekBudgets(false) == (12, 48), "First dollar budgets use Core suggestions despite saved yuan budgets");
        daily.Text = "3.50"; Enter(window, daily); await Until(() => session.Current.DeepSeekDailyBudgetUSD == 3.5 && daily.IsEnabled);
        weekly.Text = "48"; Enter(window, weekly); await Until(() => session.Current.DeepSeekWeeklyBudgetUSD == 48 && weekly.IsEnabled);
        Check(engine.LatestSnapshot?.Wallet?.Solo?.Budgets.Count == 2 &&
            new[] { daily, weekly }.All(field => ((StackPanel)field.Parent).Children.OfType<TextBlock>().Any(t => t.Text == "$")),
            "Both budget rows and the engine use dollars");
        daily.Text = "999";
        await switchWallet(false);
        Check(daily.Text == "12" && weekly.Text == "48" && AutomationProperties.GetHelpText(prices).Contains("¥5"),
            "A currency change discards a draft and restores the yuan fields and price");
        weekly.Text = "777";
        await switchWallet(true);
        Check(daily.Text == 3.5.ToString("0.##", CultureInfo.CurrentCulture) && weekly.Text == "48" &&
            session.Current.DeepSeekBudgets(false) == (12, 48), "Switching back also reloads equal saved amounts");
        Select(Find<RadioButton>(window, "settings.deepseek.mode.balance"));
        await Until(() => session.Current.DeepSeekMode == "balance" && daily.IsEnabled);
    }

    private static void Enter(Window window, TextBox field) => field.RaiseEvent(new KeyEventArgs(Keyboard.PrimaryDevice, PresentationSource.FromVisual(window), Environment.TickCount, Key.Enter) { RoutedEvent = Keyboard.KeyDownEvent });
    private static void Select(RadioButton value) => ((ISelectionItemProvider)new RadioButtonAutomationPeer(value).GetPattern(PatternInterface.SelectionItem)).Select();
    private static void Toggle(CheckBox value) => ((IToggleProvider)new CheckBoxAutomationPeer(value).GetPattern(PatternInterface.Toggle)).Toggle();
    private static void Invoke(Button value) => ((IInvokeProvider)new ButtonAutomationPeer(value).GetPattern(PatternInterface.Invoke)).Invoke();
    private static T Find<T>(DependencyObject root, string id) where T : FrameworkElement => Descendants(root).OfType<T>().SingleOrDefault(value => AutomationProperties.GetAutomationId(value) == id)
        ?? throw new InvalidOperationException("Missing element: " + id);
    private static async Task Pump() => await Dispatcher.Yield(DispatcherPriority.ContextIdle);
    private static async Task Until(Func<bool> condition)
    { var clock = Stopwatch.StartNew(); while (!condition() && clock.Elapsed.TotalSeconds < PresentationWait.Limit.TotalSeconds) await Task.Delay(20); Check(condition(), "The bounded DeepSeek settings action must finish"); await Pump(); }
    private static void Check(bool value, string message) { if (!value) throw new InvalidOperationException(message); }
    private sealed class Startup : IStartupRegistration { public StartupRegistrationState Read() => new(false, true); public bool Set(bool value) => true; }
}
