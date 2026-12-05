import Foundation
import PacerCore

package enum WindowsKimiCode {
    package static func hookCommand(executable: String, home: URL) -> String {
        func quote(_ path: String) -> String { "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        return "\(quote(executable)) \(KimiSetup.argument) \(quote(WindowsCodexExecutableDiscovery.path(home)))"
    }

    static func navigation(context: String, thread: String?, destination: URL?) -> EngineNavigationPlan {
        let parent = thread.flatMap { KimiHarness.destination(session: String($0.prefix { $0 != "." })) }
        if let url = destination ?? parent { return .init(context: context, provider: .kimiCode, url: url) }
        return .init(applicationContext: context, provider: .kimiCode)
    }
}
