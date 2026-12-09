import AppKit
import PacerCore
import PacerMacSupport

enum HerdrConversationOpener {
    @MainActor static func open(terminal: String) async -> ActivityOpenOutcome {
        await focusAndActivate { try HerdrAppClient.focus(terminal: terminal, socketPath: HerdrAppClient.socketPath()) }
    }

    @MainActor static func openAgent(_ agent: HerdrAgent) async -> ActivityOpenOutcome {
        await focusAndActivate { try HerdrAppClient.focusAgent(agent, socketPath: HerdrAppClient.socketPath()) }
    }

    @MainActor private static func focusAndActivate(_ focus: @escaping @Sendable () throws -> Void) async -> ActivityOpenOutcome {
        guard let application = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "dev.herdr.app") else {
            return .failed(L10n.text("activity.host_app_missing", "Herdr"))
        }
        let operation = Task.detached(priority: .userInitiated) { try focus() }
        let result = await withTaskCancellationHandler(operation: { await operation.result }, onCancel: { operation.cancel() })
        guard !Task.isCancelled, case .success = result else { return .failed(L10n.text("activity.open_failed")) }
        // 已确认目标终端有焦点，再把 Herdr 窗口带到前台，不向 Agent 发送输入。
        let host = HostApplication(bundleIdentifier: "dev.herdr.app", bundleURL: application, name: "Herdr")
        return await HostApplication.activate(host, provider: .codex)
    }
}
