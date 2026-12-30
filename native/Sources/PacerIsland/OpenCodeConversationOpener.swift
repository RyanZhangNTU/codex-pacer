import AppKit
import Foundation
import PacerCore
import PacerMacSupport

/// Opens an OpenCode task where it runs. A terminal-hosted TUI comes back to
/// its terminal application; otherwise OpenCode Desktop receives the official
/// `opencode://session/<id>` link and selects that exact session.
enum OpenCodeConversationOpener {
    static let desktopBundleIdentifier = "ai.opencode.desktop"

    /// Only a live or recorded non-Desktop host is a terminal target. Desktop's
    /// own shared-service process is never mistaken for a terminal window.
    static func preferredHost(live: HostApplication?, recorded: HostApplication?) -> HostApplication? {
        for host in [live, recorded] {
            guard let host, host.bundleIdentifier != desktopBundleIdentifier else { continue }
            return host
        }
        return nil
    }

    @MainActor static func open(_ activity: SessionActivity, openCodeHome: URL, recordedHost: HostApplication? = nil,
                                liveLookup: (@Sendable (String, URL) async -> HostApplication?)? = nil,
                                desktopLookup: (@MainActor () async -> URL?)? = nil) async -> ActivityOpenOutcome {
        guard activity.provider == .opencode, let session = activity.threadID,
              let link = OpenCodeHarness.conversationURL(for: session) else { return .failed(L10n.text("activity.open_failed")) }
        let live: HostApplication?
        if let liveLookup {
            live = await liveLookup(session, openCodeHome)
        } else {
            live = await Task.detached(priority: .userInitiated) {
                HostApplication.resolve(sessions: [session], provider: .opencode, home: openCodeHome)[session]
            }.value
        }
        if let host = preferredHost(live: live, recorded: recordedHost) {
            return await HostApplication.activate(host, provider: .opencode)
        }
        let application: URL?
        if let desktopLookup { application = await desktopLookup() }
        else { application = await MacLocalHarnessApplication.find(provider: .opencode) }
        guard let application else { return .failed(L10n.text("activity.opencode_host_missing")) }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        return await withCheckedContinuation { continuation in
            NSWorkspace.shared.open([link], withApplicationAt: application, configuration: configuration) { _, error in
                continuation.resume(returning: error == nil ? .openedConversation : .failed(L10n.text("activity.open_failed")))
            }
        }
    }
}
