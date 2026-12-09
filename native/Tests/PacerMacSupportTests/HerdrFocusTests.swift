import Darwin
import Foundation
import PacerMacSupport
import XCTest

final class HerdrFocusTests: XCTestCase {
    private let terminal = "remote/t1"

    func testFocusRequiresAnExistingRemoteCodexAndVerifiedSelection() async throws {
        let success = try await exchange(replies: [snapshot(), Data(#"{"ok":true}"#.utf8), selected(terminal)])
        XCTAssertNoThrow(try success.get())
        for replies in [[snapshot(), Data(#"{"ok":false}"#.utf8)],
                        [snapshot(), Data(#"{"ok":true}"#.utf8), selected("other/t1")],
                        [snapshot(), Data(#"{"error":"synthetic"}"#.utf8)]] {
            let failure = try await exchange(replies: replies)
            XCTAssertThrowsError(try failure.get()) { XCTAssertEqual($0 as? HerdrAppError, .focusFailed) }
        }
    }

    func testMissingOrNonCodexTerminalNeverReceivesAFocusCommand() async throws {
        for body in [Data(#"{"spaces":[]}"#.utf8), snapshot(app: "claude-code")] {
            let result = try await exchange(replies: [body])
            XCTAssertThrowsError(try result.get()) { XCTAssertEqual($0 as? HerdrAppError, .focusFailed) }
        }
    }

    func testAgentListCanFocusLocalAndOtherProviderAgentsButRejectsStaleIdentity() async throws {
        for body in [snapshot(app: "codex", machine: nil), snapshot(app: "claude-code")] {
            let agent = try XCTUnwrap(HerdrSnapshot.decode(body).first)
            let result = try await exchange(replies: [body, Data(#"{"ok":true}"#.utf8), selected(agent.terminal)], focusAgent: agent)
            XCTAssertNoThrow(try result.get())
        }
        let stale = HerdrAgent(id: "stale", terminal: terminal, app: "codex", name: nil, machine: "remote",
            space: "Space", tab: "Tab", status: .idle)
        let result = try await exchange(replies: [snapshot()], focusAgent: stale)
        XCTAssertThrowsError(try result.get()) { XCTAssertEqual($0 as? HerdrAppError, .focusFailed) }
    }

    @MainActor
    func testFocusRejectsMainThreadIO() {
        XCTAssertThrowsError(try HerdrAppClient.focus(terminal: terminal, socketPath: "/unused")) {
            XCTAssertEqual($0 as? HerdrAppError, .mainThreadIO)
        }
    }

    private func snapshot(app: String = "codex", machine: String? = "remote") -> Data {
        try! JSONSerialization.data(withJSONObject: ["spaces": [["id": "space", "name": "Space", "machine": machine as Any? ?? NSNull(),
            "tabs": [["id": "tab", "name": "Tab", "terminals": [["terminal": terminal, "pane": "pane",
                "status": "done", "app": app]]]]]]])
    }
    private func selected(_ address: String) -> Data {
        try! JSONSerialization.data(withJSONObject: ["agent": address])
    }

    private func exchange(replies: [Data], focusAgent: HerdrAgent? = nil) async throws -> Result<Void, Error> {
        let path = "/tmp/herdr-focus-\(UUID().uuidString).sock"
        let listener = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard listener >= 0 else { throw HerdrAppError.connectionFailed }
        defer { Darwin.close(listener); unlink(path) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8) + [0]) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, Darwin.listen(listener, 4) == 0 else { throw HerdrAppError.connectionFailed }
        let served = expectation(description: "Herdr focus requests served")
        let terminal = self.terminal
        DispatchQueue.global().async {
            defer { served.fulfill() }
            for (index, reply) in replies.enumerated() {
                var ready = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
                guard Darwin.poll(&ready, 1, 3_000) > 0 else { XCTFail("Missing focus request"); return }
                let peer = Darwin.accept(listener, nil, nil)
                guard peer >= 0 else { XCTFail("Accept failed"); return }
                defer { Darwin.close(peer) }
                var noSignal: Int32 = 1
                _ = Darwin.setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout.size(ofValue: noSignal)))
                var bytes = Data(), byte: UInt8 = 0
                while bytes.count < 4_096 {
                    var readable = pollfd(fd: peer, events: Int16(POLLIN), revents: 0)
                    guard Darwin.poll(&readable, 1, 2_000) > 0, Darwin.recv(peer, &byte, 1, 0) == 1 else {
                        XCTFail("Incomplete focus request"); return
                    }
                    bytes.append(byte)
                    if byte == 10 { break }
                }
                let request = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any]
                switch index {
                case 0: XCTAssertEqual(request?["ls"] as? Bool, true)
                case 1:
                    XCTAssertEqual(request?["do"] as? String, "agent.focus")
                    XCTAssertEqual((request?["args"] as? [String: String])?["terminal"], terminal)
                default: XCTAssertEqual(request?["status"] as? Bool, true)
                }
                let response = reply + Data([10])
                var sent = 0
                while sent < response.count {
                    let count = response.withUnsafeBytes {
                        Darwin.send(peer, $0.baseAddress!.advanced(by: sent), response.count - sent, 0)
                    }
                    if count < 0, errno == EINTR { continue }
                    guard count > 0 else { XCTFail("Write failed"); return }
                    sent += count
                }
            }
        }
        let result = await Task.detached {
            Result {
                if let focusAgent { try HerdrAppClient.focusAgent(focusAgent, socketPath: path) }
                else { try HerdrAppClient.focus(terminal: terminal, socketPath: path) }
            }
        }.value
        await fulfillment(of: [served], timeout: 5)
        return result
    }
}
