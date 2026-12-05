import Foundation
import PacerCore
import WinSDK

package enum WindowsKimiCode {
    static func registeredApplications() -> [URL] {
        WindowsURLHandler.paths(scheme: "kimi-code").compactMap { path in
            guard WindowsURLHandler.localDrivePath(path) else { return nil }
            let url = URL(fileURLWithPath: path)
            return url.lastPathComponent.caseInsensitiveCompare("Kimi Code.exe") == .orderedSame ? url : nil
        }
    }

    static func isInstalledImage(_ url: URL) -> Bool {
        let path = Array(WindowsCodexExecutableDiscovery.path(url.standardizedFileURL).utf16) + [0]
        func matches(_ candidate: URL) -> Bool {
            let expected = Array(WindowsCodexExecutableDiscovery.path(candidate.standardizedFileURL).utf16) + [0]
            return CompareStringOrdinal(path, -1, expected, -1, true) == CSTR_EQUAL
        }
        let environment = ProcessInfo.processInfo.environment
        let locations = HarnessRegistry.localHarnesses.first { $0.descriptor.id == .kimiCode }?.windowsExecutables ?? []
        let installed = ["LOCALAPPDATA", "ProgramFiles"].contains { key in
            guard let root = WindowsEnvironment.value(key, in: environment), WindowsURLHandler.localDrivePath(root) else { return false }
            return locations.contains { matches(URL(fileURLWithPath: root).appendingPathComponent($0)) }
        }
        return installed || registeredApplications().contains(where: matches)
    }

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
