using System.Text.Json;
using CodexPacer.Windows;

internal static class PreferencesChecks
{
    internal static DesktopPreferences Run()
    {
        TaskbarChecks.Run();
        DeepSeekAmounts();
        // Branches that each add an option must not push the merged payload past the engine's limit.
        int keys = PreferencesAcknowledgement.Payload(new DesktopPreferences { CompactBarConfiguration = "{}" }).Count;
        Check(keys <= PreferencesAcknowledgement.KeyLimit - 16,
            $"The preference acknowledgement keeps room below the engine's key limit ({keys} of {PreferencesAcknowledgement.KeyLimit})");
        string root = Path.GetFullPath(Path.Combine(Path.GetTempPath(), "pacer-prefs-" + Guid.NewGuid().ToString("N")));
        string file = Path.Combine(root, "preferences.json");
        // Maintenance's inspection mode must remain read-only, including on damage.
        var store = new PreferencesStore(file, recoverDamagedFiles: false);
        try
        {
            var freshRequest = JsonSerializer.SerializeToElement(CompactBarSettings.Request(new(), "en", ["deepseek"]));
            Check(freshRequest.GetProperty("useQuotaComponents").GetBoolean() && !freshRequest.TryGetProperty("options", out _)
                && !freshRequest.TryGetProperty("layout", out _) && !freshRequest.TryGetProperty("warnings", out _)
                && !freshRequest.TryGetProperty("componentOptions", out _), "A fresh projection asks Core for the standard bar");
            var missing = store.Load();
            Check(!missing.Unavailable && missing.Value.IsValid && !Directory.Exists(root), "Missing settings must use defaults without creating files");
            Check(missing.Value.IslandAppearance == "liquidGlass", "The appearance default matches the Mac preference");
            Check(missing.Value.ShowEmbeddedCodexSessions && missing.Value.ShowEmbeddedClaudeSessions, "Both independent embedding preferences default to visible");
            const string alias = "remote-ssh-discovered:lab", managed = "remote-ssh-codex-managed:019a0000-0000-7000-8000-000000000001";
            var off = missing.Value.SetSSHHost(alias, false).SetSSHHost(managed, false);
            Check(missing.Value.SshHostsOff.Length == 0 && store.Save(off) && store.Load().Value.SshHostsOff.SequenceEqual(new[] { managed, alias }),
                "Alias and Desktop host IDs persist in the order disabled");
            using (var config = JsonDocument.Parse(JsonSerializer.Serialize(off.SetSSHHost(alias, true).EngineConfiguration())))
                Check(config.RootElement.GetProperty("sshHostsOff").EnumerateArray().Select(id => id.GetString()).SequenceEqual(new[] { managed }),
                    "Re-enabling one host leaves the other disabled in the engine");
            var ids = Enumerable.Range(0, 70).Select(i => "remote-ssh-discovered:host-" + i).ToArray();
            var mixed = new object[] { false, null!, "", "wsl:ubuntu", "remote-ssh-discovered:-bad", ids[0] }.Concat(ids);
            var damagedHosts = JsonSerializer.SerializeToUtf8Bytes(new { schemaVersion = 2, monitorSSH = false, sshHostsOff = mixed });
            var bounded = PreferencesCodec.Decode(damagedHosts);
            Check(!bounded.MonitorSSH && bounded.SshHostsOff.SequenceEqual(ids.Take(64)) &&
                bounded.SetSSHHost(ids[69], false).SshHostsOff.SequenceEqual(ids.Take(63).Prepend(ids[69])),
                "Invalid and duplicate IDs use no slots, and the latest switch is kept at the limit");
            Check(PreferencesCodec.Decode(JsonSerializer.SerializeToUtf8Bytes(new { schemaVersion = 2, sshHostsOff = true })).SshHostsOff.Length == 0,
                "An invalid list uses the default");
            var original = new DesktopPreferences
            {
                Language = "zh-Hans", Position = "topRight", DisplayMode = "notch", IslandAppearance = "classic", ExpandedQuotaStyle = "classic", PositionChosen = true, LastSettingsPane = "appearance", HideProjects = true, ShowAppButtons = false, ShowEmbeddedCodexSessions = false, RetentionMinutes = 60,
                CodexHome = @"C:\中文 space\.codex", CodexExecutable = @"C:\tools 中文\codex.exe",
                DeepSeekPanelStyle = "simple", DeepSeekMode = "budget", DeepSeekDailyBudget = 12.5, DeepSeekWeeklyBudget = 70,
                DeepSeekRingPeriod = "week", DeepSeekSpeedSource = "account", DeepSeekShowsTurnCost = false, DeepSeekBalanceSource = "apiKey", DeepSeekProgressRing = false,
                CompactLayout = "{\"version\":9,\"leading\":[\"firstOutput\",\"activity\"],\"trailing\":[\"quota\"]}",
                CompactSingleTask = "count", CompactMetric = "pace", CodexQuotaWindow = "5h", ClaudeQuotaWindow = "7d", QuotaRingOuter = "claude", QuotaRingInner = "none",
                ProviderModes = new() { ["codex"] = "disabled", ["claude"] = "automatic", ["deepseek"] = "disabled" }
            };
            Check(store.Save(original), "Valid preferences must save");
            var restored = store.Load();
            Check(!restored.Unavailable && restored.Value.Language == "zh-Hans" && restored.Value.Position == "topRight"
                && restored.Value.DisplayMode == "notch" && restored.Value.ExpandedQuotaStyle == "classic" && restored.Value.PositionChosen == true && restored.Value.LastSettingsPane == "appearance"
                && restored.Value.CodexHome == original.CodexHome && restored.Value.CodexExecutable == original.CodexExecutable
                && restored.Value.DeepSeekPanelStyle == "simple" && restored.Value.DeepSeekMode == "budget" && restored.Value.DeepSeekDailyBudget == 12.5
                && restored.Value.DeepSeekWeeklyBudget == 70 && restored.Value.DeepSeekRingPeriod == "week" && restored.Value.DeepSeekSpeedSource == "account" && !restored.Value.DeepSeekShowsTurnCost
                && restored.Value.DeepSeekBalanceSource == "apiKey" && !restored.Value.DeepSeekProgressRing
                && File.ReadAllText(file).Contains("\"deepseekProgressRing\": false") && !File.ReadAllText(file).Contains("deepSeekProgressRing")
                && restored.Value.CompactLayout == original.CompactLayout && restored.Value.CompactSingleTask == "count" && restored.Value.CompactMetric == "pace"
                && restored.Value.CodexQuotaWindow == "5h" && restored.Value.ClaudeQuotaWindow == "7d" && restored.Value.QuotaRingOuter == "claude" && restored.Value.QuotaRingInner == "none"
                && restored.Value.ProviderModes["codex"] == "disabled" && restored.Value.ProviderModes["claude"] == "automatic"
                && restored.Value.HideProjects && !restored.Value.ShowAppButtons && !restored.Value.ShowEmbeddedCodexSessions && restored.Value.RetentionMinutes == 60, "Unicode source choices, module modes and display preferences must survive relaunch");
            // The collapsed bar's size, component choices and the new materials, under the Mac's keys.
            const string choices = """{"version":1,"ringLayout":"single","firstReading":{"provider":"codex","measure":"5h"},"secondReading":{"provider":"claude","measure":"window:model-week","bucket":"claude/model/abc"},"ringDim":false,"warningLimit":0}""";
            Check(store.Save(original with { CompactBarSize = "large", CompactComponentOptions = choices, IslandAppearance = "graphite", CompactSingleTask = "percent" }),
                "The bar size, component choices, graphite and the percent core must save");
            var sized = store.Load().Value; string saved = File.ReadAllText(file);
            Check(sized.CompactBarSize == "large" && sized.CompactComponentOptions == choices && sized.IslandAppearance == "graphite" && sized.CompactSingleTask == "percent"
                && saved.Contains("\"compactBarSize\": \"large\"") && saved.Contains("\"compactComponentOptions\": \"" + Convert.ToBase64String(System.Text.Encoding.UTF8.GetBytes(choices)) + "\""),
                "Component choices are stored as the Mac's data and survive relaunch");
            var legacyRoot = System.Text.Json.Nodes.JsonNode.Parse(saved)!.AsObject();
            const string configuration = """{"version":1,"leading":["activity"],"trailing":[],"quotas":{},"warnings":["ssh"],"singleTask":"stage","options":{"warningStyle":"dot"}}""";
            Check(store.Save(sized with { CompactBarConfiguration = configuration, WarningKinds = ["ssh"] }), "A quota configuration saves beside the legacy settings");
            var edited = store.Load();
            var stored = System.Text.Json.Nodes.JsonNode.Parse(File.ReadAllBytes(file))!.AsObject();
            Check(!edited.Unavailable && edited.Value.CompactBarConfiguration == configuration && edited.Value.WarningKinds.SequenceEqual(["ssh"])
                && !DesktopPreferences.WarningsOnBar(configuration) && stored["schemaVersion"]!.GetValue<int>() == 2
                && stored["compactBarConfiguration"]!.GetValue<string>() == Convert.ToBase64String(System.Text.Encoding.UTF8.GetBytes(configuration)),
                "The configuration round trips as UTF-8 data in schema 2");
            var savedRequest = JsonSerializer.SerializeToElement(CompactBarSettings.Request(edited.Value, "en", ["deepseek"]));
            Check(savedRequest.GetProperty("configuration").GetString() == configuration && !savedRequest.TryGetProperty("options", out _)
                && !savedRequest.TryGetProperty("layout", out _), "A saved configuration supersedes every migration input");
            foreach (string key in new[] { "compactIslandLayout", "compactComponentOptions", "compactSingleTask", "compactMetric", "quotaWindowID",
                "claudeQuotaWindowID", "moduleWindows", "quotaRingOuter", "quotaRingInner", "deepseekRingPeriod" })
                Check(System.Text.Json.Nodes.JsonNode.DeepEquals(stored[key], legacyRoot[key]), "Legacy setting changed: " + key);
            string atLimit = configuration.PadRight(CompactBarSettings.ByteLimit);
            stored["compactBarConfiguration"] = Convert.ToBase64String(System.Text.Encoding.UTF8.GetBytes(atLimit));
            Check(PreferencesCodec.Decode(JsonSerializer.SerializeToUtf8Bytes(stored)).CompactBarConfiguration == atLimit,
                "The 32,768-byte limit includes its endpoint");
            foreach (string damaged in new[] { "@", Convert.ToBase64String(new byte[] { 0xff }), Convert.ToBase64String("{}"u8),
                Convert.ToBase64String("{"u8), Convert.ToBase64String(System.Text.Encoding.UTF8.GetBytes(atLimit + " ")) })
            {
                stored["compactBarConfiguration"] = damaged;
                var recoveredConfig = PreferencesCodec.Decode(JsonSerializer.SerializeToUtf8Bytes(stored));
                Check(recoveredConfig.CompactBarConfiguration == null && recoveredConfig.CompactLayout == sized.CompactLayout &&
                    recoveredConfig.DeepSeekRingPeriod == "week", "A damaged configuration falls back to the saved legacy bar");
            }
            // The expanded panel's blocks and choices, also as the Mac's data; damage reads as unset.
            const string panelLayout = "{\"blocks\":[\"claude\",\"tasks\"],\"version\":1}";
            string panelOptions = PanelChoices.With(PanelChoices.With(null, "rowFields", new[] { "rate", "model" }), "pageSize", 5);
            Check(store.Save(original with { ExpandedPanelLayout = panelLayout, ExpandedPanelOptions = panelOptions, IslandExpandMode = "click", LastSettingsPane = "layout", SettingsLayoutTab = "expandedPanel" }), "The panel's layout and choices must save");
            var panel = store.Load().Value; saved = File.ReadAllText(file);
            Check(panel.ExpandedPanelLayout == panelLayout && panel.ExpandedPanelOptions == panelOptions && panel.LastSettingsPane == "layout" && panel.SettingsLayoutTab == "expandedPanel"
                && panel.IslandExpandMode == "click" && saved.Contains("\"islandExpandMode\": \"click\"")
                && saved.Contains("\"expandedPanelLayout\": \"" + Convert.ToBase64String(System.Text.Encoding.UTF8.GetBytes(panelLayout)) + "\"")
                && saved.Contains("\"expandedPanelOptions\": \"") && System.Text.Json.Nodes.JsonNode.Parse(panelOptions)!["rowFields"]!.AsArray().Count == 2,
                "The panel's layout and choices are stored as the Mac's data and survive relaunch");
            var damagedPanel = System.Text.Json.Nodes.JsonNode.Parse(saved)!.AsObject(); damagedPanel["expandedPanelLayout"] = "not base64!"; damagedPanel["expandedPanelOptions"] = Convert.ToBase64String(new byte[] { 0xff, 0xfe });
            damagedPanel["islandExpandMode"] = "future";
            File.WriteAllText(file, damagedPanel.ToJsonString());
            var panelRecovered = store.Load();
            Check(!panelRecovered.Unavailable && panelRecovered.Value.ExpandedPanelLayout == null && panelRecovered.Value.ExpandedPanelOptions == null
                && panelRecovered.Value.IslandExpandMode == "hover" && panelRecovered.Value.CompactLayout == original.CompactLayout && panelRecovered.Value.LastSettingsPane == "layout" && panelRecovered.Value.SettingsLayoutTab == "expandedPanel",
                "A damaged panel layout or choice reads as automatic and default without touching other settings");
            Check(!store.Save(original with { IslandAppearance = "tinted" }), "The retired tinted material cannot be saved");
            Check(store.Save(original with { IslandAppearance = "liquidGlassLight" }) && store.Load().Value.IslandAppearance == "liquidGlassLight", "Light Liquid Glass is a saved material");
            Check(store.Save(original with { IslandAppearance = "graphite" }) && store.Load().Value.IslandAppearance == "graphite", "Graphite is a saved material");
            Check(!store.Save(original with { CompactBarSize = "huge" }) && !store.Save(original with { CompactComponentOptions = new string('x', CompactChoices.ByteLimit + 1) }),
                "Invalid sizes and oversized choices cannot replace saved settings");
            var damagedChoices = System.Text.Json.Nodes.JsonNode.Parse(File.ReadAllText(file))!.AsObject();
            damagedChoices["compactComponentOptions"] = "@@not base64@@"; damagedChoices["compactBarSize"] = "future-size";
            File.WriteAllText(file, damagedChoices.ToJsonString());
            var recovered = store.Load();
            Check(!recovered.Unavailable && recovered.Value.CompactComponentOptions == null && recovered.Value.CompactBarSize == "standard"
                && recovered.Value.IslandAppearance == "graphite", "Damaged choices and a future size fall back without losing the other settings");
            Check(store.Save(original), "The original settings save again");
            byte[] before = File.ReadAllBytes(file);
            var independentlyHidden = original with { ShowEmbeddedCodexSessions = true, ShowEmbeddedClaudeSessions = false };
            Check(store.Save(independentlyHidden) && store.Load().Value.ShowEmbeddedCodexSessions && !store.Load().Value.ShowEmbeddedClaudeSessions,
                "Hiding Claude embedding cannot borrow or overwrite Codex's separate preference");
            using (var config = JsonDocument.Parse(JsonSerializer.Serialize(independentlyHidden.EngineConfiguration())))
                Check(config.RootElement.GetProperty("showEmbeddedCodexSessions").GetBoolean() && !config.RootElement.GetProperty("showEmbeddedClaudeSessions").GetBoolean(),
                    "The acknowledged engine configuration carries both Mac preference keys independently");
            // Settings → Collaboration, the Claude → Codex pair: off until turned on; model, effort and fast mode follow Codex;
            // runs may write in the project with network. Choices live under the Mac's per-pair keys and reach the engine.
            Check(!original.CodexDelegation && original is { CodexDelegationTrigger: "ask", CodexDelegationFollowModel: true, CodexDelegationModel: "",
                    CodexDelegationFollowEffort: true, CodexDelegationEffort: "high", CodexDelegationFollowFast: true, CodexDelegationFast: false,
                    CodexDelegationRecords: "turn", CodexDelegationRecordsHours: 24, CodexDelegationSandbox: "workspace-write-network", CodexDelegationWorktree: false,
                    CodexDelegationInstructions: "", CodexDelegationMemory: false, CodexDelegationConcurrency: 3, CodexDelegationQuotaFloor: 0 }
                && original.DelegationIsDefault && original.DelegationAdvancedIsDefault,
                "Collaboration starts off, follows Codex, clears its threads at turn end and writes in the project with network");
            var picked = original.SetDelegationFollowFast(false, true).SetDelegationFollowEffort(false, "low");
            Check(picked.CodexDelegationFast && picked.CodexDelegationEffort == "low", "First manual choice starts at the Codex defaults");
            var remembered = (picked with { CodexDelegationFast = false, CodexDelegationEffort = "high" })
                .SetDelegationFollowFast(true, null).SetDelegationFollowEffort(true, null);
            Check(store.Save(remembered) && store.Load().Value.SetDelegationFollowFast(false, true).SetDelegationFollowEffort(false, "low") is { CodexDelegationPickedFast: true, CodexDelegationFast: false,
                CodexDelegationPickedEffort: true, CodexDelegationEffort: "high" } && remembered.RestoringDelegationDefaults().DelegationIsDefault,
                "Default-valued manual choices are remembered while following Codex");
            var delegation = original with { CodexDelegation = true, CodexDelegationTrigger = "command", CodexDelegationFollowModel = false, CodexDelegationModel = "gpt-6.2-sol",
                CodexDelegationFollowEffort = false, CodexDelegationEffort = "xhigh", CodexDelegationFollowFast = false, CodexDelegationFast = true,
                CodexDelegationRecords = "timed", CodexDelegationRecordsHours = 72, CodexDelegationSandbox = "read-only", CodexDelegationWorktree = true,
                CodexDelegationInstructions = "Answer in English.\nDon't edit tests.", CodexDelegationMemory = true, CodexDelegationConcurrency = 2, CodexDelegationQuotaFloor = 20,
                CodexDelegationIntroDone = true, CodexDelegationIntroRan = true, CodexDelegationIntroFinished = true };
            Check(store.Save(delegation) && store.Load().Value is { CodexDelegation: true, CodexDelegationTrigger: "command", CodexDelegationFollowModel: false,
                    CodexDelegationModel: "gpt-6.2-sol", CodexDelegationFollowEffort: false, CodexDelegationEffort: "xhigh", CodexDelegationFollowFast: false,
                    CodexDelegationFast: true, CodexDelegationRecords: "timed", CodexDelegationRecordsHours: 72, CodexDelegationSandbox: "read-only",
                    CodexDelegationWorktree: true, CodexDelegationInstructions: "Answer in English.\nDon't edit tests.", CodexDelegationMemory: true,
                    CodexDelegationConcurrency: 2, CodexDelegationQuotaFloor: 20, CodexDelegationIntroDone: true, CodexDelegationIntroRan: true,
                    CodexDelegationIntroFinished: true },
                "Collaboration's choices and its guide's progress survive a restart");
            var pairKeys = System.Text.Json.Nodes.JsonNode.Parse(File.ReadAllText(file))!.AsObject();
            Check(pairKeys["collaboration.claude>codex.enabled"]?.GetValue<bool>() == true && pairKeys["collaboration.claude>codex.model"]?.GetValue<string>() == "gpt-6.2-sol"
                && pairKeys["collaboration.claude>codex.followModel"]?.GetValue<bool>() == false && pairKeys["collaboration.claude>codex.recordsHours"]?.GetValue<int>() == 72
                && pairKeys["collaboration.claude>codex.concurrency"]?.GetValue<int>() == 2 && pairKeys["collaboration.claude>codex.quotaFloor"]?.GetValue<int>() == 20
                && pairKeys["collaboration.claude>codex.introDone"]?.GetValue<bool>() == true && pairKeys["collaboration.claude>codex.introFinished"]?.GetValue<bool>() == true
                && !pairKeys.ContainsKey("codexDelegation") && !pairKeys.ContainsKey("codexDelegationModel"),
                "Collaboration's choices are stored under the Mac's per-pair keys");
            Check(delegation.RestoringDelegationDefaults() is { CodexDelegationIntroDone: true, CodexDelegationIntroRan: true, CodexDelegationIntroFinished: true },
                "Restore Defaults leaves the guide's progress alone");
            Check(DesktopPreferences.DelegationConcurrency.SequenceEqual([1, 2, 3, 4, 0]), "No Limit follows the four run counts");
            var unlimited = delegation with { CodexDelegationConcurrency = 0 };
            Check(store.Save(unlimited) && store.Load().Value.CodexDelegationConcurrency == 0
                && unlimited.RestoringDelegationDefaults().CodexDelegationConcurrency == 3, "No Limit survives a restart and resets to three");
            using (var config = JsonDocument.Parse(JsonSerializer.Serialize(unlimited.EngineConfiguration())))
                Check(config.RootElement.GetProperty("codexDelegation").GetProperty("maxConcurrent").GetInt32() == 0,
                    "No Limit sends an explicit zero to the engine");
            Check(store.Save(delegation), "Restore the numbered limit");
            using (var config = JsonDocument.Parse(JsonSerializer.Serialize(delegation.EngineConfiguration())))
            {
                var value = config.RootElement.GetProperty("codexDelegation");
                Check(value.GetProperty("enabled").GetBoolean() && value.GetProperty("trigger").GetString() == "command"
                    && value.GetProperty("model").GetString() == "gpt-6.2-sol" && value.GetProperty("effort").GetString() == "xhigh" && value.GetProperty("fast").GetBoolean()
                    && value.GetProperty("records").GetString() == "timed" && value.GetProperty("recordsHours").GetInt32() == 72
                    && value.GetProperty("sandbox").GetString() == "read-only" && value.GetProperty("worktree").GetBoolean()
                    && value.GetProperty("instructions").GetString() == "Answer in English.\nDon't edit tests." && value.GetProperty("memory").GetBoolean()
                    && value.GetProperty("maxConcurrent").GetInt32() == 2 && value.GetProperty("quotaFloor").GetInt32() == 20,
                    "Collaboration's choices reach the engine");
            }
            // A remembered pick stays saved while the choice follows Codex again; the engine then gets no value.
            using (var config = JsonDocument.Parse(JsonSerializer.Serialize((delegation with { CodexDelegationFollowModel = true, CodexDelegationFollowEffort = true,
                       CodexDelegationFollowFast = true, CodexDelegationQuotaFloor = 0 }).EngineConfiguration())))
            {
                var value = config.RootElement.GetProperty("codexDelegation");
                Check(value.GetProperty("model").ValueKind == JsonValueKind.Null && value.GetProperty("effort").ValueKind == JsonValueKind.Null
                    && value.GetProperty("fast").ValueKind == JsonValueKind.Null && value.GetProperty("quotaFloor").ValueKind == JsonValueKind.Null,
                    "Following Codex sends no model, effort or fast mode, and no quota floor sends none");
            }
            var restoredPair = delegation.RestoringDelegationDefaults();
            Check(restoredPair.CodexDelegation && restoredPair.DelegationIsDefault && !delegation.DelegationIsDefault && !delegation.DelegationAdvancedIsDefault
                && restoredPair.Language == delegation.Language && (original with { CodexDelegationTrigger = "command" }).DelegationAdvancedIsDefault,
                "Restore Defaults resets only the pair's choices and keeps its switch");
            // Keys from builds before the pairs are ignored and dropped at the next save.
            var earlier = System.Text.Json.Nodes.JsonNode.Parse(File.ReadAllText(file))!.AsObject();
            earlier["collaboration.claude>codex.enabled"] = false; earlier["codexDelegation"] = true; earlier["codexDelegationRows"] = false; earlier["codexDelegationTimeout"] = 120;
            File.WriteAllText(file, earlier.ToJsonString());
            var ignored = store.Load();
            Check(!ignored.Unavailable && !ignored.Value.CodexDelegation && ignored.Value.CodexDelegationModel == "gpt-6.2-sol"
                && store.Save(ignored.Value) && !File.ReadAllText(file).Contains("\"codexDelegationTimeout\""),
                "Earlier Codex for Claude keys are ignored and dropped");
            // A damaged choice falls back to its default without losing the others.
            var damagedPair = System.Text.Json.Nodes.JsonNode.Parse(File.ReadAllText(file))!.AsObject();
            damagedPair["collaboration.claude>codex.sandbox"] = "everything"; damagedPair["collaboration.claude>codex.recordsHours"] = 5;
            damagedPair["collaboration.claude>codex.model"] = "bad model!";
            File.WriteAllText(file, damagedPair.ToJsonString());
            var pairRecovered = store.Load();
            Check(!pairRecovered.Unavailable && pairRecovered.Value is { CodexDelegationSandbox: "workspace-write-network", CodexDelegationRecordsHours: 24,
                    CodexDelegationModel: "", CodexDelegationEffort: "xhigh", CodexDelegationConcurrency: 2 },
                "A damaged Collaboration choice reads as its default without touching the others");
            foreach (string damaged in new[] { "-1", "5", "false", "null", "\"0\"" })
            {
                damagedPair["collaboration.claude>codex.concurrency"] = System.Text.Json.Nodes.JsonNode.Parse(damaged);
                File.WriteAllText(file, damagedPair.ToJsonString());
                var fallback = store.Load();
                Check(!fallback.Unavailable && fallback.Value is { CodexDelegationConcurrency: 3, CodexDelegationQuotaFloor: 20 },
                    "A damaged run limit restores three and keeps the quota floor");
            }
            Check(!store.Save(original with { CodexDelegationTrigger = "always" }) && !store.Save(original with { CodexDelegationEffort = "turbo" })
                && !store.Save(original with { CodexDelegationRecords = "weekly" }) && !store.Save(original with { CodexDelegationRecordsHours = 5 })
                && !store.Save(original with { CodexDelegationSandbox = "everything" }) && !store.Save(original with { CodexDelegationConcurrency = 6 })
                && !store.Save(original with { CodexDelegationQuotaFloor = 15 }) && !store.Save(original with { CodexDelegationModel = "bad model!" })
                && !store.Save(original with { CodexDelegationInstructions = new string('x', 4001) }) && !store.Save(original with { CodexDelegationInstructions = "a\u0000b" }),
                "Collaboration choices outside the lists cannot be saved");
            Check(store.Save(original), "Restore the original settings after Collaboration");
            // Every main-window page reopens where it was; older names are kept for the window to map.
            // Former editor pages read as Layout (PreferencesPersistenceChecks covers their tabs).
            Check(store.Save(original with { LastSettingsPane = "history" }) && store.Load().Value.LastSettingsPane == "tasks",
                "A stored History destination follows the task records to Tasks");
            foreach (string pane in new[] { "overview", "tasks", "stats", "quota", "general", "appearance", "position", "layout", "notifications", "codex", "claude", "deepseek", "modules", "collaboration", "remote", "about", "support", "reminders", "connections", "help", "whatsNew" })
                Check(store.Save(original with { LastSettingsPane = pane }) && store.Load().Value.LastSettingsPane == pane, "The settings page survives a save: " + pane);
            foreach (string pane in new[] { "collapseExpand", "showExpand" })
                Check(store.Save(original with { LastSettingsPane = pane }) && store.Load().Value.LastSettingsPane == "position",
                    "An earlier settings page reopens Position & Expand: " + pane);
            Check(store.Save(original with { LastSettingsPane = "future-page" }), "Save an unknown page from a newer version");
            var futurePane = store.Load();
            Check(!futurePane.Unavailable && futurePane.Value is { LastSettingsPane: "overview", Language: "zh-Hans", HideProjects: true },
                "An unknown page opens Overview and preserves the rest of the profile");
            Check(store.Save(original with { LastSettingsPane = "harness.workbuddy", DisabledHarnessProgress = ["workbuddy"],
                    HiddenTurnCredits = ["workbuddy"], HarnessHomes = new() { ["workbuddy"] = @"D:\WorkBuddyData" } })
                && store.Load().Value is { LastSettingsPane: "harness.workbuddy", DisabledHarnessProgress: ["workbuddy"], HiddenTurnCredits: ["workbuddy"] } loaded
                && loaded.HarnessHomes.GetValueOrDefault("workbuddy") == @"D:\WorkBuddyData",
                "Local Harness page and progress settings survive a restart");
            Check(store.Save(original with { AppTheme = "dark", AccentColor = "graphite" }) && store.Load().Value is { AppTheme: "dark", AccentColor: "graphite" }
                && File.ReadAllText(file).Contains("\"appTheme\": \"dark\"") && File.ReadAllText(file).Contains("\"accentColor\": \"graphite\""),
                "Theme and accent save under the Mac's keys");
            Check(!store.Save(original with { AccentColor = "teal" }) && !store.Save(original with { AppTheme = "dim" }), "Unknown themes and accents cannot be saved");
            Check(store.Save(original), "Restore the original saved fixture before rejected-write assertions");
            Check(restored.Value.IslandAppearance == "classic" && JsonDocument.Parse(before).RootElement.GetProperty("islandAppearance").GetString() == "classic",
                "The original appearance key and value survive relaunch");
            Check(!store.Save(original with { IslandAppearance = "unknown" }), "An invalid appearance cannot replace saved settings");
            Check(!store.Save(original with { CodexHome = "relative\\folder" }), "Relative data homes cannot replace saved settings");
            Check(!store.Save(original with { RetentionMinutes = -1 }), "Invalid retention cannot replace saved settings");
            Check(!store.Save(original with { DisplayMode = "unknown" }), "An invalid display mode cannot replace saved settings");
            Check(!store.Save(original with { ExpandedQuotaStyle = "unknown" }), "An invalid quota style cannot replace saved settings");
            Check(!store.Save(original with { IslandExpandMode = "unknown" }), "An invalid expand mode cannot replace saved settings");
            Check(!store.Save(original with { CompactLayout = new string('x', 8193) }) && !store.Save(original with { QuotaRingOuter = "Foreign Ring!" })
                && !store.Save(original with { CompactSingleTask = "foreign" }) && !store.Save(original with { CompactMetric = "foreign" })
                && !store.Save(original with { CodexQuotaWindow = "bad\nvalue" }), "Invalid compact choices cannot replace saved settings");
            Check(!store.Save(original with { DeepSeekPanelStyle = "unknown" }) && !store.Save(original with { DeepSeekMode = "unknown" })
                && !store.Save(original with { DeepSeekDailyBudget = -1 }) && !store.Save(original with { DeepSeekWeeklyBudget = double.PositiveInfinity })
                && !store.Save(original with { DeepSeekBalanceSource = "foreign" }),
                "Invalid or nonfinite spending preferences cannot replace saved settings");
            Check(before.SequenceEqual(File.ReadAllBytes(file)), "Rejected settings must leave the last valid file intact");
            File.WriteAllText(file, "{\"schemaVersion\":1,\"position\":\"bottomRight\"}");
            var legacy = store.Load();
            Check(legacy.Value.ShowEmbeddedClaudeSessions, "An older profile without the Claude embedding key keeps sessions visible");
            Check(legacy.Value.ClaudeProgressRing && legacy.Value.CodexProgressRing && legacy.Value.DeepSeekProgressRing,
                "A profile that never saved a progress ring choice turns all three rings on, as on the Mac");
            Check(legacy.Value.IslandAppearance == "liquidGlass", "A missing appearance uses Liquid Glass without rewriting the profile");
            Check(!legacy.Unavailable && legacy.Value.HasChosenPosition && legacy.Value.DisplayMode == "automatic"
                && legacy.Value.LastSettingsPane == "overview" && legacy.Value.ShowEmbeddedCodexSessions && legacy.Value.ExpandedQuotaStyle == "split"
                && legacy.Value.DeepSeekMode == "balance" && legacy.Value.DeepSeekPanelStyle == "detailed" && legacy.Value.DeepSeekDailyBudget == null && legacy.Value.DeepSeekShowsTurnCost
                && legacy.Value.DeepSeekBalanceSource == "automatic", "Older corner choices must remain explicit while new optional settings use defaults");
            File.WriteAllText(file, "{\"schemaVersion\":1,\"position\":\"bottomRight\",\"expandedQuotaStyle\":\"future-style\"}");
            var unknownStyle = store.Load();
            Check(!unknownStyle.Unavailable && unknownStyle.Value.Position == "bottomRight" && unknownStyle.Value.ExpandedQuotaStyle == "split",
                "An unknown quota style must fall back to Split Ring without discarding unrelated choices or rewriting the profile");
            const string futureAppearance = "{\"schemaVersion\":1,\"position\":\"topRight\",\"islandAppearance\":\"future\"}";
            File.WriteAllText(file, futureAppearance);
            var unknownSurface = store.Load();
            Check(!unknownSurface.Unavailable && unknownSurface.Value.IslandAppearance == "liquidGlass" && unknownSurface.Value.Position == "topRight"
                && File.ReadAllText(file) == futureAppearance, "A future appearance falls back without losing other choices or rewriting the file");
            File.WriteAllText(file, """{"schemaVersion":2,"providerModule.workbuddy":"enabled","providerModule.future-harness":"disabled","providerModule.bad?key":"enabled","providerModule.future-mode":"foreign"}""");
            var modules = store.Load().Value;
            Check(modules.ProviderModes.Count == 5 && modules.ProviderModes["workbuddy"] == "enabled" && modules.ProviderModes["future-harness"] == "disabled",
                "Loading preserves valid module choices, including ones the engine does not support yet");
            Check(store.Save(modules with { HideProjects = true }) && store.Load().Value.ProviderModes.OrderBy(pair => pair.Key).SequenceEqual(modules.ProviderModes.OrderBy(pair => pair.Key)),
                "Saving an unrelated setting keeps registered and future module choices");
            var hundred = new Dictionary<string, string>(modules.ProviderModes, StringComparer.Ordinal);
            for (int i = 0; i < 100; i++) hundred["fixture-" + i] = i % 2 == 0 ? "enabled" : "disabled";
            Check(store.Save(modules with { ProviderModes = hundred }) &&
                store.Load().Value.ProviderModes.OrderBy(pair => pair.Key).SequenceEqual(hundred.OrderBy(pair => pair.Key)),
                "A profile with a hundred more modules preserves every choice after relaunch");
            foreach (string damaged in new[]
            {
                "not JSON", "null", "{}", "{\"schemaVersion\":3}", "{\"schemaVersion\":\"one\"}",
                "{\"schemaVersion\":1,\"providerModes\":null}", "{\"schemaVersion\":1,\"retentionMinutes\":-1}",
                new string('x', PreferencesStore.MaximumBytes + 1)
            })
            {
                File.WriteAllText(file, damaged);
                var fallback = store.Load();
                Check(fallback.Unavailable && fallback.Value.IsValid && fallback.Value.Language == "system" && fallback.Value.HideProjects,
                    "Malformed or future settings must fall back without crashing or revealing project names");
                Check(File.ReadAllText(file) == damaged, "Loading must never rewrite a settings file");
            }
            return restored.Value;
        }
        finally
        {
            // This fixture creates files only in its own unique temporary directory.
            if (Directory.Exists(root))
            {
                foreach (string entry in Directory.EnumerateFiles(root, "*", SearchOption.TopDirectoryOnly)) File.Delete(entry);
                Directory.Delete(root);
            }
        }
    }
    private static void DeepSeekAmounts()
    {
        var old = PreferencesCodec.Decode(JsonSerializer.SerializeToUtf8Bytes(new
        {
            schemaVersion = 2, deepseekDailyBudget = 10, deepseekWeeklyBudget = 50, deepseekLowBalanceLine = 12, deepseekSpikeLimit = 5
        }));
        Check(old is { DeepSeekDailyBudget: 10, DeepSeekWeeklyBudget: 50, DeepSeekLowBalanceLine: 12, DeepSeekSpikeLimit: 5,
            DeepSeekDailyBudgetUSD: null, DeepSeekWeeklyBudgetUSD: null, DeepSeekLowBalanceLineUSD: null, DeepSeekSpikeLimitUSD: null },
            "An older file keeps all four amounts in yuan only");
        var both = old with { DeepSeekDailyBudgetUSD = 2.5, DeepSeekWeeklyBudgetUSD = 15, DeepSeekLowBalanceLineUSD = 3, DeepSeekSpikeLimitUSD = 1.25 };
        var bytes = PreferencesCodec.Encode(both);
        using var file = JsonDocument.Parse(bytes);
        var saved = file.RootElement;
        Check(saved.GetProperty("deepseekDailyBudgetUSD").GetDouble() == 2.5 && saved.GetProperty("deepseekWeeklyBudgetUSD").GetDouble() == 15 &&
            saved.GetProperty("deepseekLowBalanceLineUSD").GetDouble() == 3 && saved.GetProperty("deepseekSpikeLimitUSD").GetDouble() == 1.25,
            "Dollar amounts use the Mac keys");
        var restored = PreferencesCodec.Decode(bytes);
        var config = JsonSerializer.SerializeToElement(restored.EngineConfiguration());
        var budgets = config.GetProperty("deepseekSettings");
        var reminders = config.GetProperty("reminderSettings");
        Check(budgets.GetProperty("daily").GetDouble() == 10 && budgets.GetProperty("weekly").GetDouble() == 50 &&
            reminders.GetProperty("lowLine").GetDouble() == 12 && reminders.GetProperty("spikeLine").GetDouble() == 5 &&
            budgets.GetProperty("dailyUSD").GetDouble() == 2.5 && budgets.GetProperty("weeklyUSD").GetDouble() == 15 &&
            reminders.GetProperty("lowLineUSD").GetDouble() == 3 && reminders.GetProperty("spikeLineUSD").GetDouble() == 1.25,
            "Both sets of saved amounts reach the engine after reload");
        var cleared = PreferencesCodec.Decode(PreferencesCodec.Encode(restored with { DeepSeekLowBalanceLineUSD = null }, bytes));
        Check(cleared is { DeepSeekLowBalanceLineUSD: null, DeepSeekLowBalanceLine: 12, DeepSeekSpikeLimitUSD: 1.25 },
            "Clearing one dollar line leaves the other amounts in place");
        Check(!(both with { DeepSeekDailyBudgetUSD = 0 }).IsValid && !(both with { DeepSeekWeeklyBudgetUSD = double.NaN }).IsValid &&
            !(both with { DeepSeekLowBalanceLineUSD = -1 }).IsValid && !(both with { DeepSeekSpikeLimitUSD = double.PositiveInfinity }).IsValid,
            "Dollar amounts use the same positive finite limits");
    }
    private static void Check(bool value, string message) { if (!value) throw new InvalidOperationException(message); }
}
