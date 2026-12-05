using System.Text.Json;
using CodexPacer.Windows;

internal static class PreferencesChecks
{
    internal static DesktopPreferences Run()
    {
        string root = Path.GetFullPath(Path.Combine(Path.GetTempPath(), "pacer-prefs-" + Guid.NewGuid().ToString("N")));
        string file = Path.Combine(root, "preferences.json");
        // Maintenance's inspection mode must remain read-only, including on damage.
        var store = new PreferencesStore(file, recoverDamagedFiles: false);
        try
        {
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
            var first = new CompactReadingId("codex", "5h");
            var second = new CompactReadingId("claude", "window:model-week", "claude/model/abc");
            var ringOptions = new CompactChoices { RingLayout = "single", FirstReading = first, SecondReading = second, RingDim = false, WarningLimit = 0 };
            var choices = ringOptions.ToJson();
            Check(store.Save(original with { CompactBarSize = "large", CompactComponentOptions = choices, IslandAppearance = "graphite", CompactSingleTask = "percent" }),
                "The bar size, component choices, graphite and the percent core must save");
            var sized = store.Load().Value; string saved = File.ReadAllText(file);
            Check(sized.CompactBarSize == "large" && sized.CompactComponentOptions == choices && sized.IslandAppearance == "graphite" && sized.CompactSingleTask == "percent"
                && saved.Contains("\"compactBarSize\": \"large\"") && saved.Contains("\"compactComponentOptions\": \"" + Convert.ToBase64String(System.Text.Encoding.UTF8.GetBytes(choices)) + "\""),
                "Component choices are stored as the Mac's data and survive relaunch");
            Check(CompactChoices.Parse(sized.CompactComponentOptions) == ringOptions, "A single ring retains both saved readings across relaunch");
            using (var automatic = JsonDocument.Parse(CompactChoices.With(choices, "secondReading", null)))
            {
                var options = automatic.RootElement;
                Check(!options.TryGetProperty("secondReading", out _) && !options.GetProperty("firstReading").TryGetProperty("bucket", out _),
                    "Automatic and the service's own bucket are omitted from the saved choices");
            }
            var invalidStyle = CompactChoices.With(choices, "ringLayout", "future");
            Check(CompactChoices.Parse(invalidStyle) == ringOptions with { RingLayout = "concentric" },
                "An unknown ring style preserves both readings");
            var edited = CompactChoices.With(invalidStyle, "firstReading", second);
            Check(CompactChoices.Parse(edited) == ringOptions with { RingLayout = "concentric", FirstReading = second },
                "Editing one slot keeps the other slot's full reading ID");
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
            const string damagedField = "{\"version\":1,\"multiRing\":\"segments\",\"paceTick\":\"yes\",\"warningStyle\":\"dot\",\"ringLayout\":\"future\",\"later\":[1,2]}";
            var readBack = CompactChoices.Parse(damagedField);
            Check(readBack.MultiRing == "segments" && readBack.WarningStyle == "dot" && readBack.PaceTick && readBack.RingLayout == "concentric",
                "A damaged or unknown field reads as its default without resetting the other choices");
            var oneChange = System.Text.Json.Nodes.JsonNode.Parse(CompactChoices.With(damagedField, "lowColor", false))!.AsObject();
            Check(oneChange["lowColor"]!.GetValue<bool>() == false && oneChange["multiRing"]!.GetValue<string>() == "segments" && oneChange["warningStyle"]!.GetValue<string>() == "dot"
                && oneChange["paceTick"]!.GetValue<string>() == "yes" && oneChange["ringLayout"]!.GetValue<string>() == "future" && oneChange["later"] is System.Text.Json.Nodes.JsonArray,
                "Saving one choice keeps every other field as saved, even values this version cannot read");
            Check(CompactChoices.Parse(CompactChoices.With("broken", "warningLimit", 0)) == CompactChoices.Default with { WarningLimit = 0 },
                "Unreadable text starts the change from the defaults");
            Check(CompactChoices.Parse(sized.CompactComponentOptions).MultiRing == "average" && CompactChoices.Parse("broken").MultiRing == "average"
                && CompactChoices.Parse("{}").MultiRing == "average" && CompactChoices.Parse("{\"multiRing\":\"unknown\"}").MultiRing == "average"
                && CompactChoices.Parse("{\"multiRing\":7}").MultiRing == "average" && CompactChoices.Parse("{\"multiRing\":\"service\"}").MultiRing == "service"
                && CompactChoices.Parse(new string('x', CompactChoices.ByteLimit + 1)) == CompactChoices.Default, "Choices parse per field and fall back when damaged");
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
            Check(!store.Save(original with { CodexDelegationTrigger = "always" }) && !store.Save(original with { CodexDelegationEffort = "turbo" })
                && !store.Save(original with { CodexDelegationRecords = "weekly" }) && !store.Save(original with { CodexDelegationRecordsHours = 5 })
                && !store.Save(original with { CodexDelegationSandbox = "everything" }) && !store.Save(original with { CodexDelegationConcurrency = 6 })
                && !store.Save(original with { CodexDelegationQuotaFloor = 15 }) && !store.Save(original with { CodexDelegationModel = "bad model!" })
                && !store.Save(original with { CodexDelegationInstructions = new string('x', 4001) }) && !store.Save(original with { CodexDelegationInstructions = "a\u0000b" }),
                "Collaboration choices outside the lists cannot be saved");
            Check(store.Save(original), "Restore the original settings after Collaboration");
            // Every main-window page reopens where it was; older names are kept for the window to map.
            // Former editor pages read as Layout (PreferencesPersistenceChecks covers their tabs).
            foreach (string pane in new[] { "overview", "history", "general", "appearance", "position", "collapseExpand", "layout", "notifications", "codex", "claude", "deepseek", "modules", "collaboration", "remote", "about", "support", "reminders", "connections", "help", "whatsNew" })
                Check(store.Save(original with { LastSettingsPane = pane }) && store.Load().Value.LastSettingsPane == pane, "The settings page survives a save: " + pane);
            Check(store.Save(original with { LastSettingsPane = "future-page" }) && store.Load().Value.LastSettingsPane == "overview", "An unknown page opens Overview, as on the Mac");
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
            // A module mode is saved under its own key, which a later save keeps, so this runs after the byte comparison.
            foreach (string mode in new[] { "automatic", "enabled", "disabled" })
            {
                var kimi = original with { LastSettingsPane = "harness.kimi-code", ProviderModes = new(original.ProviderModes) { ["kimi-code"] = mode },
                    DisabledHarnessProgress = ["kimi-code"], HarnessHomes = new() { ["kimi-code"] = root } };
                Check(store.Save(kimi), "Save the Kimi Code module settings");
                var kimiSaved = store.Load().Value;
                Check(kimiSaved.LastSettingsPane == kimi.LastSettingsPane && kimiSaved.ProviderModes["kimi-code"] == mode &&
                    kimiSaved.DisabledHarnessProgress is ["kimi-code"] && kimiSaved.HarnessHomes["kimi-code"] == root,
                    "Kimi Code keeps its folder and progress preference across module mode changes");
            }
            foreach (string provider in new[] { "zcode", "grok-build", "minimax-code" })
            foreach (string mode in new[] { "automatic", "enabled", "disabled" })
            {
                var settings = original with { LastSettingsPane = "harness." + provider, HarnessHomes = new() { [provider] = root },
                    DisabledHarnessProgress = [provider], ProviderModes = new(original.ProviderModes) { [provider] = mode, ["kimi-code"] = "disabled" } };
                Check(store.Save(settings), "Save " + provider + " settings");
                var savedModule = store.Load().Value;
                Check(savedModule.LastSettingsPane == settings.LastSettingsPane && savedModule.HarnessHomes[provider] == root &&
                    savedModule.DisabledHarnessProgress.SequenceEqual([provider]) && savedModule.ProviderModes[provider] == mode &&
                    savedModule.ProviderModes["kimi-code"] == "disabled", provider + " keeps its folder, ring and independent module mode");
            }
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
    private static void Check(bool value, string message) { if (!value) throw new InvalidOperationException(message); }
}
