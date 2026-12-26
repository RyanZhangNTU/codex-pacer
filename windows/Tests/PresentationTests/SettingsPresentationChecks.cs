using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Automation.Peers;
using System.Windows.Automation.Provider;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using CodexPacer.Windows;

internal static partial class SettingsPresentationChecks
{
    internal static async Task Run(string language, bool dark, string output)
    {
        CultureInfo previousCulture = CultureInfo.CurrentUICulture;
        CultureInfo.CurrentUICulture = CultureInfo.GetCultureInfo(language);
        await using var engine = new EngineClient();
        EngineSnapshot? latest = null;
        engine.Snapshot += value => latest = value;
        var saved = new List<DesktopPreferences>(); bool rejectSave = false;
        int configureCalls = 0;
        Task configureAcknowledgement = Task.CompletedTask;
        var session = new PreferencesSession(new(), async value =>
        {
            configureCalls++;
            await engine.SendAsync("configure", value);
            await configureAcknowledgement;
        }, value =>
        {
            if (rejectSave) { rejectSave = false; return false; }
            saved.Add(value); return true;
        });
        var startup = new StartupFixture(); UiText ui = UiText.For(language == "zh-Hans");
        using var topology = new MutableDisplayTopology(new DisplayMonitor(new(1), "qa-main", "QA Main", "DISPLAY1",
            new(0, 0, 1920, 1080), new(0, 0, 1920, 1040), true));
        var window = new SettingsWindow(ui, session, startup, true, dark, engine, displayTopology: topology, historyClient: new HistorySamples(language).Client()) { ShowActivated = false, IsHitTestVisible = false };
        string scenario = language + (dark ? "-dark" : "-light");
        int restartRequests = 0, quitRequests = 0;
        window.RestartRequested += () => restartRequests++; window.QuitRequested += () => quitRequests++;
        try
        {
            await engine.StartAsync(Path.Combine(AppContext.BaseDirectory, "Engine/PacerEngine.exe"), true, language, referenceFixture: true);
            window.Show(); await Dispatcher.Yield(DispatcherPriority.ContextIdle); window.UpdateLayout();
            Check(WindowRendering.Mode(window) == "SoftwareOnly", "Opaque Settings must use software rendering in multi-adapter and virtual-display sessions");
            TypographyChecks.Check(window.FontFamily, FontWeights.Normal);
            Check(Math.Abs(window.ClientContent.ActualWidth - SettingsWindow.DefaultWidth) < 0.5
                && Math.Abs(window.ClientContent.ActualHeight - SettingsWindow.DefaultHeight) < 0.5, "The main window opens at the Mac's default size");
            Check(window.ResizeMode == ResizeMode.CanResize && window.MinWidth >= SettingsWindow.MinimumWidth && window.MinHeight >= SettingsWindow.MinimumHeight,
                "The main window resizes down to the Mac's minimum client size");
            var overview = Find<RadioButton>(window, "settings.pane.overview");
            var firstPages = ((StackPanel)overview.Parent).Children.OfType<RadioButton>().Take(4).ToArray();
            Check(overview.IsChecked == true && firstPages.All(row => row.IsEnabled)
                && firstPages.Select(AutomationProperties.GetAutomationId).SequenceEqual(
                    ["settings.pane.overview", "settings.pane.tasks", "settings.pane.stats", "settings.pane.quota"]),
                "The main window opens on Overview with the four activity pages in Mac order");
            await window.NavigateAsync("whatsNew"); await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            Check(window.Title == ui.Text("menu.settings_title"), "The system window title must use the shared catalog");
            var update = Find<Button>(window, "settings.update.check");
            var automatic = Find<CheckBox>(window, "settings.update.automatic");
            Check(!update.IsEnabled && !automatic.IsEnabled, "The preview cannot expose unimplemented update actions");
            Check(Find<TextBlock>(window, "settings.about.version").Text.Length > 0, "Help & Updates shows the installed version in the sidebar");
            // A check started from Help & Updates reports in its card, as on the Mac.
            Check(window.ShowsUpdatesInline, "Help & Updates takes over update reports while it shows");
            window.InlineUpdate("checking"); Check(Find<TextBlock>(window, "settings.update.status").Text == ui.Text("updates.checking"), "Checking shows in the card");
            window.InlineUpdate("upToDate"); Check(Find<TextBlock>(window, "settings.update.status").Text == ui.Text("main.update.up_to_date"), "An up-to-date result shows in the card");
            window.InlineUpdate("failed"); Check(Find<TextBlock>(window, "settings.update.status").Text == ui.Text("windows.updates.failed")
                && !Find<ProgressBar>(window, "settings.update.progress").IsVisible, "A failure shows in the card without a stale progress bar");
            window.InlineUpdate("offer");
            await window.NavigateAsync("general"); await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            // Opening Help & Updates and returning to General each saved the page.
            int navigationSaves = saved.Count;
            Check(Find<RadioButton>(window, "settings.pane.general").IsEnabled
                && Find<RadioButton>(window, "settings.pane.appearance").IsEnabled
                && Find<RadioButton>(window, "settings.pane.notifications").IsEnabled
                && Find<RadioButton>(window, "settings.pane.remote").IsEnabled, "Implemented settings and connection panes are available");
            var search = Find<TextBox>(window, "settings.search");
            search.Text = ui.Text("main.search.remote").Split(' ')[0]; window.UpdateLayout();
            Check(window.SearchMatches().Contains("remote") && Find<Button>(window, "settings.search.result.remote").IsVisible
                && !Find<RadioButton>(window, "settings.pane.general").IsVisible, "Search lists pages by their shared search words in place of the groups");
            search.Text = ui.Text("main.pane.overview"); window.UpdateLayout();
            Check(window.SearchMatches().Contains("overview"), "Search finds a page by its own title");
            foreach (string activity in new[] { "tasks", "stats", "quota" })
            {
                search.Text = ui.Text("main.search." + activity);
                Check(window.SearchMatches().Contains(activity), "History search words open " + activity);
            }
            foreach (string key in new[] { "history.record", "windows.history.importTitle", "history.keep", "history.remove" })
            {
                search.Text = ui.Text(key);
                Check(window.SearchMatches().Contains("general"), "General indexes " + key);
            }
            search.Text = "␀"; window.UpdateLayout();
            Check(window.SearchMatches().Count == 0 && Find<TextBlock>(window, "settings.search.empty").IsVisible, "Search says when nothing matches");
            search.Clear(); window.UpdateLayout();
            Check(Find<RadioButton>(window, "settings.pane.general").IsVisible && Find<RadioButton>(window, "settings.pane.general").IsChecked == true,
                "Clearing the search restores the grouped pages and keeps the current one");
            var privacy = Find<CheckBox>(window, "settings.hide_projects");
            var login = Find<CheckBox>(window, "settings.startup");
            Check(privacy.ActualWidth == 38 && privacy.ActualHeight == 22 && privacy.IsChecked == false && session.Current.ShowAppButtons,
                "Switch geometry and defaults must match the source preferences");
            string screenshot = Path.Combine(output, "settings-" + scenario + "-general.png");
            window.CapturePreview(screenshot); CheckOpaque(screenshot, window);

            Toggle(login); Check(startup.Enabled && startup.Calls == 1, "Accessible login toggles must reach only the injected startup service");
            foreach (var blocked in new[] { (StartupBlockReason.Disabled, "windows.settings.startup_disabled"),
                (StartupBlockReason.Policy, "windows.settings.startup_policy"), (StartupBlockReason.Unknown, "windows.settings.startup_unknown") })
            {
                startup.BlockReason = blocked.Item1; window.RefreshSystemState();
                var status = Find<TextBlock>(window, "settings.startup.status");
                Check(login.IsChecked == true && status.Text == ui.Text(blocked.Item2) &&
                    new TextBlockAutomationPeer(status).GetName() == status.Text,
                    "A registered but blocked entry must stay requested and expose its actual OS state accessibly");
            }
            var startupSettings = Find<Button>(window, "settings.startup.settings");
            startup.RejectOpen = true; Invoke(startupSettings);
            await Until(() => startup.OpenCalls == 1, "The system settings entry must use the injected launcher");
            Check(Find<TextBlock>(window, "settings.issue").Text == ui.Text("windows.settings.startup_settings_failed") && login.IsChecked == true,
                "Opening Windows Settings can fail without changing the startup choice");
            startup.RejectOpen = false; Invoke(startupSettings);
            await Until(() => startup.OpenCalls == 2, "The system settings entry must remain usable after failure");
            startup.BlockReason = StartupBlockReason.None; window.RefreshSystemState();
            startup.RejectNext = true; Toggle(login);
            Check(startup.Enabled && login.IsChecked == true && startup.Calls == 2, "Rejected startup changes must restore the switch");
            Toggle(privacy);
            await Until(() => session.Current.HideProjects && privacy.IsEnabled, "Accessible privacy changes must await the real engine acknowledgement");
            Check(latest?.Tasks.Count > 0 && latest.Tasks.All(value => value.Title == (language == "en" ? "Local task" : "本地任务")),
                "The settings switch must redact names before they cross the engine protocol");
            // App buttons are one of the Expanded Panel's header buttons, as on the Mac.
            await window.NavigateAsync("layout", "expandedPanel"); await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            await Until(() => Descendants(window).OfType<CheckBox>().Any(value => AutomationProperties.GetAutomationId(value) == "panel.option.action.apps"), "The panel page must load its blocks");
            window.SelectPanelBlock("actions"); await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            var apps = Find<CheckBox>(window, "panel.option.action.apps");
            Check(apps.IsChecked == true, "App buttons default on with the panel's buttons");
            Toggle(apps);
            await Until(() => !session.Current.ShowAppButtons && apps.IsEnabled, "App button choices must commit immediately");
            await window.NavigateAsync("general"); await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            navigationSaves += 2;
            // Returning rebuilt General, so its switches are new controls.
            privacy = Find<CheckBox>(window, "settings.hide_projects"); login = Find<CheckBox>(window, "settings.startup");
            Check(configureCalls == 1, "Host-only choices cannot restart or reconfigure data collectors");

            var picker = Find<ComboBox>(window, "settings.language");
            var pickerPeer = (ComboBoxAutomationPeer)UIElementAutomationPeer.CreatePeerForElement(picker);
            var expand = (IExpandCollapseProvider)pickerPeer.GetPattern(PatternInterface.ExpandCollapse);
            expand.Expand(); await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            Check(picker.IsDropDownOpen, "The custom language selector must expose its native expand pattern");
            Escape(window); Check(window.IsVisible, "Escape belongs to an open selector before the settings window");
            string alternate = language == "en" ? "zh-Hans" : "en";
            var choice = picker.Items.OfType<ComboBoxItem>().Single(item => (string)item.Tag == alternate);
            var choicePeer = pickerPeer.GetChildren().Single(peer => peer.GetName() == (string)choice.Content);
            Check(choicePeer.GetPattern(PatternInterface.SelectionItem) is ISelectionItemProvider, "Language items must expose selection through the real ComboBox accessibility tree");
            ((ISelectionItemProvider)choicePeer.GetPattern(PatternInterface.SelectionItem)).Select();
            await Until(() => session.Current.Language == alternate && picker.IsEnabled, "Accessible language selection must persist without replacing the running UI language");
            expand.Collapse();
            var restart = Find<Button>(window, "settings.restart");
            Check(restart.IsVisible && window.Title == ui.Text("menu.settings_title") && configureCalls == 1,
                "Changing language must offer restart and preserve the current UI and engine language until restart");
            Invoke(restart); await Until(() => restartRequests == 1, "The restart action must reach the application lifecycle owner");

            rejectSave = true; Toggle(privacy);
            await Until(() => configureCalls >= 3 && privacy.IsEnabled, "A failed disk write must finish its engine rollback");
            Check(session.Current.HideProjects && privacy.IsChecked == true && latest!.Tasks.All(value => value.Title == (language == "en" ? "Local task" : "本地任务"))
                && saved.Count == navigationSaves + 3, "A failed save must leave both visible privacy state and persisted choices at their previous values");
            Select(Find<RadioButton>(window, "settings.pane.appearance"));
            await Until(() => session.Current.LastSettingsPane == "appearance" && Find<RadioButton>(window, "appearance.style.classic").IsEnabled,
                "Appearance opens its material choices");
            Check(Find<RadioButton>(window, "appearance.style.liquidGlass").IsEnabled == (Environment.OSVersion.Version.Build >= 22621),
                "Glass availability follows the OS minimum");
            Check(!Descendants(window).OfType<FrameworkElement>().Any(value => AutomationProperties.GetAutomationId(value).StartsWith("settings.position.")),
                "Appearance contains no position controls");
            var solidSurface = Find<RadioButton>(window, "appearance.style.classic");
            Select(solidSurface); await Until(() => session.Current.IslandAppearance == "classic" && solidSurface.IsEnabled,
                "Classic surface selection persists through its accessible radio control");
            Check(configureCalls == 3 && Find<TextBlock>(window, "appearance.status").Text == ui.Text("windows.appearance.surface_classic"),
                "Surface selection shows its effective state without reconfiguring collectors");
            if (Environment.OSVersion.Version.Build >= 22621)
            {
                var glassSurface = Find<RadioButton>(window, "appearance.style.liquidGlass");
                Select(glassSurface); await Until(() => session.Current.IslandAppearance == "liquidGlass" && glassSurface.IsEnabled,
                    "Liquid Glass can be restored through the same preference");
                rejectSave = true; Select(solidSurface);
                await Until(() => glassSurface.IsChecked == true && glassSurface.IsEnabled, "A failed surface save restores the acknowledged choice");
            }
            string appearanceImage = Path.Combine(output, "settings-" + scenario + "-appearance.png");
            window.CapturePreview(appearanceImage); CheckOpaque(appearanceImage, window);
            // The quota style moved to the Expanded Panel's quota blocks, as on the Mac.
            await window.NavigateAsync("layout", "expandedPanel"); await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            await Until(() => Descendants(window).OfType<RadioButton>().Any(value => AutomationProperties.GetAutomationId(value) == "panel.option.codex.style.classic"), "The panel page must load its quota blocks");
            window.SelectPanelBlock("codex"); await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            var classic = Find<RadioButton>(window, "panel.option.codex.style.classic");
            Check(classic.IsEnabled, "The classic quota style must be available through the original segmented choice");
            Select(classic); await Until(() => session.Current.ExpandedQuotaStyle == "classic" && classic.IsEnabled,
                "Classic selection must save immediately without reconfiguring data sources");
            Check(configureCalls == 3, "The quota style belongs only to the desktop presentation");
            rejectSave = true; Select(Find<RadioButton>(window, "panel.option.codex.style.split"));
            await Until(() => classic.IsChecked == true && classic.IsEnabled, "A failed quota-style save must restore the acknowledged selection");
            Select(Find<RadioButton>(window, "panel.option.codex.style.split"));
            await Until(() => session.Current.ExpandedQuotaStyle == "split", "Split Ring must remain selectable after rollback");
            await window.NavigateAsync("position"); await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            var scroller = Find<ScrollViewer>(window, "settings.content");
            Check(Find<ComboBox>(window, "settings.position.display").IsEnabled && Find<CheckBox>(window, "settings.position.fullscreen").IsEnabled,
                "Position offers display selection and fullscreen visibility");
            var scrolling = (IScrollProvider)new ScrollViewerAutomationPeer(scroller).GetPattern(PatternInterface.Scroll);
            if (scrolling.VerticallyScrollable) scrolling.SetScrollPercent(ScrollPatternIdentifiers.NoScroll, 100);
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            var fullscreen = Find<CheckBox>(window, "settings.position.fullscreen");
            Check(fullscreen.TranslatePoint(new Point(0, fullscreen.ActualHeight), window.ClientContent).Y <= SettingsWindow.DefaultHeight + 0.01,
                "The overlay scroller must make the bottom setting reachable without narrowing the cards");
            if (scrolling.VerticallyScrollable) scrolling.SetScrollPercent(ScrollPatternIdentifiers.NoScroll, 0);
            Select(Find<RadioButton>(window, "settings.position.island"));
            await Until(() => session.Current.DisplayMode == "notch", "The attached choice must save immediately");
            var resetPosition = Find<Button>(window, "settings.position.reset");
            Check(!resetPosition.IsVisible, "Attached mode hides the free-position reset");
            rejectSave = true; Select(Find<RadioButton>(window, "settings.position.free"));
            await Until(() => Find<RadioButton>(window, "settings.position.island").IsChecked == true && !rejectSave,
                "A failed mode write restores the selected appearance");
            Select(Find<RadioButton>(window, "settings.position.free"));
            // At the untouched center there is nothing to return to, so the reset waits, as on the Mac.
            await Until(() => session.Current.DisplayMode == "floating" && resetPosition.IsVisible && !resetPosition.IsEnabled,
                "Free Move starts at the untouched center with nothing to reset");
            Check(!session.Current.HasChosenPosition && session.Current.IslandPlacement == null,
                "Toggling modes does not invent a position");
            var placement = new IslandPlacement(IslandEdge.Right, 1, .62);
            await session.ChangeAsync(p => p with { IslandPlacement = placement });
            await Until(() => resetPosition.IsEnabled, "A saved placement offers the reset");
            rejectSave = true; Invoke(resetPosition);
            await Until(() => !rejectSave && resetPosition.IsEnabled, "A failed position reset must settle");
            Check(session.Current.IslandPlacement == placement, "A failed reset retains the last saved placement");
            Invoke(resetPosition);
            await Until(() => session.Current.IslandPlacement == null && !resetPosition.IsEnabled, "Reset returns to the untouched center");
            Check(session.Current.Position == "center" && configureCalls == 3,
                "Appearance choices and navigation cannot restart data collectors");
            Select(Find<RadioButton>(window, "settings.pane.remote"));
            await Until(() => session.Current.LastSettingsPane == "remote" && Descendants(window).OfType<FrameworkElement>().Any(value =>
                AutomationProperties.GetAutomationId(value) == "settings.connections.summary"), "Connections opens with its live summary");
            // SSH monitoring moved to Remote's SSH card, as on the Mac.
            var remoteSSH = Find<CheckBox>(window, "settings.connections.ssh");
            Check(remoteSSH.IsChecked == true, "SSH monitoring uses the shared default");
            const string demoHost = "remote-ssh-discovered:demo", hostToggle = "settings.connections.monitor." + demoHost;
            var hostSwitch = Find<CheckBox>(window, hostToggle);
            Check(hostSwitch.IsChecked == true && AutomationProperties.GetName(hostSwitch).Contains("SSH"),
                "The host switch defaults on and is named for the host");
            var original = latest!;
            var page = original.Connections!;
            var host = page.Hosts.Single(value => value.Id == demoHost);
            var problem = ui.Text("connections.host.codex_signed_out");
            var modules = host.Modules.Select(module => module with { RetrySetup = module.Provider == "claude" }).ToList();
            if (!modules.Any(module => module.RetrySetup))
                modules.Add(new("claude:" + demoHost, demoHost, "claude", "connected", "connected", "success", "", 0, true, false));
            var blockedHost = host with { DelegationProblem = problem, Modules = modules };
            window.RefreshConnections(original with { Connections = page with { Hosts = [blockedHost] },
                ClaudeRemoteSetups = [new(demoHost, "test", true, false, true, null, null)] });
            Check(Descendants(window).OfType<TextBlock>().Count(label => label.Text == problem) == 1 &&
                Find<Button>(window, "settings.connections.setup." + demoHost).IsEnabled, "One host note uses the existing setup Retry");
            window.RefreshConnections(original);
            Check(!Descendants(window).OfType<TextBlock>().Any(label => label.Text == problem), "A healthy host clears the note");
            hostSwitch = Find<CheckBox>(window, hostToggle);
            Toggle(hostSwitch);
            await Until(() => session.Current.SshHostsOff.Contains(demoHost) && Find<CheckBox>(window, hostToggle) is { IsChecked: false, IsEnabled: true }
                && Descendants(window).OfType<TextBlock>().Any(label => label.Text == ui.Text("connections.host.not_monitored")),
                "Turning the host off keeps its row with a plain status");
            Toggle(Find<CheckBox>(window, hostToggle));
            await Until(() => !session.Current.SshHostsOff.Contains(demoHost) && Find<CheckBox>(window, hostToggle) is { IsChecked: true, IsEnabled: true },
                "The host can resume without changing the master switch");
            Toggle(remoteSSH); await Until(() => !session.Current.MonitorSSH && remoteSSH.IsEnabled, "The SSH switch awaits engine acknowledgement");
            Toggle(remoteSSH); await Until(() => session.Current.MonitorSSH && remoteSSH.IsEnabled, "SSH monitoring can be enabled again");
            string connectionsImage = Path.Combine(output, "settings-" + scenario + "-connections.png");
            window.CapturePreview(connectionsImage); CheckOpaque(connectionsImage, window);
            await CheckCategories(window, session, ui, engine, scenario, output);
            await window.NavigateAsync("layout", "expandedPanel");
            window.SelectPanelBlock("tasks");
            await Until(() => Descendants(window).OfType<CheckBox>().Any(value => AutomationProperties.GetAutomationId(value) == "panel.option.showContextLevel"
                && value is { IsVisible: true, IsEnabled: true, IsChecked: true }), "The tasks inspector shows Context usage enabled");
            await CheckExpandedPanelTabSwitch(window, session, scenario);
            var context = Find<CheckBox>(window, "panel.option.showContextLevel");
            var savedOptions = session.Current.ExpandedPanelOptions;
            var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            configureAcknowledgement = release.Task;
            try
            {
                Toggle(context);
                await Until(() => latest?.ExpandedPanel?.Options.ShowContextLevel == false, "Core publishes the context edit while its save is pending");
                Check(session.Current.ExpandedPanelOptions == savedOptions && !context.IsEnabled && context.IsChecked == false,
                    "A snapshot during the save must leave the context switch where the user set it");
            }
            finally { release.TrySetResult(); }
            await Until(() => session.Current.ExpandedPanelOptions != savedOptions && context.IsEnabled && context.IsChecked == false,
                "The saved context switch becomes editable again");
            Select(Find<RadioButton>(window, "settings.pane.position"));
            await Until(() => session.Current.LastSettingsPane == "position", "Position can be reopened after Connections");
            Invoke(Find<Button>(window, "settings.quit")); await Until(() => quitRequests == 1, "Quit must use the application lifecycle callback");
            Escape(window); Check(!window.IsVisible, "Escape must close a settled settings window");
            var reopened = new SettingsWindow(ui, session, startup, true, dark) { ShowActivated = false, IsHitTestVisible = false };
            try
            {
                reopened.Show(); await Dispatcher.Yield(DispatcherPriority.ContextIdle);
                Check(Find<RadioButton>(reopened, "settings.pane.position").IsChecked == true
                    && Find<RadioButton>(reopened, "settings.position.free").IsChecked == true,
                    "Reopening settings must restore the last pane and position");
            }
            finally { reopened.AllowClose = true; reopened.Close(); }
            Console.WriteLine("PASS settings " + scenario + ": General/Appearance bounds, captures, UI Automation, position rules, rollback and lifecycle actions");
        }
        catch
        {
            try { window.CapturePreview(Path.Combine(output, "failed-settings-" + scenario + ".png")); }
            catch (Exception error) { Console.WriteLine("Settings diagnostic capture unavailable: " + error.Message); }
            throw;
        }
        finally { window.AllowClose = true; window.Close(); CultureInfo.CurrentUICulture = previousCulture; }
    }

    private static async Task CheckExpandedPanelTabSwitch(SettingsWindow window, PreferencesSession session, string scenario)
    {
        var page = Find<ScrollViewer>(window, "settings.content");
        window.UpdateLayout();
        double settledHeight = page.ExtentHeight;
        var scrollInfo = (IScrollInfo)page.Template.FindName("PART_ScrollContentPresenter", page);

        (Border? Editor, int Inspectors, FrameworkElement[] Options) ReadLayout()
        {
            var elements = Descendants(page).OfType<FrameworkElement>().ToArray();
            var editor = elements.OfType<Border>().SingleOrDefault(border => AutomationProperties.GetAutomationId(border) == "panel.editor");
            var notice = elements.OfType<TextBlock>().SingleOrDefault(label => AutomationProperties.GetAutomationId(label) == "panel.inspector.notice");
            // The notice and the per-block stacks share the inspector body.
            int inspectors = notice?.Parent is Border { Parent: StackPanel body }
                ? body.Children.OfType<StackPanel>().Count(panel => panel.IsVisible) : 0;
            var options = elements.Where(element => element.IsVisible
                && AutomationProperties.GetAutomationId(element).StartsWith("panel.option.", StringComparison.Ordinal)).ToArray();
            return (editor, inspectors, options);
        }
        string DescribeLayout(DesktopPreferences preferences, Border? editor, int inspectors, FrameworkElement[] options)
        {
            var states = options.Select(option => $"{AutomationProperties.GetAutomationId(option)} (IsEnabled={option.IsEnabled})");
            return $"LastSettingsPane={preferences.LastSettingsPane}, SelectedLayoutTab={preferences.SelectedLayoutTab}, "
                + $"panel.editor={editor != null}, outline populated={editor?.Child is StackPanel { Children.Count: > 0 }}, "
                + $"visible inspector panels={inspectors}, visible panel.option ids=[{string.Join(", ", states)}], "
                + $"ExtentHeight={page.ExtentHeight:F1}, measured extent={scrollInfo.ExtentHeight:F1} DIPs";
        }
        var taskOptions = ReadLayout().Options.Select(AutomationProperties.GetAutomationId).ToArray();
        bool ShowsTaskOptions(FrameworkElement[] options)
            => options.Select(AutomationProperties.GetAutomationId).SequenceEqual(taskOptions);
        static bool HasSavedContextSwitch(FrameworkElement[] options)
            => options.OfType<CheckBox>().Any(check => AutomationProperties.GetAutomationId(check) == "panel.option.showContextLevel" && check.IsChecked == true);

        await window.NavigateAsync("layout", "collapsedBar");

        var previous = session.Current;
        int tabSaves = 0;
        var changes = new List<string>();
        var layoutObserved = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        string? firstPopulatedLayout = null, lastLayout = null, violation = null;
        string ChangedEvents() => $"Changed events [{string.Join(" | ", changes)}]";
        string Diagnostics() => $"Expected task options [{string.Join(", ", taskOptions)}] and height {settledHeight:F1} DIPs. "
            + $"{ChangedEvents()}. First populated layout [{firstPopulatedLayout ?? "none"}]. Last layout [{lastLayout ?? "none"}].";

        void ObserveLayout(object? sender, EventArgs args)
        {
            if (tabSaves == 0 || violation != null) return;
            var (editor, inspectors, options) = ReadLayout();
            lastLayout = DescribeLayout(session.Current, editor, inspectors, options);
            bool populated = editor?.Child is StackPanel { Children.Count: > 0 };
            bool showsTaskOptions = ShowsTaskOptions(options);
            if (inspectors > 1 || (options.Length > 0 && (editor == null || !showsTaskOptions)))
                violation = "A layout pass showed content outside the selected task inspector.";
            if (populated && firstPopulatedLayout == null)
            {
                firstPopulatedLayout = lastLayout;
                if (inspectors != 1 || !showsTaskOptions || !HasSavedContextSwitch(options))
                    violation ??= "The first populated layout must show the selected task inspector and its saved context switch.";
                // Read the measured extent before the ScrollViewer publishes it.
                if (Math.Abs(scrollInfo.ExtentHeight - settledHeight) > 1)
                    violation ??= "The first populated layout must measure the settled height.";
            }
            if (populated || violation != null) layoutObserved.TrySetResult();
        }

        void ObserveTabSave(DesktopPreferences preferences)
        {
            var before = previous;
            previous = preferences;
            // Match the tab transition even if another save finishes first.
            bool switchedTab = before.SelectedLayoutTab == "collapsedBar" && preferences.SelectedLayoutTab == "expandedPanel"
                && preferences == (before with { LastSettingsPane = "layout", SettingsLayoutTab = "expandedPanel" });
            if (switchedTab)
            {
                tabSaves++;
                window.UpdateLayout();
            }
            var (editor, inspectors, options) = ReadLayout();
            string layout = DescribeLayout(preferences, editor, inspectors, options);
            if (!switchedTab)
            {
                var fields = typeof(DesktopPreferences).GetProperties()
                    .Where(property => !Equals(property.GetValue(before), property.GetValue(preferences)))
                    .Select(property => property.Name);
                changes.Add($"{layout}, changed preferences=[{string.Join(", ", fields)}]");
                return;
            }

            changes.Add(layout);
            // A cache miss can leave only the loading placeholder during the save.
            bool valid = editor == null ? inspectors == 0 && options.Length == 0
                : editor.Child is StackPanel { IsEnabled: false, Children.Count: > 0 } && inspectors == 1
                    && ShowsTaskOptions(options) && options.All(option => !option.IsEnabled) && HasSavedContextSwitch(options);
            if (!valid)
            {
                violation ??= "During the tab save, the page must show either the placeholder or only the disabled task inspector with its saved context switch.";
                layoutObserved.TrySetResult();
            }
        }

        page.LayoutUpdated += ObserveLayout;
        session.Changed += ObserveTabSave;
        try
        {
            await window.NavigateAsync("layout", "expandedPanel");
            Check(tabSaves == 1, $"Expected one Expanded panel tab save, observed {tabSaves}. {Diagnostics()}");
            try { await layoutObserved.Task.WaitAsync(PresentationWait.Limit); }
            catch (TimeoutException error)
            {
                throw new TimeoutException($"The Expanded panel outline did not populate. {Diagnostics()}", error);
            }
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            Check(tabSaves == 1, $"Expected one Expanded panel tab save, observed {tabSaves}. {Diagnostics()}");
            if (violation != null) throw new InvalidOperationException($"{violation} {Diagnostics()}");
            var (editor, inspectors, options) = ReadLayout();
            Check(Math.Abs(page.ExtentHeight - settledHeight) <= 1 && editor?.Child is StackPanel { Children.Count: > 0 }
                && inspectors == 1 && ShowsTaskOptions(options),
                "The Expanded panel must settle at the selected task inspector's height. "
                + $"Settled layout [{DescribeLayout(session.Current, editor, inspectors, options)}]. {Diagnostics()}");
        }
        finally
        {
            session.Changed -= ObserveTabSave;
            page.LayoutUpdated -= ObserveLayout;
        }
        if (changes.Count > tabSaves) Console.WriteLine($"Additional saves during Expanded panel navigation ({scenario}). {ChangedEvents()}");
    }

    private static T Find<T>(DependencyObject root, string id) where T : FrameworkElement
        => Descendants(root).OfType<T>().Single(value => AutomationProperties.GetAutomationId(value) == id);
    private static void Toggle(CheckBox check) => ((IToggleProvider)new CheckBoxAutomationPeer(check).GetPattern(PatternInterface.Toggle)).Toggle();
    private static void Select(RadioButton choice) => ((ISelectionItemProvider)new RadioButtonAutomationPeer(choice).GetPattern(PatternInterface.SelectionItem)).Select();
    private static void Invoke(Button button) => ((IInvokeProvider)new ButtonAutomationPeer(button).GetPattern(PatternInterface.Invoke)).Invoke();
    private static void Escape(Window window) => window.RaiseEvent(new KeyEventArgs(Keyboard.PrimaryDevice, PresentationSource.FromVisual(window), Environment.TickCount, Key.Escape) { RoutedEvent = Keyboard.KeyDownEvent });
    private static void CheckOpaque(string path, SettingsWindow window)
    {
        Check(File.Exists(path) && new FileInfo(path).Length > 0, "The demo export must contain an image");
        Check(window.Background is SolidColorBrush brush && brush.Color.A == 255,
            "The actual settings surface must remain opaque");
    }
    private static async Task Until(Func<bool> condition, string message)
    {
        var clock = Stopwatch.StartNew(); while (!condition() && clock.Elapsed < PresentationWait.Limit) await Task.Delay(25);
        Check(condition(), message); await Dispatcher.Yield(DispatcherPriority.ContextIdle);
    }
    private static void Check(bool value, string message) { if (!value) throw new InvalidOperationException(message); }
    private sealed class StartupFixture : IStartupRegistration
    {
        internal bool Enabled, RejectNext, RejectOpen; internal int Calls, OpenCalls;
        internal StartupBlockReason BlockReason;
        public StartupRegistrationState Read() => new(Enabled, true, BlockReason);
        public bool Set(bool value) { Calls++; if (RejectNext) { RejectNext = false; return false; } Enabled = value; return true; }
        public bool OpenSettings() { OpenCalls++; return !RejectOpen; }
    }
}
