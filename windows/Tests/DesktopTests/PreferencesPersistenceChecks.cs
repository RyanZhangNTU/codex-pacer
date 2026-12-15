using System.Reflection;
using System.Text.Json;
using System.Text.Json.Nodes;
using CodexPacer.Windows;

internal static class PreferencesPersistenceChecks
{
    internal static async Task Run(string enginePath)
    {
        string root = Path.Combine(Path.GetTempPath(), "pacer-persistence-中文-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(root);
        try
        {
            await using var engine = new EngineClient();
            await engine.StartAsync(enginePath, true, "en", referenceFixture: true);
            foreach (string method in new[] { "storageRecoveryStatus", "recoverFutureStorage" })
            {
                var status = await engine.QueryAsync<JsonElement>(method);
                Check(status.TryGetProperty("futureFiles", out var files) && files.GetArrayLength() == 0 && !engine.IsConnectionClosed,
                    "Recovery replies must pass the production protocol parser and keep demo isolated from real stores");
            }
            var alternate = new DesktopPreferences
            {
                Language = "zh-Hans", WelcomeGuideVersion = 4, WhatsNewVersion = "4.2.0", Position = "bottomRight", PositionChosen = true, DisplayMode = "floating", IslandAppearance = "classic",
                IslandPlacement = new(IslandEdge.Bottom, .35, 1),
                TaskbarMode = true, TaskbarConfiguration = TaskbarChecks.Layout,
                ExpandedQuotaStyle = "classic", CompactLayout = "{\"version\":9,\"leading\":[],\"trailing\":[],\"warnings\":[\"ssh\"]}",
                CompactSingleTask = "count", CompactMetric = "pace", CodexQuotaWindow = "7d", ClaudeQuotaWindow = "5h", QuotaRingOuter = "none", QuotaRingInner = "deepseek",
                DeepSeekPanelStyle = "simple", DeepSeekMode = "budget", DeepSeekBalanceSource = "apiKey", DeepSeekDailyBudget = 25, DeepSeekWeeklyBudget = 120,
                DeepSeekRingPeriod = "week", DeepSeekSpeedSource = "account", DeepSeekShowsTurnCost = false, SystemNotifications = true,
                TaskAlertSound = true, TaskAlertSoundName = TaskAlertSounds.SystemSounds.Names.LastOrDefault() ?? "",
                WarningKinds = ["ssh"], DeepSeekLowBalanceLine = 15, DeepSeekSpikeLimit = 8, CodexResetExpiryDays = 3, LastSettingsPane = "layout", SettingsLayoutTab = "expandedPanel",
                IslandHideMode = "always", IslandAlertPopups = false, HideProjects = true,
                ShowAppButtons = false, ShowEmbeddedCodexSessions = false, ShowEmbeddedClaudeSessions = false, MonitorWSL = false, MonitorSSH = false, ShowClaudeCloudProjects = false, RetentionMinutes = 240,
                CodexExecutable = @"C:\合成 path\codex.exe", CodexHome = @"C:\合成 path\.codex", ClaudeHome = @"C:\合成 path\.claude",
                ClaudeOrganization = "11111111-1111-4111-8111-111111111111", DeepseekHome = @"C:\合成 path\.dsh",
                ProviderModes = new() { ["codex"] = "enabled", ["claude"] = "disabled", ["deepseek"] = "automatic" },
                DisplaySelection = "specified", DisplayID = @"\\?\DISPLAY#SYNTHETIC", DisplayName = "QA Display", DisplayX = -1920, DisplayY = -120, ShowInFullscreen = true
            };
            var properties = typeof(DesktopPreferences).GetProperties(BindingFlags.Public | BindingFlags.Instance).Where(p => p.Name != "SchemaVersion").ToArray();
            int acknowledged = 0;
            foreach (var property in properties)
            {
                string file = Path.Combine(root, property.Name + ".json");
                var store = new PreferencesStore(file);
                var initial = store.Load().Value;
                await engine.SendAsync("configure", initial.EngineConfiguration());
                var session = new PreferencesSession(initial, value => engine.SendAsync("configure", value), store.Save, async value =>
                { acknowledged++; return await PreferencesAcknowledgement.ValidateAsync(engine, value); });
                Check(await session.ChangeAsync(value =>
                {
                    var next = value with { }; property.SetValue(next, property.GetValue(alternate));
                    if (property.Name == "CompactLayout") next = next with { WarningKinds = alternate.WarningKinds };
                    if (property.Name is "DisplaySelection" or "DisplayID") next = next with { DisplaySelection = alternate.DisplaySelection, DisplayID = alternate.DisplayID };
                    return next;
                }) == PreferencesApplyResult.Applied, property.Name + " must acknowledge and commit");
                var restart = new PreferencesStore(file).Load();
                Check(!restart.Unavailable, property.Name + " must survive a fresh store");
                Check(JsonSerializer.Serialize(property.GetValue(restart.Value)) == JsonSerializer.Serialize(property.GetValue(session.Current)), property.Name + " must survive restart without losing its value");
                Check(JsonDocument.Parse(File.ReadAllBytes(file)).RootElement.GetProperty("schemaVersion").GetInt32() == PreferencesCodec.Version, "Edits use the current storage schema");
            }
            Check(acknowledged == properties.Length, "Every persisted option must receive an engine acknowledgement, including host-only options");
            Check(properties.Length >= 37, "The persistence table must cover every public option");
            string fresh = Path.Combine(root, "new-profile", "preferences.json");
            Directory.CreateDirectory(Path.GetDirectoryName(fresh)!);
            try
            {
                var store = new PreferencesStore(fresh);
                Check(store.Load(registeredCloudDefault: () => true) is ({ ShowClaudeCloudProjects: true, DisplayMode: "automatic", TaskAlertSound: false }, false),
                    "An installer upgrade keeps the previous defaults even with an empty data directory");
                var firstLaunch = store.Load(migrateOptIns: true);
                var saved = JsonNode.Parse(File.ReadAllBytes(fresh))!.AsObject();
                var reopened = new PreferencesStore(fresh).Load();
                Check(firstLaunch is ({ ShowClaudeCloudProjects: false, DisplayMode: "floating", TaskbarMode: false }, false)
                    && saved["islandDisplayMode"]!.GetValue<string>() == "floating" && reopened is ({ DisplayMode: "floating" }, false),
                    "First launch saves Free Move and starts with cloud projects off, even before a preference edit");
                Check(firstLaunch.Value is { IslandAlertPopups: true, TaskAlertSound: true }
                    && saved["islandAlertPopups"]!.GetValue<bool>() && saved["taskAlertSound"]!.GetValue<bool>()
                    && reopened.Value is { IslandAlertPopups: true, TaskAlertSound: true },
                    "First launch saves both alert switches as on and restores them on restart");
                foreach (int schema in new[] { 1, PreferencesCodec.Version })
                {
                    File.WriteAllText(fresh, JsonSerializer.Serialize(new { schemaVersion = schema }));
                    var implicitMode = store.Load(migrateOptIns: true, durableEvidence: _ => false).Value;
                    Check(implicitMode.ShowClaudeCloudProjects &&
                        JsonNode.Parse(File.ReadAllBytes(fresh))!["showClaudeCloudProjects"]!.GetValue<bool>(), "Existing implicit on becomes explicit");
                    Check(implicitMode is { DisplayMode: "automatic", TaskAlertSound: false } && store.Save(implicitMode with { Language = "en" })
                        && new PreferencesStore(fresh).Load() is ({ DisplayMode: "automatic", TaskAlertSound: false }, false),
                        "Missing keys keep automatic mode and sound off through migration, an unrelated edit and relaunch");
                    Check(store.Save(new DesktopPreferences { IslandAlertPopups = false })
                        && store.Load(migrateOptIns: true).Value is { ShowClaudeCloudProjects: false, IslandAlertPopups: false, TaskAlertSound: false },
                        "Cloud projects, pop-up alerts and sound stay off when saved that way");
                }
                foreach (string mode in new[] { "automatic", "notch", "floating" })
                {
                    File.WriteAllText(fresh, JsonSerializer.Serialize(new { schemaVersion = PreferencesCodec.Version, islandDisplayMode = mode }));
                    var chosen = store.Load(migrateOptIns: true, durableEvidence: _ => false, registeredCloudDefault: () => false).Value;
                    Check(chosen.DisplayMode == mode && store.Save(chosen with { Language = "zh-Hans" })
                        && new PreferencesStore(fresh).Load().Value.DisplayMode == mode,
                        "A saved " + mode + " choice wins over the install record and survives relaunch");
                }
                File.Delete(fresh);
                File.WriteAllText(Path.Combine(Path.GetDirectoryName(fresh)!, "prior-state"), "");
                Check(store.Load() is ({ ShowClaudeCloudProjects: true, DisplayMode: "automatic", TaskAlertSound: false }, false),
                    "A portable copy with existing data keeps cloud projects on, automatic mode and sound off");
                Directory.CreateDirectory(Path.Combine(Path.GetDirectoryName(fresh)!, "Updates"));
                Check(store.Load(migrateOptIns: true, registeredCloudDefault: () => false).Value is { ShowClaudeCloudProjects: false, DisplayMode: "floating" },
                    "A fresh installer record takes precedence over existing files and update staging");
                Check(store.Load(registeredCloudDefault: () => true).Value is { ShowClaudeCloudProjects: false, DisplayMode: "floating", TaskAlertSound: true },
                    "Once persisted, the new profile's choices survive a later upgrade record");
            }
            finally { Directory.Delete(Path.GetDirectoryName(fresh)!, recursive: true); }
            await CheckAcknowledgement();
            CheckTransactions(root);
            CheckCanonicalKeys(root);
            CheckIslandPreferences(root);
            CheckTaskAlertSoundPreferences();
            CheckEmbeddedSessionKeys(root);
            await PreferencesRecoveryChecks.Run(root);
        }
        finally { foreach (string file in Directory.EnumerateFiles(root)) File.Delete(file); Directory.Delete(root); }
    }
    private static async Task CheckAcknowledgement()
    {
        var gate = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        int commands = 0, saves = 0;
        var session = new PreferencesSession(new(), _ => { commands++; return Task.CompletedTask; }, _ => { saves++; return true; },
            async value => { await gate.Task; return value; });
        var pending = session.ChangeAsync(value => value with { Language = "zh-Hans" });
        Check(!pending.IsCompleted && !session.Current.HideProjects && saves == 0 && commands == 0,
            "Host-only choices wait asynchronously for acknowledgement before touching disk or current state");
        gate.SetResult();
        Check(await pending == PreferencesApplyResult.Applied && saves == 1 && commands == 0,
            "Read-only preference acknowledgement never reconfigures collectors");
        var failed = new PreferencesSession(new(), _ => { commands++; return Task.CompletedTask; }, _ => { saves++; return true; },
            _ => Task.FromException<DesktopPreferences>(new IOException("Synthetic acknowledgement failure")));
        Check(await failed.ChangeAsync(value => value with { HideProjects = true }) == PreferencesApplyResult.EngineFailed
            && !failed.Current.HideProjects && saves == 1 && commands == 0, "A failed read-only acknowledgement cannot configure or save an edit");
    }
    private static void CheckTransactions(string root)
    {
        string file = Path.Combine(root, "concurrent.json"); var seed = new PreferencesStore(file);
        Check(seed.Save(new()), "Synthetic preferences initialize");
        var first = new PreferencesStore(file); var second = new PreferencesStore(file);
        var a = first.Load().Value; var b = second.Load().Value;
        Check(first.Save(a with { HideProjects = true }), "The first independent writer commits");
        byte[] before = File.ReadAllBytes(file);
        Check(!second.Save(b with { Language = "zh-Hans" }) && before.SequenceEqual(File.ReadAllBytes(file)), "A stale writer cannot erase another process's privacy edit");
        Check(second.Save(second.Load().Value with { Language = "zh-Hans" }) && new PreferencesStore(file).Load().Value.HideProjects,
            "A refreshed writer preserves the first edit");
        foreach (string damaged in new[] { "not JSON", "{\"schemaVersion\":3}", "{\"schemaVersion\":2,\"compactIslandLayout\":\"%%%\"}", new string('x', PreferencesStore.MaximumBytes + 1) })
        {
            File.WriteAllText(file, damaged); var store = new PreferencesStore(file, recoverDamagedFiles: false);
            Check(store.Load().Unavailable, "A damaged profile is reported");
            Check(!store.Save(new()) && File.ReadAllText(file) == damaged, "Saving after a failed read must preserve the original bytes");
        }
    }
    private static void CheckCanonicalKeys(string root)
    {
        string file = Path.Combine(root, "keys.json");
        File.WriteAllText(file, "{\"schemaVersion\":2,\"appLanguage\":\"future\",\"islandDisplayMode\":\"future\",\"floatingIsland\":true,\"compactSingleTask\":\"future\",\"compactMetric\":\"future\",\"quotaRingOuter\":\"\",\"quotaRingInner\":\"future\",\"futureOption\":42}");
        var store = new PreferencesStore(file); var value = store.Load();
        Check(!value.Unavailable && value.Value.Language == "system" && value.Value.CompactSingleTask == "stage" && value.Value.CompactMetric == "remaining", "Unknown preference strings use the Mac defaults");
        Check(value.Value.DisplayMode == "floating", "An unknown display mode retains the Mac legacy floatingIsland fallback");
        Check(value.Value.QuotaRingOuter == "none" && value.Value.QuotaRingInner == "future",
            "A present empty ring means no ring; another module's ring is kept and draws nothing until that module exists");
        Check(!value.Value.HasChosenPosition && value.Value.QuotaRingInner != new DesktopPreferences().QuotaRingInner, "Missing choices remain distinct from explicit empty ring choices");
        Check(store.Save(value.Value with { LastSettingsPane = "layout", RetentionMinutes = 60, Language = "en" }), "Canonical choices save");
        var saved = JsonNode.Parse(File.ReadAllBytes(file))!.AsObject();
        Check(saved["appLanguage"]!.GetValue<string>() == "en" && saved["settingsPane"]!.GetValue<string>() == "layout" && saved["settingsLayoutTab"]!.GetValue<string>() == "collapsedBar"
            && saved["completedRetentionMinutes"]!.GetValue<int>() == 60 && saved["futureOption"]!.GetValue<int>() == 42,
            "Mac keys and unknown future keys survive an edit");
        Check(!saved.ContainsKey("language") && !saved.ContainsKey("retentionMinutes") && !saved.ContainsKey("providerModes") && !saved.ContainsKey("islandPosition"), "The new profile has no duplicate aliases or invented position choice");
        File.WriteAllText(file, "{\"schemaVersion\":1,\"language\":\"zh-Hans\",\"position\":\"topLeft\",\"quotaRingOuter\":\"\"}");
        var legacy = new PreferencesStore(file); var old = legacy.Load();
        Check(!old.Unavailable && old.Value.HasChosenPosition && old.Value.QuotaRingOuter == "", "Version 1 keeps its corner and automatic ring semantics");
        Check(legacy.Save(old.Value) && new PreferencesStore(file).Load().Value.Language == "zh-Hans", "Legacy preferences migrate on the next successful edit");
        Check(!JsonNode.Parse(File.ReadAllBytes(file))!.AsObject().ContainsKey("quotaRingOuter"), "A migrated automatic ring is absent, as in Mac UserDefaults");
    }
    private static void CheckIslandPreferences(string root)
    {
        string file = Path.Combine(root, "island.json");
        File.WriteAllText(file, """{"schemaVersion":2,"appLanguage":"en","minimalNotch":true,"autoAvoidApps":true,"avoidBrowsers":false,"avoidAppPaths":["example.exe"],"expandOnTaskEnd":false,"futureOption":42}""");
        var store = new PreferencesStore(file, recoverDamagedFiles: false);
        var loaded = store.Load();
        Check(!loaded.Unavailable && loaded.Value.Language == "en" && loaded.Value is { IslandHideMode: "never", IslandAlertPopups: true, SettingsLayoutTab: "collapsedBar" },
            "Retired options load without recovery and leave the new choices at their defaults");
        foreach (string mode in new[] { "idle", "always", "never" })
        {
            var value = loaded.Value with { IslandHideMode = mode, IslandAlertPopups = false, SettingsLayoutTab = "expandedPanel" };
            Check(store.Save(value), "The new island choices save");
            var saved = new PreferencesStore(file).Load();
            Check(!saved.Unavailable && saved.Value.IslandHideMode == mode && !saved.Value.IslandAlertPopups && saved.Value.SettingsLayoutTab == "expandedPanel",
                "The hide mode, alert switch and editor tab survive reopening the file");
        }
        var json = JsonNode.Parse(File.ReadAllBytes(file))!.AsObject();
        Check(new[] { "minimalNotch", "autoAvoidApps", "avoidBrowsers", "avoidAppPaths", "expandOnTaskEnd" }.All(key => !json.ContainsKey(key))
            && json["futureOption"]!.GetValue<int>() == 42, "Only the retired keys are discarded");
        json["islandHideMode"] = "future"; json["settingsLayoutTab"] = "future";
        File.WriteAllText(file, json.ToJsonString());
        var unknown = new PreferencesStore(file, recoverDamagedFiles: false).Load();
        Check(!unknown.Unavailable && unknown.Value is { IslandHideMode: "never", SettingsLayoutTab: "collapsedBar", IslandAlertPopups: false },
            "Unrecognized modes use their defaults and preserve the alert switch");
        foreach (var (old, pane, tab) in new[] { ("collapsed", "layout", "collapsedBar"), ("collapsedBar", "layout", "collapsedBar"),
            ("expandedPanel", "layout", "expandedPanel"), ("showExpand", "position", "expandedPanel"),
            ("collapseExpand", "position", "expandedPanel"), ("appearance.position", "position", "expandedPanel") })
        {
            json["settingsPane"] = old; json["settingsLayoutTab"] = "expandedPanel";
            File.WriteAllText(file, json.ToJsonString());
            var migrated = new PreferencesStore(file).Load();
            Check(!migrated.Unavailable && migrated.Value.LastSettingsPane == pane && migrated.Value.SettingsLayoutTab == tab, "Stored destination " + old);
        }
        var legacy = PreferencesCodec.Decode("""{"schemaVersion":1,"lastSettingsPane":"collapseExpand","settingsLayoutTab":"expandedPanel"}"""u8);
        Check(legacy is { LastSettingsPane: "position", SettingsLayoutTab: "expandedPanel" }, "The legacy pane moves without changing the Layout tab");
    }
    private static void CheckTaskAlertSoundPreferences()
    {
        var catalog = TaskAlertSounds.SystemSounds;
        string fallback = catalog.Names.Contains("Windows Notify System Generic") ? "Windows Notify System Generic" : catalog.Names.FirstOrDefault() ?? "";
        var defaults = PreferencesCodec.Decode("""{"schemaVersion":2}"""u8);
        Check(!defaults.TaskAlertSound && defaults.TaskAlertSoundName == fallback, "A file without sound settings keeps sound off and the Windows default selected");

        string selected = catalog.Names.LastOrDefault(name => name != fallback) ?? fallback;
        var chosen = defaults with { TaskAlertSound = true, TaskAlertSoundName = selected };
        byte[] encoded = PreferencesCodec.Encode(chosen);
        using var json = JsonDocument.Parse(encoded);
        Check(json.RootElement.GetProperty("taskAlertSound").GetBoolean() && json.RootElement.GetProperty("taskAlertSoundName").GetString() == selected,
            "Task sound choices use the shared keys");
        var restored = PreferencesCodec.Decode(encoded);
        Check(restored.TaskAlertSound && restored.TaskAlertSoundName == selected, "Task sound choices survive reopening the profile");
        var configuration = JsonSerializer.SerializeToElement(restored.EngineConfiguration());
        Check(configuration.GetProperty("taskAlertSound").GetBoolean() && !configuration.TryGetProperty("taskAlertSoundName", out _),
            "The engine receives the sound switch and the desktop owns the file name");
        var missing = PreferencesCodec.Decode("""{"schemaVersion":2,"taskAlertSound":true,"taskAlertSoundName":"../missing"}"""u8);
        Check(missing.TaskAlertSound && missing.TaskAlertSoundName == fallback, "An unknown sound uses the Windows default");
        var damaged = PreferencesCodec.Decode("""{"schemaVersion":2,"taskAlertSound":"on","taskAlertSoundName":7,"appLanguage":"en"}"""u8);
        Check(!damaged.TaskAlertSound && damaged.TaskAlertSoundName == fallback && damaged.Language == "en",
            "Invalid sound values leave the rest of the profile readable");
    }

    private static void CheckEmbeddedSessionKeys(string root)
    {
        string file = Path.Combine(root, "embedding.json");
        File.WriteAllText(file, "{\"schemaVersion\":2,\"showEmbeddedCodexSessions\":false,\"showEmbeddedClaudeSessions\":true,\"futureOption\":42}");
        var loaded = new PreferencesStore(file).Load();
        Check(!loaded.Unavailable && !loaded.Value.ShowEmbeddedCodexSessions && loaded.Value.ShowEmbeddedClaudeSessions,
            "Schema 2 reads the independent Mac keys without borrowing another provider's visibility");
        foreach (var (codex, claude) in new[] { (true, false), (false, false), (false, true), (true, true) })
        {
            var store = new PreferencesStore(file);
            Check(store.Save(store.Load().Value with { ShowEmbeddedCodexSessions = codex, ShowEmbeddedClaudeSessions = claude }), "Both visibility choices save independently");
            var restarted = new PreferencesStore(file).Load();
            Check(!restarted.Unavailable && restarted.Value.ShowEmbeddedCodexSessions == codex && restarted.Value.ShowEmbeddedClaudeSessions == claude,
                "Restart preserves all combinations of the two provider switches");
            using var saved = JsonDocument.Parse(File.ReadAllBytes(file)); var json = saved.RootElement;
            Check(json.GetProperty("schemaVersion").GetInt32() == 2 && json.GetProperty("showEmbeddedCodexSessions").GetBoolean() == codex
                && json.GetProperty("showEmbeddedClaudeSessions").GetBoolean() == claude && json.GetProperty("futureOption").GetInt32() == 42,
                "Edits use schema 2 and the exact Mac boolean keys while preserving unknown options");
        }
        File.WriteAllText(file, "{\"schemaVersion\":2}");
        var missing = new PreferencesStore(file).Load();
        Check(!missing.Unavailable && missing.Value.ShowEmbeddedCodexSessions && missing.Value.ShowEmbeddedClaudeSessions,
            "Missing schema 2 visibility keys default to on for both providers");
        File.WriteAllText(file, "{\"schemaVersion\":1,\"showEmbeddedCodexSessions\":false}");
        var legacy = new PreferencesStore(file); var first = legacy.Load();
        Check(!first.Unavailable && !first.Value.ShowEmbeddedCodexSessions && first.Value.ShowEmbeddedClaudeSessions && legacy.Save(first.Value),
            "An older single-switch profile migrates without hiding Claude's sessions");
        using var migrated = JsonDocument.Parse(File.ReadAllBytes(file));
        Check(migrated.RootElement.GetProperty("schemaVersion").GetInt32() == 2 && migrated.RootElement.GetProperty("showEmbeddedClaudeSessions").GetBoolean(),
            "The migrated profile writes the new Claude default with its Mac key");
    }
    private static void Check(bool condition, string message) { if (!condition) throw new InvalidOperationException(message); }
}
