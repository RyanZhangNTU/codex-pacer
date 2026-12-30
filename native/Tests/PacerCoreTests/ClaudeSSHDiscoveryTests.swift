#if canImport(PacerMacSupport)
import PacerMacSupport
#else
@testable import PacerEngineSupport
#endif
import XCTest
@testable import PacerCore

final class ClaudeSSHDiscoveryTests: XCTestCase {
    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-ssh-discovery-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
    private func write(_ value: [String: Any], _ relative: String, root: URL) throws {
        let file = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: value).write(to: file, options: .atomic)
    }
    private let desktop = "Library/Application Support/Claude/ssh_configs.json"

    func testManagedListsDeduplicateCanonicalRoutesAndPreserveCodexIdentityAndClaudeOptions() async throws {
        let root = try fixture(), home = root.appendingPathComponent(".claude"), codex = root.appendingPathComponent(".codex")
        let id = "remote-ssh-discovered:gpu-alias"
        try write(["codex-managed-remote-connections": [["source": "discovered", "hostId": id, "alias": "gpu-alias"]],
            "remote-connection-auto-connect-by-host-id": [id: true]], ".codex/.codex-global-state.json", root: root)
        try write(["configs": [
            ["id": "shared", "name": "GPU", "sshHost": "fixture@gpu.example", "sshIdentityFile": "/fixture/key file"],
            ["id": "only", "name": "Claude only", "sshHost": "fixture@only.example", "sshPort": 2200],
            ["id": "overridden", "name": "Old", "sshHost": "old.example"]], "trustedHosts": ["not-a-target.example"],
            "privateKey": "PRIVATE"], desktop, root: root)
        try write(["sshConfigs": [["id": "overridden", "name": "User settings", "sshHost": "new.example"]]],
            ".claude/settings.json", root: root)
        let discovery = ClaudeSSHDiscovery { host, port in
            .init(hostname: host == "gpu-alias" || host == "fixture@gpu.example" ? "gpu.example" : host,
                  user: "fixture", port: port ?? 22)
        }
        let targets = await discovery.configured(codexHome: codex, claudeHome: home, userHome: root)
        XCTAssertEqual(targets.count, 3)
        XCTAssertEqual(targets.first?.id, id)
        XCTAssertEqual(targets.first?.alias, "gpu-alias")
        XCTAssertEqual(targets.first?.sshIdentityFile, "/fixture/key file")
        let only = try XCTUnwrap(targets.first { $0.name == "Claude only" })
        XCTAssertEqual(only.effectiveSSHHost, "fixture@only.example")
        XCTAssertEqual(only.sshPort, 2200)
        XCTAssertTrue(only.id.hasPrefix("remote-ssh-discovered:claude-"))
        XCTAssertEqual(targets.first { $0.name == "User settings" }?.effectiveSSHHost, "new.example")
        XCTAssertFalse(targets.contains { $0.effectiveSSHHost == "old.example" || $0.effectiveSSHHost == "not-a-target.example" })
        XCTAssertFalse(String(describing: targets).contains("PRIVATE"))
        let before = targets.map(\.id)
        try write(["sshConfigs": [["id": "overridden", "name": "Renamed", "sshHost": "new.example"]]], ".claude/settings.json", root: root)
        let renamed = await discovery.configured(codexHome: codex, claudeHome: home, userHome: root)
        XCTAssertEqual(renamed.map(\.id), before, "Display names do not replace sources")
        try write(["configs": []], desktop, root: root)
        try write(["sshConfigs": []], ".claude/settings.json", root: root)
        let removed = await discovery.configured(codexHome: codex, claudeHome: home, userHome: root)
        XCTAssertEqual(removed.map(\.id), [id], "Removing a host in Claude removes only its source")
    }

    func testCodexEntriesThatReachOneMachineShareOneHelper() async throws {
        let root = try fixture(), codex = root.appendingPathComponent(".codex")
        let alias = "remote-ssh-discovered:gpu-alias"
        let same = "remote-ssh-codex-managed:019a0000-0000-7000-8000-0000000000a1"
        let other = "remote-ssh-codex-managed:019a0000-0000-7000-8000-0000000000a2"
        try write(["codex-managed-remote-connections": [
            ["source": "discovered", "hostId": alias, "alias": "gpu-alias"],
            ["source": "codex-managed", "hostId": same, "alias": NSNull(), "hostname": "fixture@gpu.example"],
            ["source": "codex-managed", "hostId": other, "alias": NSNull(), "hostname": "fixture@other.example", "sshPort": 2200]],
            "remote-connection-auto-connect-by-host-id": [alias: true, same: true, other: true]], ".codex/.codex-global-state.json", root: root)
        let discovery = ClaudeSSHDiscovery { host, port in
            .init(hostname: host == "gpu-alias" || host == "fixture@gpu.example" ? "gpu.example" : host, user: "fixture", port: port ?? 22)
        }
        let targets = await discovery.configuredCodex(home: codex, userHome: root)
        XCTAssertEqual(targets.map(\.id), [alias, other], "The SSH config alias keeps the helper for its machine")
        XCTAssertEqual(targets.first?.sameMachineIDs, [same])
        let claude = await discovery.configured(codexHome: codex, claudeHome: root, userHome: root)
        XCTAssertNotNil(targets.first?.historyRoute)
        XCTAssertEqual(targets.first?.historyRoute, claude.first?.historyRoute)
        XCTAssertNotEqual(targets.first?.historyRoute, targets.last?.historyRoute)
        XCTAssertEqual(targets.last?.sameMachineIDs, [])
        XCTAssertEqual(targets.last?.sshPort, 2200)
    }

    func testInvalidRoutesAndIdentityPathsAreRejectedButBrokenSafeRoutesRemainVisible() async throws {
        let root = try fixture()
        try write(["configs": [
            ["sshHost": "fixture@valid.example", "sshPort": 2222, "sshIdentityFile": "/fixture/key's name"],
            ["sshHost": "::1", "sshPort": 22],
            ["sshHost": "-oProxyCommand=bad"], ["sshHost": "host\n"], ["sshHost": "user@host;bad"],
            ["sshHost": "safe", "sshPort": true], ["sshHost": "safe", "sshPort": 0],
            ["sshHost": "safe", "sshIdentityFile": "-oBad"], ["sshHost": "safe", "sshIdentityFile": "/key\n"]]], desktop, root: root)
        let discovery = ClaudeSSHDiscovery { _, _ in nil }
        let targets = await discovery.configured(codexHome: root, claudeHome: root.appendingPathComponent(".claude"), userHome: root)
        XCTAssertEqual(targets.count, 2)
        let args = try XCTUnwrap(targets.first?.sshArguments())
        XCTAssertEqual(Array(args.suffix(6)), ["-p", "2222", "-i", "/fixture/key's name", "--", "fixture@valid.example"])
        XCTAssertTrue(args.contains("StrictHostKeyChecking=yes"))
        let installer = try ClaudeRemoteSetup.arguments(target: targets[0])
        XCTAssertEqual(Array(installer.dropLast()), args, "Collection and setup use the same route and key")
    }

    func testOpaqueIncludeReusesRouteForFiveMinutesAndInvalidationEndsTheWait() async throws {
        final class Clock: @unchecked Sendable {
            private let lock = NSLock()
            private var time: TimeInterval = 0
            func now() -> TimeInterval { lock.withLock { time } }
            func advance(_ interval: TimeInterval) { lock.withLock { time += interval } }
        }
        actor Reads {
            var count = 0
            func resolve() -> ClaudeSSHRoute? { count += 1; return nil }
        }
        let root = try fixture(), config = root.appendingPathComponent("ssh_config")
        try Data("Include profiles/%h.conf\n".utf8).write(to: config)
        let id = "remote-ssh-discovered:fixture"
        try write(["codex-managed-remote-connections": [["source": "discovered", "hostId": id, "alias": "fixture"]],
                   "remote-connection-auto-connect-by-host-id": [id: true]], ".codex-global-state.json", root: root)
        let clock = Clock(), reads = Reads()
        let discovery = ClaudeSSHDiscovery(uptime: { clock.now() }, resolve: { _, _ in await reads.resolve() },
                                          validDestination: { _ in true }, sshConfigFiles: [config])
        func count() async -> Int {
            _ = await discovery.configuredCodex(home: root, userHome: root)
            _ = await discovery.discovered(codexHome: root, claudeHome: root, userHome: root)
            return await reads.count
        }
        let first = await count()
        XCTAssertEqual(first, 1)
        clock.advance(299)
        let cached = await count()
        XCTAssertEqual(cached, first)
        clock.advance(1)
        let expired = await count()
        XCTAssertEqual(expired, first + 1)
        await discovery.invalidateRoutes()
        let invalidated = await count()
        XCTAssertEqual(invalidated, expired + 1)
        try Data("Host fixture\n".utf8).write(to: config)
        let known = await count()
        XCTAssertEqual(known, invalidated + 1, "Both discovery paths share the resolved route")
        clock.advance(3_600)
        let unchanged = await count()
        XCTAssertEqual(unchanged, known)
    }

    func testDiscoveryIsBoundedAndCachesRouteReadsUntilSSHConfigurationChanges() async throws {
        actor Reads {
            var count = 0
            func resolve(_ host: String, _ port: Int?) -> ClaudeSSHRoute { count += 1; return .init(hostname: host, user: "fixture", port: port ?? 22) }
        }
        let root = try fixture(), reads = Reads()
        let ssh = root.appendingPathComponent(".ssh/config")
        try write(["configs": (0..<20).map { ["id": String($0), "name": "Host \($0)", "sshHost": "host-\($0)"] }], desktop, root: root)
        let discovery = ClaudeSSHDiscovery(resolve: { await reads.resolve($0, $1) },
                                          validDestination: { _ in true }, sshConfigFiles: [ssh])
        let first = await discovery.configured(codexHome: root, claudeHome: root.appendingPathComponent(".claude"), userHome: root)
        XCTAssertEqual(first.count, 8)
        let all = await discovery.discovered(codexHome: root, claudeHome: root.appendingPathComponent(".claude"), userHome: root)
        let off = SSHHostMonitoring(offIDs: [all[0].id, all[3].id])
        XCTAssertEqual(all.count, 20)
        XCTAssertEqual(off.monitored(all).map(\.alias), [1, 2, 4, 5, 6, 7, 8, 9].map { "host-\($0)" })
        XCTAssertEqual(off.setting(all[0].id, monitored: true).monitored(all).first, first.first)
        let initial = await reads.count
        _ = await discovery.configured(codexHome: root, claudeHome: root.appendingPathComponent(".claude"), userHome: root)
        let cached = await reads.count
        XCTAssertEqual(cached, initial)
        try FileManager.default.createDirectory(at: ssh.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("Host host-0\nHostName changed.example\n".utf8).write(to: ssh)
        _ = await discovery.configured(codexHome: root, claudeHome: root.appendingPathComponent(".claude"), userHome: root)
        let changed = await reads.count
        XCTAssertGreaterThan(changed, cached)
        try Data("Include = \"includes/*/route ?.conf\"\n".utf8).write(to: ssh)
        let included = root.appendingPathComponent(".ssh/includes/unit/route 1.conf")
        try FileManager.default.createDirectory(at: included.deletingLastPathComponent(), withIntermediateDirectories: true)
        func count() async -> Int {
            _ = await discovery.configured(codexHome: root, claudeHome: root.appendingPathComponent(".claude"), userHome: root)
            return await reads.count
        }
        let empty = await count()
        try Data("Include nested.conf".utf8).write(to: included)
        let added = await count()
        XCTAssertGreaterThan(added, empty)
        try Data("HostName nested.example".utf8).write(to: root.appendingPathComponent(".ssh/nested.conf"))
        let nested = await count()
        XCTAssertGreaterThan(nested, added)
        try FileManager.default.removeItem(at: included)
        let removed = await count()
        XCTAssertGreaterThan(removed, nested)
        let stable = await count()
        XCTAssertEqual(stable, removed)
        try write(["sshConfigs": [["sshHost": "another.example"]]], ".claude/settings.json", root: root)
        let newList = await count()
        XCTAssertEqual(newList, stable + 1, "Only the newly listed host needs a route")
        await discovery.invalidateRoutes()
        let invalidated = await count()
        XCTAssertGreaterThan(invalidated, newList)
        let id = "remote-ssh-discovered:fixture"
        var globalState: [String: Any] = ["codex-managed-remote-connections": [["source": "discovered", "hostId": id, "alias": "fixture"]],
                                          "remote-connection-auto-connect-by-host-id": [id: true]]
        try write(globalState, ".codex-global-state.json", root: root)
        let withCodexList = await count()
        XCTAssertEqual(withCodexList, invalidated + 1)
        globalState["unrelated-ui-state"] = "changed"
        try write(globalState, ".codex-global-state.json", root: root)
        let codexTargets = await discovery.configuredCodex(home: root, userHome: root)
        XCTAssertEqual(codexTargets.map(\.id), [id])
        let afterRewrite = await count()
        XCTAssertEqual(afterRewrite, withCodexList, "Rewriting Codex global state reuses every existing SSH route")
        try write(["configs": [["sshHost": "host-0"]]], desktop, root: root)
        let withDesktopList = await count()
        XCTAssertEqual(withDesktopList, withCodexList, "Removing Desktop entries leaves the remaining routes cached")
    }
}
