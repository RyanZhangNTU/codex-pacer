using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Automation.Peers;
using System.Windows.Automation.Provider;
using System.Windows.Controls;
using System.Windows.Threading;
using CodexPacer.Windows;

internal static class TaskbarSettingsChecks
{
    internal static async Task Run(string language, bool dark)
    {
        const string island = """{ "version":1, "leading":["tps"], "trailing":["warnings"], "quotas":{}, "warnings":["ssh"] }""";
        var savedPlace = new IslandPlacement(IslandEdge.Left, 0, .6);
        var starting = new DesktopPreferences { LastSettingsPane = "position", SettingsLayoutTab = "expandedPanel", DisplayMode = "floating",
            IslandPlacement = savedPlace, IslandHideMode = "idle", IslandExpandMode = "click", CompactBarConfiguration = island, WarningKinds = ["ssh"] };
        await using var engine = new EngineClient();
        await engine.StartAsync(Path.Combine(AppContext.BaseDirectory, "Engine/PacerEngine.exe"), true, language, referenceFixture: true, demoCodexWindows: true);
        await Wait(() => engine.LatestSnapshot?.CompactContext != null, "The reference fixture publishes compact context");
        var noProviders = await NativeCompactBar.Taskbar.ReadAsync(new(), language, []);
        Check(noProviders.Settings is { Quotas.Count: 0 } none && none.Leading.SequenceEqual(["activity"]) && none.Trailing.SequenceEqual(["warnings"]),
            "With no service on, Core's menu bar default keeps the activity badge and warnings without a quota");
        var session = new PreferencesSession(starting, _ => Task.CompletedTask, _ => true, p => PreferencesAcknowledgement.ValidateAsync(engine, p));
        var ui = UiText.For(language == "zh-Hans");
        var registry = new RegistryFixture();
        var window = new SettingsWindow(ui, session, new Startup(), true, dark, engine, taskbarPromotionSource: registry) { IsHitTestVisible = false, ShowActivated = false };
        try
        {
            window.Show(); await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            var cards = Descendants(window).OfType<RadioButton>().Where(card => card.GroupName == "settings.position.modes").ToArray();
            Check(cards.Select(AutomationProperties.GetAutomationId).SequenceEqual(["settings.position.island", "settings.position.free", "settings.position.taskbar"]),
                "Position presents Island, Free Move and Taskbar in order");
            var taskbar = cards[2];
            var display = Find<ComboBox>(window, "settings.position.display");
            var memory = Find<CheckBox>(window, "settings.position.memory");
            var reset = Find<Button>(window, "settings.position.reset");
            var fullscreen = Find<CheckBox>(window, "settings.position.fullscreen");
            var link = Find<Button>(window, "settings.position.taskbar_link");
            var hint = Find<TaskbarPromotionHint>(window, "settings.position.taskbar_hidden");
            Check(display.IsVisible && memory.IsVisible && reset.IsVisible && !link.IsVisible && registry.Signal == null,
                "Island mode shows the position controls and leaves the registry watcher off");
            Check(Find<TextBlock>(window, "settings.subtitle").Text == ui.Text("windows.position_subtitle"), "Position's subtitle names the taskbar");
            ((ISelectionItemProvider)new RadioButtonAutomationPeer(taskbar).GetPattern(PatternInterface.SelectionItem)).Select();
            await Wait(() => session.Current.TaskbarMode && link.IsEnabled, "Selecting Taskbar saves the mode");
            Check(taskbar.IsChecked == true && !display.IsVisible && !memory.IsVisible && !reset.IsVisible && fullscreen.IsVisible && link.IsVisible,
                "Taskbar hides the three position rows and shows its Layout link");
            Check(session.Current.DisplayMode == "floating" && session.Current.IslandPlacement == savedPlace
                && session.Current.IslandHideMode == "idle" && session.Current.IslandExpandMode == "click", "Entering Taskbar preserves the island preferences");
            registry.Set(0);
            await Wait(() => hint.IsVisible, "A hidden notification-area icon shows the promotion hint");
            Check(Find<Button>(window, "settings.position.taskbar_settings").IsVisible, "The hint includes the taskbar settings button");
            registry.Set(1);
            await Wait(() => !hint.IsVisible, "Promoting the icon removes the hint immediately");

            Invoke(link);
            try
            {
                await Wait(() => session.Current.LastSettingsPane == "layout" && session.Current.SelectedLayoutTab == "collapsedBar"
                    && session.Current.TaskbarConfiguration != null && FindOrNull<Button>(window, "compact.component.quotaComponent.toggle")?.IsEnabled == true,
                    "The link opens the Taskbar editor and saves its fresh projection");
            }
            catch (TimeoutException error)
            {
                var toggle = FindOrNull<Button>(window, "compact.component.quotaComponent.toggle");
                throw new TimeoutException(error.Message + $" (pane={session.Current.LastSettingsPane}, tab={session.Current.SelectedLayoutTab}, "
                    + $"saved={session.Current.TaskbarConfiguration != null}, toggle={(toggle == null ? "missing" : toggle.IsEnabled ? "enabled" : "disabled")}, "
                    + $"taskbarFailure={NativeCompactBar.Taskbar.HasFailure}, pending={NativeCompactBar.Taskbar.LastPending}, last={ShellProjection.LastFailure ?? "none"})", error);
            }
            Check(registry.Signal == null, "Leaving Position disposes its registry watcher");
            var tab = Find<RadioButton>(window, "settings.layout.tab.collapsedBar");
            Check(Equals(tab.Content, ui.Text("windows.taskbar")) && tab.IsChecked == true
                && AutomationProperties.GetName(tab) == ui.Text("settings.pane.collapsed")
                && Find<TextBlock>(window, "settings.subtitle").Text == ui.Text("windows.taskbar_layout_subtitle"), "The Layout tab and subtitle describe Taskbar");
            var tiles = Descendants(window).OfType<Button>().Select(AutomationProperties.GetAutomationId)
                .Where(id => id.StartsWith("compact.component.", StringComparison.Ordinal) && id.EndsWith(".toggle", StringComparison.Ordinal)).ToHashSet();
            Check(tiles.SetEquals(["compact.component.activity.toggle", "compact.component.quotaComponent.toggle", "compact.component.warnings.toggle"]),
                "The Taskbar library contains only activity, quota and warnings");
            var before = CompactBarSettings.Read(session.Current.TaskbarConfiguration)!;
            Check(before.Leading.Concat(before.Trailing).Count() == 3 && before.Quotas.Count == 1 && before.Leading.Contains("activity")
                && before.Leading.Concat(before.Trailing).Contains("warnings"), "The editor starts from the filtered Core defaults");
            Check(Descendants(window).OfType<TaskbarIconFace>().Single().Width == 32, "The preview draws the primary icon at twice tray size");
            Invoke(Find<Button>(window, "compact.component.quotaComponent.toggle"));
            await Wait(() => CompactBarSettings.Read(session.Current.TaskbarConfiguration)?.Quotas.Count == 2
                && Descendants(window).OfType<TaskbarIconFace>().Count() == 2, "Adding a quota adds a tray icon");
            Check(session.Current.CompactBarConfiguration == island, "The default projection and editor write preserve the island configuration byte for byte");
            string primary = before.Quotas.Keys.Single();
            window.SelectCompactComponent(primary);
            await Wait(() => FindOrNull<RadioButton>(window, "compact.quota.show.numberOnly")?.IsEnabled == true, "The quota inspector offers its Show choices");
            var numberOnly = Find<RadioButton>(window, "compact.quota.show.numberOnly");
            ((ISelectionItemProvider)new RadioButtonAutomationPeer(numberOnly).GetPattern(PatternInterface.SelectionItem)).Select();
            await Wait(() => CompactBarSettings.Read(session.Current.TaskbarConfiguration)?.Quotas[primary].Show == "numberOnly",
                "The quota inspector saves Number as its Show choice");
            var snapshot = engine.LatestSnapshot!;
            var projected = await NativeCompactBar.Taskbar.ReadAsync(session.Current, language,
                NativeCompactBar.Providers(session.Current, snapshot), snapshot.CompactContext);
            Check(projected.Components.Single(component => component.Id == primary).Quota?.Rings.Length == 0
                && projected.TaskbarRingComponents?.Single(component => component.Id == primary).Quota?.Rings.Length > 0
                && session.Current.CompactBarConfiguration == island, "Tray faces receive rings for number-only quotas without changing either saved layout");

            await window.NavigateAsync("collapseExpand");
            var hide = Find<RadioButton>(window, "settings.collapseExpand.hide.idle");
            var expand = Find<RadioButton>(window, "settings.collapseExpand.expand.click");
            Check(!hide.IsVisible && !expand.IsVisible && Find<CheckBox>(window, "settings.collapseExpand.popups").IsVisible
                && Find<ComboBox>(window, "settings.collapseExpand.retention").IsVisible
                && Find<TextBlock>(window, "settings.subtitle").Text == ui.Text("windows.taskbar_collapse_subtitle")
                && !Descendants(window).OfType<CollapseExpandPreview>().Any(), "Taskbar keeps alerts and retention and removes island interactions from the page");

            string? taskbarLayout = session.Current.TaskbarConfiguration;
            await session.ChangeAsync(p => p with { TaskbarMode = false });
            await window.NavigateAsync("layout", "collapsedBar");
            Check(Equals(Find<RadioButton>(window, "settings.layout.tab.collapsedBar").Content, ui.Text("settings.pane.collapsed"))
                && Find<TextBlock>(window, "settings.subtitle").Text == ui.Text("layout.subtitle")
                && session.Current.TaskbarConfiguration == taskbarLayout, "Leaving Taskbar restores the collapsed-bar tab and keeps the Taskbar layout");
        }
        finally { window.AllowClose = true; window.Close(); }
    }

    private static Task Wait(Func<bool> condition, string message) => PresentationWait.UntilAsync(condition, message);
    private static T? FindOrNull<T>(DependencyObject root, string id) where T : FrameworkElement =>
        Descendants(root).OfType<T>().SingleOrDefault(value => AutomationProperties.GetAutomationId(value) == id);
    private static T Find<T>(DependencyObject root, string id) where T : FrameworkElement =>
        FindOrNull<T>(root, id) ?? throw new InvalidOperationException("Missing control " + id);
    private static void Invoke(Button value) => ((IInvokeProvider)new ButtonAutomationPeer(value).GetPattern(PatternInterface.Invoke)).Invoke();
    private static void Check(bool value, string message) { if (!value) throw new InvalidOperationException(message); }
    private sealed class RegistryFixture : ITrayIconPromotionSource, IDisposable
    {
        private TrayIconRegistryEntry[] entries = [];
        internal Action? Signal;
        internal void Set(int promoted) { entries = [new(Environment.ProcessPath!, TaskbarLayout.PrimaryUid, promoted)]; Signal!(); }
        public IReadOnlyList<TrayIconRegistryEntry> Read() => entries;
        public IDisposable Watch(Action read) { Signal = read; return this; }
        public void Dispose() => Signal = null;
    }
    private sealed class Startup : IStartupRegistration
    {
        public StartupRegistrationState Read() => new(false, true);
        public bool Set(bool enabled) => true;
    }
}
