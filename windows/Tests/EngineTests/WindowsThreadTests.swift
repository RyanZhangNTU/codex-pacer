@testable import PacerEngineSupport
#if os(Windows)
import Foundation
import WinSDK
import XCTest

final class WindowsThreadTests: XCTestCase {
    /// Foundation's `Thread` on Windows never closed the handle that
    /// `_beginthreadex` returned, so every finished WinHTTP request thread left
    /// a handle to an exited thread behind.
    func testFinishedThreadsLeaveNoHandles() async throws {
        await runThreads(5)
        let before = handleCount()
        await runThreads(50)
        // Fifty threads that each kept their handle would add fifty.
        XCTAssertLessThan(handleCount() - before, 20)
    }

    func testThreadRunsItsWork() async throws {
        let value = await withCheckedContinuation { (done: CheckedContinuation<Int, Never>) in
            if !WindowsThread.start(name: "Pacer test", { done.resume(returning: 42) }) { done.resume(returning: -1) }
        }
        XCTAssertEqual(value, 42)
    }

    func testPipeAndTelemetryWorkUseNamedPrivateThreads() async throws {
        let input = EngineInput { Data(Self.threadName().utf8) }
        let first = try await input.next()
        let second = try await input.next()
        XCTAssertEqual(first, Data("Pacer stdin".utf8))
        XCTAssertEqual(second, first)

        let runtime = EngineRuntime(demo: true, dismissalStore: nil, output: { _ in
            XCTAssertEqual(Self.threadName(), "Pacer protocol")
        })
        await runtime.hello()
        // WindowsThread sets the description before startRequest returns.
        let named = DispatchSemaphore(value: 0)
        let name = await withCheckedContinuation { (done: CheckedContinuation<String, Never>) in
            let started = WindowsTelemetryTransport().startRequest {
                _ = named.wait(timeout: .now() + 3)
                done.resume(returning: Self.threadName())
            }
            named.signal()
            if !started { done.resume(returning: "") }
        }
        XCTAssertEqual(name, "Claude telemetry")
    }

    func testStandaloneCommandRunsWhenWindowsCannotStartItsPrivateThread() async {
        let executor = WindowsPipeExecutor(name: "Pacer command test", start: { _, _ in false })
        XCTAssertFalse(executor.hasThread)
        let command = EngineInput(pipe: executor)
        let ran = expectation(description: "standalone command completed")
        ran.assertForOverFulfill = true
        await command.runBlockingCommand { ran.fulfill() }
        await fulfillment(of: [ran], timeout: 1)
    }

    private static func threadName() -> String {
        var value: UnsafeMutablePointer<UInt16>?
        guard GetThreadDescription(GetCurrentThread(), &value) >= 0, let value else { return "" }
        defer { _ = LocalFree(UnsafeMutableRawPointer(value)) }
        return String(decodingCString: value, as: UTF16.self)
    }

    func testReleasingInputStopsItsIdleThread() async throws {
        var input: EngineInput? = EngineInput { Data(String(GetCurrentThreadId()).utf8) }
        let bytes = try await input?.next()
        let id = try XCTUnwrap(DWORD(String(decoding: try XCTUnwrap(bytes), as: UTF8.self)))
        let thread = try XCTUnwrap(OpenThread(DWORD(SYNCHRONIZE), false, id))
        defer { CloseHandle(thread) }
        input = nil
        XCTAssertEqual(WaitForSingleObject(thread, 2_000), DWORD(WAIT_OBJECT_0))
    }

    private func handleCount() -> Int {
        var count: DWORD = 0
        XCTAssertTrue(GetProcessHandleCount(GetCurrentProcess(), &count))
        return Int(count)
    }

    private func runThreads(_ count: Int) async {
        for _ in 0..<count {
            let started = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
                if !WindowsThread.start(name: "Pacer test", { done.resume(returning: true) }) { done.resume(returning: false) }
            }
            XCTAssertTrue(started)
        }
    }
}
#endif
