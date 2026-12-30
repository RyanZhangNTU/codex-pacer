using System;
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
using System.Windows.Threading;
using CodexPacer.Windows;

internal static class ReminderSettingsChecks
{
    internal static async Task Run(string language, bool dark, string output)
    {
        var ui = UiText.For(language == "zh-Hans");
        await CheckWarningHeaders(ui, dark);
        var oldCulture = CultureInfo.CurrentCulture; CultureInfo.CurrentCulture = CultureInfo.GetCultureInfo(language);
        await using var engine = new EngineClient(); int configurations = 0, systemSettingsOpened = 0; bool reject = false;
        var preferences = new DesktopPreferences { IslandAppearance = "classic", LastSettingsPane = "reminders" };
        var session = new PreferencesSession(preferences, async value => { configurations++; await engine.SendAsync("configure", value); }, _ => { if (reject) { reject = false; return false; } return true; });
        var system = new Notifications();
        using var notifications = new NotificationSession(session, system, value => Application.Current.Dispatcher.InvokeAsync(value), _ => { }, true);
        var island = new IslandWindow(engine, true, language == "zh-Hans", animationOverride: false) { IsHitTestVisible = false, ShowActivated = false };
        session.Changed += island.ApplyPreferences;
        SettingsWindow Make() => new(ui, session, new Startup(), true, dark, engine, notifications: notifications,
            openNotificationSettings: () => systemSettingsOpened++) { IsHitTestVisible = false, ShowActivated = false };
        var window = Make(); string scenario = language + (dark ? "-dark" : "-light");
        try
        {
            window.Show(); island.Show();
            await engine.StartAsync(Path.Combine(AppContext.BaseDirectory, "Engine/PacerEngine.exe"), true, language, preferences.EngineConfiguration(), referenceFixture: true);
            await Until(() => engine.LatestSnapshot?.Wallet?.Balance != null
                && engine.LatestSnapshot.DeepseekConnection?.Refreshing == false);
            island.Reveal(); await island.WaitForPresentationAsync(); await Pump();
            var taskEvents = Find<Border>(window, "settings.reminders.taskEvents");
            var form = (StackPanel)taskEvents.Parent;
            var taskRows = ((StackPanel)taskEvents.Child).Children.OfType<Grid>().ToArray();
            var popups = Find<CheckBox>(taskEvents, "settings.reminders.popups");
            var sound = Find<CheckBox>(taskEvents, "settings.reminders.alertSound");
            var systemSwitch = Find<CheckBox>(taskEvents, "settings.reminders.notifications");
            var retention = Find<ComboBox>(taskEvents, "settings.reminders.retention");
            void CheckRows(params FrameworkElement[] controls)
            {
                window.UpdateLayout();
                var visible = taskRows.Where(row => row.IsVisible).ToArray();
                Check(visible.Length == controls.Length && visible.Zip(controls).All(pair => pair.First.IsAncestorOf(pair.Second) && pair.Second.IsVisible),
                    "The task event rows and their conditional controls appear in order");
            }
            Check(Find<TextBlock>(window, "settings.subtitle").Text == ui.Text("main.subtitle.notifications")
                && form.Children.OfType<Border>().First() == taskEvents
                && AutomationProperties.GetName(taskEvents) == ui.Text("main.notify.group.task_events")
                && form.Children.OfType<TextBlock>().First(t => t.IsVisible && AutomationProperties.GetHeadingLevel(t) == AutomationHeadingLevel.Level2).Text
                    == ui.Text("main.notify.group.task_events"), "Alerts & Notifications opens with the task events card");
            CheckRows(popups, sound, systemSwitch, retention);
            foreach (var (control, key) in new[] { (popups, "show_expand.popups_info"), (sound, "main.notify.alert_sound_info"),
                (systemSwitch, "settings.system_notifications_detail") })
            {
                var info = Find<Button>(taskEvents, AutomationProperties.GetAutomationId(control) + ".info");
                var detail = Descendants(taskEvents).OfType<TextBlock>().Single(text => text.Text == ui.Text(key));
                Check(control.ToolTip == null && info.ToolTip == null && info.IsVisible && !detail.IsVisible, "The explanation starts behind its info button");
                info.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
                Check(detail.IsVisible && AutomationProperties.GetHelpText(control) == detail.Text, "The info button reveals the accessible explanation");
                info.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            }
            Toggle(sound); await Until(() => session.Current.TaskAlertSound && sound.IsEnabled);
            CheckRows(popups, sound, Find<Button>(taskEvents, "settings.reminders.sound"), systemSwitch, retention);
            Toggle(sound); await Until(() => !session.Current.TaskAlertSound && sound.IsEnabled);
            CheckRows(popups, sound, systemSwitch, retention);
            var low = Find<TextBox>(window, "settings.reminders.lowLine"); var spike = Find<TextBox>(window, "settings.reminders.spikeLine");
            var lowSwitch = Find<CheckBox>(window, "settings.reminders.lowBalance"); var budget = Find<CheckBox>(window, "settings.reminders.budget");
            Check(Math.Abs(window.ClientContent.ActualWidth - SettingsWindow.DefaultWidth) < 0.5 && Math.Abs(window.ClientContent.ActualHeight - SettingsWindow.DefaultHeight) < 0.5 && low.Tag is string { Length: > 0 } && spike.Tag is string { Length: > 0 }, "Reminder geometry and automatic thresholds follow the original page and Core rules");
            var ssh = Find<CheckBox>(window, "settings.reminders.ssh"); bool sshShown = session.Current.WarningKinds.Contains("ssh");
            Check(ssh.IsEnabled && ssh.ToolTip == null && Find<CheckBox>(window, "settings.reminders.fiveHour").IsEnabled, "The SSH reminder is configurable like the quota reminders");
            Toggle(ssh); await Until(() => session.Current.WarningKinds.Contains("ssh") != sshShown && ssh.IsEnabled);
            Toggle(ssh); await Until(() => session.Current.WarningKinds.Contains("ssh") == sshShown && ssh.IsEnabled);
            window.CapturePreview(Path.Combine(output, "settings-" + scenario + "-reminders.png"));
            low.Text = "90"; Enter(window, low); await Until(() => session.Current.DeepSeekLowBalanceLine == 90 && low.IsEnabled);
            Check(engine.LatestSnapshot!.Wallet?.Alert?.Kind == "lowBalance", "The saved threshold changes the real wallet state");
            var warnings = (CompactWarningsView)island.FindName("WarningGlyphs");
            await island.WaitForPresentationAsync();
            await Until(() => warnings.Visibility == Visibility.Visible && warnings.Children.OfType<Border>().Any()
                && warnings.IsMeasureValid && warnings.IsArrangeValid);
            Check(warnings.Visibility == Visibility.Visible && warnings.Children.OfType<Border>().All(value => value.ActualHeight == 15), "The live capsule is 15 points high at the standard size");
            var peer = UIElementAutomationPeer.CreatePeerForElement(warnings);
            Check(peer?.GetAutomationControlType() == AutomationControlType.Group && peer.GetChildren() is not { Count: > 0 } && peer.GetName().Contains("DeepSeek"), "The warning slot exposes one summary without duplicate glyph names");
            Toggle(lowSwitch); await Until(() => !session.Current.WarningKinds.Contains("lowBalance") && lowSwitch.IsEnabled);
            Check(engine.LatestSnapshot!.Wallet?.Alert == null, "Turning a warning off changes the live header");
            CultureInfo.CurrentCulture = CultureInfo.GetCultureInfo("ro-RO");
            low.Text = "2,5"; Enter(window, low); spike.Text = "7.25"; Enter(window, spike);
            await Until(() => session.Current.DeepSeekLowBalanceLine == 2.5 && session.Current.DeepSeekSpikeLimit != null && spike.IsEnabled);
            Check(session.Current.DeepSeekSpikeLimit == 7.25, "A decimal point must not inflate the spike threshold in a comma locale");
            CultureInfo.CurrentCulture = CultureInfo.GetCultureInfo(language);
            int before = configurations; spike.Text = "NaN"; Enter(window, spike); await Pump();
            Check(configurations == before && Find<TextBlock>(window, "settings.reminders.amount.issue").Visibility == Visibility.Visible, "Invalid money input does not reach the engine");
            spike.Text = ""; Enter(window, spike); await Until(() => session.Current.DeepSeekSpikeLimit == null && spike.IsEnabled);
            reject = true; low.Text = "43"; Enter(window, low); await Until(() => low.IsEnabled && low.Text == "2.5");
            Check(session.Current.DeepSeekLowBalanceLine == 2.5 && engine.LatestSnapshot!.Wallet?.State == "normal", "A failed save restores the acknowledged threshold and field");
            var wallet = engine.LatestSnapshot!.Wallet!; double spent = wallet.Today + wallet.Elsewhere;
            await session.ChangeAsync(p => p with { DeepSeekMode = "budget", DeepSeekDailyBudget = spent / 0.9, DeepSeekWeeklyBudget = null }); await Pump();
            Check(engine.LatestSnapshot!.Wallet?.Alert?.Kind == "nearingBudget", "A budget crossing reaches the compact warning slot");
            Toggle(budget); await Until(() => !session.Current.WarningKinds.Contains("budget") && budget.IsEnabled);
            Check(engine.LatestSnapshot!.Wallet?.Alert == null, "The budget switch controls the live alert");
            // Codex's banked resets: the bar switch, and the days ahead that reject anything outside 1 to 30.
            var resetSwitch = Find<CheckBox>(window, "settings.reminders.resetExpiry");
            var resetDays = Find<TextBox>(window, "settings.reminders.resetExpiryDays");
            bool resetShown = session.Current.WarningKinds.Contains("resetExpiry");
            Toggle(resetSwitch); await Until(() => session.Current.WarningKinds.Contains("resetExpiry") != resetShown && resetSwitch.IsEnabled);
            Toggle(resetSwitch); await Until(() => session.Current.WarningKinds.Contains("resetExpiry") == resetShown && resetSwitch.IsEnabled);
            Check(resetDays.Text == "3", "Without a choice the field shows Core's three-day default");
            resetDays.Text = "5"; Enter(window, resetDays); await Until(() => session.Current.CodexResetExpiryDays == 5 && resetDays.IsEnabled);
            int resetBefore = configurations; resetDays.Text = "31"; Enter(window, resetDays); await Pump();
            Check(configurations == resetBefore && session.Current.CodexResetExpiryDays == 5 && resetDays.Text == "5", "Days outside 1 to 30 never reach the engine");
            int[] minutes = [5, 15, 30, 60, 240, 0];
            Check(retention.SelectedValue is 30 && retention.Items.Cast<ComboBoxItem>().Select(item => (int)item.Tag!).SequenceEqual(minutes),
                "Retention defaults to 30 minutes and offers every interval through Until Clicked");
            foreach (int value in minutes)
            {
                retention.SelectedValue = value;
                await Until(() => session.Current.RetentionMinutes == value && retention.IsEnabled);
            }
            reject = true; retention.SelectedValue = 5;
            await Until(() => !reject && retention.IsEnabled && retention.SelectedValue is 0);
            Check(session.Current.RetentionMinutes == 0 && taskEvents.IsVisible, "A failed retention save restores Until Clicked in place");
            system.Result = NotificationAvailability.Denied;
            before = configurations; Toggle(systemSwitch); await Until(() => !notifications.IsChanging);
            Check(!session.Current.SystemNotifications && systemSwitch.IsChecked == false && Find<TextBlock>(window, "settings.reminders.notifications.issue").Visibility == Visibility.Visible, "Native denial resets the switch and explains the Windows setting");
            var systemSettings = Find<Button>(window, "settings.reminders.notifications.settings");
            CheckRows(popups, sound, systemSwitch, systemSettings, retention);
            var settingsPeer = new ButtonAutomationPeer(systemSettings);
            Check(systemSettings.Focusable && settingsPeer.GetName().Contains(ui.Text("settings.system_notifications")),
                "The system settings link remains keyboard accessible and names the notification setting");
            ((IInvokeProvider)settingsPeer.GetPattern(PatternInterface.Invoke)).Invoke(); await Pump();
            await Until(() => systemSettingsOpened == 1);
            Check(systemSettingsOpened == 1 && configurations == before, "The native settings entry opens once without changing collectors");
            system.Result = NotificationAvailability.Available; Toggle(systemSwitch); await Until(() => session.Current.SystemNotifications && !notifications.IsChanging);
            CheckRows(popups, sound, systemSwitch, retention);
            Check(configurations == before, "System notification choices do not reconfigure collectors");
            Toggle(systemSwitch); await Until(() => !session.Current.SystemNotifications && !notifications.IsChanging);
            var pending = new TaskCompletionSource<NotificationAvailability>(TaskCreationOptions.RunContinuationsAsynchronously); system.Pending = pending.Task;
            Toggle(systemSwitch); window.AllowClose = true; window.Close(); pending.SetResult(NotificationAvailability.Available);
            await Until(() => session.Current.SystemNotifications && !notifications.IsChanging);
            window = Make(); window.Show(); await Pump();
            Check(Find<CheckBox>(window, "settings.reminders.notifications").IsChecked == true, "Registration survives settings-window closure and reopening");
            Check(Find<ComboBox>(window, "settings.reminders.retention").SelectedValue is 0, "Until Clicked survives reopening Alerts & Notifications");
            Check(system.Deliveries == 0, "Synthetic UI checks cannot emit real notifications");
            await engine.SendAsync("shutdown"); await Until(() => !Find<TextBox>(window, "settings.reminders.lowLine").IsEnabled);
            Console.WriteLine("PASS reminders " + scenario + ": Core thresholds, warning capsules, UIA summary, independent edits/rollback, retention, native denial, host-only notification switch and settings reopen");
        }
        finally { window.AllowClose = true; window.Close(); island.StopPresentation(); island.AllowClose = true; island.Close(); CultureInfo.CurrentCulture = oldCulture; }
    }
    internal static async Task Dollars(SettingsWindow window, PreferencesSession session, EngineClient engine, Func<bool, Task> switchWallet)
    {
        await window.NavigateAsync("notifications"); await Pump();
        var low = Find<TextBox>(window, "settings.reminders.lowLine");
        var spike = Find<TextBox>(window, "settings.reminders.spikeLine");
        Check(low.Text == "" && spike.Text == "" && low.Tag is string placeholder && placeholder.EndsWith(" 3", StringComparison.Ordinal) &&
            Equals(spike.Tag, engine.LatestSnapshot?.Wallet?.Reminders?.SpikePlaceholder) &&
            AutomationProperties.GetHelpText(low).Contains("$2") && AutomationProperties.GetHelpText(spike).Contains("$1") &&
            new[] { low, spike }.All(field => ((StackPanel)field.Parent).Children.OfType<TextBlock>().Any(t => t.Text == "$")),
            "Blank dollar lines use the platform alert, automatic spike and dollar help");
        low.Text = "90"; Enter(window, low); await Until(() => session.Current.DeepSeekLowBalanceLineUSD == 90 && low.IsEnabled);
        Check(engine.LatestSnapshot?.Wallet?.Alert is { Kind: "lowBalance", Label: "$" }, "The dollar line drives the warning");
        spike.Text = "1.50"; Enter(window, spike); await Until(() => session.Current.DeepSeekSpikeLimitUSD == 1.5 && spike.IsEnabled);
        low.Text = "999"; spike.Text = "777";
        await switchWallet(false);
        Check(low.Text == "8" && spike.Text == "6" && session.Current is { DeepSeekLowBalanceLine: 8, DeepSeekSpikeLimit: 6,
            DeepSeekLowBalanceLineUSD: 90, DeepSeekSpikeLimitUSD: 1.5 }, "Unsaved reminder text stays out of the other wallet");
    }

    private static async Task CheckWarningHeaders(UiText ui, bool dark)
    {
        await using var engine = new EngineClient();
        await engine.StartAsync(Environment.ProcessPath!, true, "moduleLibrary", referenceFixture: true);
        Task Publish(bool codex, bool deepseek, bool credits, bool antigravity = false) =>
            PresentationWait.CommandSnapshotAsync(engine, "setModules", new EngineModule[]
            {
                new("codex", "automatic", codex, codex), new("claude", "disabled", false, false),
                new("deepseek", "automatic", deepseek, deepseek),
                new("antigravity", "automatic", antigravity, antigravity, "Antigravity", Balance: "quotaWindows", Local: true),
                new("workbuddy", "automatic", credits, credits, "WorkBuddy", ReportsAccountCredits: true)
            });
        await Publish(true, true, true);
        var session = new PreferencesSession(new() { LastSettingsPane = "notifications" }, _ => Task.CompletedTask, _ => true);
        var window = new SettingsWindow(ui, session, new Startup(), true, dark, engine) { ShowActivated = false, IsHitTestVisible = false };
        try
        {
            window.Show(); await Pump();
            var page = Find<ScrollViewer>(window, "settings.content");
            var columns = Find<StackPanel>(window, "settings.reminders.columns");
            void CheckHeader(string? first)
            {
                window.UpdateLayout();
                var labels = Descendants(page).OfType<TextBlock>().Where(text => text.IsVisible).ToArray();
                Check(labels.Count(t => t.Text == ui.Text("main.notify.bar")) == (first == null ? 0 : 1)
                    && labels.Count(t => t.Text == ui.Text("settings.system_notifications")) == (first == null ? 1 : 2),
                    "Only the first warning card adds a pair of column labels alongside the task switch");
                if (first == null) { Check(!columns.IsVisible, "No warning card means no columns"); return; }
                var header = Find<Grid>(page, "settings.reminders." + first + ".header");
                var section = (StackPanel)header.Parent;
                var card = (Border)section.Children[section.Children.IndexOf(header) + 1];
                var firstWarning = Descendants(page).OfType<CheckBox>().First(box => box.IsVisible
                    && AutomationProperties.GetAutomationId(box) is "settings.reminders.fiveHour" or "settings.reminders.lowBalance" or "settings.reminders.lowCredits");
                Check(columns.IsVisible && columns == Find<StackPanel>(window, "settings.reminders.columns")
                    && columns.Parent == header && card.IsAncestorOf(firstWarning)
                    && Descendants(columns).OfType<TextBlock>().Where(t => t.IsVisible).Select(t => t.Text)
                        .SequenceEqual([ui.Text("main.notify.bar"), ui.Text("settings.system_notifications")]),
                    "The labels move to the first visible warning card: " + first);
            }
            CheckHeader("quota");
            var follows = Find<CheckBox>(window, "settings.reminders.fiveHour.system");
            Check(!follows.IsEnabled && Equals(follows.ToolTip, ui.Text("main.notify.follows")) && ToolTipService.GetShowOnDisabled(follows)
                && AutomationProperties.GetHelpText(follows) == ui.Text("main.notify.follows"),
                "The read-only system column names the switch it follows, as the Mac's help does");
            Check(columns.Children.OfType<TextBlock>().All(t => Math.Abs(t.Width - 76) < .5) && !Descendants(columns).OfType<Button>().Any(),
                "The column labels are plain and match the Mac's 76-point columns");
            await Publish(false, true, true); CheckHeader("deepseek");
            await Publish(false, false, true); CheckHeader("lowCredits");
            await Publish(false, false, false); CheckHeader(null);
            await Publish(false, true, true, antigravity: true); CheckHeader("quota");
        }
        finally { window.AllowClose = true; window.Close(); }
    }
    private static void Enter(Window window, TextBox field) => field.RaiseEvent(new KeyEventArgs(Keyboard.PrimaryDevice, PresentationSource.FromVisual(window), Environment.TickCount, Key.Enter) { RoutedEvent = Keyboard.KeyDownEvent });
    private static void Toggle(CheckBox value) => ((IToggleProvider)new CheckBoxAutomationPeer(value).GetPattern(PatternInterface.Toggle)).Toggle();
    private static T Find<T>(DependencyObject root, string id) where T : FrameworkElement => Descendants(root).OfType<T>().SingleOrDefault(value => AutomationProperties.GetAutomationId(value) == id)
        ?? throw new InvalidOperationException("Missing element: " + id);
    private static async Task Pump() => await Dispatcher.Yield(DispatcherPriority.ContextIdle);
    private static async Task Until(Func<bool> condition)
    { var watch = Stopwatch.StartNew(); while (!condition() && watch.Elapsed.TotalSeconds < PresentationWait.Limit.TotalSeconds) await Task.Delay(20); Check(condition(), "The reminder settings action must finish"); await Pump(); }
    private static void Check(bool value, string message) { if (!value) throw new InvalidOperationException(message); }
    private sealed class Startup : IStartupRegistration { public StartupRegistrationState Read() => new(false, true); public bool Set(bool value) => true; }
    private sealed class Notifications : ISystemNotifications
    {
        public event Action<string>? Activated { add { } remove { } }
        internal NotificationAvailability Result = NotificationAvailability.Available;
        internal Task<NotificationAvailability>? Pending;
        internal int Deliveries;
        public Task<NotificationAvailability> EnableAsync() => Pending ?? Task.FromResult(Result);
        public Task DisableAsync() => Task.CompletedTask;
        public Task ClearAsync() => Task.CompletedTask;
        public bool Deliver(NotificationContent content) { Deliveries++; return true; }
        public void Dispose() { }
    }
}
