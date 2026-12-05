using System.Diagnostics;
using System.Text;
using System.Text.Json;
using CodexPacer.Windows;

internal static class Program
{
    private static readonly TimeSpan Deadline = TimeSpan.FromSeconds(10);

    private static async Task<int> Main(string[] args)
    {
        Environment.SetEnvironmentVariable("MINIMAX_DATA_DIR", Path.Combine(Path.GetTempPath(), "pacer-minimax-code-" + Guid.NewGuid().ToString("N")));
        Environment.SetEnvironmentVariable("GROK_BUILD_CONFIG_DIR", Path.Combine(Path.GetTempPath(), "pacer-grok-build-" + Guid.NewGuid().ToString("N")));
        Environment.SetEnvironmentVariable("KIMI_CODE_HOME", Path.Combine(Path.GetTempPath(), "pacer-kimi-" + Guid.NewGuid().ToString("N")));
        Environment.SetEnvironmentVariable("ZCODE_CONFIG_DIR", Path.Combine(Path.GetTempPath(), "pacer-zcode-" + Guid.NewGuid().ToString("N")));
        Environment.SetEnvironmentVariable("ZCODE_SESSION_DB", null);
        Environment.SetEnvironmentVariable("ZCODE_SESSION_DB_PATH", null);
        if (args is ["--watchdog-decisions"])
        { EngineKernelWatchdogChecks.Decisions(); Console.WriteLine("PASS kernel window and rolling restart budget"); return 0; }
        if (args is ["--watchdog-only", var watchdogEngine, var mode] && mode is "control" or "fixture")
        {
            await EngineKernelWatchdogChecks.ClientGate(watchdogEngine);
            if (mode == "fixture") await EngineKernelWatchdogChecks.EngineGate(watchdogEngine);
            await EngineKernelWatchdogChecks.Engine(watchdogEngine, mode == "fixture");
            Console.WriteLine("PASS kernel watchdog " + mode);
            return 0;
        }
        if (args is ["--quota-schedule-only"])
        { QuotaScheduleChecks.Run(); Console.WriteLine("PASS quota hold, early/late wake, completed slot and clock-boundary scheduling"); return 0; }
        if (args is ["--serve-update-feed", var updateDirectory, var updateScope, var updateInstaller, var updateArchitecture])
        { await WindowsUpdateChecks.Serve(updateDirectory, updateScope, updateInstaller, updateArchitecture); return 0; }
        if (args is ["--serve-update-feed", var pacedDirectory, var pacedScope, var pacedInstaller, var pacedArchitecture, var pace]
            && int.TryParse(pace, System.Globalization.NumberStyles.None, System.Globalization.CultureInfo.InvariantCulture, out int bytesPerSecond) && bytesPerSecond > 0)
        { await WindowsUpdateChecks.Serve(pacedDirectory, pacedScope, pacedInstaller, pacedArchitecture, bytesPerSecond); return 0; }
        if (args is ["--serve-update-feed", var patchDirectory, var patchScope, var patchInstaller, var patchArchitecture, var patchPace, var patchFile]
            && int.TryParse(patchPace, System.Globalization.NumberStyles.None, System.Globalization.CultureInfo.InvariantCulture, out int patchBytesPerSecond))
        { await WindowsUpdateChecks.Serve(patchDirectory, patchScope, patchInstaller, patchArchitecture, patchBytesPerSecond, patchFile); return 0; }
        if (args is ["--updates-only"])
        { await WindowsUpdateChecks.Run(); return 0; }
        if (args is ["--update-installer-only", var installerScope, var installerBuild, var installerPath])
        { WindowsUpdateChecks.CheckInstallerFile(installerPath, installerScope, installerBuild); return 0; }
        if (args is ["--preferences-only", var preferencesEngine])
        { PreferencesChecks.Run(); await PreferencesPersistenceChecks.Run(preferencesEngine); Console.WriteLine("PASS preferences persistence, acknowledgement, recovery and forward-version protection"); return 0; }
        if (args is ["--deepseek-only", var budgetEngine]) { await DeepSeekOptionPersistenceChecks.Run(budgetEngine); return 0; }
        if (args is ["--crash-log-only", var crashEngine])
        { await EngineCrashLogChecks.Run(Path.GetFullPath(crashEngine)); Console.WriteLine("PASS engine crash reports: allowed fields, retention, the engine's report, and engines ended from outside or in the middle of a frame"); return 0; }
        if (args is ["--address-guard-only", var guardEngine])
        { await EngineAddressSpaceChecks.Run(Path.GetFullPath(guardEngine)); Console.WriteLine("PASS engine address guard: command lines, a guarded engine, and an engine without randomized addresses"); return 0; }
        if (args is ["--display-preferences-read", var preferences, var expected])
            return DisplaySelectionChecks.ReadAfterRestart(preferences, expected);
        if (args is ["--display-only", var displayEngine])
        {
            await DisplaySelectionChecks.Run(Path.GetDirectoryName(Path.GetFullPath(displayEngine))!);
            FullscreenDisplayChecks.Run(); Console.WriteLine("PASS display selection, preference restart and fullscreen policy"); return 0;
        }
        if (args is ["--guide-preferences-read", var guideFile, var guideVersion, var guideMajor]) return GuideSessionChecks.ReadAfterRestart(guideFile, guideVersion, guideMajor);
        if (args is ["--guide-controls-only"])
        { await GuideControlChecks.Run(); Console.WriteLine("PASS combined embedded-session flags, schema 2 reopen and save rollback"); return 0; }
        if (args is ["--conversation-only"])
        { await ConversationApplicationChecks.Run(); Console.WriteLine("PASS conversation routing and prepared-host activation boundaries"); return 0; }
        if (args is ["--open-workbuddy-test-chat", var workBuddyEngine])
        {
            // Opt-in: use a local synthetic chat and the real desktop route.
            await using var client = new EngineClient();
            await client.StartAsync(Path.GetFullPath(workBuddyEngine), false, "en", configuration: new
            {
                providerModes = new Dictionary<string, string> { ["codex"] = "disabled", ["claude"] = "disabled",
                    ["deepseek"] = "disabled", ["workbuddy"] = "enabled" },
                monitorSSH = false, monitorWSL = false, monitorDurable = false, retentionMinutes = 1440
            }, readOnlyDiagnostics: true);
            var snapshot = client.LatestSnapshot;
            var rows = snapshot?.Tasks.Where(task => task.Provider == "workbuddy").ToArray() ?? [];
            if (rows.Length != 1 || snapshot?.ActivityLinks?.SingleOrDefault(link => link.ActivityID == rows[0].Id) is not { } target)
                throw new InvalidOperationException("Expected exactly one visible local WorkBuddy test chat.");
            var plan = await client.QueryAsync<EngineNavigationPlan>("prepareActivityOpen", new { context = target.Context });
            var apps = new WindowsConversationApplication(_ => false);
            if (!await apps.OpenAsync(plan)) throw new InvalidOperationException("The verified WorkBuddy application did not start.");
            await client.SendAsync("completeActivityOpen", new { context = target.Context });
            Console.WriteLine("PASS WorkBuddy prepared navigation and verified installed handler");
            return 0;
        }
        if (args is ["--platform-only"])
        { WindowsPlatformChecks.Run(); Console.WriteLine("PASS Windows 10 minimum, notification capability failures and glass fallback"); return 0; }
        if (args is ["--pages-only", var pagesEngine])
        { PreferencesChecks.Run(); await PreferencesSessionChecks.Run(); await GuideControlChecks.Run(); await GuideSessionChecks.Run(Path.GetFullPath(pagesEngine)); Console.WriteLine("PASS preferences, guide versions, restart, quiet runs and public links"); return 0; }
        if (args is ["--startup-only"])
        { SettingsServiceChecks.Run(); StartupRegistrationChecks.Run(); Console.WriteLine("PASS startup ownership, OS disablement, policy, rollback and cleanup"); return 0; }
        if (args is ["--ssh-only"])
        { SshTerminalChecks.Run(); Console.WriteLine("PASS SSH terminal argv, fallback and preference persistence"); return 0; }
        if (args is ["--installation-only"])
        { InstallationServiceChecks.Run(); Console.WriteLine("PASS installation identity, repair, ownership, data retention, failure rollback and notification cleanup"); return 0; }
        if (args.Contains("--hold")) { await Task.Delay(Timeout.Infinite); return 0; }
        int fixture = Array.IndexOf(args, "--language");
        if (fixture >= 0) { await Fixture(args[fixture + 1]); return 0; }
        if (args.Length is 2 or 3 && args[0] == "--quota-check")
            return await CheckQuota(Path.GetFullPath(args[1]), args.Length == 3 ? args[2] : "");
        if (args.Length is 2 or 3 && args[0] == "--harness-identity")
            return HarnessApplicationChecks.CheckIdentity(Path.GetDirectoryName(Path.GetFullPath(args[1]))!, args.Length == 3 ? args[2] : null);
        if (args.Length != 1 || !File.Exists(args[0])) throw new ArgumentException("Supply the built PacerEngine.exe.");
        string engine = Path.GetFullPath(args[0]);
        int failed = 0, passed = 0;
        async Task Test(string name, Func<Task> run)
        {
            try { await run(); passed++; Console.WriteLine("PASS " + name); }
            catch (Exception error) { failed++; Console.WriteLine("FAIL " + name + ": " + error); }
        }

        await Test("cancelled engine commands leave complete protocol frames", EngineCommandWriterChecks.Run);
        await Test("Windows update verification and asynchronous lifecycle", () => WindowsUpdateChecks.Run());

        await Test("quota alternation deadlines preserve four-second slots and 350 ms fades", () => { QuotaScheduleChecks.Run(); return Task.CompletedTask; });
        await Test("guide pages preserve version records, quiet launches and browser actions", () => GuideSessionChecks.Run(engine));
        await Test("legacy guide controls coordinate independent embedded-session preferences", GuideControlChecks.Run);
        await Test("Windows platform capabilities fail closed", () => { WindowsPlatformChecks.Run(); return Task.CompletedTask; });
        await Test("an engine that stops after ten minutes restarts with the app, an earlier stop does not", () => { EngineRecoveryChecks.Run(); return Task.CompletedTask; });
        await Test("kernel watchdog windows and rolling restart budget", () => { EngineKernelWatchdogChecks.Decisions(); return Task.CompletedTask; });
        await Test("client requires reference inputs for kernel workload", () => EngineKernelWatchdogChecks.ClientGate(engine));
        await Test("engine requires reference inputs for kernel workload", () => EngineKernelWatchdogChecks.EngineGate(engine));
        await Test("kernel watchdog with a healthy engine", () => EngineKernelWatchdogChecks.Engine(engine, false));
        await Test("kernel watchdog with a hot engine", () => EngineKernelWatchdogChecks.Engine(engine, true));
        await Test("engine crash reports: allowed fields, retention, the engine's report, and engines ended from outside or in the middle of a frame", () => EngineCrashLogChecks.Run(engine));
        await Test("engine address guard: command lines, a guarded engine, and an engine without randomized addresses", () => EngineAddressSpaceChecks.Run(engine));
        await Test("opaque fullscreen occlusion respects z-order, transparency, regions and monitor bounds", () => { OcclusionPolicyChecks.Run(); return Task.CompletedTask; });
        await Test("occlusion refresh trails location-event bursts with a bounded rate", () => { OcclusionRefreshChecks.Run(); return Task.CompletedTask; });
        await Test("connection actions bind setup retries and quota reads to the current source", () => { ConnectionActionChecks.Run(); return Task.CompletedTask; });
        await Test("display selection, reconnect, DPI anchors and preferences", () => DisplaySelectionChecks.Run(Path.GetDirectoryName(engine)!));
        await Test("fullscreen policy isolates the selected screen and requested visibility", () => { FullscreenDisplayChecks.Run(); return Task.CompletedTask; });

        await Test("real engine: demo, configuration rejection and acknowledged privacy", async () =>
        {
            await using var client = new EngineClient();
            EngineSnapshot? latest = null;
            client.Snapshot += value => latest = value;
            await client.StartAsync(engine, true, "zh-Hans", referenceFixture: true);
            Check(latest?.Demo == true && latest.Tasks.Select(t => t.Provider).Distinct().Count() == 3, "Three demo providers");
            var initial = latest!;
            Check(initial.QuotaDashboard is { SchemaVersion: 1, Providers.Count: 3 }
                && initial.QuotaDashboard.Providers.Single(value => value.Provider == "codex").Weekly.RemainingPercent == 43,
                "The optional dashboard extension must carry the shared period projection");
            Check(initial.CapturedAt == 1_800_000_000 && initial.Presentation?.Rows.Count == 7 && initial.Wallet?.Balance == 86.4,
                $"The original Mac synthetic clock, task families and wallet reach the renderer (clock={initial.CapturedAt}, rows={initial.Presentation?.Rows.Count}, balance={initial.Wallet?.Balance})");
            try
            {
                await client.SendAsync("configure", new { hideProjects = true, enabledProviders = new[] { "Not A Module!" } });
                throw new InvalidOperationException("Invalid configuration was acknowledged.");
            }
            catch (EngineCommandException error) { Check(error.Code == "invalidConfiguration", "Typed rejection"); }
            await client.SendAsync("refresh");
            Check(latest!.Tasks.Select(t => t.Title).SequenceEqual(initial.Tasks.Select(t => t.Title)), "Atomic rejected configuration");
            await client.SendAsync("configure", new { hideProjects = true });
            Check(latest!.Sequence > initial.Sequence && latest.Tasks.All(t => t.Title == "本地任务"), "Names hidden before IPC");
            try
            {
                await client.SendAsync("demoStage", new { demoStage = "wrong type" });
                throw new InvalidOperationException("Malformed parameters were accepted.");
            }
            catch (EngineCommandException error) { Check(error.Code == "invalidCommand", "Malformed command keeps its correlation ID"); }
            await client.SendAsync("demoStage", new { demoStage = 3 });
            Check(latest!.Tasks.Any(t => t.Unread && t.Phase == "completed"), "Shared completion projection");
            await client.SendAsync("demoStage", new { demoStage = 4 });
            var compacting = latest.Tasks.Single(task => task.CompactingSince.HasValue);
            var row = latest.Presentation!.Rows.Single(value => value.Id == compacting.Id);
            Check(compacting.ContextLevel is { UsedTokens: 443000, CapacityTokens: 486400, Fraction: 0.91, MeasuredAt: > 0 }
                && row.ContextLevel == compacting.ContextLevel && row.CompactingSince == compacting.CompactingSince
                && compacting.CompactingSince == compacting.ContextLevel.MeasuredAt, "Task and row carry the same context sample and Unix start time");
        });

        await Test("provider-pinned conversation links, matched cloud fallback and existing host plans", ConversationApplicationChecks.Run);
        await Test("SSH terminal argv, console fallback and shared preference key", () => { SshTerminalChecks.Run(); return Task.CompletedTask; });
        await Test("WSL terminal argv, unsafe plan rejection and failed launch", () => { WslTerminalChecks.Run(); return Task.CompletedTask; });
        await Test("real engine: Claude/Codex/DeepSeek discovery, reads and write notifications beyond MAX_PATH", () => LongPathChecks.Run(engine));

        await Test("real Claude file notification: first reply after large Desktop metadata", async () =>
        {
            string root = Path.Combine(Path.GetTempPath(), "pacer-claude-first-中文-" + Guid.NewGuid().ToString("N"));
            string project = Path.Combine(root, "projects", "synthetic-desktop"); Directory.CreateDirectory(project);
            try
            {
                await using var client = new EngineClient();
                EngineSnapshot? latest = null; client.Snapshot += value => latest = value;
                await client.StartAsync(engine, false, "en", configuration: new { enabledProviders = new[] { "claude" },
                    claudeHome = root, hideProjects = true }, readOnlyDiagnostics: true);
                await client.SendAsync("setExpanded", new { expanded = true });
                string session = Guid.NewGuid().ToString("D"), prompt = Guid.NewGuid().ToString("D"), assistant = Guid.NewGuid().ToString("D"), stamp = DateTimeOffset.UtcNow.ToString("O");
                string Row(object value) => JsonSerializer.Serialize(value) + "\n";
                var text = new StringBuilder(Row(new { type = "user", sessionId = session, uuid = prompt, timestamp = stamp, origin = new { kind = "human" },
                    message = new { role = "user", content = "synthetic-private-prompt" } }));
                string metadata = Row(new { type = "api-request-shape", sessionId = session, timestamp = stamp, payload = new string('x', 70000) });
                for (int i = 0; i < 8; i++) text.Append(metadata);
                text.Append(Row(new { type = "assistant", sessionId = session, uuid = assistant, parentUuid = prompt, timestamp = stamp,
                    message = new { role = "assistant", content = new[] { new { type = "text", text = "synthetic-private-reply" } }, stop_reason = "end_turn" } }));
                text.Append(Row(new { type = "system", sessionId = session, uuid = Guid.NewGuid().ToString("D"), parentUuid = assistant, timestamp = stamp,
                    subtype = "stop_hook_summary", preventedContinuation = false, hookErrors = Array.Empty<string>(), hookAdditionalContext = Array.Empty<string>() }));
                await File.WriteAllTextAsync(Path.Combine(project, session + ".jsonl"), text.ToString(), new UTF8Encoding(false));
                // No refresh command follows this write. The actual process
                // must discover, drain and publish through directory notifications.
                var until = Stopwatch.StartNew();
                while (latest?.Tasks.Any(task => task.SessionId == session && task.Phase == "completed") != true && until.Elapsed < Deadline) await Task.Delay(25);
                Check(latest?.Tasks.Any(task => task.SessionId == session && task.Phase == "completed" && task.Unread) == true, "A genuinely new first transcript must retain its ending and unread indication");
                string snapshot = JsonSerializer.Serialize(latest);
                Check(!snapshot.Contains("synthetic-private-prompt", StringComparison.Ordinal) && !snapshot.Contains("synthetic-private-reply", StringComparison.Ordinal), "Actual process output must exclude transcript text");
            }
            finally
            {
                string cleanup = Path.GetFullPath(root), temporary = Path.GetFullPath(Path.GetTempPath()).TrimEnd(Path.DirectorySeparatorChar) + Path.DirectorySeparatorChar;
                if (!cleanup.StartsWith(temporary, StringComparison.OrdinalIgnoreCase) || !Path.GetFileName(cleanup).StartsWith("pacer-claude-first-", StringComparison.Ordinal) || new DirectoryInfo(cleanup).LinkTarget != null)
                    throw new InvalidOperationException("Unexpected Claude fixture directory");
                Directory.Delete(cleanup, true);
            }
        });

        DesktopPreferences? saved = null;
        await Test("backdrop policy, restoration, device ownership and idle scheduling", () => { BackdropChecks.Run(); return Task.CompletedTask; });
        await Test("preferences round trip, bounded corrupt files and rejected updates", () =>
        {
            saved = PreferencesChecks.Run(); return Task.CompletedTask;
        });
        await Test("isolated login registration and allowlisted desktop activation", () =>
        {
            SettingsServiceChecks.Run(); return Task.CompletedTask;
        });
        await Test("DeepSeek replies keep bounded session identity and exclude tokens", () =>
        { DeepSeekIdentityReplyChecks.Run(); return Task.CompletedTask; });
        await Test("startup OS disablement, policy, upgrade ownership and transactional failure recovery", () =>
        { StartupRegistrationChecks.Run(); return Task.CompletedTask; });
        await Test("installation, repair and uninstall retain user data and protect foreign registrations", () =>
        { InstallationServiceChecks.Run(); return Task.CompletedTask; });
        await Test("shared Harness desktop identity, cached availability and fresh activation", () =>
        {
            HarnessApplicationChecks.Run(Path.GetDirectoryName(engine)!); return Task.CompletedTask;
        });
        await Test("immediate settings edits serialize, recover and preserve acknowledged state", PreferencesSessionChecks.Run);
        await Test("all settings acknowledge, persist, restart and migrate without overwriting another writer", () => PreferencesPersistenceChecks.Run(engine));
        await Test("DeepSeek options persist and restore through independent engine restarts", () => DeepSeekOptionPersistenceChecks.Run(engine));
        await Test("native notification lifecycle, privacy, action payloads and permission races", NotificationChecks.Run);
        await Test("notification actions wait for initialization and cancel on quit", NotificationActionChecks.Run);
        await Test("real engine: snoozing an old notice while DeepSeek is disabled", () => NotificationActionChecks.RunWithEngine(engine));
        await Test("saved settings apply shared module modes, privacy and language to the engine", async () =>
        {
            Check(saved != null, "The round-trip fixture must produce saved settings");
            await using var client = new EngineClient();
            await client.StartAsync(engine, true, saved!.Language, saved.EngineConfiguration(), referenceFixture: true);
            var latest = client.LatestSnapshot ?? throw new InvalidOperationException("Initialize must publish the saved configuration before acknowledging it.");
            var modules = latest.Modules?.ToDictionary(m => m.Provider) ?? throw new InvalidOperationException("Saved module modes must be projected.");
            foreach (var (provider, mode) in saved.ProviderModes)
            {
                Check(modules.TryGetValue(provider, out var module) && module.Mode == mode && module.Enabled == (provider == "claude"),
                    $"Saved {provider} mode {mode} produced mode {module?.Mode} and enabled {module?.Enabled}.");
            }
            Check(modules.TryGetValue("antigravity", out var antigravity) && antigravity is { Installed: false, Enabled: false },
                $"The ordinary demo must leave Antigravity undetected and off (installed={antigravity?.Installed}, enabled={antigravity?.Enabled}).");
            Check(latest!.Tasks.Count > 0 && latest.Tasks.All(value => value.Provider is "claude" or "workbuddy" or "workbuddy-ai" && value.Title == "本地任务")
                && latest.Wallet == null, "Saved privacy and module choices must apply before the first snapshot");
            // WorkBuddy's credits dial joins Claude's periods; Claude keeps both of its own.
            Check(latest.QuotaDashboard?.Classic.Slots.Select(value => value.Id).Where(value => value.StartsWith("claude:", StringComparison.Ordinal))
                    .SequenceEqual(new[] { "claude:5h", "claude:7d" }) == true,
                "A single-provider dashboard must keep both native Classic periods in the managed DTO");
            await client.SendAsync("configure", new { providerModes = new { codex = "enabled", claude = "disabled", deepseek = "disabled" } });
            latest = client.LatestSnapshot!;
            Check(latest.QuotaDashboard is { Classic.Kind: "legacyCodex", Split.Kind: "splitSingle", LegacyCodex.Fresh: true }
                && latest.QuotaDashboard.LegacyCodex.Buckets.First().Windows.First().RemainingPercent == 43,
                "Codex's original Classic bars and Split Ring must share the same provider value in the managed projection");
        });

        await Test("real engine: correlated source queries and explicit default restoration", async () =>
        {
            await using var client = new EngineClient();
            var settled = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            client.Snapshot += snapshot =>
            {
                if (snapshot.DeepseekConnection is { Refreshing: false } && snapshot.Wallet?.Balance != null)
                    settled.TrySetResult();
            };
            await client.StartAsync(engine, true, "en", referenceFixture: true);
            // Initialization can finish before the demo wallet's async read.
            // Establish the query baseline after that independent projection.
            await settled.Task.WaitAsync(Deadline);
            ulong sequence = client.LatestSnapshot!.Sequence;
            var queries = await Task.WhenAll(Enumerable.Range(1, 3).Select(index => client.QueryAsync<CodexSourceReport>("inspectCodexSource",
                new { codexExecutable = @"C:\Demo\" + index + @"\codex.exe", codexHome = @"C:\Demo\" + index })));
            for (int index = 1; index <= queries.Length; index++)
                Check(queries[index - 1].SelectedExecutable == @"C:\Demo\" + index + @"\codex.exe"
                    && queries[index - 1].EffectiveHome == @"C:\Demo\" + index, "Query values must survive frame disposal and remain correlated");
            Check(client.LatestSnapshot!.Sequence == sequence, "Source inspection cannot publish or change collectors");
            string path = @"C:\Demo\custom-source";
            await client.SendAsync("configure", new { codexHome = path });
            Check((await client.QueryAsync<CodexSourceReport>("inspectCodexSource")).EffectiveHome == path, "The settings query must report the actual configured home");
            using var configuration = JsonDocument.Parse(JsonSerializer.Serialize(new DesktopPreferences().EngineConfiguration()));
            foreach (string key in new[] { "codexHome", "claudeHome", "deepseekHome" })
                Check(configuration.RootElement.GetProperty(key).GetString() == "", "A cleared preference must send an explicit empty source override");
            await client.SendAsync("configure", new DesktopPreferences().EngineConfiguration());
            var restored = await client.QueryAsync<CodexSourceReport>("inspectCodexSource");
            Check(restored.EffectiveHome != path && restored.EffectiveHome.Contains("Demo"), "Clearing the source must restore the synthetic inherited home");
            try { await client.QueryAsync<CodexSourceReport>("refresh"); throw new InvalidOperationException("A valueless command was accepted as a query."); }
            catch (InvalidDataException) { }
            try { await client.QueryAsync<int>("inspectCodexSource"); throw new InvalidOperationException("An incompatible query value was accepted."); }
            catch (InvalidDataException) { }
            ulong beforeOversized = client.LatestSnapshot!.Sequence;
            try { await client.SendAsync("configure", new { codexExecutable = new string('x', 64 * 1024) }); throw new InvalidOperationException("An oversized command was sent."); }
            catch (EngineCommandException error) { Check(error.Code == "commandLimit", "Oversized settings must use the normal rejected-command path"); }
            Check(client.LatestSnapshot!.Sequence == beforeOversized, "A locally rejected command cannot mutate engine state");
            await client.SendAsync("refresh");
        });

        await Test("fragmented Unicode frames and correlated results", async () =>
        {
            await using var client = new EngineClient();
            EngineSnapshot? latest = null;
            client.Snapshot += value => latest = value;
            await client.StartAsync(Environment.ProcessPath!, true, "fragmented");
            Check(latest?.Tasks.Single().StageLabel == "思考中", "Split UTF8 frame");
            Check(latest?.CodexHooks is { State: "running", Pending: null, UpdateAvailable: true }, "Running hooks can offer an update");
            await Task.WhenAll(Enumerable.Range(0, 8).Select(_ => client.SendAsync("refresh")));
            Check(latest!.Sequence == 9, "Every result is paired with its command");
        });

        await Test("incompatible engine is rejected before initialize", async () =>
        {
            await using var client = new EngineClient(TimeSpan.FromSeconds(1));
            try { await client.StartAsync(Environment.ProcessPath!, true, "incompatible"); }
            catch (IOException) { return; }
            throw new InvalidOperationException("An incompatible engine was accepted.");
        });

        await Test("out of order snapshots close the owned connection", async () =>
        {
            await using var client = new EngineClient(TimeSpan.FromSeconds(1));
            var failedProtocol = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            client.Status += code => { if (code == "engineProtocolFailed") failedProtocol.TrySetResult(); };
            await client.StartAsync(Environment.ProcessPath!, true, "outOfOrder");
            try { await client.SendAsync("refresh"); } catch (IOException) { }
            await failedProtocol.Task.WaitAsync(Deadline);
        });

        await Test("quit removes an unresponsive owned engine and its descendant", async () =>
        {
            var client = new EngineClient(TimeSpan.FromMilliseconds(250));
            EngineSnapshot? latest = null;
            client.Snapshot += value => latest = value;
            await client.StartAsync(Environment.ProcessPath!, true, "hang");
            int childId = int.Parse(latest!.Tasks.Single().Id, System.Globalization.CultureInfo.InvariantCulture);
            using Process child = Process.GetProcessById(childId);
            await client.DisposeAsync();
            await child.WaitForExitAsync().WaitAsync(Deadline);
            Check(child.HasExited, "Owned descendant exited");
            await client.DisposeAsync();
        });
        await Test("managed renderer uses the shared Swift motion and preserves reversal velocity", () =>
        {
            using var motion = new NativeMotion(Path.GetDirectoryName(engine)!, new(550, 20, 300, 32));
            motion.RetargetTo(new(480, 20, 440, 560), MotionRest.Panel, 0);
            var first = motion.At(1.0 / 60);
            Check(first.Bounds.Width > 300 && first.Bounds.Height > 32 && first.Content == 0, "Native first-frame reveal");
            Check(Math.Abs(first.Bounds.Y - 20) < 1e-9, "Fixed top anchor");
            var shown = motion.At(0.1);
            motion.RetargetTo(new(550, 20, 300, 32), MotionRest.Bar, 0.11);
            var reversal = motion.At(0.11);
            Check(reversal.Bounds == shown.Bounds && reversal.WidthVelocity == shown.WidthVelocity && reversal.HeightVelocity == shown.HeightVelocity,
                "Retarget from the last displayed position and velocity");
            var finished = motion.At(2);
            Check(finished.Finished && finished.Window == new MotionBounds(550, 20, 300, 32) && finished.Content == 0, "Exact folded geometry");
            var line = new MotionBounds(678, 20, 44, 4.5);
            motion.RetargetTo(line, MotionRest.Hidden, 3);
            var hidden = motion.At(5);
            Check(hidden.Drawing == line && hidden.Window.Height == 5 && hidden is { Hidden: 1, Feedback: 0, HandleOpacity: 1, Header: 0 }
                && hidden.Alert == default, "ABI 2 keeps fractional drawing bounds and clears the alert fields");
            motion.RetargetTo(new(674, 20, 52, 6), MotionRest.HiddenHover, 5);
            var feedback = motion.At(5.06);
            Check(Math.Abs(feedback.Feedback - 0.875) < 1e-9 && feedback.Hidden == 1 && feedback.WidthVelocity > 0,
                "Halfway through pointer feedback the Core ease-out has covered seven eighths of the distance");
            var alertBounds = new MotionBounds(410, 20, motion.AlertWidth, motion.AlertHeight);
            motion.RetargetTo(alertBounds, MotionRest.Alert, 6);
            var canvas = motion.CanvasAt(6);
            var face = motion.At(6.20).Alert;
            Check(face is { HasAlert: true, Shape: > 0 and < 1, SurfaceOpacity: 1, HeaderBlur: 3, DidLand: false, Reduced: false }
                && face.Reveal[0] > face.Reveal[1] && face.Reveal[1] > face.Reveal[2] && face.Reveal[2] > face.Reveal[3]
                && Math.Abs(face.Offset[1] + face.Reveal[1] - 1) < 1e-9 && Math.Abs(face.Blur[2] - 6 * face.Offset[2]) < 1e-9
                && Math.Abs(face.Scale[0] - (0.92 + 0.08 * face.Reveal[0])) < 1e-9 && face.Badge > 0 && face.Mark == 0,
                "The bridge preserves the alert face and the four staggered parts in wire order");
            var later = motion.At(6.36).Alert;
            Check(later.Reveal[3] > later.Reveal[4] && later.Reveal[4] > later.Reveal[5] && later.Reveal[5] > later.Reveal[6]
                && later.Offset[6] > later.Offset[5] && later.Blur[6] > later.Blur[5] && later.Scale[6] < later.Scale[5],
                "The final columns and summary use their own Core samples");
            var landed = motion.At(6.60);
            Check(landed.Alert is { DidLand: true, Mark: 1, HaloScale: > 1, HaloOpacity: > 0, Glow: > 0, Depth: 1, Wave: not 0 }
                && landed.Bounds == alertBounds && canvas.Width >= alertBounds.Width && canvas.Height >= alertBounds.Height,
                "Landing, mark, halo, wave, depth and glow survive canvas sampling");
            motion.RetargetTo(line, MotionRest.Hidden, 7, reduceMotion: true);
            Check(motion.At(7.075).Alert.Reduced && motion.At(7.16).Alert == default, "A reduced alert exit clears every face field");
            motion.Dispose();
            for (int index = 0; index < 50; index++)
            {
                using var another = new NativeMotion(Path.GetDirectoryName(engine)!, new(550, 20, 300, 32));
                Check(another.At(0).Finished, "Repeated motion ownership");
            }
            var layout = new NativeLayout(Path.GetDirectoryName(engine)!);
            var corner = layout.Measure(new(-1920, -400, 1920, 1080), new(-1872, -400, 1872, 1040),
                2, 0, 0, 4, false, 404, 402, 162, 135);
            Check(corner.Target == new MotionBounds(-32, 495, 32, 135) && corner.Position == 4 && corner.StripWidth == 32,
                "Original bottom-right strip geometry through the CLR");
            var offsetScreen = new MotionBounds(-1920, -400, 1920, 1080);
            var topTaskbar = new MotionBounds(-1872, -352, 1872, 992);
            var atTop = layout.PlaceAlert(offsetScreen, topTaskbar, true, corner.Target, IslandEdge.Free, 4, 580, 86);
            Check(atTop == new AlertPlacement(new(-1250, -352, 580, 86), 0, FlatSides.Top, false),
                "An attached Windows alert stays centered on its screen and clears a top taskbar");
            var fromStrip = layout.PlaceAlert(offsetScreen, topTaskbar, false, corner.Target, corner.Dock, corner.MotionAnchor, 580, 112);
            Check(fromStrip == new AlertPlacement(new(-580, 518, 580, 112), 4, FlatSides.Right, false),
                "A saved bottom-right position keeps the strip's corner on a negative-origin display");
            var wide = layout.Measure(new(-1920, -400, 1920, 1080), new(-1872, -400, 1872, 1040), 2, 0, 0, 4, false, 404, 402, 162, 135, 3);
            Check(wide.Target == new MotionBounds(-43, 495, 43, 135) && wide.StripWidth == 43, "The extra large size widens the strip through the bridge");
            var bars = new[] { 0, 1, 2, 3 }.Select(size => layout.Measure(new(0, 0, 1920, 1080), new(0, 0, 1920, 1040), 2, 0, 0, 0, false, 404, 402, 162, 135, size).HeaderHeight).ToArray();
            var attached = layout.Measure(new(0, 0, 1920, 1080), new(0, 0, 1920, 1040), 1, 0, 0, 0, false, 404, 402, 162, 135, 2);
            Check(bars.SequenceEqual(new double[] { 32, 36, 42, 48 }) && attached.HeaderHeight == 42 && attached.Attached,
                "Every bar takes its height from the size, attached ones too without a camera housing");
            return Task.CompletedTask;
        });
        Console.WriteLine($"Desktop integration: {passed} passed, {failed} failed.");
        return failed == 0 ? 0 : 1;
    }

    private static void Check(bool value, string message) { if (!value) throw new InvalidOperationException(message); }

    private static async Task<int> CheckQuota(string engine, string executable)
    {
        // Opt-in real-account check. Never print task metadata, identity or
        // diagnostic strings; the normal integration suite uses demo data.
        await using var client = new EngineClient();
        var ready = new TaskCompletionSource<EngineSnapshot>(TaskCreationOptions.RunContinuationsAsynchronously);
        client.Snapshot += snapshot =>
        {
            var source = snapshot.Sources.FirstOrDefault(value => value.Id == "codex:quota");
            if (source?.Available == true || source?.Reason != null) ready.TrySetResult(snapshot);
        };
        await client.StartAsync(engine, false, "en", new { enabledProviders = new[] { "codex" }, hideProjects = true, codexExecutable = executable });
        try
        {
            var snapshot = await ready.Task.WaitAsync(TimeSpan.FromSeconds(20));
            var quota = snapshot.Quota.FirstOrDefault(value => value.Provider == "codex");
            bool connected = snapshot.Sources.Any(value => value.Id == "codex:quota" && value.Available);
            Console.WriteLine(JsonSerializer.Serialize(new
            {
                connected, stale = quota?.Stale,
                failure = snapshot.Sources.FirstOrDefault(value => value.Id == "codex:quota")?.Failure,
                windows = quota?.Windows.Select(value => new { value.DurationMinutes, value.RemainingPercent }),
                diagnosticAvailable = snapshot.Sources.Any(value => value.Id == "codex:quota" && value.Reason != null)
            }));
            return connected ? 0 : 1;
        }
        catch (TimeoutException)
        {
            Console.WriteLine("{\"connected\":false,\"timeout\":true}"); return 1;
        }
    }

    private static async Task Fixture(string mode)
    {
        Console.InputEncoding = new UTF8Encoding(false);
        Console.OutputEncoding = new UTF8Encoding(false);
        async Task Write(object value)
        {
            byte[] data = JsonSerializer.SerializeToUtf8Bytes(value).Concat(new byte[] { 10 }).ToArray();
            Stream output = Console.OpenStandardOutput();
            if (mode == "fragmented") { foreach (byte part in data) await output.WriteAsync(new[] { part }); }
            else await output.WriteAsync(data);
            await output.FlushAsync();
        }
        await Write(new { protocolVersion = mode == "incompatible" ? 99 : 1, type = "hello", engine = "PacerEngine" });
        if (mode == "incompatible") { await Task.Delay(Timeout.Infinite); return; }
        ulong sequence = 0;
        Process? child = null;
        while (await Console.In.ReadLineAsync() is string line)
        {
            using var document = JsonDocument.Parse(line);
            string method = document.RootElement.GetProperty("method").GetString()!;
            string id = document.RootElement.GetProperty("id").GetString()!;
            if (method == "shutdown")
            {
                if (mode == "hang") { await Task.Delay(Timeout.Infinite); return; }
                await Write(new { protocolVersion = 1, type = "result", id, ok = true }); return;
            }
            if (mode == "hang" && child == null)
            {
                var start = new ProcessStartInfo(Environment.ProcessPath!) { UseShellExecute = false, CreateNoWindow = true };
                start.ArgumentList.Add("--hold"); child = Process.Start(start)!;
            }
            sequence++;
            await Write(new
            {
                protocolVersion = 1, type = "snapshot", sequence = mode == "outOfOrder" ? 1UL : sequence,
                demo = true, capturedAt = 1000, codexHooks = new { state = "running", updateAvailable = true },
                tasks = new[] { new { id = child?.Id.ToString() ?? "fixture", provider = "codex", title = "Fixture",
                    source = "local", phase = "running", stage = "thinking", stageLabel = "思考中" } },
                requests = Array.Empty<object>(), sources = Array.Empty<object>(), quota = Array.Empty<object>(), notices = Array.Empty<object>(),
                runningCount = 1, waitingCount = 0, rateIsFresh = false
            });
            await Write(new { protocolVersion = 1, type = "result", id, ok = true });
            if (mode == EngineCrashLogChecks.TruncatedFixture)
            {
                // Stops as an engine does when it fails while writing: error text with paths, half a frame, an exit code.
                Console.Error.Write("earlier line about D:\\private\\folder\nFixture/Engine.swift:7: Fatal error: could not read D:\\private\\folder\\file\nCurrent stack trace:\n0    0x00007ff81e20cea9\n");
                Console.Error.Flush();
                Stream output = Console.OpenStandardOutput();
                await output.WriteAsync(Encoding.UTF8.GetBytes("{\"protocolVersion\":1,\"type\":\"snap")); await output.FlushAsync();
                Environment.Exit(7);
            }
        }
    }
}
