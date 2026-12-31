using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net.NetworkInformation;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using Microsoft.Win32;
using Forms = System.Windows.Forms;

namespace CodexPacer.Windows;

public partial class App : Application
{
    private Mutex? instance;
    private WindowsInstanceActivation? instanceActivation;
    private EngineClient? engine;
    private DeepSeekConnectionCoordinator? webConnection;
    private ClaudeConnectionCoordinator? claudeConnection;
    private HarnessAccounts? harnessAccounts;
    internal TrayIcons? Tray { get; private set; }
    private IslandWindow? island;
    private bool quitting, sleeping;
    private DesktopPreferences preferences = new();
    private PreferencesStore? preferencesStore;
    private PreferencesSession? settingsSession;
    private NotificationSession? notifications;
    private NotificationActions? notificationActions;
    private readonly CancellationTokenSource notificationLifetime = new();
    private SettingsWindow? settings;
    private IStartupRegistration? startupRegistration;
    private UiText? ui;
    private bool demo;
    private string? demoAlert;
    private bool demoAlertHold;
    private bool demoAlertSound;
    private bool demoSubagents, demoUSD, demoCodexWindows, demoAntigravity, demoAntigravityGuide;
    private readonly HashSet<string> shownProgressApprovals = new(StringComparer.Ordinal);
    private readonly HashSet<string> shownMissedConversations = new(StringComparer.Ordinal);
    private string? demoPreferencesFile;
    private Guid? demoPreferencesScope;
    private bool? demoDark;
    private string engineExecutable = "";
    private readonly TaskCompletionSource engineReady = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private long engineReadyTicks;
    private bool restarting;
    private int pendingPowerChanges;
    private EngineKernelWatchdog? kernelWatchdog;
    private readonly Stopwatch kernelClock = new();
    private System.Windows.Threading.DispatcherTimer? kernelTimer;
    [DllImport("kernel32.dll")]
    private static extern long GetTickCount64();

    protected override async void OnStartup(StartupEventArgs e)
    {
        if (Environment.GetEnvironmentVariable(PresentationTestDisplay.EnvironmentKey) is string display && e.Args.Contains("--reference-fixture"))
        {
            try { PresentationTestDisplay.Start(display); }
            catch (Exception error) { Console.Error.WriteLine(error.Message); Shutdown(1); return; }
            Exit += (_, args) => args.ApplicationExitCode = PresentationTestDisplay.Current!.ExitCode(args.ApplicationExitCode);
        }
        base.OnStartup(e);
        if (!WindowsPlatformPolicy.Supports(Environment.OSVersion.Version.Major, Environment.OSVersion.Version.Build))
        {
            MessageBox.Show(UiText.For(CultureInfo.CurrentUICulture.TwoLetterISOLanguageName == "zh").Text("windows.platform.unsupported"), "Codex Pacer");
            Shutdown(1); return;
        }
        if (e.Args is ["--uninstall-notifications"])
        {
            try { _ = WindowsInstallationIdentity.ForApp(AppContext.BaseDirectory); Shutdown(await WindowsNotificationCleanup.UninstallAsync() ? 0 : 1); }
            catch { Shutdown(1); }
            return;
        }
        if (e.Args is ["--qa-register-notifications"])
        {
            try
            {
                var identity = WindowsInstallationIdentity.ForApp(AppContext.BaseDirectory);
                if (identity.QaScope == null) { Shutdown(2); return; }
                using var probe = new WindowsSystemNotifications(Path.Combine(AppContext.BaseDirectory, "Assets/Pacer.ico"), identity.DisplayName, suppressDisplay: true);
                var availability = await probe.EnableAsync().WaitAsync(TimeSpan.FromSeconds(10));
                Shutdown(availability is NotificationAvailability.Failed or NotificationAvailability.Unsupported ? 1 : 0);
            }
            catch { Shutdown(1); }
            return;
        }
        demoAntigravity = e.Args.Contains("--demo-antigravity");
        demoAntigravityGuide = e.Args.Contains("--demo-antigravity-guide");
        demo = demoAntigravity || demoAntigravityGuide || e.Args.Contains("--demo");
        demoSubagents = demo && e.Args.Contains("--demo-subagents");
        demoUSD = demo && e.Args.Contains("--demo-usd");
        demoCodexWindows = demo && e.Args.Contains("--demo-codex-windows");
        int alertIndex = Array.IndexOf(e.Args, "--demo-alert");
        if (demo && alertIndex >= 0 && alertIndex + 1 < e.Args.Length &&
            e.Args[alertIndex + 1] is "completed" or "interrupted" or "approval" or "many") demoAlert = e.Args[alertIndex + 1];
        demoAlertHold = demoAlert != null && e.Args.Contains("--demo-alert-hold");
        demoAlertSound = demo && e.Args.Contains("--demo-alert-sound");
        int themeIndex = Array.IndexOf(e.Args, "--theme");
        if (themeIndex >= 0)
        {
            if (!demo || themeIndex + 1 >= e.Args.Length || e.Args[themeIndex + 1] is not ("light" or "dark"))
                throw new ArgumentException("Theme previews require demo mode and light or dark.");
            demoDark = e.Args[themeIndex + 1] == "dark";
        }

        int restartIndex = Array.IndexOf(e.Args, "--restart-from");
        if (restartIndex >= 0)
        {
            if (restartIndex + 1 >= e.Args.Length || !int.TryParse(e.Args[restartIndex + 1], out int parent) || parent <= 0 || parent == Environment.ProcessId)
                throw new ArgumentException("Invalid relaunch process.");
            try
            {
                using var previous = Process.GetProcessById(parent);
                await previous.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(30));
            }
            catch (ArgumentException) { /* The previous app already exited. */ }
            catch (TimeoutException) { Shutdown(); return; }
        }
        bool referenceFixture = e.Args.Contains("--reference-fixture");
        if (referenceFixture && !demo) throw new ArgumentException("Reference fixtures require demo mode.");
        bool kernelTimeFixture = referenceFixture && e.Args.Contains("--kernel-time-fixture");
        string? historyFixture = null;
        int historyIndex = Array.IndexOf(e.Args, "--history-fixture");
        if (historyIndex >= 0)
        {
            // The engine refuses a folder inside a real agent home or Pacer's own data.
            if (!referenceFixture || historyIndex + 1 >= e.Args.Length || !Path.IsPathFullyQualified(e.Args[historyIndex + 1]))
                throw new ArgumentException("A History fixture requires reference inputs and an absolute folder.");
            historyFixture = e.Args[historyIndex + 1];
        }
        // Bitmap-only reference exports cannot sample another native HWND.
        // Material acceptance uses protected desktop captures in BackdropTests.
        if (referenceFixture) preferences = preferences with { IslandAppearance = "classic" };
        int quotaStyleIndex = Array.IndexOf(e.Args, "--expanded-quota-style");
        if (quotaStyleIndex >= 0)
        {
            if (!demo || quotaStyleIndex + 1 >= e.Args.Length || e.Args[quotaStyleIndex + 1] is not ("split" or "classic"))
                throw new ArgumentException("Quota style fixtures require demo mode and a supported style.");
            preferences = preferences with { ExpandedQuotaStyle = e.Args[quotaStyleIndex + 1] };
        }
        int providersIndex = Array.IndexOf(e.Args, "--demo-providers");
        if (providersIndex >= 0)
        {
            if (!demo || providersIndex + 1 >= e.Args.Length) throw new ArgumentException("Provider fixtures require demo mode.");
            string[] known = ["codex", "claude", "deepseek", "workbuddy", "workbuddy-ai", "antigravity", "opencode"];
            string[] providers = e.Args[providersIndex + 1] == "all" ? ["codex", "claude", "deepseek"] : e.Args[providersIndex + 1].Split(',');
            if (providers.Length < 1 || providers.Length > known.Length || providers.Distinct().Count() != providers.Length || providers.Any(value => !known.Contains(value)))
                throw new ArgumentException("Unknown demo providers.");
            preferences = preferences with { ProviderModes = known.ToDictionary(provider => provider, provider => providers.Contains(provider) ? "enabled" : "disabled") };
        }
        string[] positions = ["center", "topLeft", "bottomLeft", "topRight", "bottomRight"];
        int position = 0, positionIndex = Array.IndexOf(e.Args, "--position");
        if (positionIndex >= 0)
        {
            position = positionIndex + 1 < e.Args.Length ? Array.IndexOf(positions, e.Args[positionIndex + 1]) : -1;
            if (position < 0) throw new ArgumentException("Unknown island position.");
        }
        int stage = 0, stageIndex = Array.IndexOf(e.Args, "--stage");
        const int lastStage = 4;
        if (stageIndex >= 0 && (!demo || stageIndex + 1 >= e.Args.Length || !int.TryParse(e.Args[stageIndex + 1], out stage) || stage < 0 || stage > lastStage))
            throw new ArgumentException($"Demo stage must be between 0 and {lastStage}.");
        int capture = Array.IndexOf(e.Args, "--capture-preview");
        bool captureSettings = e.Args.Contains("--settings-preview");
        if (captureSettings && (!demo || capture < 0)) throw new ArgumentException("Settings capture requires a demo preview destination.");
        int paneIndex = Array.IndexOf(e.Args, "--settings-pane");
        if (paneIndex >= 0)
        {
            if (!demo || !captureSettings || paneIndex + 1 >= e.Args.Length || e.Args[paneIndex + 1] is not ("overview" or "history" or "tasks" or "stats" or "quota" or "general" or "appearance" or "appearance.position" or "position" or "showExpand" or "collapseExpand" or "layout" or "collapsed" or "collapsedBar" or "expandedPanel" or "codex" or "claude" or "deepseek" or "modules" or "harness.workbuddy" or "harness.workbuddy-ai" or "harness.antigravity" or "notifications" or "reminders" or "remote" or "about" or "support"))
                throw new ArgumentException("Settings pane fixtures require a supported demo preview.");
        }
        if (capture >= 0 && (!demo || capture + 1 >= e.Args.Length || !Path.IsPathFullyQualified(e.Args[capture + 1])))
            throw new ArgumentException("Preview capture requires demo mode and an absolute output path.");
        Guid? activationQa = null;
        int activationQaIndex = Array.IndexOf(e.Args, "--activation-qa");
        if (activationQaIndex >= 0)
        {
            if (!demo || !referenceFixture || activationQaIndex + 1 >= e.Args.Length || !Guid.TryParse(e.Args[activationQaIndex + 1], out var scope))
                throw new ArgumentException("Instance fixtures require demo mode, reference inputs and a unique scope.");
            activationQa = scope;
        }
        if (e.Args.Contains("--hide-before-activation") && activationQa == null) throw new ArgumentException("Hidden activation fixtures require an isolated demo scope.");
        int activationStartupDelay = 0, activationDelayIndex = Array.IndexOf(e.Args, "--activation-startup-delay");
        if (activationDelayIndex >= 0 && (activationQa == null || capture < 0 || activationDelayIndex + 1 >= e.Args.Length ||
            !int.TryParse(e.Args[activationDelayIndex + 1], out activationStartupDelay) || activationStartupDelay is < 0 or > 5000))
            throw new ArgumentException("Startup delays require an isolated first-instance capture and at most five seconds.");
        string instanceName = "Local\\CodexPacer.Windows" + (activationQa is Guid fixtureScope ? ".QA." + fixtureScope.ToString("N") : capture >= 0 ? ".Preview." + Environment.ProcessId : "");
        instance = new Mutex(true, instanceName, out bool created);
        if (!created)
        {
            if (e.Args.Contains("----AppNotificationActivated:"))
            {
                // COM can race the first process's HWND/registration. Let the
                // SDK deliver its opaque ref, then forward it for validation.
                using var pendingNotification = new WindowsSystemNotifications(Path.Combine(AppContext.BaseDirectory, "Assets/Pacer.ico"));
                var forwarded = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
                pendingNotification.Activated += arguments => forwarded.TrySetResult(WindowsInstanceActivation.TryActivateNotification(arguments));
                await pendingNotification.EnableAsync();
                bool delivered = false;
                try { delivered = await forwarded.Task.WaitAsync(TimeSpan.FromSeconds(10)); } catch (TimeoutException) { }
                instance.Dispose(); Shutdown(delivered ? 0 : 1); return;
            }
            bool sent = WindowsInstanceActivation.TryActivate(e.Args.Contains("--settings") ? InstanceAction.Settings : InstanceAction.Show, activationQa);
            if (!sent && activationQa == null)
                MessageBox.Show(UiText.For(CultureInfo.CurrentUICulture.TwoLetterISOLanguageName == "zh").Text("windows.instance.already_running"), "Codex Pacer", MessageBoxButton.OK, MessageBoxImage.Information);
            instance.Dispose(); Shutdown(sent ? 0 : 1); return;
        }
        if (activationStartupDelay > 0) await Task.Delay(activationStartupDelay);
        var activationForCapture = new TaskCompletionSource<InstanceAction>(TaskCreationOptions.RunContinuationsAsynchronously);
        bool preferencesUnavailable = false;
        int preferencesQaIndex = Array.IndexOf(e.Args, "--demo-preferences");
        if (preferencesQaIndex >= 0)
        {
            if (!demo || !referenceFixture || (activationQa == null && capture < 0) || preferencesQaIndex + 1 >= e.Args.Length
                || !Path.IsPathFullyQualified(e.Args[preferencesQaIndex + 1])) throw new ArgumentException("Persistent demo preferences require an isolated reference fixture.");
            demoPreferencesFile = Path.GetFullPath(e.Args[preferencesQaIndex + 1]);
            if (string.Equals(demoPreferencesFile, PreferencesStore.DefaultFile, StringComparison.OrdinalIgnoreCase))
                throw new ArgumentException("A demo cannot use production preferences.");
            demoPreferencesScope = activationQa;
        }
        if (!demo || demoPreferencesFile != null)
        {
            preferencesStore = new PreferencesStore(demoPreferencesFile);
            (preferences, preferencesUnavailable) = preferencesStore.Load(migrateOptIns: !demo);
            if (positionIndex < 0) position = Array.IndexOf(positions, preferences.Position);
        }
        if (paneIndex >= 0)
        {
            string destination = e.Args[paneIndex + 1];
            preferences = preferences with { LastSettingsPane = DesktopPreferences.SettingsPage(destination),
                SettingsLayoutTab = DesktopPreferences.EditorTab(destination) ?? preferences.SettingsLayoutTab };
        }
        string language = CultureInfo.CurrentUICulture.TwoLetterISOLanguageName == "zh" ? "zh-Hans" : "en";
        if (preferencesStore != null && preferences.Language != "system") language = preferences.Language;
        int languageIndex = Array.IndexOf(e.Args, "--language");
        if (languageIndex >= 0 && languageIndex + 1 < e.Args.Length && e.Args[languageIndex + 1] is "en" or "zh-Hans") language = e.Args[languageIndex + 1];
        ui = UiText.For(language == "zh-Hans");
        await CreateWindowsUpdaterAsync(e.Args, activationQa, referenceFixture);
        engine = new EngineClient();
        SystemEvents.PowerModeChanged += OnPowerModeChanged;
        NetworkChange.NetworkAddressChanged += OnNetworkAddressChanged;
        ShellProjection.Client = engine;
        webConnection = new DeepSeekConnectionCoordinator(engine, demo ? new OfflineDeepSeekWebSession() : new DeepSeekWebSession(ui),
            Dispatcher, bridgeEnabled: !demo);
        claudeConnection = new ClaudeConnectionCoordinator(engine, demo ? new OfflineClaudeWebSession() : new ClaudeWebSession(ui),
            Dispatcher, bridgeEnabled: !demo, newSession: async () => settingsSession != null &&
                await settingsSession.ChangeAsync(value => value with { ClaudeOrganization = "" }) == PreferencesApplyResult.Applied);
        var accounts = harnessAccounts = HarnessAccounts.ForWorkBuddy(ui, demo, Dispatcher);
        engine.Snapshot += async _ =>
        {
            if (quitting || !engineReady.Task.IsCompletedSuccessfully) return;
            try { await claudeConnection.ModuleChangedAsync(); }
            catch (Exception error) when (ProviderLoginWindow.Recoverable(error) || error is EngineCommandException)
            { if (!quitting) island?.SetStatus(ui.Text("windows.connection.refresh_failed")); }
        };
        engine.Snapshot += snapshot =>
        {
            // Colors come with the registry entry; the island redraws on its next snapshot.
            PacerPalette.RegisterModules(snapshot.Modules);
            WindowsConversationApplication.Register(snapshot.Modules);
            UpdateProgressGuideFloat();
            foreach (var account in accounts.All)
                account.SetEnabled(snapshot.Modules?.Any(module =>
                    module.Provider == account.Provider && module is { Enabled: true, ReportsAccountCredits: true }) == true);
        };
        // The engine draws the collapsed bar and sends reminders, so it gets
        // every change of the reading the host's sign-in produced.
        if (!demo) accounts.Changed += provider => _ = PushAccountCreditsAsync(provider);
        Activated += async (_, _) =>
        {
            if (quitting || !engineReady.Task.IsCompletedSuccessfully) return;
            try { await webConnection.StartAsync(); await claudeConnection.StartAsync(); }
            catch (Exception error) when (DeepSeekLoginWindow.Recoverable(error) || error is EngineCommandException)
            { if (!quitting) island?.SetStatus(ui.Text("windows.connection.refresh_failed")); }
        };
        var applications = demo ? new WindowsDesktopApplications(_ => true, _ => true) : new WindowsDesktopApplications();
        island = new IslandWindow(engine, demo, language == "zh-Hans", position, desktopApplications: applications,
            displayMode: positionIndex >= 0 ? 2 : Array.IndexOf(new[] { "automatic", "notch", "floating" }, preferences.DisplayMode),
            canConnectDeepSeekWeb: () => webConnection.Available, harnessAccounts: accounts) { HoldsDemoAlert = demoAlertHold };
        island.Presence.Changed += OnPresenceChanged;
        if (capture < 0 || activationQa != null)
            instanceActivation = new WindowsInstanceActivation(island, action =>
            {
                if (quitting || updates?.Status.Busy == true && FocusUpdateWindow()) return;
                bool wasVisible = island.IsVisible, wasExpanded = island.LogicalTarget.Height > 38;
                if (action == InstanceAction.Settings) OpenSettings();
                else { island.Reveal(); island.Activate(); }
                if (activationQa != null && capture >= 0)
                {
                    File.WriteAllText(Path.ChangeExtension(e.Args[capture + 1], ".activation.json"), System.Text.Json.JsonSerializer.Serialize(new {
                        schemaVersion = 1, syntheticOnly = true, receiver = Environment.ProcessId, action = action.ToString(),
                        wasVisible, wasExpanded, visible = island.IsVisible, expanded = island.LogicalTarget.Height > 38,
                        settingsVisible = settings?.IsVisible == true }));
                    activationForCapture.TrySetResult(action);
                }
            }, activationQa, Quit, arguments => { if (!quitting && notifications?.DesiredEnabled == true) _ = notificationActions?.HandleReferenceAsync(arguments); });
        if (activationQa != null && capture >= 0) { island.IsHitTestVisible = false; island.ShowActivated = false; }
        try { startupRegistration = demo ? new DemoStartupRegistration() : WindowsInstallationIdentity.ForApp(AppContext.BaseDirectory).Startup(); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or System.Text.Json.JsonException or ArgumentException)
        { startupRegistration = new UnavailableStartupRegistration(); }
        settingsSession = new PreferencesSession(preferences, async configuration =>
        {
            await engineReady.Task;
            await engine.SendAsync("configure", configuration);
        }, value => preferencesStore?.Save(value) ?? demo, async value =>
        {
            await engineReady.Task.WaitAsync(TimeSpan.FromSeconds(15));
            return await PreferencesAcknowledgement.ValidateAsync(engine, value);
        });
        if (!demo)
        {
            bool handledMissingWSL = false;
            engine.Snapshot += snapshot => _ = Dispatcher.InvokeAsync(async () =>
            {
                if (snapshot.WslAvailability != "unavailable") { handledMissingWSL = false; return; }
                if (quitting || handledMissingWSL || !settingsSession.Current.MonitorWSL) return;
                handledMissingWSL = true;
                await settingsSession.ChangeAsync(value => engine.LatestSnapshot?.WslAvailability == "unavailable"
                    ? value with { MonitorWSL = false } : value);
            });
            // The Collaboration guide's steps tick once the ledger shows a run, and one that
            // ended. Cleanup removes runs, so each is kept once seen.
            bool knownRan = settingsSession.Current.CodexDelegationIntroRan, knownEnded = settingsSession.Current.CodexDelegationIntroFinished;
            engine.Snapshot += snapshot =>
            {
                if (snapshot.CodexDelegation is not { } runs) return;
                bool ran = runs.SeenRun == true && !knownRan, ended = runs.SeenEnded == true && !knownEnded;
                if (!ran && !ended) return;
                knownRan |= ran; knownEnded |= ended;
                _ = Dispatcher.InvokeAsync(async () =>
                {
                    if (quitting) return;
                    await settingsSession.ChangeAsync(value => value with
                    {
                        CodexDelegationIntroRan = value.CodexDelegationIntroRan || ran || ended,
                        CodexDelegationIntroFinished = value.CodexDelegationIntroFinished || ended
                    });
                });
            };
        }
        island.CompactSession = settingsSession;
        island.SaveIslandPlacement = edit => settingsSession.ChangeAsync(edit);
        notificationActions = new NotificationActions(engineReady.Task, () => quitting || settingsSession.Current.SystemNotifications != true, island.Reveal,
            () => engine.SendAsync("snoozeDeepSeekSpike"), OpenNotificationLink, notificationLifetime.Token, () => applications.Open("deepseek"),
            (kind, reference) => engine.QueryAsync<EngineNotificationActivation>("activateNotification", new { context = reference, notificationAction = kind }),
            async link =>
            {
                var plan = await engine.QueryAsync<EngineNavigationPlan>("prepareActivityOpen", new { context = link.Context });
                bool Current() => !quitting && settingsSession.Current.SystemNotifications;
                bool opened = false;
                try
                {
                    opened = Current() && plan.Context == link.Context && plan.Provider == link.Provider &&
                        await applications.OpenConversationAsync(plan, engine, Current);
                    return opened;
                }
                finally
                {
                    await engine.SendAsync(opened ? "completeActivityOpen" : "cancelActivityOpen", new { context = link.Context });
                }
            },
            provider => { Dispatcher.Invoke(() => OpenProviderSettings(provider)); return true; },
            () => WindowsConversationApplication.OpenApplicationAsync("antigravity"));
        notifications = new NotificationSession(settingsSession,
            demo ? new DemoSystemNotifications() : new WindowsSystemNotifications(Path.Combine(AppContext.BaseDirectory, "Assets/Pacer.ico")),
            action => Dispatcher.InvokeAsync(action), action => _ = notificationActions.HandleReferenceAsync(action), demo, () => applications.CanOpenHarness);
        engine.Snapshot += notifications.Receive;
        await notifications.RefreshAsync();
        int? launchPosition = positionIndex >= 0 ? position : null;
        settingsSession.Changed += value =>
        {
            if (value.Position != preferences.Position || value.DisplayMode != preferences.DisplayMode ||
                value.IslandPlacement != preferences.IslandPlacement) launchPosition = null;
            preferences = value;
            island.ApplyPreferences(launchPosition is int forced ? value with { Position = positions[forced], DisplayMode = "floating", IslandPlacement = null } : value);
            Tray?.ApplyPreferences(value);
        };
        island.ApplyPreferences(positionIndex >= 0 ? preferences with { Position = positions[position], DisplayMode = "floating", IslandPlacement = null } : preferences);
        MainWindow = island;
        if (capture < 0)
        {
            var tray = Tray = new TrayIcons(ui, island, engine, preferences, OpenSettings, Quit);
            island.TaskbarIconAnchor = uid => tray.Anchor(uid);
        }
        island.QuitRequested += Quit;
        island.SettingsRequested += OpenSettings;
        island.ProviderSettingsRequested += OpenProviderSettings;
        island.ResetExpiriesRequested += async () => { OpenSettings(); if (settings != null) await settings.ShowResetExpiriesAsync(); };
        island.DeepSeekWebSignInRequested += async context =>
        {
            try { if (webConnection != null) await webConnection.ConnectAsync(context); }
            catch (Exception error) when (DeepSeekLoginWindow.Recoverable(error) || error is EngineCommandException)
            { if (!quitting) island.SetStatus(ui.Text("windows.connection.refresh_failed")); }
        };
        if (preferences.TaskbarMode) island.StartTaskbarPresentation();
        else island.Show();
        if (activationQa != null && e.Args.Contains("--hide-before-activation")) island.Hide();
        if (capture < 0 && e.Args.Contains("--settings")) OpenSettings();
        string executable = Path.Combine(AppContext.BaseDirectory, "Engine", "PacerEngine.exe");
        int index = Array.IndexOf(e.Args, "--engine");
        if (index >= 0 && index + 1 < e.Args.Length) executable = e.Args[index + 1];
        engineExecutable = executable;
        try
        {
            string? runtimeRoot = null, codexProgressRuntimeRoot = null;
            string? watchdogRoot = null;
            EngineCrashLog? crashLog = null;
            if (!demo)
                try
                {
                    var identity = WindowsInstallationIdentity.ForApp(AppContext.BaseDirectory);
                    watchdogRoot = identity.DataRoot;
                    runtimeRoot = Path.Combine(identity.DataRoot, "ClaudeRuntime");
                    codexProgressRuntimeRoot = identity.CodexProgressRuntimeRoot;
                    crashLog = EngineCrashLog.Prepare(Path.Combine(identity.DataRoot, EngineCrashLog.Folder), typeof(App).Assembly.GetName().Version?.ToString() ?? "0.0.0");
                }
                catch (Exception error) when (error is IOException or UnauthorizedAccessException or ArgumentException) { }
            if (demo && kernelTimeFixture && activationQa != null && demoPreferencesFile != null)
            {
                watchdogRoot = Path.GetDirectoryName(demoPreferencesFile);
                crashLog = EngineCrashLog.Prepare(Path.Combine(watchdogRoot!, EngineCrashLog.Folder), typeof(App).Assembly.GetName().Version?.ToString() ?? "0.0.0");
            }
            if (capture < 0 && watchdogRoot != null && crashLog != null)
            {
                kernelWatchdog = new(kernelTimeFixture ? EngineKernelThread.Fixture : EngineKernelThread.DispatchManager,
                    Path.Combine(watchdogRoot, "engine-watchdog.json"), crashLog, Restart, GetTickCount64);
                kernelTimer = new() { Interval = EngineKernelWindow.Interval };
                kernelTimer.Tick += (_, _) => SampleKernelTime();
                engine.Snapshot += StartKernelWatchdog;
            }
            await engine.StartAsync(executable, demo, language, configuration: preferences.EngineConfiguration(), referenceFixture: referenceFixture,
                claudeRuntimeRoot: runtimeRoot, codexProgressRuntimeRoot: codexProgressRuntimeRoot, crashLog: crashLog, demoSubagents: demoSubagents, demoAlert: demoAlert, demoAlertSound: demoAlertSound,
                demoAntigravity: demoAntigravity, demoAntigravityGuide: demoAntigravityGuide, kernelTimeFixture: kernelTimeFixture, demoCodexWindows: demoCodexWindows, historyFixture: historyFixture, demoUSD: demoUSD);
            if (updates != null) await updates.LoadSavedPricingAsync();
            ShellProjection.Ready();
            engineReady.TrySetResult();
            engineReadyTicks = Environment.TickCount64;
            if (capture < 0) engine.Status += RestartAfterEngineExit;
            await webConnection.StartAsync();
            await claudeConnection.StartAsync();
            if (!demo && harnessAccounts != null) { pushedAccountCredits.Clear(); foreach (var account in harnessAccounts.All) await PushAccountCreditsAsync(account.Provider); }
            await island.SynchronizeExpansionAsync();
            if (preferencesUnavailable) island.SetStatus(ui.Text("windows.settings.read_failed"));
            if (demo && stage != 0) await engine.SendAsync("demoStage", new { demoStage = stage });
            if (demo && demoAlert == null && !e.Args.Contains("--collapsed") && (!preferences.TaskbarMode || capture >= 0)) island.Reveal();
            if (capture < 0 && !preferencesUnavailable) await BeginGuidesAsync(e.Args);
            if (capture < 0) await StartWindowsUpdaterAsync(e.Args);
            if (capture >= 0)
            {
                if (activationQa != null)
                {
                    var action = await activationForCapture.Task.WaitAsync(TimeSpan.FromSeconds(15));
                    if (action == InstanceAction.Settings) captureSettings = true;
                    else { island.Reveal(); await island.SynchronizeExpansionAsync(); }
                }
                if (captureSettings)
                {
                    OpenSettings(); await System.Windows.Threading.Dispatcher.Yield(System.Windows.Threading.DispatcherPriority.ContextIdle);
                    await settings!.WaitForSourceInspectionAsync();
                    await settings!.HistoryOpening;
                    if (settings!.CurrentHistoryPage is { } page) await page.Work;
                    settings!.CapturePreview(e.Args[capture + 1]);
                }
                else
                {
                    if (demoAlert != null) await island.WaitForDemoAlertAsync();
                    await island.WaitForPresentationAsync();
                    island.CapturePreview(e.Args[capture + 1]);
                }
                Quit();
            }
        }
        catch (Exception ex) when (ex is IOException or TimeoutException or System.ComponentModel.Win32Exception)
        {
            engineReady.TrySetException(new IOException("Engine initialization failed."));
            island.SetStatus(ui.Text("windows.engine.start_failed"));
        }
    }

    private void OpenSettings()
    {
        if (quitting || updates?.Status.Busy == true && FocusUpdateWindow() || settingsSession == null || startupRegistration == null || ui == null) return;
        island?.DismissForSettings();
        if (settings == null)
        {
            settings = new SettingsWindow(ui, settingsSession, startupRegistration, demo, darkOverride: demoDark, engine: engine, sourceReady: engineReady.Task, notifications: notifications,
                webConnection: webConnection, claudeConnection: claudeConnection, surfaceWindow: island, preferencesStore: preferencesStore,
                updater: updates, harnessAccounts: harnessAccounts);
            settings.QuitRequested += Quit; settings.RestartRequested += Restart;
            settings.WelcomeRequested += () => _ = ShowGuideAsync(true);
            settings.SignedReleaseNotesRequested += ShowSignedUpdateNotes;
            settings.Closed += (_, _) => settings = null;
        }
        if (!settings.IsVisible && !demo) _ = CheckCodexHooksOnOpen();
        settings.Show();
        if (PresentationTestDisplay.Current == null) settings.Activate();
    }

    private async Task CheckCodexHooksOnOpen()
    {
        try
        {
            await engineReady.Task;
            if (!quitting && engine?.LatestSnapshot?.CodexHooks?.ChecksOnSettingsOpen == true)
                await engine.SendAsync("codexHookSettingsOpened");
        }
        catch (Exception error) when (ProviderLoginWindow.Recoverable(error) || error is EngineCommandException) { }
    }

    private void UpdateProgressGuideFloat()
    {
        if (engine is not { } client || settingsSession == null || ui == null || island == null) return;
        HarnessGuideFloat.Follow();
        var module = client.LatestSnapshot?.Modules?.FirstOrDefault(value => value.Provider == "antigravity");
        bool active = !sleeping && !quitting && !client.IsConnectionClosed;
        if (module == null) return;
        bool ringEnabled = !settingsSession.Current.DisabledHarnessProgress.Contains(module.Provider, StringComparer.Ordinal);
        var trigger = module.GetProgressGuideFloatTrigger(shownProgressApprovals, shownMissedConversations, active, ringEnabled, demo, demoAntigravityGuide);
        if (trigger == null) return;
        trigger.Remember(shownProgressApprovals, shownMissedConversations);
        if (HarnessGuideFloat.Current?.Provider == module.Provider) return;
        var appearance = island.AppearanceSource?.Current;
        bool dark = demoDark ?? appearance?.Dark ?? SettingsWindow.IsSystemDark();
        var resources = HarnessGuideFloat.StandaloneResources(dark, appearance, AccentPalette.Controls(settingsSession.Current.AccentColor, !demo));
        var area = PresentationTestDisplay.Current?.WorkPixels ?? Forms.Screen.FromHandle(AppWindows.GetForegroundWindow()).WorkingArea;
        HarnessGuideFloat.Open(module, client, settingsSession, ui, resources, !dark, area);
    }

    private readonly Dictionary<string, string> pushedAccountCredits = new(StringComparer.Ordinal);
    private async Task PushAccountCreditsAsync(string provider)
    {
        // Sleep hides the reading without changing the account; the engine keeps
        // its last credits and alert state until a fresh reading arrives.
        if (quitting || harnessAccounts?[provider] is not { } account || engine is not { } client || !engineReady.Task.IsCompletedSuccessfully
            || account.Busy || account.Sleeping) return;
        var payload = new { provider, accountCredits = account.EngineCredits(), stale = account.State == "unavailable" };
        string encoded = System.Text.Json.JsonSerializer.Serialize(payload);
        if (pushedAccountCredits.TryGetValue(provider, out var pushed) && pushed == encoded) return;
        pushedAccountCredits[provider] = encoded;
        try { await client.SendAsync("setAccountCredits", payload); }
        catch (Exception error) when (DeepSeekLoginWindow.Recoverable(error) || error is EngineCommandException) { pushedAccountCredits.Remove(provider); }
    }

    private async void OpenProviderSettings(string provider)
    {
        if (!DesktopPreferences.ValidProviderId(provider)) return;
        OpenSettings();
        if (settings != null) await settings.NavigateAsync(provider);
    }

    private bool OpenNotificationLink(Uri uri)
    {
        try { using var process = Process.Start(new ProcessStartInfo(uri.AbsoluteUri) { UseShellExecute = true }); return true; }
        catch (Exception error) when (error is System.ComponentModel.Win32Exception or InvalidOperationException) { OpenProviderSettings("deepseek"); return false; }
    }

    private async void Restart()
    {
        if (quitting || restarting || settingsSession == null || ui == null) return;
        restarting = true;
        kernelWatchdog?.Reset();
        await settingsSession.WaitForChangesAsync();
        if (quitting) return;
        if (kernelWatchdog?.RestartRequested == true && KernelSamplingPaused)
        {
            restarting = false;
            kernelWatchdog.RestartFailed();
            return;
        }
        var start = new ProcessStartInfo(Environment.ProcessPath!) { UseShellExecute = false, WorkingDirectory = AppContext.BaseDirectory };
        start.ArgumentList.Add("--restart-from"); start.ArgumentList.Add(Environment.ProcessId.ToString(CultureInfo.InvariantCulture));
        start.ArgumentList.Add("--engine"); start.ArgumentList.Add(engineExecutable);
        if (demo)
        {
            start.ArgumentList.Add("--demo"); start.ArgumentList.Add("--language");
            start.ArgumentList.Add(preferences.Language == "system" ? (CultureInfo.CurrentUICulture.TwoLetterISOLanguageName == "zh" ? "zh-Hans" : "en") : preferences.Language);
            if (demoSubagents) start.ArgumentList.Add("--demo-subagents");
            if (demoUSD) start.ArgumentList.Add("--demo-usd");
            if (demoCodexWindows) start.ArgumentList.Add("--demo-codex-windows");
            if (demoAlert != null) { start.ArgumentList.Add("--demo-alert"); start.ArgumentList.Add(demoAlert); }
            if (demoAlertHold) start.ArgumentList.Add("--demo-alert-hold");
            if (demoAlertSound) start.ArgumentList.Add("--demo-alert-sound");
            if (demoAntigravity) start.ArgumentList.Add("--demo-antigravity");
            if (demoAntigravityGuide) start.ArgumentList.Add("--demo-antigravity-guide");
        }
        if (demoPreferencesFile != null)
        {
            start.ArgumentList.Add("--reference-fixture"); start.ArgumentList.Add("--demo-preferences"); start.ArgumentList.Add(demoPreferencesFile);
            if (demoPreferencesScope is Guid scope) { start.ArgumentList.Add("--activation-qa"); start.ArgumentList.Add(scope.ToString("D")); }
            if (demoDark is bool dark) { start.ArgumentList.Add("--theme"); start.ArgumentList.Add(dark ? "dark" : "light"); }
        }
        try
        {
            using var next = Process.Start(start) ?? throw new IOException("The relaunch process could not start.");
            Quit();
        }
        catch (Exception error) when (error is IOException or System.ComponentModel.Win32Exception or InvalidOperationException)
        { restarting = false; kernelWatchdog?.RestartFailed(); island?.SetStatus(ui.Text("windows.restart_failed")); }
    }

    private void StartKernelWatchdog(EngineSnapshot snapshot)
    {
        engine!.Snapshot -= StartKernelWatchdog;
        if (quitting || engine.IsConnectionClosed) return;
        kernelClock.Start();
        SampleKernelTime();
        kernelTimer!.Start();
    }

    private bool KernelSamplingPaused => sleeping || pendingPowerChanges != 0 ||
        updates?.Status.Busy == true || engine?.IsConnectionClosed != false;

    private void SampleKernelTime()
    {
        if (engine?.IsConnectionClosed != false || engine.ProcessId is not int processId)
        { StopKernelWatchdog(); return; }
        if (quitting || restarting || KernelSamplingPaused)
        { kernelWatchdog?.Reset(); return; }
        kernelWatchdog?.Sample(kernelClock.Elapsed, processId);
    }

    private void StopKernelWatchdog()
    {
        kernelTimer?.Stop();
        kernelWatchdog?.Dispose();
    }

    // An engine that ran for a while and then stopped restarts with the app, as
    // the user's own restart would. One that stops soon after starting keeps
    // the stopped status instead of restarting in a loop, and an update in
    // progress finishes first.
    private void RestartAfterEngineExit(string status)
    {
        if (status is not ("engineStopped" or "engineProtocolFailed")) return;
        StopKernelWatchdog();
        if (quitting || restarting || updates?.Status.Busy == true
            || !EngineRecovery.ShouldRestart(TimeSpan.FromMilliseconds(Environment.TickCount64 - engineReadyTicks))) return;
        Restart();
    }

    private async void Quit()
    {
        if (quitting) return;
        quitting = true;
        Tray?.Dispose();
        StopKernelWatchdog();
        HarnessGuideFloat.Current?.Close();
        SystemEvents.PowerModeChanged -= OnPowerModeChanged;
        NetworkChange.NetworkAddressChanged -= OnNetworkAddressChanged;
        if (island != null) island.Presence.Changed -= OnPresenceChanged;
        instanceActivation?.Dispose();
        notificationLifetime.Cancel();
        guideWindow?.Close();
        if (settingsSession != null) await settingsSession.WaitForChangesAsync();
        if (settings != null) { settings.AllowClose = true; settings.Close(); }
        if (webConnection != null) await webConnection.DisposeAsync();
        if (claudeConnection != null) await claudeConnection.DisposeAsync();
        if (harnessAccounts != null) await harnessAccounts.DisposeAsync();
        if (updates != null) await updates.DisposeAsync();
        island?.StopPresentation();
        if (engine != null && notifications != null) engine.Snapshot -= notifications.Receive;
        notifications?.Dispose();
        notificationLifetime.Dispose();
        if (engine != null) await engine.DisposeAsync();
        if (island != null) island.AllowClose = true;
        instance?.Dispose();
        Shutdown();
    }

    protected override void OnExit(ExitEventArgs e)
    {
        Tray?.Dispose();
        base.OnExit(e);
    }

    private void OnPowerModeChanged(object sender, PowerModeChangedEventArgs change)
    {
        string? method = change.Mode switch { PowerModes.Suspend => "prepareForSleep", PowerModes.Resume => "resumeAfterSleep", _ => null };
        if (method == null) return;
        Dispatcher.BeginInvoke(new Action(async () =>
        {
            kernelWatchdog?.Reset();
            sleeping = change.Mode == PowerModes.Suspend;
            if (sleeping) HarnessGuideFloat.Current?.Close();
            if (quitting || !engineReady.Task.IsCompletedSuccessfully || engine == null) return;
            foreach (var account in harnessAccounts?.All ?? []) account.SetSleeping(change.Mode == PowerModes.Suspend);
            pendingPowerChanges++;
            try { await engine.SendAsync(method); }
            catch (Exception error) when (DeepSeekLoginWindow.Recoverable(error) || error is EngineCommandException)
            { if (!quitting && ui != null) island?.SetStatus(ui.Text("windows.connection.refresh_failed")); }
            finally { pendingPowerChanges--; }
        }));
    }

    // A VPN or Wi-Fi coming back (Modern Standby may send no resume) or the
    // user's return (unlock, reconnect, display on) retries unreachable SSH
    // hosts instead of waiting out their backoff. The engine coalesces bursts
    // and ignores this while asleep.
    private void OnNetworkAddressChanged(object? sender, EventArgs change) => RequestSSHReconnect(networkChanged: true);

    private void OnPresenceChanged() { if (island?.Presence.Present == true) RequestSSHReconnect(); }

    private void RequestSSHReconnect(bool networkChanged = false) => Dispatcher.BeginInvoke(new Action(async () =>
    {
        if (quitting || !engineReady.Task.IsCompletedSuccessfully || engine == null) return;
        try { await engine.SendAsync("reconnectSSH", new { networkChanged }); }
        catch (Exception error) when (DeepSeekLoginWindow.Recoverable(error) || error is EngineCommandException) { }
    }));
}
