import Darwin
import Foundation
import XCTest
import PacerMacSupport

final class HerdrAppClientTests: XCTestCase {
    func testRemoteSessionTitleIsMatchedByFullTerminalAddress() {
        let agents = ["a/t1", "b/t1", "t1"].map { terminal in
            HerdrAgent(id: terminal, terminal: terminal, app: "codex", name: nil,
                machine: terminal == "t1" ? nil : String(terminal.prefix(1)), space: "Workspace", tab: "1", status: .working)
        }
        let response = Data(#"{"id":1,"result":{"terminals":[{"address":"a/t1","title":"Session Alpha","status":{"app":"codex"},"argv":["private"],"prompt":"private"},{"address":"b/t1","title":"Session Beta","status":{"app":"codex"}},{"address":"t1","title":"Local session","status":{"app":"codex"}}]}}"#.utf8)
        let enriched = HerdrAppClient.applyingTerminalTitles(response, to: agents)
        XCTAssertEqual(enriched.map(\.displayTitle), ["Session Alpha", "Session Beta", "Workspace"])
        XCTAssertEqual(enriched.map(\.id), agents.map(\.id))
        XCTAssertEqual(enriched.map(\.status), agents.map(\.status))
        for malformed in [#"{"id":2,"result":{"terminals":[]}}"#, #"{"id":1,"error":{"message":"private"}}"#, "invalid"] {
            XCTAssertEqual(HerdrAppClient.applyingTerminalTitles(Data(malformed.utf8), to: agents), agents)
        }
    }

    func testDisplayTitlePrecedenceAndNumericTabFallback() {
        func agent(name: String? = nil, tab: String = "1", title: String? = nil) -> HerdrAgent {
            .init(id: "test", terminal: "t1", app: "codex", name: name, machine: "remote",
                  space: "Workspace", tab: tab, status: .working, title: title)
        }
        XCTAssertEqual(agent(name: "Pane", title: "Session").displayTitle, "Session")
        XCTAssertEqual(agent(name: "Pane").displayTitle, "Pane")
        XCTAssertEqual(agent(tab: "Named tab").displayTitle, "Named tab")
        XCTAssertEqual(agent().displayTitle, "Workspace")
        XCTAssertEqual(agent(name: "  ", title: " \n ").displayTitle, "Workspace")
        XCTAssertEqual(agent(title: String(repeating: "x", count: 500)).displayTitle.count, 240)
    }

    func testCoreSocketPathRespectsExplicitSocketAndStateDirectory() {
        let home = URL(fileURLWithPath: "/test-home")
        XCTAssertEqual(HerdrAppClient.coreSocketPath(environment: [:], home: home),
            "/test-home/.local/state/herdr-core/default/default.sock")
        XCTAssertEqual(HerdrAppClient.coreSocketPath(environment: ["HC_SOCKET": "/custom.sock"], home: home), "/custom.sock")
        XCTAssertEqual(HerdrAppClient.coreSocketPath(environment: ["XDG_STATE_HOME": "/state", "HC_SCOPE": "request-scope"], home: home),
            "/state/herdr-core/default/default.sock")
    }

    func testDecodeKeepsOnlyStatusBearingTerminalsAndDisplayMetadata() throws {
        let data = Data(#"""
        {"spaces":[{"id":"s1","name":"Workspace","machine":"remote","folder":"private-folder",
          "tabs":[{"id":"t1","name":"Tab","terminals":[
            {"terminal":"term1","pane":"p1","status":"working","app":"codex","name":"Agent","sub_agents":["child-id"],"prompt":"private-prompt","recent":"private-recent"},
            {"terminal":"term2","pane":"p2","status":null,"app":null,"name":null,"sub_agents":[]},
            {"terminal":"term3","pane":"p3","status":"new-wire-status","app":null,"name":null,"sub_agents":[]}
          ]}]}]}
        """#.utf8)
        let agents = try HerdrSnapshot.decode(data)
        XCTAssertEqual(agents.count, 2)
        XCTAssertEqual(agents[0], HerdrAgent(id: "2:s12:t12:p15:term1", terminal: "term1",
                                          app: "codex", name: "Agent", machine: "remote",
                                          space: "Workspace", tab: "Tab", status: .working))
        XCTAssertEqual(agents[1].status, .unknown)
        XCTAssertNil(agents[1].app)
        XCTAssertNil(agents[1].name)
    }

    func testKnownStatusesAndNullMachine() throws {
        for status in ["working", "blocked", "done", "idle", "unknown", ""] {
            let agent = try XCTUnwrap(HerdrSnapshot.decode(snapshot(status: status)).first)
            XCTAssertEqual(agent.status, HerdrAgent.Status(rawValue: status) ?? .unknown)
            XCTAssertNil(agent.machine)
        }
        XCTAssertEqual(try HerdrSnapshot.decode(Data(#"{"spaces":[]}"#.utf8)), [])
    }

    func testIdentityUsesAllRoutingComponentsAndSurvivesDisplayChanges() throws {
        let original = try XCTUnwrap(HerdrSnapshot.decode(snapshot()).first)
        let renamed = try XCTUnwrap(HerdrSnapshot.decode(snapshot(spaceName: "Renamed")).first)
        XCTAssertEqual(original.id, renamed.id)
        for field in ["space", "tab", "pane", "terminal"] {
            let changed = try XCTUnwrap(HerdrSnapshot.decode(snapshot(changedID: field)).first)
            XCTAssertNotEqual(original.id, changed.id)
        }
        let first = try XCTUnwrap(HerdrSnapshot.decode(snapshot(spaceID: "a:b", tabID: "c")).first)
        let second = try XCTUnwrap(HerdrSnapshot.decode(snapshot(spaceID: "a", tabID: "b:c")).first)
        XCTAssertNotEqual(first.id, second.id)
    }

    func testMalformedResponseHasOnlyFixedError() {
        for input in ["private-response", #"{"spaces":null}"#, #"{"spaces":[{"id":7}]}"#] {
            XCTAssertThrowsError(try HerdrSnapshot.decode(Data(input.utf8))) {
                XCTAssertEqual($0 as? HerdrAppError, .invalidResponse)
            }
        }
    }

    func testSocketPathPrecedence() {
        let home = URL(fileURLWithPath: "/test-home")
        XCTAssertEqual(HerdrAppClient.socketPath(environment: [:], home: home),
                       "/test-home/.config/herdr-app/herdr-app.sock")
        XCTAssertEqual(HerdrAppClient.socketPath(environment: ["XDG_CONFIG_HOME": "/config"], home: home),
                       "/config/herdr-app/herdr-app.sock")
        XCTAssertEqual(HerdrAppClient.socketPath(environment: ["HERDR_APP_HOME": "/override", "XDG_CONFIG_HOME": "/config"], home: home),
                       "/override/herdr-app.sock")
        XCTAssertEqual(HerdrAppClient.socketPath(environment: ["HERDR_APP_HOME": "", "XDG_CONFIG_HOME": ""], home: home),
                       "/test-home/.config/herdr-app/herdr-app.sock")
    }

    func testSocketReadsFragmentedLineAndIgnoresFollowingLines() async throws {
        let body = snapshot()
        let result = try await exchange(chunks: [body.prefix(12), body.dropFirst(12), Data("\nignored\n".utf8)])
        XCTAssertEqual(try result.get(), try HerdrSnapshot.decode(body))
    }

    func testSocketRejectsEvenValidJSONWithoutNewline() async throws {
        let result = try await exchange(chunks: [snapshot()])
        XCTAssertThrowsError(try result.get()) {
            XCTAssertEqual($0 as? HerdrAppError, .truncatedResponse)
        }
    }

    func testSocketTimesOutWhenPeerKeepsUnterminatedResponseOpen() async throws {
        let result = try await exchange(chunks: [snapshot()], holdOpen: true)
        XCTAssertThrowsError(try result.get()) {
            XCTAssertEqual($0 as? HerdrAppError, .timedOut)
        }
    }

    func testSocketRejectsOversizedLineAndMalformedLine() async throws {
        let oversized = try await exchange(chunks: [Data(repeating: 32, count: 2 * 1_024 * 1_024 + 1)])
        XCTAssertThrowsError(try oversized.get()) {
            XCTAssertEqual($0 as? HerdrAppError, .responseTooLarge)
        }
        let malformed = try await exchange(chunks: [Data("invalid\n".utf8)])
        XCTAssertThrowsError(try malformed.get()) {
            XCTAssertEqual($0 as? HerdrAppError, .invalidResponse)
        }
    }

    func testSocketRejectsInvalidPathsAndMissingListenerOffMainThread() async {
        for path in ["", String(repeating: "a", count: 200), "a\0b"] {
            let error = await Task.detached { () -> HerdrAppError? in
                do { _ = try HerdrAppClient.read(socketPath: path); return nil }
                catch { return error as? HerdrAppError }
            }.value
            XCTAssertEqual(error, .invalidSocketPath)
        }
        let error = await Task.detached { () -> HerdrAppError? in
            do { _ = try HerdrAppClient.read(socketPath: "/tmp/\(UUID().uuidString).sock"); return nil }
            catch { return error as? HerdrAppError }
        }.value
        XCTAssertEqual(error, .connectionFailed)
    }

    @MainActor
    func testReadRejectsMainThreadBeforeOpeningSocket() {
        XCTAssertThrowsError(try HerdrAppClient.read(socketPath: "/unused")) {
            XCTAssertEqual($0 as? HerdrAppError, .mainThreadIO)
        }
    }

    private func snapshot(status: String = "working", spaceName: String = "Space",
                          changedID: String = "", spaceID: String = "s", tabID: String = "t") -> Data {
        let object: [String: Any] = ["spaces": [[
            "id": changedID == "space" ? "other" : spaceID, "name": spaceName, "machine": NSNull(),
            "tabs": [["id": changedID == "tab" ? "other" : tabID, "name": "Tab", "terminals": [[
                "terminal": changedID == "terminal" ? "other" : "term",
                "pane": changedID == "pane" ? "other" : "pane", "status": status,
                "app": NSNull(), "name": NSNull(), "sub_agents": []
            ]]]]
        ]]]
        return try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    private func exchange(chunks: [Data], holdOpen: Bool = false) async throws -> Result<[HerdrAgent], Error> {
        let path = "/tmp/herdr-\(UUID().uuidString).sock"
        let listener = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard listener >= 0 else { throw HerdrAppError.connectionFailed }
        defer {
            Darwin.close(listener)
            unlink(path)
        }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8) + [0]) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, Darwin.listen(listener, 1) == 0 else { throw HerdrAppError.connectionFailed }
        let served = expectation(description: "Temporary socket server finished")
        DispatchQueue.global().async {
            defer { served.fulfill() }
            var waiting = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            guard Darwin.poll(&waiting, 1, 3_000) > 0 else { XCTFail("Client did not connect"); return }
            let peer = Darwin.accept(listener, nil, nil)
            guard peer >= 0 else { XCTFail("Accept failed"); return }
            defer { Darwin.close(peer) }
            var noSignal: Int32 = 1
            _ = Darwin.setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &noSignal,
                                  socklen_t(MemoryLayout.size(ofValue: noSignal)))
            var request = Data()
            var byte: UInt8 = 0
            while request.count < 64 {
                var ready = pollfd(fd: peer, events: Int16(POLLIN), revents: 0)
                guard Darwin.poll(&ready, 1, 2_000) > 0, Darwin.recv(peer, &byte, 1, 0) == 1 else {
                    XCTFail("Request was incomplete"); return
                }
                request.append(byte)
                if byte == 10 { break }
            }
            XCTAssertEqual(request, Data("{\"ls\":true}\n".utf8))
            for chunk in chunks {
                var sent = 0
                while sent < chunk.count {
                    let count = chunk.withUnsafeBytes {
                        Darwin.send(peer, $0.baseAddress!.advanced(by: sent), chunk.count - sent, 0)
                    }
                    if count < 0, errno == EINTR { continue }
                    guard count > 0 else { return }
                    sent += count
                }
            }
            if holdOpen {
                var closed = pollfd(fd: peer, events: Int16(POLLIN), revents: 0)
                _ = Darwin.poll(&closed, 1, 2_000)
            }
        }
        let result = await Task.detached {
            Result { try HerdrAppClient.read(socketPath: path) }
        }.value
        await fulfillment(of: [served], timeout: 4)
        return result
    }
}
