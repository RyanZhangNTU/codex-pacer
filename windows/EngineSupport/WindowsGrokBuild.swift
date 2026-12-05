import Foundation
import PacerCore
import WinSDK

package enum WindowsGrokBuild {
    // Both runners prepend the PowerShell invocation operator to a quoted command.
    package static func hookCommand(executable: String, home: URL) -> String? {
        guard home.isFileURL, !home.path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return command(executable: executable, folder: WindowsCodexExecutableDiscovery.path(home))
    }

    static func command(executable: String, folder: String) -> String? {
        let forbidden = CharacterSet(charactersIn: "'\u{2018}\u{2019}\u{201A}\u{201B}").union(.controlCharacters).union(.newlines)
        guard [executable, folder].allSatisfy({ WindowsURLHandler.localDrivePath($0) &&
            !$0.unicodeScalars.contains(where: forbidden.contains) }) else { return nil }
        return "'\(executable)' \(GrokBuildSetup.argument) '\(folder)'"
    }

    package static func isUserHome(_ home: URL, programData: String? = ProcessInfo.processInfo.environment["ProgramData"]) -> Bool {
        guard home.isFileURL else { return false }
        let path = WindowsCodexExecutableDiscovery.path(home.standardizedFileURL)
        guard WindowsURLHandler.localDrivePath(path) else { return false }
        let separators = CharacterSet(charactersIn: "\\/")
        let roots: [String] = [#"C:\ProgramData"#, programData].compactMap { $0 }
        let enterprise = roots.map { $0.replacingOccurrences(of: "/", with: "\\").trimmingCharacters(in: separators) + "\\Cursor" }
        func isEnterprise(_ path: String) -> Bool {
            let selected = path.replacingOccurrences(of: "/", with: "\\").trimmingCharacters(in: separators)
            return enterprise.contains { selected.caseInsensitiveCompare($0) == .orderedSame }
        }
        guard !isEnterprise(path) else { return false }
        // The enterprise directory can also be selected by its DOS short name.
        var buffer = [UInt16](repeating: 0, count: 32768)
        let length = Int(GetLongPathNameW(Array(path.utf16) + [0], &buffer, DWORD(buffer.count)))
        return length == 0 || (length < buffer.count && !isEnterprise(String(decoding: buffer.prefix(length), as: UTF16.self)))
    }

    static func navigation(context: String, destination: URL?) -> EngineNavigationPlan {
        var plan = EngineNavigationPlan(applicationContext: context, provider: .grokBuild)
        guard let destination, destination.isFileURL, destination.host?.isEmpty != false,
              destination.query == nil, destination.fragment == nil else { return plan }
        let path = WindowsCodexExecutableDiscovery.path(destination)
        guard WindowsURLHandler.localDrivePath(path) else { return plan }
        let drive = GetDriveTypeW(Array(path.prefix(3).utf16) + [0])
        guard drive == DRIVE_FIXED || drive == DRIVE_REMOVABLE,
              WindowsFileSystem().metadata(destination)?.isDirectory == true else { return plan }
        plan.workspace = path
        return plan
    }
}
