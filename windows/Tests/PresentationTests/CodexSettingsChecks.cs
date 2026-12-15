using System;
using System.Collections.Generic;
using System.Diagnostics;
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

internal static class CodexSettingsChecks
{
    internal static async Task Run(string language, bool dark, string output)
    {
        await CheckCompactionHints(language, dark, output);
        await using var engine = new EngineClient();
        var preferences = new DesktopPreferences { IslandAppearance = "classic", LastSettingsPane = "codex", ProviderModes = new()
            { ["codex"] = "enabled", ["claude"] = "enabled", ["deepseek"] = "enabled" } };
        bool rejectSave = false, rejectEngine = false; int configurations = 0;
        var session = new PreferencesSession(preferences, async value =>
        { configurations++; if (rejectEngine) throw new IOException("Synthetic lost acknowledgement and restore failure"); await engine.SendAsync("configure", value); }, _ =>
        { if (!rejectSave) return true; rejectSave = false; return false; });
        var ready = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        UiText ui = UiText.For(language == "zh-Hans");
        var window = new SettingsWindow(ui, session, new Startup(), true, dark, engine, ready.Task) { ShowActivated = false, IsHitTestVisible = false };
        string name = language + (dark ? "-dark" : "-light");
        try
        {
            window.Show(); await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            Check(Find<TextBlock>(window, "settings.codex.monitoring").Text == ui.Text("monitoring.checking"),
                "Opening settings before engine initialization must wait instead of reporting a failed source check");
            await engine.StartAsync(Path.Combine(AppContext.BaseDirectory, "Engine/PacerEngine.exe"), true, language,
                preferences.EngineConfiguration(), referenceFixture: true);
            ready.TrySetResult();
            await Until(() => Find<TextBlock>(window, "settings.codex.monitoring").Text.StartsWith(ui.Text("monitoring.on"), StringComparison.Ordinal),
                "The provider page's first row says Codex's tasks are monitored");
            // Every module page's Status card: task monitoring, account, usage, in that order.
            Check(Find<TextBlock>(window, "settings.codex.account").Text.StartsWith(ui.Text("claude.account.signed_in"), StringComparison.Ordinal)
                && Find<TextBlock>(window, "settings.codex.quota").IsVisible && !Descendants(window).OfType<FrameworkElement>().Any(value => AutomationProperties.GetAutomationId(value) == "settings.codex.cli.status"),
                "Codex's Status card reads task monitoring, account and usage, with the CLI folded into monitoring");
            Check(Math.Abs(window.ClientContent.ActualWidth - SettingsWindow.DefaultWidth) < 0.5 && Math.Abs(window.ClientContent.ActualHeight - SettingsWindow.DefaultHeight) < 0.5,
                "The provider page must keep the original Mac client and sidebar dimensions");
            var module = Find<CheckBox>(window, "settings.codex.enabled");
            Check(module.IsChecked == true && module.ActualWidth == 38 && module.ActualHeight == 22,
                "The module switch must use the original settings geometry and actual module state");
            var embedded = Find<CheckBox>(window, "settings.codex.embedded");
            Check(embedded.IsEnabled && embedded.IsChecked == true, "The source page must expose the acknowledged embedded-session preference");
            Toggle(embedded);
            await Until(() => !session.Current.ShowEmbeddedCodexSessions && embedded.IsEnabled, "Hiding embedded sessions must await the real engine configuration");
            Toggle(embedded);
            await Until(() => session.Current.ShowEmbeddedCodexSessions && embedded.IsEnabled, "The embedded-session choice must restore immediately");
            var progress = Find<CheckBox>(window, "settings.codex.progress_ring");
            Check(progress.IsEnabled && progress.IsChecked == true, "Codex progress is on by default, as on the Mac");
            Toggle(progress);
            await Until(() => !session.Current.CodexProgressRing && session.Current.ClaudeProgressRing && progress.IsEnabled &&
                engine.LatestSnapshot?.Presentation?.Rows.All(row => row.Provider != "codex" || row.ProgressState == null) == true,
                "Disabling Codex progress must remove only its rings after acknowledgement");
            Toggle(progress);
            await Until(() => session.Current.CodexProgressRing && session.Current.ClaudeProgressRing &&
                engine.LatestSnapshot?.Presentation?.Rows.Any(row => row.Provider == "codex" && row.ProgressState == "pending") == true,
                "Enabling Codex progress must reach the engine and show the dashed ring");
            Toggle(progress);
            await Until(() => !session.Current.CodexProgressRing && progress.IsEnabled, "Codex progress can be turned off again");
            // Dot tasks and Codex's hooks live on Codex's page, as Claude's cloud projects and hooks live on Claude's.
            Check(Find<Button>(window, "settings.codex.monitoring.info").IsVisible, "Codex's hooks are explained behind its monitoring row's info button");
            var durable = Find<CheckBox>(window, "settings.codex.dot_tasks");
            Check(durable.IsEnabled && durable.IsChecked == false, "Dot starts disabled");
            Toggle(durable);
            await Until(() => session.Current.MonitorDurable && durable.IsEnabled, "Enabling Dot must await engine acknowledgement");
            Toggle(durable);
            await Until(() => !session.Current.MonitorDurable && durable.IsEnabled, "Disabling Dot must await engine acknowledgement");
            await window.NavigateAsync("layout", "expandedPanel");
            await Until(() => Descendants(window).OfType<CheckBox>().Any(value => AutomationProperties.GetAutomationId(value) == "panel.option.showContextLevel"), "Tasks inspector loads");
            window.SelectPanelBlock("tasks");
            var context = Find<CheckBox>(window, "panel.option.showContextLevel");
            Check(context.IsChecked == true && AutomationProperties.GetName(context) == ui.Text("main.panel.context_level"), "Context usage defaults on");
            var info = Find<Button>(window, "panel.option.showContextLevel.info");
            Invoke(info); await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            var help = Descendants(window).OfType<TextBlock>().Single(text => text.IsVisible && text.Text == ui.Text("main.panel.context_level_help"));
            help.BringIntoView(); window.UpdateLayout();
            window.CapturePreview(Path.Combine(output, "context-switch-" + name + ".png"));
            await PresentationWait.CommandSnapshotAsync(engine, "demoStage", new { demoStage = 4 });
            Toggle(context);
            // The switch shows Core's projection of the saved choice, which can land after the save; toggling sooner turns a stale "on" off again.
            await Until(() => context.IsEnabled && context.IsChecked == false && session.Current.ExpandedPanelOptions?.Contains("\"showContextLevel\":false", StringComparison.Ordinal) == true
                && engine.LatestSnapshot?.ExpandedPanel?.Options.ShowContextLevel == false, "Disabling the switch persists false, reaches Core and shows off");
            Check(engine.LatestSnapshot?.Presentation?.Rows.Any(row => row.CompactingSince != null && row.ContextLevel == null
                && row.Status == ui.Text("activity.compacting_context")) == true, "Hiding context keeps the compacting status");
            Toggle(context);
            await Until(() => context.IsEnabled && session.Current.ExpandedPanelOptions?.Contains("showContextLevel", StringComparison.Ordinal) == false
                && engine.LatestSnapshot?.ExpandedPanel?.Options.ShowContextLevel == true, "Enabling the switch omits the default key",
                // A failed apply (an engine refusal or timeout) rolls the choice back and says so in the issue line.
                () => $"enabled {context.IsEnabled}, checked {context.IsChecked}, options {session.Current.ExpandedPanelOptions ?? "null"}, "
                    + $"core {engine.LatestSnapshot?.ExpandedPanel?.Options.ShowContextLevel}, issue \"{Descendants(window).OfType<TextBlock>().FirstOrDefault(text => AutomationProperties.GetAutomationId(text) == "settings.issue")?.Text}\" "
                    + $"(apply failed reads \"{ui.Text("windows.settings.apply_failed")}\")");
            await PresentationWait.CommandSnapshotAsync(engine, "demoStage", new { demoStage = 0 });
            await window.NavigateAsync("codex"); await window.WaitForSourceInspectionAsync(); await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            module = Find<CheckBox>(window, "settings.codex.enabled");
            int sourceConfigurations = configurations;
            Check(Find<RadioButton>(window, "settings.pane.codex").IsChecked == true
                && Find<RadioButton>(window, "settings.pane.claude").IsEnabled
                && Find<RadioButton>(window, "settings.pane.deepseek").IsEnabled
                && Find<RadioButton>(window, "settings.pane.remote").IsEnabled,
                "Implemented provider and connection panes must be reachable");
            window.CapturePreview(Path.Combine(output, "settings-" + name + "-codex.png"));
            var expander = Find<Expander>(window, "settings.codex.locations");
            var disclosureTitle = Descendants(expander).OfType<TextBlock>().Single(value => value.Text == ui.Text("provider.custom_locations"));
            Check(((SolidColorBrush)disclosureTitle.Foreground).Color == ((SolidColorBrush)window.Resources["SettingsPrimary"]).Color,
                "The disclosure title must retain readable settings text in both themes instead of inheriting island white");
            ((IExpandCollapseProvider)new ExpanderAutomationPeer(expander).GetPattern(PatternInterface.ExpandCollapse)).Expand();
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            var executable = Find<TextBox>(window, "settings.codex.executable");
            var home = Find<TextBox>(window, "settings.codex.home");
            Check(executable.IsVisible && home.IsVisible, "Keyboard and accessibility expansion must expose both source fields");
            Edit(executable, "relative\\codex.exe");
            await Until(() => Find<TextBlock>(window, "settings.codex.executable.issue").IsVisible,
                "An invalid executable must keep a readable inline issue");
            Check(configurations == sourceConfigurations && session.Current.CodexExecutable == "" && executable.Text == "relative\\codex.exe",
                "Invalid drafts must remain editable without changing the saved or active source");
            window.CapturePreview(Path.Combine(output, "settings-" + name + "-codex-invalid.png"));
            Edit(executable, " \"C:\\Demo\\中文 tools\\codex.exe\" "); Enter(executable);
            await Until(() => session.Current.CodexExecutable == @"C:\Demo\中文 tools\codex.exe" && executable.IsEnabled,
                "A valid source must normalize and await engine acknowledgement");
            Check(configurations == sourceConfigurations + 1 && executable.Text == session.Current.CodexExecutable,
                "Repeated Enter during the same validation cannot configure twice");
            Edit(home, @"C:\Demo\alternate Codex home");
            await Until(() => session.Current.CodexHome == @"C:\Demo\alternate Codex home" && home.IsEnabled, "The selected source home must save immediately");
            Check((await engine.QueryAsync<CodexSourceReport>("inspectCodexSource")).EffectiveHome == session.Current.CodexHome,
                "The settings field must describe the source actually used by the engine");
            Edit(home, "");
            await Until(() => session.Current.CodexHome == "" && home.IsEnabled && configurations == sourceConfigurations + 3,
                "Clearing an override must explicitly restore the default home");
            string fallback = (await engine.QueryAsync<CodexSourceReport>("inspectCodexSource")).EffectiveHome;
            Check(fallback != @"C:\Demo\alternate Codex home", "The old source cannot survive a cleared path");
            rejectSave = true; Edit(home, @"C:\Demo\rejected-home");
            await Until(() => configurations == sourceConfigurations + 5 && home.IsEnabled && home.Text == "", "A failed save must restore the field after engine rollback");
            Check(session.Current.CodexHome == "" && (await engine.QueryAsync<CodexSourceReport>("inspectCodexSource")).EffectiveHome == fallback,
                "Rollback to a default source must restore the actual engine source as well as preferences");
            Toggle(module);
            await Until(() => session.Current.ProviderModes["codex"] == "disabled" && module.IsEnabled, "The module switch must disable Codex in the actual engine");
            Check(!home.IsVisible && engine.LatestSnapshot!.QuotaDashboard!.Providers.All(value => value.Provider != "codex"),
                "Disabling a module must hide its local controls and remove its quota work");
            Toggle(module);
            await Until(() => session.Current.ProviderModes["codex"] == "enabled" && module.IsEnabled, "The provider must be re-enabled through its saved module mode");
            Invoke(Find<Button>(window, "settings.codex.automatic"));
            await Until(() => session.Current.ProviderModes["codex"] == "automatic" && module.IsEnabled, "Use Automatic must restore installation-based selection");
            Check(!Find<Button>(window, "settings.codex.automatic").IsVisible && module.IsChecked == true
                && engine.LatestSnapshot!.Modules!.Single(value => value.Provider == "codex").Mode == "automatic",
                "The footer, switch and actual module mode must agree after restoring Automatic");
            window.CapturePreview(Path.Combine(output, "settings-" + name + "-codex-expanded.png"));
            await window.NavigateAsync("general");
            var link = new QuotaConnectionView("codex", new("unavailable", null, [new("settings", ui.Text("common.settings"), true)]),
                ui, null, () => _ = window.NavigateAsync("codex"));
            var linkWindow = new Window { Content = link, Width = 360, Height = 90, Background = Brushes.Black, ShowActivated = false, IsHitTestVisible = false };
            try
            {
                linkWindow.Show(); await Dispatcher.Yield(DispatcherPriority.ContextIdle);
                var action = Find<Button>(linkWindow, "quota.codex.settings"); Check(action.IsEnabled, "Codex recovery settings must expose an enabled action"); Invoke(action);
                await Until(() => session.Current.LastSettingsPane == "codex" && Find<RadioButton>(window, "settings.pane.codex").IsChecked == true,
                    "The recovery action must select the actual Codex source pane");
            }
            finally { linkWindow.Close(); }
            await Until(() => Find<TextBlock>(window, "settings.codex.monitoring").Text.StartsWith(ui.Text("monitoring.on"), StringComparison.Ordinal), "Reopening must reload the acknowledged source");
            Check(Find<TextBox>(window, "settings.codex.executable").Text == session.Current.CodexExecutable,
                "Provider navigation must retain the saved normalized executable");
            int beforeConcurrentEdit = configurations;
            Edit(Find<TextBox>(window, "settings.codex.executable"), @"C:\Demo\second-cli\codex.exe");
            Edit(Find<TextBox>(window, "settings.codex.home"), @"C:\Demo\second-home");
            await Until(() => session.Current.CodexExecutable == @"C:\Demo\second-cli\codex.exe" && session.Current.CodexHome == @"C:\Demo\second-home"
                && Find<TextBox>(window, "settings.codex.home").IsEnabled,
                "Validation of a second field cannot discard the first field's pending edit");
            Check(configurations == beforeConcurrentEdit + 2, "Independent path edits must each be applied once through the serialized session");
            var concurrent = await engine.QueryAsync<CodexSourceReport>("inspectCodexSource");
            Check(concurrent.Executable == session.Current.CodexExecutable && concurrent.EffectiveHome == session.Current.CodexHome,
                "Both continuous source edits must reach the actual engine configuration");
            int restarts = 0; window.RestartRequested += () => restarts++;
            rejectEngine = true; Edit(Find<TextBox>(window, "settings.codex.home"), @"C:\Demo\unacknowledged-home");
            await Until(() => session.RequiresRestart && Find<Button>(window, "settings.recovery_restart").IsVisible,
                "An unconfirmed source and failed restore must offer restart on the current provider pane");
            Check(!Find<TextBox>(window, "settings.codex.home").IsEnabled,
                "An uncertain engine state must prevent further source edits");
            Invoke(Find<Button>(window, "settings.recovery_restart")); await Until(() => restarts == 1, "The recovery restart must reach the lifecycle owner without requiring navigation");
            await engine.SendAsync("shutdown");
            await Until(() => engine.IsConnectionClosed && !Descendants(window).OfType<QuotaHistoryChart>().Any()
                && Find<TextBlock>(window, "settings.codex.monitoring").Text == ui.Text("windows.connection.closed"),
                "A stopped engine cannot leave a fresh chart or a successful source check on screen");
            await engine.DisposeAsync();
            var offlineSession = new PreferencesSession(preferences, _ => Task.CompletedTask, _ => true);
            var offline = new SettingsWindow(ui, offlineSession, new Startup(), true, dark, engine) { ShowActivated = false, IsHitTestVisible = false };
            try
            {
                offline.Show(); await offline.WaitForSourceInspectionAsync();
                Check(Find<TextBlock>(offline, "settings.codex.monitoring").Text == ui.Text("windows.connection.closed")
                    && !Find<Button>(offline, "settings.codex.monitoring.action").IsVisible,
                    "A stopped engine must say the connection closed without claiming that the CLI is missing");
                Check(!Descendants(offline).OfType<QuotaHistoryChart>().Any()
                    && Descendants(offline).OfType<TextBlock>().Any(value => value.Text == ui.Text("windows.connection.closed")),
                    "Reopening settings after disconnection must hide old account and chart values immediately");
            }
            finally { offline.AllowClose = true; offline.Close(); }
            Console.WriteLine("PASS Codex settings " + name + ": source inspection, UI Automation, validation, default restoration, rollback, module modes and recovery navigation");
        }
        catch
        {
            try { window.CapturePreview(Path.Combine(output, "failed-settings-" + name + "-codex.png")); } catch { }
            throw;
        }
        finally { window.AllowClose = true; window.Close(); ready.TrySetCanceled(); }
    }
    private static async Task CheckCompactionHints(string language, bool dark, string output)
    {
        var ui = UiText.For(language == "zh-Hans");
        await using var engine = new EngineClient();
        await engine.StartAsync(Environment.ProcessPath!, true, "compactionHints", referenceFixture: true);
        var session = new PreferencesSession(new DesktopPreferences { LastSettingsPane = "overview" }, _ => Task.CompletedTask, _ => true);
        int guideLinks = 0;
        var window = new SettingsWindow(ui, session, new Startup(), true, dark, engine, guideLinkLauncher: _ => { guideLinks++; return true; })
            { ShowActivated = false, ShowInTaskbar = false };
        Task Publish(object hooks, string? progress = null) => PresentationWait.CommandSnapshotAsync(engine, "setHooks", new
        {
            modules = new[] { new EngineModule("codex", "enabled", true, true, Monitoring: new("on", "success", ui.Text("monitoring.on"))) },
            hooks, progress
        });
        TextBlock? Hint() => Descendants(window).OfType<TextBlock>().SingleOrDefault(text => text.IsVisible && AutomationProperties.GetAutomationId(text) == "settings.codex.compaction.hint");
        Button UpdateButton() => Find<Button>(window, "settings.codex.hooks.update");
        var available = new { state = "running", updateAvailable = true };
        try
        {
            // Demo hides the setup row. Use the normal window with the same offline engine and in-memory preferences.
            if (!dark)
            {
                var settings = new SettingsWindow(ui, session, new Startup(), false, engine: engine)
                    { ShowActivated = false, ShowInTaskbar = false };
                try
                {
                    settings.Show();
                    await settings.NavigateAsync("codex");
                    foreach (string status in new[] { "failed", "disconnected", "ready" })
                    {
                        await Publish(new { state = "running" }, status);
                        await Until(() => Find<TextBlock>(settings, "settings.codex.progress_state") is { IsVisible: true } label
                            && label.Text == ui.Text("codex.progress_setup." + status), "Progress reporting state " + status);
                        Check(Find<Button>(settings, "settings.codex.progress_retry").IsVisible == (status == "failed"),
                            "Retry can fix registration, but cannot reconnect a loaded Codex conversation");
                    }
                    await settings.NavigateAsync("overview");
                }
                finally { settings.AllowClose = true; settings.Close(); }
            }
            window.Show();
            foreach (string pane in new[] { "overview", "codex" })
            {
                await window.NavigateAsync(pane);
                foreach (string state in new[] { "running", "needsApproval", "settingUp", "off", "installFailed", "needsCodexUpdate", "notInstalled" })
                {
                    await Publish(new { state, updateAvailable = false });
                    Check(Hint() == null, $"No hook update on {pane} while {state}");
                }
                await Publish(new { state = "running" });
                Check(Hint() == null, "Snapshots without the update flag leave the hint hidden");
                await Publish(available);
                await Until(() => Hint()?.Text == ui.Text("codex.hooks.update_hint"), "Hook update text on " + pane);
                var hint = Hint()!;
                var update = UpdateButton();
                Check(hint.FontSize == 12 && hint.TextWrapping == TextWrapping.Wrap && update.IsVisible && update.IsEnabled
                    && Equals(update.Content, ui.Text("codex.hooks.update")), "The hint shows an Update button on " + pane);
                hint.BringIntoView(); window.UpdateLayout();
                window.CapturePreview(Path.Combine(output, $"context-hint-{pane}-{language}-{(dark ? "dark" : "light")}.png"));
            }
            Check(Find<TextBlock>(window, "settings.codex.monitoring").Text == ui.Text("monitoring.on")
                && await engine.QueryAsync<int>("inspectHookUpdates") == 0, "Monitoring stays on until the user chooses Update");
            await window.NavigateAsync("general");
            Check(Hint() == null, "General has no hook update");
            await window.NavigateAsync("codex");
            Invoke(UpdateButton());
            await Until(() => !UpdateButton().IsEnabled, "Update is disabled while the command is pending");
            await window.NavigateAsync("overview");
            Check(!UpdateButton().IsEnabled, "Switching panes keeps the pending update disabled");
            await engine.SendAsync("finishHookUpdate", new { reject = false });
            await Until(() => engine.LatestSnapshot?.CodexHooks is { State: "needsApproval", Pending: 9, OpensSettings: true } && Hint() == null,
                "The update offer disappears when all nine hooks need approval");
            Check(await engine.QueryAsync<int>("inspectHookUpdates") == 1 && guideLinks == 0 && CodexHooksGuideFloat.Current == null,
                "One click sends one update command and leaves the guide closed");
            await Publish(available);
            Invoke(UpdateButton());
            await Until(() => !UpdateButton().IsEnabled, "Overview disables Update while waiting for the engine");
            await engine.SendAsync("finishHookUpdate", new { reject = true });
            await Until(() => Find<TextBlock>(window, "settings.issue") is { IsVisible: true } issue
                && issue.Text == ui.Text("windows.connection.refresh_failed") && UpdateButton().IsEnabled,
                "A rejected update shows the Settings issue and enables Update again");
            await window.NavigateAsync("codex");
            var retry = UpdateButton();
            Invoke(retry);
            await Until(() => !retry.IsEnabled, "The user can retry the update");
            await engine.SendAsync("shutdown");
            await Until(() => engine.IsConnectionClosed && Hint() == null && retry.IsEnabled
                && Find<TextBlock>(window, "settings.issue").Text == ui.Text("windows.connection.refresh_failed"),
                "A closed connection ends the pending update and shows the Settings issue");
        }
        finally { CodexHooksGuideFloat.Current?.Close(); window.AllowClose = true; window.Close(); }
    }

    private static T Find<T>(DependencyObject root, string id) where T : FrameworkElement
        => Descendants(root).OfType<T>().Single(value => AutomationProperties.GetAutomationId(value) == id);
    private static void Edit(TextBox field, string value)
    { ((IValueProvider)new TextBoxAutomationPeer(field).GetPattern(PatternInterface.Value)).SetValue(value); Enter(field); }
    private static void Enter(TextBox field) => field.RaiseEvent(new KeyEventArgs(Keyboard.PrimaryDevice, PresentationSource.FromVisual(field), Environment.TickCount, Key.Enter) { RoutedEvent = Keyboard.KeyDownEvent });
    private static void Toggle(CheckBox check) => ((IToggleProvider)new CheckBoxAutomationPeer(check).GetPattern(PatternInterface.Toggle)).Toggle();
    private static void Invoke(Button button) => ((IInvokeProvider)new ButtonAutomationPeer(button).GetPattern(PatternInterface.Invoke)).Invoke();
    /// `detail` describes the state a timed-out wait ended in.
    private static async Task Until(Func<bool> condition, string message, Func<string>? detail = null)
    {
        var clock = Stopwatch.StartNew(); while (!condition() && clock.Elapsed < PresentationWait.Limit) await Task.Delay(25);
        Check(condition(), detail == null || condition() ? message : message + " (" + detail() + ")"); await Dispatcher.Yield(DispatcherPriority.ContextIdle);
    }
    private static void Check(bool value, string message) { if (!value) throw new InvalidOperationException(message); }
    private sealed class Startup : IStartupRegistration
    { public StartupRegistrationState Read() => new(false, true); public bool Set(bool enabled) => true; }
}
