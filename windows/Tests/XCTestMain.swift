import Foundation
import WinSDK
import PacerEngineSupport
import XCTest
import PacerCore
import CodexPacerPortablePackageDiscoveredTests

// All portable suites use XCTest. Keep SwiftPM discovery, without importing
// the optional Swift Testing overlays into the Windows test runner.
@main
@available(*, deprecated, message: "SwiftPM discovery permits deprecated test cases through this compatibility entry point.")
struct WindowsTestRunner {
    static func main() {
        let isolated = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        precondition(SetEnvironmentVariableW(Array("KIMI_CODE_HOME".utf16) + [0], Array(isolated.path.utf16) + [0]))
        WindowsResources.configure()
        XCTMain(__allDiscoveredTests())
    }
}
