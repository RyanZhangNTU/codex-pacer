import PacerMacSupport
import AppKit
import Darwin
import SwiftUI
import PacerCore
import UserNotifications

private let showExistingIsland = Notification.Name("com.codexpacer.island.showExistingInstance")

@main
enum PacerMain {
    @MainActor static func main() {
        let arguments = CommandLine.arguments
        if TaskProgressReporter.serveLocalHarnessIfRequested(arguments: arguments, flagEnabled: MacProgressPluginStorage.flagEnabled, read: {
            var buffer = [UInt8](repeating: 0, count: 4096)
            let count = Darwin.read(STDIN_FILENO, &buffer, buffer.count)
            return count > 0 ? Data(buffer.prefix(count)) : nil
        }) { return }
        let durableReporter = arguments.count == 4 && arguments[3] == CodexProgressReporter.durableArgument
        if arguments.count == 3 || durableReporter, arguments[1] == CodexProgressReporter.argument {
            let home = URL(fileURLWithPath: arguments[2], isDirectory: true)
            var reporter = CodexProgressReporter(home: home, capturesDurableReceipts: durableReporter)
            let mailbox = durableReporter ? MacDurableProgressMailbox(home: home) : nil
            var buffer = [UInt8](repeating: 0, count: 4096)
            do {
                while true {
                    let count = Darwin.read(STDIN_FILENO, &buffer, buffer.count)
                    guard count > 0 else { break }
                    for reply in try reporter.receive(Data(buffer.prefix(count))) { try FileHandle.standardOutput.write(contentsOf: reply) }
                    if let mailbox {
                        for receipt in reporter.takeDurableReceipts() { mailbox.record(receipt) }
                    }
                }
            } catch { }
            return
        }
        L10n.configureResources(bundle: MacResources.bundle)
        if let index = CommandLine.arguments.firstIndex(of: "--diagnose-claude-cache") {
            let action = index + 1 < CommandLine.arguments.count ? CommandLine.arguments[index + 1] : ""
            let result = ClaudeQuotaClient.credentialCacheDiagnostics(action: action)
            if let data = try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]),
               let text = String(data: data, encoding: .utf8) { print(text) }
            return
        }
        if CommandLine.arguments.contains("--diagnose-claude-cloud") {
            // The WebKit cookie store needs a real main run loop.
            NSApplication.shared.setActivationPolicy(.prohibited)
            Task { @MainActor in
                let monitor = makeClaudeCloudMonitor()
                for line in await monitor.diagnostics() { print(line) }
                exit(0)
            }
            RunLoop.main.run()
        }
        if CommandLine.arguments.contains("--diagnose-claude") {
            Task.detached { await diagnoseClaude(); exit(0) }
            dispatchMain()
        }
        if CommandLine.arguments.contains("--diagnose-task") {
            Task.detached { await diagnoseTask(); exit(0) }
            dispatchMain()
        }
        if CommandLine.arguments.contains("--diagnose-events") {
            Task.detached { await diagnoseEvents(); exit(0) }
            dispatchMain()
        }
        if CommandLine.arguments.contains("--diagnose") {
            Task.detached { await diagnose(); exit(0) }
            dispatchMain()
        }
        let defaults = UserDefaults.standard
        let appData = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CodexPacerIsland", isDirectory: true)
        let domain = Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName
        let saved = defaults.persistentDomain(forName: domain) ?? [:]
        let preview = defaults.persistentDomain(forName: ClaudeCloudProjectsPreference.previewDomain) ?? [:]
        let hasPriorData = ClaudeCloudProjectsPreference.hasPriorData(appData: appData)
        let cloudProjectsDefault = ClaudeCloudProjectsPreference.initialValue(
            releaseDefaults: defaults.persistentDomain(forName: ClaudeCloudProjectsPreference.releaseDomain) ?? [:],
            previewDefaults: preview, hasPriorData: { hasPriorData })
        // AppKit owns the main run loop. An async MainActor.run closure around
        // app.run() would hold the actor job and block all refresh tasks.
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let lockURL = appData.appendingPathComponent("instance.lock")
        let instance: IslandInstanceLock
        do { instance = try IslandInstanceLock(at: lockURL) }
        catch {
            let alert = NSAlert()
            alert.messageText = L10n.text("app.launch_failed")
            alert.informativeText = error.localizedDescription
            alert.runModal()
            return
        }
        guard instance.acquired else {
            DistributedNotificationCenter.default().postNotificationName(showExistingIsland,
                object: nil, userInfo: nil, deliverImmediately: true)
            return
        }
        PreferencesMigration.prepareMacLaunch(defaults: defaults, saved: saved, preview: preview, hasPriorData: hasPriorData)
        let key = IslandModel.showsClaudeCloudProjectsKey
        if let cloudProjectsDefault, defaults.persistentDomain(forName: domain)?[key] == nil {
            defaults.set(cloudProjectsDefault, forKey: key)
        }
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime((delegate, instance)) { app.run() }
    }

    /// Read-only protocol/counter checks; no identities, titles or transcripts.
    @MainActor static func makeClaudeCloudMonitor() -> ClaudeCloudProjectMonitor {
        ClaudeCloudProjectMonitor(cookieProvider: { await ClaudeWebSessionStore.session() },
            selectedOrganization: { UserDefaults.standard.string(forKey: "claudeWebOrganizationID") })
    }

    private static func diagnoseClaude() async {
        let defaults = UserDefaults.standard
        let configured = defaults.string(forKey: "claudeHome") ?? ""
        let home = URL(fileURLWithPath: CodexExecutableResolver.normalize(configured.isEmpty
            ? (ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"] ?? NSHomeDirectory() + "/.claude") : configured))
        let args = CommandLine.arguments
        let index = args.firstIndex(of: "--observe-seconds")
        let seconds = index.flatMap { $0 + 1 < args.count ? Int(args[$0 + 1]) : nil }.map { min(60, max(5, $0)) } ?? 20
        print("Claude Desktop installed: \(ClaudeApplicationResolver.find() != nil)")
        print("Claude CLI available: \(ClaudeApplicationResolver.findExecutable() != nil)")
        let setup = ClaudeHookInstaller.details(home: home)
        print("Task hooks configured: \(setup.hooksConfigured); request telemetry configured: \(setup.telemetryConfigured); telemetry conflict: \(setup.telemetryConflictReason.rawValue)")
        if !args.contains("--skip-quota") {
            let client = ClaudeQuotaClient(home: home)
            do {
                let snapshot = try await client.readQuota()
                print("Claude quota connected: \(snapshot.windows.count) windows; reset timestamps: \(snapshot.windows.filter { $0.resetsAt != nil }.count); account scope verified: \(snapshot.accountScope != nil)")
                print("Quota source: \(await client.currentSource()?.rawValue ?? "unavailable")")
            } catch { print((error as? LocalizedError)?.errorDescription ?? "Claude quota unavailable") }
            await client.shutdown()
        }
        let monitor = ClaudeActivityMonitor()
        let codexHome = URL(fileURLWithPath: ProcessInfo.processInfo.environment["CODEX_HOME"] ?? NSHomeDirectory() + "/.codex")
        let targets = args.contains("--desktop-only") || !monitorSSH ? [] : await ClaudeSSHDiscovery.shared.discovered(
            codexHome: codexHome, claudeHome: home, userHome: FileManager.default.homeDirectoryForCurrentUser)
        await monitor.start(home: home, remoteTargets: SSHHostMonitoring(defaults: .standard).monitored(targets)) { values, statuses, requests, performance in
            let groups = ActivityTaskGroup.make(values), now = Date()
            let summary: [String: Any] = ["connectedSources": statuses.values.filter(\.connected).count,
                "runningTasks": groups.filter(\.isRunning).count, "waitingTasks": groups.filter(\.isWaiting).count,
                "completedTasks": values.filter { [.completed, .interrupted].contains($0.phase) }.count,
                "subagents": groups.reduce(0) { $0 + $1.runningSubagentCount }, "pendingRequests": requests.count,
                "availableRates": values.filter { $0.displayedOutputEstimate(at: now) != nil }.count,
                "availableFirstOutput": values.filter { $0.firstTokenLatency != nil }.count,
                "numericUpdates": performance.count,
                // Per source in key order, labelled by kind only so host aliases stay out of the output.
                "sources": statuses.keys.sorted().map { key -> [String: Any] in
                    let status = statuses[key]!, own = values.filter { ($0.sourceHostID ?? "local") == key }
                    return ["kind": key == "local" ? "local" : ConnectionSource.isSSHSourceID(key) ? "ssh" : "other",
                        "connected": status.connected, "claudeHome": status.sourceAvailable.map { $0 ? 1 : 0 } ?? -1,
                        "exactSpans": status.exactRequestSpans ? 1 : 0,
                        "running": own.filter { [.running, .waitingForInput].contains($0.phase) }.count,
                        "completed": own.filter { [.completed, .interrupted].contains($0.phase) }.count]
                }]
            if let data = try? JSONSerialization.data(withJSONObject: summary, options: [.sortedKeys]),
               let text = String(data: data, encoding: .utf8) { print(text) }
        }
        try? await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
        if let bytes = try? JSONSerialization.data(withJSONObject: await monitor.diagnostics(), options: [.sortedKeys]),
           let text = String(data: bytes, encoding: .utf8) { print(text) }
        await monitor.shutdown()
    }

    /// Read-only numeric summary; never prints task names, text or account data.
    private static func diagnoseTask() async {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: "--thread-id"), index + 1 < args.count,
              let thread = UUID(uuidString: args[index + 1])?.uuidString.lowercased() else {
            print("A valid --thread-id is required."); return
        }
        let home = URL(fileURLWithPath: ProcessInfo.processInfo.environment["CODEX_HOME"] ?? NSHomeDirectory() + "/.codex")
        let reader = LocalActivityReader(fileMetadata: MacFileSystem.codexMetadata, writerProbe: MacRolloutWriters.probe)
        let logged = await reader.read(home: home, phaseAwareRate: true)
        let group = ActivityTaskGroup.make(logged.activities).first { $0.primary.threadID == thread && $0.primary.sourceHostID == nil }
        let now = Date()
        let summary: [String: Any] = ["observed": group != nil,
            "liveParentObserved": group?.primary.hasLiveEvidence ?? false,
            "runningSubagents": group?.runningSubagentCount ?? 0,
            "observedSubagents": max(0, (group?.members.count ?? 1) - 1),
            "taskTPS": group?.displayedRate(at: now)?.value as Any? ?? NSNull(),
            "estimated": group?.rateIsEstimated(at: now) ?? true]
        if let bytes = try? JSONSerialization.data(withJSONObject: summary, options: [.sortedKeys]),
           let text = String(data: bytes, encoding: .utf8) { print(text) }
    }

    private static var monitorSSH: Bool { UserDefaults.standard.object(forKey: "monitorSSH") as? Bool ?? true }

    private static func diagnoseEvents() async {
        let home = URL(fileURLWithPath: ProcessInfo.processInfo.environment["CODEX_HOME"] ?? NSHomeDirectory() + "/.codex")
        let monitor = RealtimeActivityMonitor()
        let args = CommandLine.arguments
        let index = args.firstIndex(of: "--observe-seconds")
        let seconds = index.flatMap { $0 + 1 < args.count ? Int(args[$0 + 1]) : nil }.map { min(60, max(5, $0)) } ?? 20
        // Local Codex reaches Pacer only through its hooks; only the spool's age is printed.
        let reader = LocalActivityReader(fileMetadata: MacFileSystem.codexMetadata, writerProbe: MacRolloutWriters.probe)
        let local = await reader.read(home: home)
        let lastRow = await reader.lastHookRow
        print("Codex hook spool: \(lastRow.map { "last event \(Int(Date().timeIntervalSince($0)))s ago" } ?? "no events")")
        print("Local Codex tasks followed: \(local.activities.count)")
        await monitor.start(home: home, includeSSH: monitorSSH, sshMonitoring: SSHHostMonitoring(defaults: .standard)) { _ in }
        try? await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
        let statuses = await monitor.statuses()
        for (source, status) in statuses.sorted(by: { $0.key < $1.key }) {
            print("Source \(source): connected=\(status.connected), attached=\(status.attachedThreads), notifications=\(status.notifications), fallbackScans=\(status.fallbackScans), fileWatch=\(status.watchingLogs), helperCPU=\(status.helperCpuSeconds)s, loopIterations=\(status.helperLoopIterations)")
        }
        let activities = await monitor.activities()
        print("Stream-evidenced tasks: \(activities.filter(\.hasLiveEvidence).count)")
        print("Candidate session records: \(activities.count); internal reviews: \(activities.filter(\.isInternalReview).count)")
        await monitor.shutdown()
    }

    private static func diagnose() async {
        let discovery = CodexExecutableResolver.discover(customPath: UserDefaults.standard.string(forKey: "codexExecutable") ?? "")
        guard let selection = discovery.selected else {
            print(discovery.issue ?? "Codex CLI unavailable"); exit(1)
        }
        let executable = selection.url
        print("CLI source: \(selection.source)")
        print("CLI path: \(executable.path)")
        let configuredHome = UserDefaults.standard.string(forKey: "codexHome") ?? ""
        let home = URL(fileURLWithPath: CodexExecutableResolver.normalize(configuredHome.isEmpty
            ? (ProcessInfo.processInfo.environment["CODEX_HOME"] ?? NSHomeDirectory() + "/.codex") : configuredHome))
        print("Codex home: \(home.path)")
        let client = CodexClient(executable: executable, home: home)
        do {
            let snapshot = try await client.readQuota()
            // Only protocol availability is printed; no identity, credentials or task text.
            print("Quota connected: \(snapshot.buckets.count) buckets, \(snapshot.windows.count) windows")
            print("Window durations: \(snapshot.windows.compactMap(\.durationMinutes)) minutes")
            print("Workspace identity verified: \(snapshot.accountScope != nil)")
            print("Reset summary available: \(snapshot.resetCredits != nil)")
            print("Reset expiry details complete: \(snapshot.resetCredits?.hasCompleteDetails == true)")
            print("Credit balance available: \(snapshot.credits?.amount != nil || snapshot.credits?.unlimited == true)")
            print("Legacy rate-limit request used: \(await client.usesLegacyRateLimitRequest())")
            let local = await LocalActivityReader(fileMetadata: MacFileSystem.codexMetadata, writerProbe: MacRolloutWriters.probe).read(home: home)
            let overview = ActivityOverview(activities: local.activities, at: Date())
            print("User task states: \(overview.running.count) running, \(overview.waiting.count) waiting")
            print("Internal review tasks included: \(overview.activities.filter(\.isInternalReview).count)")
            print("Fresh aggregate output rate available: \(overview.tokensPerSecond != nil)")
            let remote = RealtimeActivityMonitor()
            await remote.start(home: home, includeSSH: monitorSSH, sshMonitoring: SSHHostMonitoring(defaults: .standard)) { _ in }
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            let remoteActivities = await remote.activities()
            let combined = ActivityOverview(activities: local.activities + remoteActivities, at: Date())
            print("SSH running tasks: \(remoteActivities.filter { $0.observedPhase(at: Date()) == .running }.count)")
            print("Combined running user tasks: \(combined.running.count)")
            print("Connected sources: \(await remote.statuses().values.filter(\.connected).count)")
            await remote.shutdown()
            await client.disconnect()
        } catch {
            print(CodexDiagnosticText.description(of: error))
            await client.disconnect()
            exit(1)
        }
    }
}

@MainActor
private final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, UNUserNotificationCenterDelegate, NSMenuItemValidation {
    private var model: IslandModel!
    private var updater: AppUpdater!
    private var pricing: MacPricingUpdater?
    private var panel: PanelController!
    private lazy var notificationPreference = SystemNotificationPreference()
    private lazy var launchAtLogin = LaunchAtLoginPreference(demo: model.isDemo)
    private var settingsWindow: NSWindow?
    private var welcomeWindow: NSWindow?
    private var whatsNewWindow: NSWindow?
    private static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    private var demoConversationWindow: NSWindow?
    private var reopenObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        UserDefaults.standard.register(defaults: ["completedRetentionMinutes": 30, "systemNotifications": false])
        AppTheme(defaults: .standard).apply()
        var demoArguments = CommandLine.arguments
        let guideDemo = demoArguments.contains("--demo-antigravity-guide")
        if guideDemo { demoArguments.append("--demo-antigravity") }
        model = IslandModel(demo: demoArguments.contains("--demo") || demoArguments.contains("--demo-antigravity"),
                            initiallyExpanded: demoArguments.contains("--expanded"), demoArguments: demoArguments)
        if !model.isDemo { model.historyRecorder = HistoryRecorder(storage: MacHistoryStorage()) }
        model.makeClaudeCloudMonitor = { PacerMain.makeClaudeCloudMonitor() }
        updater = AppUpdater(enabled: !model.isDemo)
        if !model.isDemo {
            // Price tables follow the automatic update check setting.
            pricing = MacPricingUpdater()
            pricing?.start { [updater] in await updater?.automaticallyChecks ?? false }
        }
        panel = PanelController(model: model)
        reopenObserver = DistributedNotificationCenter.default().addObserver(forName: showExistingIsland,
            object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    if self.model.isMenuBar { self.showSettings() } else { self.panel.show() }
                }
            }
        model.onSettings = { [weak self] in self?.showSettingsPane($0) }
        model.onQuit = { [weak self] in self?.quit() }
        model.onRelaunch = { [weak self] in self?.relaunchForLanguage() }
        model.onClaudeLogin = { [weak self] in
            self?.model.close()
            ClaudeWebLogin.open { [weak self] newSession in self?.model.retryClaudeWebConnection(afterSignIn: newSession) }
        }
        model.onClaudeOrganizationSelection = { [weak self] organizations in
            self?.model.close()
            ClaudeWebLogin.chooseOrganization(organizations) { [weak self] organization in
                self?.model.retryClaudeWebConnection(organizationID: organization)
            }
        }
        ClaudeWebLogin.onVisibilityChange = { [weak self] visible in
            self?.model.setInteractionSuspended(visible)
        }
        model.onOpenActivity = { [weak self] activity in
            guard let self else { return .failed(L10n.text("activity.open_failed")) }
            return await self.openActivity(activity)
        }
        model.onOpenDesktopApplication = { [weak self] provider, application in
            guard let self else { return .failed(L10n.text("activity.open_failed")) }
            return await self.openDesktopApplication(provider, at: application)
        }
        UNUserNotificationCenter.current().delegate = self
        NotificationDelivery.registerCategories()
        let mainMenu = NSMenu()
        let applicationItem = NSMenuItem()
        let applicationMenu = NSMenu()
        let settingsItem = NSMenuItem(title: L10n.text("common.settings_menu"), action: #selector(showSettings), keyEquivalent: ",")
        settingsItem.target = self
        applicationMenu.addItem(settingsItem)
        let updateItem = NSMenuItem(title: L10n.text("updates.check"), action: #selector(checkForUpdates), keyEquivalent: "")
        updateItem.target = self
        applicationMenu.addItem(updateItem)
        if model.isDemo {
            for stage in DemoTaskStage.allCases {
                let shortcut = guideDemo && stage == .compacting ? "6" : String(stage.rawValue + 1)
                let item = NSMenuItem(title: L10n.text("demo.menu", stage.label), action: #selector(demoStageChanged(_:)), keyEquivalent: shortcut)
                item.tag = stage.rawValue; item.target = self; applicationMenu.addItem(item)
            }
        }
        if guideDemo {
            let item = NSMenuItem(title: L10n.text("demo.menu", L10n.text("demo.antigravity_missed_tool")),
                                  action: #selector(demoMissedProgressTool), keyEquivalent: "5")
            item.target = self; applicationMenu.addItem(item)
        }
        applicationMenu.addItem(.separator())
        let quitItem = NSMenuItem(title: L10n.text("common.quit"), action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        applicationMenu.addItem(quitItem)
        applicationItem.submenu = applicationMenu
        mainMenu.addItem(applicationItem)
        let fileItem = NSMenuItem(title: L10n.text("common.file_menu"), action: nil, keyEquivalent: "")
        let fileMenu = NSMenu(title: L10n.text("common.file_menu"))
        let closeItem = NSMenuItem(title: L10n.text("common.close_window"),
            action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        // Resolve through the focused window, including WebKit/SSO and
        // Settings. A borderless island is not an auxiliary close target.
        closeItem.target = nil
        fileMenu.addItem(closeItem)
        fileItem.submenu = fileMenu
        mainMenu.addItem(fileItem)
        NSApp.mainMenu = mainMenu
        model.start()
        updater.start()
        updateDockIcon(windowOpen: false)
        if CommandLine.arguments.contains("--settings") { showSettings() }
        let quiet = model.isDemo || CommandLine.arguments.contains("--settings")
        // Once per major line, after the island appears; --welcome forces it for checks.
        // The guide covers this version, so its update note stays quiet.
        if CommandLine.arguments.contains("--welcome") || (!quiet && WelcomeGuide.shouldShow()) {
            if !model.isDemo, let version = Self.version { WhatsNew.markSeen(version) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in self?.showWelcome() }
        } else if let version = Self.version {
            // Within a line, each update's highlights once; --whats-new forces them.
            // A note for a module that is off stays quiet; the version updates all the same.
            let pending = WhatsNew.pending(current: version, enabledModules: Set(model.enabledProviders))
            if CommandLine.arguments.contains("--whats-new") || (!quiet && !pending.isEmpty) {
                let releases = pending.isEmpty ? Array(WhatsNew.releases.prefix(1)) : pending
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                    self?.showWhatsNew(version: version, releases: releases)
                }
            } else if !quiet {
                WhatsNew.markSeen(version)
            }
        }
    }

    /// The result shows on the Help & Updates page, so the check opens it.
    @objc private func checkForUpdates() {
        showSettingsPane(.page(.about))
        updater.checkForUpdates()
    }
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        menuItem.action == #selector(checkForUpdates) ? updater.canCheck : true
    }
    @objc private func quit() { NSApp.terminate(nil) }
    private func relaunchForLanguage() -> String? {
        guard let helper = Bundle.main.url(forAuxiliaryExecutable: "PacerRelaunch") else {
            return L10n.text("language.missing_helper")
        }
        let process = Process()
        process.executableURL = helper
        process.arguments = [String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundlePath, "--settings"]
            + CommandLine.arguments.filter { ["--demo", "--demo-notch"].contains($0) }
        do { try process.run() }
        catch { return CodexDiagnosticText.description(of: error) }
        // Schedule outside both the actor job and main dispatch-queue drain.
        // terminateLater's nested AppKit loop must be able to run shutdown tasks.
        perform(#selector(quit), with: nil, afterDelay: 0)
        return nil
    }
    @objc private func demoMissedProgressTool() { model.setDemoStage(.tool, missedProgressTool: true) }
    @objc private func demoStageChanged(_ sender: NSMenuItem) {
        if let stage = DemoTaskStage(rawValue: sender.tag) { model.setDemoStage(stage) }
    }
    private func showDemoDestination(title: String, _ view: (@escaping () -> Void) -> DemoConversationView) -> ActivityOpenOutcome {
        let window = demoConversationWindow ?? NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 320),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = title; window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view { [weak self] in
            self?.demoConversationWindow?.orderOut(nil); self?.panel.show()
        })
        window.center(); window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        demoConversationWindow = window; model.close(); return .openedConversation
    }
    /// Brings the desktop app forward, launching it if needed; no conversation opens.
    private func openDesktopApplication(_ provider: AgentProvider, at application: URL) async -> ActivityOpenOutcome {
        if model.isDemo {
            return showDemoDestination(title: L10n.text("demo.app_title")) { DemoConversationView(application: provider, onReturn: $0) }
        }
        if !HarnessRegistry.legacyIDs.contains(provider), await MacLocalHarnessApplication.find(provider: provider) != application {
            return .failed(L10n.text("activity.open_failed"))
        }
        model.close()
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        return await withCheckedContinuation { continuation in
            NSWorkspace.shared.openApplication(at: application, configuration: configuration) { _, error in
                continuation.resume(returning: error.map {
                    .failed(L10n.text("activity.open_app_failed", provider.displayName, CodexDiagnosticText.description(of: $0)))
                } ?? .openedConversation)
            }
        }
    }
    private func openActivity(_ activity: SessionActivity) async -> ActivityOpenOutcome {
        if model.isDemo {
            if activity.provider.opensApplicationForTasks {
                _ = showDemoDestination(title: L10n.text("demo.app_title")) { DemoConversationView(application: activity.provider, onReturn: $0) }
                return .openedApplication
            }
            return showDemoDestination(title: L10n.text("demo.chat_title")) { DemoConversationView(activity: activity, onReturn: $0) }
        }
        if activity.provider == .opencode {
            guard model.canOpen(activity) else { return .failed(L10n.text("activity.open_failed")) }
            let openCodeHome = model.localHarnessHome(.opencode)
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/opencode", isDirectory: true)
            let outcome = await OpenCodeConversationOpener.open(activity, openCodeHome: openCodeHome,
                                                               recordedHost: model.hostApplication(for: activity))
            if case .failed = outcome { return outcome }
            model.close()
            return outcome
        }
        if activity.provider == .antigravity, let session = activity.threadID, AntigravitySession.isCLI(session) {
            // A CLI task opens in the terminal running agy, never in the app.
            guard activity.sourceHostID == nil, let cliHome = model.antigravityCLIHome else {
                if activity.sourceHostID != nil { return .failed(L10n.text("activity.antigravity_cli_remote")) }
                return .failed(L10n.text("activity.antigravity_cli_host_missing"))
            }
            let current = await Task.detached(priority: .userInitiated) {
                HostApplication.resolve(sessions: [session], provider: .antigravity, home: cliHome)[session]
            }.value
            guard let host = current ?? model.hostApplication(for: activity) else {
                return .failed(L10n.text("activity.antigravity_cli_host_missing"))
            }
            model.close()
            return await HostApplication.activate(host, provider: .antigravity)
        }
        if activity.provider.opensApplicationForTasks {
            guard await MacLocalHarnessApplication.openApplication(provider: activity.provider) else { return .failed(L10n.text("activity.open_failed")) }
            model.close()
            return .openedApplication
        }
        if let destination = model.localHarnessDestination(for: activity) {
            model.close()
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            return await withCheckedContinuation { continuation in
                NSWorkspace.shared.open([destination.url], withApplicationAt: destination.application, configuration: configuration) { _, error in
                    continuation.resume(returning: error == nil ? .openedConversation : .failed(L10n.text("activity.open_failed")))
                }
            }
        }
        if activity.provider == .claude {
            guard model.canOpen(activity) else { return .failed(L10n.text("activity.open_failed")) }
            model.close()
            return await ClaudeConversationOpener.open(activity, home: model.claudeHome,
                sourceTarget: model.claudeRemoteTargets.first { $0.id == activity.sourceHostID },
                recordedHost: model.claudeHost(for: activity))
        }
        if activity.provider == .deepseek {
            // Harness has no conversation link; bringing it forward shows its session list.
            guard let application = DeepSeekApplicationResolver.find() else { return .failed(L10n.text("deepseek.app_missing")) }
            model.close()
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            return await withCheckedContinuation { continuation in
                NSWorkspace.shared.openApplication(at: application, configuration: configuration) { _, error in
                    continuation.resume(returning: error.map {
                        .failed(L10n.text("activity.open_app_failed", AgentProvider.deepseek.displayName, CodexDiagnosticText.description(of: $0)))
                    } ?? .openedConversation)
                }
            }
        }
        if activity.sourceHostID == nil, activity.launchedByEmbeddingApp {
            guard model.canOpen(activity) else { return .failed(L10n.text("activity.open_failed")) }
            model.close()
            return await CodexConversationOpener.open(activity, home: model.home, recordedHost: model.hostApplication(for: activity))
        }
        guard model.canOpen(activity), let threadURL = activity.threadURL else { return .failed(L10n.text("activity.open_failed")) }
        guard let appURL = CodexApplicationResolver.find() else { return .failed(L10n.text("activity.app_missing")) }
        model.close()
        return await withCheckedContinuation { continuation in
            NSWorkspace.shared.open([threadURL], withApplicationAt: appURL,
                configuration: NSWorkspace.OpenConfiguration()) { _, error in
                continuation.resume(returning: error.map { .failed(L10n.text("activity.open_failed_detail", CodexDiagnosticText.description(of: $0))) } ?? .openedConversation)
                }
        }
    }
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner])
    }
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let action = response.actionIdentifier, identifier = response.notification.request.identifier
        let appID = response.notification.request.content.userInfo["taskApplication"] as? String
        let activityID = response.notification.request.content.userInfo["taskActivity"] as? String
        Task { @MainActor [weak self] in
            guard let self else { return }
            if action == UNNotificationDefaultActionIdentifier, let provider = appID.flatMap(AgentProvider.init(rawValue:)),
               provider.opensApplicationForTasks, self.model.isModuleEnabled(provider),
               self.model.desktopApplications[provider] != nil {
                // A notice about a task still on the island opens it as a row click does,
                // which also clears an ended card; otherwise just open the app.
                if let activityID, let activity = self.model.activities.first(where: { $0.id == activityID }), self.model.canOpen(activity) {
                    self.model.open(activity)
                } else {
                    self.model.openDesktopApplication(provider)
                }
                return
            }
            switch action {
            case NotificationDelivery.openHarnessAction: self.model.openDeepSeekApp()
            case NotificationDelivery.snoozeSpikeAction: self.model.snoozeDeepSeekSpike()
            case NotificationDelivery.topUpAction: NSWorkspace.shared.open(IslandModel.deepseekTopUpURL)
            // Allowing Pacer in Codex starts on Codex's page, where its monitoring row opens Codex.
            default: if identifier == NotificationDelivery.identifier(IslandModel.codexHooksNoticeID) { self.showSettingsPane(.page(.codex)) } else { self.panel.show() }
            }
        }
        completionHandler()
    }

    /// Pacer's main window (Overview, Tasks, Stats, Quota and settings). It
    /// resizes and remembers its frame; the sidebar runs under the controls.
    @objc private func showSettings() { showSettingsPane(nil) }

    private func showSettingsPane(_ destination: SettingsDestination?) {
        if model.isModuleEnabled(.codex) { model.syncCodexHooks(.settingsOpened) }
        var navigation = SettingsSelection()
        if let destination {
            navigation.open(destination)
            navigation.save()
        }
        model.close()
        if settingsWindow == nil {
            let window = SettingsWindow(contentRect: NSRect(origin: .zero, size: SettingsWindow.defaultContentSize),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                backing: .buffered, defer: false)
            window.title = L10n.text("menu.settings_title")
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.isReleasedWhenClosed = false
            window.contentMinSize = NSSize(width: 860, height: 560)
            window.delegate = self
            window.center()
            window.setFrameAutosaveName("PacerMainWindow")
            settingsWindow = window
        }
        // The guide's module switches would race Settings' own copy, so
        // Settings closes (and applies pending changes) before it opens.
        settingsWindow?.contentView = NSHostingView(rootView: SettingsView(model: model, updater: updater,
            notificationPreference: notificationPreference, launchAtLogin: launchAtLogin,
            onClose: { [weak self] in self?.closeSettings() },
            onShowWelcome: { [weak self] in self?.closeSettings(); self?.showWelcome() },
            onDockIconChange: { [weak self] _ in self?.updateDockIcon() }, navigation: navigation))
        updateDockIcon(windowOpen: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// The Dock icon follows the user's choice: while the main window is open,
    /// always or never. The island alone never needs it.
    private func updateDockIcon(windowOpen: Bool? = nil) {
        let open = windowOpen ?? (settingsWindow?.isVisible == true)
        let policy: NSApplication.ActivationPolicy = DockIconPreference.load().showsIcon(windowOpen: open) ? .regular : .accessory
        guard NSApp.activationPolicy() != policy else { return }
        NSApp.setActivationPolicy(policy)
        // Leaving the Dock deactivates the app; keep the open window in front.
        if policy == .accessory, open { NSApp.activate(ignoringOtherApps: true) }
    }

    /// Reopening from Finder or the Dock brings the main window back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if model.isMenuBar || settingsWindow?.isVisible != true { showSettings() }
        return true
    }

    /// The page reaches the top edge like the main window; the title stays
    /// for the Window menu and VoiceOver, and the background drags the window.
    private static func useBorderlessTitle(_ window: NSWindow) {
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
    }

    private func showWelcome() {
        if welcomeWindow == nil {
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: WelcomeView.size),
                styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
            window.title = L10n.text("welcome.window_title")
            Self.useBorderlessTitle(window)
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            welcomeWindow = window
        }
        welcomeWindow?.contentView = NSHostingView(rootView: WelcomeView(model: model, notificationPreference: notificationPreference,
            launchAtLogin: launchAtLogin,
            onOpenSettings: { [weak self] pane in self?.closeWelcome(); self?.showSettingsPane(pane) },
            onDone: { [weak self] in self?.closeWelcome() }).modifier(SavedPacerAccent()))
        welcomeWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func showWhatsNew(version: String, releases: [WhatsNew.Release]) {
        if whatsNewWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: WhatsNewView.width, height: 300),
                styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
            window.title = L10n.text("whats_new.window_title")
            Self.useBorderlessTitle(window)
            window.isReleasedWhenClosed = false
            window.delegate = self
            whatsNewWindow = window
        }
        var view = WhatsNewView(version: version, releases: releases, launchAtLogin: launchAtLogin, model: model,
            onSettingsChange: { [weak self] in self?.model.applySettings(sourceChanged: false) },
            onOpenPane: { [weak self] pane in self?.closeWhatsNew(); self?.showSettingsPane(pane) },
            onDone: { [weak self] in self?.closeWhatsNew() })
        let hosting = NSHostingView(rootView: view)
        let screen = whatsNewWindow?.screen ?? NSScreen.main ?? NSScreen.screens.first
        let titleHeight = whatsNewWindow.map { $0.frame.height - $0.contentRect(forFrameRect: $0.frame).height } ?? 28
        let maximumHeight = min(640, max(0, (screen?.visibleFrame.height ?? 800) - titleHeight - 48))
        view.height = min(hosting.fittingSize.height, maximumHeight)
        // An opened explanation grows the note downward, up to the same limit.
        view.onNaturalHeight = { [weak self, weak hosting] natural in
            guard let window = self?.whatsNewWindow, let hosting, window.contentView === hosting else { return }
            let height = min(natural.rounded(.up), maximumHeight)
            guard abs(height - (hosting.rootView.height ?? height)) >= 1 else { return }
            hosting.rootView.height = height
            var frame = window.frame
            let size = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: WhatsNewView.width, height: height)).size
            frame.origin.y += frame.height - size.height
            frame.size = size
            if let visible = window.screen?.visibleFrame, frame.minY < visible.minY { frame.origin.y = visible.minY }
            window.setFrame(frame, display: true)
        }
        hosting.rootView = view
        whatsNewWindow?.contentView = hosting
        whatsNewWindow?.setContentSize(NSSize(width: WhatsNewView.width, height: view.height ?? maximumHeight))
        whatsNewWindow?.center()
        whatsNewWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func closeWhatsNew() {
        if !model.isDemo, let version = Self.version { WhatsNew.markSeen(version) }
        whatsNewWindow?.orderOut(nil)
        whatsNewWindow?.contentView = nil
    }

    /// Demo runs never record the guide, so checks leave preferences untouched.
    private func closeWelcome() {
        if !model.isDemo { WelcomeGuide.markShown() }
        welcomeWindow?.orderOut(nil)
        welcomeWindow?.contentView = nil
    }

    private func closeSettings() {
        settingsWindow?.orderOut(nil)
        settingsWindow?.contentView = nil
        updateDockIcon(windowOpen: false)
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow else { return }
        if closing === welcomeWindow, !model.isDemo { WelcomeGuide.markShown() }
        if closing === whatsNewWindow, !model.isDemo, let version = Self.version { WhatsNew.markSeen(version) }
        guard closing === settingsWindow || closing === welcomeWindow || closing === whatsNewWindow else { return }
        closing.contentView = nil
        // The floating guide outlives Settings: the user works in the app with Settings closed.
        if closing === settingsWindow { updateDockIcon(windowOpen: false) }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        ClaudeWebLogin.close()
        if let reopenObserver { DistributedNotificationCenter.default().removeObserver(reopenObserver) }
        panel.stop()
        let deadline = ShutdownDeadline(), model = self.model
        // This reply also runs if cooperative cleanup tasks never resume.
        DispatchQueue.main.asyncAfter(deadline: .now() + ShutdownDeadline.maximumWait) {
            OwnedProcessTermination.terminateAll()
            sender.reply(toApplicationShouldTerminate: true)
        }
        Task { @MainActor in
            await deadline.perform([{ await model?.shutdown() }])
        }
        return .terminateLater
    }
}
