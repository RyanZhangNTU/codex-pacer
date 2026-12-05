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
        // Grok Build's data folder is under the profile; keep tests away from a real one.
        let grok = isolated.appendingPathComponent("grok-build", isDirectory: true)
        precondition(SetEnvironmentVariableW(Array("GROK_BUILD_CONFIG_DIR".utf16) + [0], Array(grok.path.utf16) + [0]))
        let miniMax = isolated.appendingPathComponent("minimax-code", isDirectory: true)
        precondition(SetEnvironmentVariableW(Array("MINIMAX_DATA_DIR".utf16) + [0], Array(miniMax.path.utf16) + [0]))
        let zcode = isolated.appendingPathComponent("zcode", isDirectory: true)
        precondition(SetEnvironmentVariableW(Array("ZCODE_CONFIG_DIR".utf16) + [0], Array(zcode.path.utf16) + [0]))
        for name in ["ZCODE_SESSION_DB", "ZCODE_SESSION_DB_PATH"] {
            _ = SetEnvironmentVariableW(Array(name.utf16) + [0], nil)
        }
        WindowsResources.configure()
        XCTestObservationCenter.shared.addTestObserver(StandardErrorEcho())
        XCTMain(__allDiscoveredTests())
    }
}

/// GitHub's Windows runner shows none of the test runner's standard output, so
/// failures also go to standard error. In CI each suite's start does too, which
/// names the suite of a test that ends the process.
private final class StandardErrorEcho: XCTestObservation {
    private let suites = ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true"

    func testSuiteWillStart(_ testSuite: XCTestSuite) {
        if suites { write("Suite \(testSuite.name) started") }
    }

    func testCase(_ testCase: XCTestCase, didFailWithDescription description: String, inFile filePath: String?, atLine lineNumber: Int) {
        write("FAIL \(testCase.name) at \(filePath ?? "?") line \(lineNumber): \(description)")
    }

    private func write(_ line: String) { FileHandle.standardError.write(Data((line + "\n").utf8)) }
}
