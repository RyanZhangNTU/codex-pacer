using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Linq;
using System.Text.Json;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Automation.Peers;
using System.Windows.Automation.Provider;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Threading;
using CodexPacer.Windows;

internal static class DisplaySettingsChecks
{
    internal static async Task Run(string language, bool dark)
    {
        var main = new DisplayMonitor(new(1), "qa-main", "QA Main", "DISPLAY1", new(0, 0, 2560, 1440), new(0, 0, 2560, 1400), true);
        var left = new DisplayMonitor(new(2), "qa-left", "QA Left", "DISPLAY2", new(-1920, 0, 0, 1080), new(-1920, 0, 0, 1040), false);
        using var topology = new MutableDisplayTopology(main, left);
        int configurations = 0, saves = 0; bool reject = false;
        var session = new PreferencesSession(new() { LastSettingsPane = "position" }, _ => { configurations++; return Task.CompletedTask; }, _ =>
        { saves++; if (!reject) return true; reject = false; return false; });
        var ui = UiText.For(language == "zh-Hans");
        var window = new SettingsWindow(ui, session, new Startup(), true, dark, displayTopology: topology) { IsHitTestVisible = false, ShowActivated = false };
        try
        {
            window.Show(); await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            var picker = Find<ComboBox>(window, "settings.position.display"); var fullscreen = Find<CheckBox>(window, "settings.position.fullscreen");
            Check(picker.IsEnabled && fullscreen.IsEnabled && picker.Items.Count == 4, "Main Display, Follow Pointer, both monitors and fullscreen are accessible choices");
            Check(AutomationProperties.GetName((ComboBoxItem)picker.Items[1]) == ui.Text("settings.follow_pointer"),
                "Follow Pointer appears immediately after Main Display in both languages");
            Check(picker.Items.Cast<ComboBoxItem>().Count(item => AutomationProperties.GetName(item) == ui.Text("settings.main_display")) == 1,
                "The localized Main Display choice appears exactly once");
            Check(AutomationProperties.GetName(picker) == ui.Text("settings.display_picker") && AutomationProperties.GetName(fullscreen) == ui.Text("settings.fullscreen"),
                "Display and fullscreen keep localized accessible names");
            Check(picker.SelectedIndex == 0 && !fullscreen.IsChecked.GetValueOrDefault(), "The UI retains the Mac defaults");
            Check(session.Current.DisplaySelection == "automatic" && saves == 0, "Opening settings reads the automatic alias without rewriting it");
            var memory = Find<CheckBox>(window, "settings.position.memory");
            var current = Find<TextBlock>(window, "settings.position.current");
            async Task SetMemory(bool on)
            {
                if (memory.IsChecked != on) ((IToggleProvider)new CheckBoxAutomationPeer(memory).GetPattern(PatternInterface.Toggle)).Toggle();
                await Until(() => session.Current.IslandPositionPerDisplay == on && memory.IsEnabled);
            }
            await SetMemory(false);
            Check(!current.IsVisible, "Several displays without per-display memory have no current-display label");
            await SetMemory(true);
            Check(current.IsVisible && current.Text == ui.Text("appearance.position_display").Replace("%@", main.Name),
                "The card names the primary display while per-display memory is on");
            picker.SelectedIndex = 1;
            await Until(() => session.Current.DisplaySelection == "followPointer" && picker.IsEnabled);
            Check(session.Current.DisplayID == "" && picker.SelectedIndex == 1, "Following leaves the fixed monitor unset");
            picker.SelectedIndex = 3;
            await Until(() => session.Current.DisplayID == left.DevicePath && picker.IsEnabled);
            Check(session.Current.DisplaySelection == "specified" && session.Current.DisplayX == -1920 && session.Current.DisplayName == left.Name, "Selection stores stable identity and fallback position");
            Check(current.Text == ui.Text("appearance.position_display").Replace("%@", left.Name), "The card follows the selected display");
            Check(picker.SelectionBoxItem is string shown && shown == AutomationProperties.GetName((ComboBoxItem)picker.SelectedItem) && shown.StartsWith(left.Name, StringComparison.Ordinal),
                "The closed picker shows the chosen display's name, not an element type");
            ((IToggleProvider)new CheckBoxAutomationPeer(fullscreen).GetPattern(PatternInterface.Toggle)).Toggle();
            await Until(() => session.Current.ShowInFullscreen && fullscreen.IsEnabled);
            reject = true; picker.SelectedIndex = 0;
            await Until(() => !reject && picker.IsEnabled && picker.SelectedIndex == 3);
            Check(session.Current.DisplayID == left.DevicePath && fullscreen.IsChecked == true, "Failed saves restore the acknowledged display and leave fullscreen unchanged");
            string before = JsonSerializer.Serialize(session.Current);
            topology.Set(main); await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            Check(!current.IsVisible, "With one display the current-display label disappears");
            Check(JsonSerializer.Serialize(session.Current) == before && picker.SelectedItem is ComboBoxItem { IsEnabled: false }, "Disconnect retains the selection and shows a disabled saved item");
            Check(Find<TextBlock>(window, "settings.position.display.status").Text == ui.Text("windows.appearance.display_fallback"), "The fallback explanation is localized");
            topology.Set(main, left with { DeviceName = "DISPLAY8" }); await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            Check(picker.SelectedItem is ComboBoxItem { IsEnabled: true } && picker.SelectedIndex == 3
                && Find<TextBlock>(window, "settings.position.display.status").Visibility == Visibility.Collapsed, "Reconnect restores the saved choice without writing preferences");
            picker.SelectedIndex = 1; await Until(() => session.Current.DisplaySelection == "followPointer" && picker.IsEnabled);
            topology.Set(main); await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            Check(picker.SelectedIndex == 1 && session.Current.DisplayID == "" && session.Current.DisplayName == "" && !current.IsVisible,
                "A single display retains Follow Pointer and clears the previous fixed choice");
            topology.Set(main, left);
            picker.SelectedIndex = 0; await Until(() => session.Current.DisplaySelection == "primary" && picker.IsEnabled);
            Check(configurations == 0, "Selection, fullscreen, disconnect and reconnect never reconfigure collectors");
            window.AllowClose = true; window.Close();
            foreach (string alias in new[] { "primary", "automatic" })
            {
                Check(await session.ChangeAsync(p => p with { DisplaySelection = alias }) == PreferencesApplyResult.Applied, "Both stored Main Display aliases remain supported");
                int savedBeforeOpen = saves; string storedBeforeOpen = JsonSerializer.Serialize(session.Current);
                var reopened = new SettingsWindow(ui, session, new Startup(), true, dark, displayTopology: topology) { IsHitTestVisible = false, ShowActivated = false };
                try
                {
                    reopened.Show(); await Dispatcher.Yield(DispatcherPriority.ContextIdle);
                    var reopenedPicker = Find<ComboBox>(reopened, "settings.position.display");
                    Check(reopenedPicker.SelectedIndex == 0 && Find<CheckBox>(reopened, "settings.position.fullscreen").IsChecked == true,
                        "Reopening restores both independent choices");
                    topology.Set(main, left); await Dispatcher.Yield(DispatcherPriority.ContextIdle);
                    Check(reopenedPicker.Items.Count == 4 && reopenedPicker.SelectedIndex == 0 && saves == savedBeforeOpen
                        && JsonSerializer.Serialize(session.Current) == storedBeforeOpen && configurations == 0,
                        "Opening and refreshing topology preserve either stored alias without saving or configuring collectors");
                }
                finally { reopened.AllowClose = true; reopened.Close(); }
            }
            Console.WriteLine("PASS display settings " + language + (dark ? "-dark" : "-light") + ": identity, defaults, rollback, disconnect/reconnect and collector isolation");
        }
        finally { window.AllowClose = true; window.Close(); }
    }
    private static T Find<T>(DependencyObject root, string id) where T : FrameworkElement => SelfAndDescendants(root).OfType<T>().Single(value => AutomationProperties.GetAutomationId(value) == id);
    private static async Task Until(Func<bool> ready)
    { var clock = Stopwatch.StartNew(); while (!ready() && clock.Elapsed.TotalSeconds < PresentationWait.Limit.TotalSeconds) await Task.Delay(20); Check(ready(), "Display settings did not settle"); }
    private static void Check(bool condition, string message) { if (!condition) throw new InvalidOperationException(message); }
    private sealed class Startup : IStartupRegistration { public StartupRegistrationState Read() => new(false, true); public bool Set(bool value) => true; }
}
