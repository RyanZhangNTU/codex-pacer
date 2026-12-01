#if canImport(PacerMacSupport)
import PacerMacSupport
#else
@testable import PacerEngineSupport
#endif
import Foundation
import XCTest
@testable import PacerCore

final class ClaudeRemoteSetupContractTests: XCTestCase {
    private let success = #"{"hooksConfigured":true,"telemetryConfigured":true,"statusLineConfigured":true,"telemetryConflict":false,"telemetryConflictReason":"none"}"#
    private var target: RemoteActivityTarget { RemoteActivityTarget(id: "fixture-host", name: "Fixture", alias: "fixture-host", home: "/private-codex-home") }

    func testAutomaticSetupRunsOncePerDigestForConnectedHostsAndBacksOffFailures() throws {
        let suite = testDefaultsName("pacer-claude-auto")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite)); defer { removeTestDefaults(suite) }

        func host(_ alias: String) -> RemoteActivityTarget {
            RemoteActivityTarget(id: "remote-ssh-discovered:" + alias, name: alias, alias: alias, home: "~/.claude")
        }
        func stream(connected: Bool, source: Bool? = true) -> RuntimeStreamStatus {
            var status = RuntimeStreamStatus(); status.connected = connected; status.sourceAvailable = source; return status
        }
        let targets = ["current", "outdated", "fresh", "offline", "no-claude", "busy", "failed", "failed-long-ago"].map(host)
        var statuses = Dictionary(uniqueKeysWithValues: targets.map { ($0.id, stream(connected: true)) })
        statuses[host("offline").id] = stream(connected: false, source: nil)
        statuses[host("no-claude").id] = stream(connected: false, source: false)
        let now = Date()
        let pending = ClaudeRemoteAutoSetup.pending(targets: targets, statuses: statuses,
            configured: ["current": "digest-2", "outdated": "digest-1"], digest: "digest-2",
            failures: [host("failed").id: now.addingTimeInterval(-60), host("failed-long-ago").id: now.addingTimeInterval(-ClaudeRemoteAutoSetup.retryInterval)],
            inFlight: [host("busy").id], now: now)
        XCTAssertEqual(pending.map(\.alias), ["outdated", "fresh", "failed-long-ago"])

        // Current hosts are checked again only when the caller tracks checks:
        // once per launch, then every 30 minutes while telemetry stays off and
        // every six hours otherwise.
        let current = Array(targets.prefix(2)), digests = Dictionary(uniqueKeysWithValues: current.map { ($0.alias, "digest-2") })
        func due(_ checks: [String: Date]?, _ conflicts: [String: ClaudeTelemetryConflict] = [:], after: TimeInterval = 0) -> [String] {
            ClaudeRemoteAutoSetup.pending(targets: current, statuses: statuses, configured: digests, digest: "digest-2", failures: [:], inFlight: [],
                now: now.addingTimeInterval(after), checkedAt: checks, conflicts: conflicts).map(\.alias)
        }
        let checked = Dictionary(uniqueKeysWithValues: current.map { ($0.id, now) })
        XCTAssertEqual(due(nil), [], "Without check times only a changed digest makes a host due")
        XCTAssertEqual(due([:]), current.map(\.alias), "Each launch checks current hosts once")
        XCTAssertEqual(due(checked, [current[0].alias: .managed], after: 31 * 60), [current[0].alias])
        XCTAssertEqual(due(checked, after: 31 * 60), [])
        XCTAssertEqual(due(checked, after: 6 * 60 * 60 + 1), current.map(\.alias))
        for index in 0..<40 { ClaudeRemoteAutoSetup.recordConfigured(alias: String(format: "host-%02d", index), digest: "digest", defaults: defaults) }
        let recorded = ClaudeRemoteAutoSetup.configuredDigests(defaults: defaults)
        XCTAssertEqual(recorded.count, 32)
        XCTAssertEqual(recorded["host-39"], "digest")
        ClaudeRemoteAutoSetup.recordConfigured(alias: "host-38", digest: "digest", conflict: .existing, defaults: defaults)
        ClaudeRemoteAutoSetup.recordConfigured(alias: "host-39", digest: "digest", conflict: .managed, defaults: defaults)
        XCTAssertEqual(ClaudeRemoteAutoSetup.telemetryConflicts(defaults: defaults), ["host-38": .existing, "host-39": .managed])
        ClaudeRemoteAutoSetup.recordConfigured(alias: "host-38", digest: "digest", defaults: defaults)
        XCTAssertEqual(ClaudeRemoteAutoSetup.telemetryConflicts(defaults: defaults), ["host-39": .managed], "A clean setup clears the note")
        for index in 40..<72 { ClaudeRemoteAutoSetup.recordConfigured(alias: "host-\(index)", digest: "digest", defaults: defaults) }
        XCTAssertEqual(ClaudeRemoteAutoSetup.telemetryConflicts(defaults: defaults), [:], "A host dropped from the digests loses its note")
        XCTAssertFalse(try ClaudeRemoteSetup.adapterDigest().isEmpty)
        XCTAssertEqual(try ClaudeRemoteSetup.adapterDigest(), try ClaudeRemoteSetup.adapterDigest())
        // Switching the progress ring changes the digest, so configured hosts are set up again.
        XCTAssertNotEqual(try ClaudeRemoteSetup.adapterDigest(progressRing: true), try ClaudeRemoteSetup.adapterDigest())
        func payload(_ ring: Bool) throws -> [String: Any] {
            let command = try ClaudeRemoteSetup.command(progressRing: ring)
            let encoded = try XCTUnwrap(command.split(separator: " ").last.map(String.init))
            return try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(Data(base64Encoded: encoded))) as? [String: Any])
        }
        XCTAssertEqual(try payload(false)["progressRing"] as? Bool, false, "Off is stated, so a host loses an earlier ring")
        XCTAssertNil(try payload(false)["progressServer"])
        XCTAssertEqual(try payload(true)["progressRing"] as? Bool, true)
        XCTAssertEqual((try payload(true)["progressServer"] as? String).flatMap { Data(base64Encoded: $0) }, try ClaudeRemoteSetup.progressServer())
    }

    func testOnlyEffectiveSSHChoicesChangeTheDigestAndBlockersRecheckAfterThirtyMinutes() throws {
        let base = try ClaudeRemoteSetup.adapterDigest()
        var settings = ClaudeCodexDelegation.Settings(codex: "/local/bin", model: "first", instructions: "PRIVATE sentinel", quotaFloor: 20)
        settings.command = "/local/python"; settings.codexHome = "/local/home"
        func desired(_ hint: String? = nil) -> ClaudeRemoteSetup.Delegation { .init(settings: settings, remoteCodexHome: hint) }
        let original = desired(), digest = original.digest(adapter: base)
        settings.codex = nil; settings.command = nil; settings.quotaFloor = nil; settings.codexHome = nil
        XCTAssertEqual(desired(), original)
        XCTAssertEqual(desired("~/.codex"), original, "Without a Desktop home hint the SSH environment chooses")
        XCTAssertNotEqual(desired("/remote/profile").digest(adapter: base), digest)
        settings.trigger = .command
        XCTAssertNotEqual(desired().digest(adapter: base), digest)
        settings.trigger = .ask; settings.model = "second"
        XCTAssertNotEqual(desired().digest(adapter: base), digest)
        var oversized = settings
        oversized.model = String(repeating: "a", count: 1 << 20)
        XCTAssertThrowsError(try ClaudeRemoteSetup.delegationInput(.init(settings: oversized, remoteCodexHome: nil)))
        let privateData = try ClaudeRemoteSetup.delegationInput(original)
        let newline = try XCTUnwrap(privateData.firstIndex(of: 10)), body = privateData.suffix(from: newline + 1)
        XCTAssertEqual(Int(String(decoding: privateData.prefix(upTo: newline), as: UTF8.self)), body.count)
        let privateFields = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual((privateFields["runner"] as? String).flatMap { Data(base64Encoded: $0) }, ClaudeCodexDelegation.runnerScript())
        let options = try XCTUnwrap(privateFields["settings"] as? [String: Any])
        XCTAssertEqual(options["instructions"] as? String, "PRIVATE sentinel")
        for key in ["codex", "command", "codexHome", "quotaFloor"] { XCTAssertNil(options[key]) }
        let arguments = try ClaudeRemoteSetup.arguments(target: target)
        let publicPayload = try XCTUnwrap(arguments.last?.split(separator: " ").last.flatMap { Data(base64Encoded: String($0)) })
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: publicPayload) as? [String: Any])
        XCTAssertNil(fields["runner"]); XCTAssertNil(fields["settings"]); XCTAssertEqual(fields["delegationOnStdin"] as? Bool, true)
        XCTAssertFalse(String(decoding: publicPayload, as: UTF8.self).contains("PRIVATE sentinel"))
        var status = RuntimeStreamStatus(); status.connected = true
        let checked = Date()
        func due(_ seconds: Double, blocked: Bool, desired: String) -> Bool {
            !ClaudeRemoteAutoSetup.pending(targets: [target], statuses: [target.id: status], configured: [target.alias: digest],
                digest: base, failures: [:], inFlight: [], now: checked.addingTimeInterval(seconds), checkedAt: [target.id: checked],
                targetDigests: [target.id: desired], blocked: blocked ? [target.id] : []).isEmpty
        }
        XCTAssertFalse(due(1799, blocked: true, desired: digest)); XCTAssertTrue(due(1800, blocked: true, desired: digest))
        XCTAssertFalse(due(1800, blocked: false, desired: digest)); XCTAssertTrue(due(0, blocked: false, desired: base))
    }

    func testDelegationReporterUsesClaudeReachabilityAndRemovesOnlyOwnedRegistrations() {
        var connected = RuntimeStreamStatus(); connected.connected = true
        let ssh = RemoteActivityTarget(id: "remote-ssh-discovered:a", name: "A", alias: "a", home: "~/.claude")
        let wsl = RemoteActivityTarget(id: ConnectionSource.wslPrefix + "a", name: "WSL", alias: "wsl-a", home: "/home/a/.claude")
        func plan(_ state: ClaudeRemoteSetup.DelegationStatus, _ configured: [String: String] = [:], codex: [RemoteActivityTarget] = []) -> CodexRemoteProgressSetup.Schedule {
            .init(codex: codex, statuses: [:], claude: [ssh, wsl], claudeStatuses: [ssh.id: connected, wsl.id: connected],
                  delegation: [ssh.id: state, wsl.id: state], configured: configured)
        }
        let active = plan(.ready)
        XCTAssertEqual(active.targets.map(\.id), [ssh.id])
        XCTAssertEqual(active.targets.first?.effectiveSSHHost, ssh.alias)
        XCTAssertEqual(active.targets.first?.usesDelegationCodexHome, true)
        XCTAssertTrue(plan(.signedOut).targets.isEmpty)
        let remove = plan(.off, [active.targets[0].alias: "previous"])
        XCTAssertEqual(remove.disabled, [ssh.id]); XCTAssertEqual(remove.targets, active.targets)
        let known = RemoteActivityTarget(id: ssh.id, name: "A", alias: "a", home: "/remote/codex")
        let overlap = plan(.ready, codex: [known])
        XCTAssertEqual(overlap.targets, [known]); XCTAssertEqual(overlap.statuses[ssh.id]?.connected, true)
        let implicit = RemoteActivityTarget(id: ssh.id, name: "A", alias: "a", home: "~/.codex")
        let shared = plan(.ready, codex: [implicit]).targets
        XCTAssertEqual(shared.count, 1)
        XCTAssertEqual(shared.first?.additionalDelegationReporter, true)
        XCTAssertEqual(plan(.off, codex: [implicit]).targets.first?.additionalDelegationReporter, false)
    }

    func testSSHArgumentsRequireSafeAliasAndReturnOnlyStrictBooleanStatus() throws {
        let args = try ClaudeRemoteSetup.arguments(target: target)
        XCTAssertEqual(Array(args.dropLast(3)), ["-T", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes", "-o", "ForwardAgent=no",
            "-o", "ClearAllForwardings=yes", "-o", "ConnectTimeout=6", "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=2"])
        XCTAssertEqual(args[args.count - 3], "--"); XCTAssertEqual(args[args.count - 2], target.alias)
        XCTAssertFalse(args.last!.contains(target.home))
        for alias in ["-oProxyCommand=bad", "fixture host", "host\n", "host;private"] {
            XCTAssertThrowsError(try ClaudeRemoteSetup.arguments(target: RemoteActivityTarget(id: "fixture", name: "Fixture", alias: alias, home: "~/.claude")))
        }
        XCTAssertTrue(try ClaudeRemoteSetup.status(data: Data(success.utf8), exitStatus: 0).telemetryConfigured)
        for text in [success.replacingOccurrences(of: "true", with: "1"), success.dropLast() + #", "privatePath":"PRIVATE"}"#] {
            XCTAssertThrowsError(try ClaudeRemoteSetup.status(data: Data(text.utf8), exitStatus: 0))
        }
        XCTAssertThrowsError(try ClaudeRemoteSetup.status(data: Data(), exitStatus: 255)) { error in
            XCTAssertEqual(error as? ClaudeRemoteSetup.Failure, .connectionFailed)
        }
    }

}
