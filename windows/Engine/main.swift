import Foundation
import PacerEngineSupport
import PacerCore
import WindowsInstallerSupport

if WindowsPlatformCompatibility.supports(ProcessInfo.processInfo.operatingSystemVersion) {
    await PacerEngine.run { WindowsCodexHookRuntime.platform(root: $0) }
} else {
    try? FileHandle.standardError.write(contentsOf: Data("Codex Pacer requires Windows 10 build 19041 or later.\n".utf8))
    exit(1)
}
