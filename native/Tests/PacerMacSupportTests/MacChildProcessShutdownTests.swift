import Foundation
import PacerMacSupport
import XCTest
@testable import PacerCore

final class MacChildProcessShutdownTests: XCTestCase {
    func testSIGTERMIgnoringChildAndStalledReaderCannotBlockShutdown() async throws {
        let ready = expectation(description: "Synthetic child has installed its SIGTERM handler")
        let request = ChildProcessRequest(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", """
        trap '' TERM
        printf 'ready\\n'
        exec /bin/sleep 60
        """], environment: ["PATH": "/usr/bin:/bin"])
        let child = try MacChildProcessLauncher().launch(request, output: { data in
            if String(decoding: data, as: UTF8.self).contains("ready") { ready.fulfill() }
        }, ended: {})
        defer { child.close(); child.terminateImmediately() }
        await fulfillment(of: [ready], timeout: TestWait.limit)
        let stalledReader = ShutdownSignal(), started = Date()
        child.close()
        await ShutdownDeadline().finish(readers: [stalledReader], children: [child])
        // The deadline is 0.65 s against a child that would sleep for 60; a loaded
        // runner took 1.0 s once, so the bound only has to show it was cut short.
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        let exited = await child.waitForExit()
        XCTAssertTrue(exited)
        XCTAssertFalse(child.isRunning)
        XCTAssertEqual(child.terminationStatus, 9, "Only the owned child must receive SIGKILL")
    }
}
