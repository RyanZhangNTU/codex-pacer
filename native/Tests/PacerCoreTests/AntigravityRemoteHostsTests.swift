import Foundation
import XCTest
@testable import PacerCore

/// Which SSH hosts the Antigravity module reads, and how the Remote page shows them.
final class AntigravityRemoteHostsTests: XCTestCase {
    private func codex(_ alias: String, destination: String? = nil) -> RemoteActivityTarget {
        RemoteActivityTarget(id: ConnectionSource.sshPrefix + alias, name: alias.uppercased(), alias: alias, home: "~/.codex", sshDestination: destination)
    }
    private func hosts(_ destinations: [String], pacer: [RemoteActivityTarget], off: [String] = []) -> AntigravityRemoteHosts {
        AntigravityRemoteHosts(destinations: destinations, pacer: pacer, monitoring: .init(offIDs: off), validDestination: { value in
            !value.isEmpty && !value.contains(" ") && !value.hasPrefix("-")
        })
    }
    private func status(connected: Bool = false, found: Bool? = nil, failed: Bool = false) -> RuntimeStreamStatus {
        var value = RuntimeStreamStatus()
        value.connected = connected; value.sourceAvailable = found
        if connected || found == false { value.remoteHostOnline = true }
        if !connected && !failed && found != false { value.remoteHostOnline = false }
        value.attachedThreads = connected ? 2 : 0
        return value
    }

    func testSettingsListsReadOnlyTheSSHKeysAsAntigravityStoresThem() {
        let connections = #"[{"host":"gpu"},{"host":"lab@10.0.0.2"},{"other":1},{"host":7}]"#
        let recent = #"["gpu","box",{"host":"nested"}]"#
        let file = try! JSONSerialization.data(withJSONObject: ["ssh.recentConnections": connections, "ssh.recentHosts": recent,
                                                                "workbench.private": "sentinel-private-value"])
        XCTAssertEqual(AntigravityAppSettings.sshDestinations(file), ["gpu", "lab@10.0.0.2", "box"])
        XCTAssertEqual(AntigravityAppSettings.sshDestinations(nil), [])
        XCTAssertEqual(AntigravityAppSettings.sshDestinations(Data("not json".utf8)), [])
        // A list stored as JSON rather than as JSON text is not Antigravity's format.
        let raw = try! JSONSerialization.data(withJSONObject: ["ssh.recentHosts": ["gpu"]])
        XCTAssertEqual(AntigravityAppSettings.sshDestinations(raw), [])
        let many = try! JSONSerialization.data(withJSONObject: ["ssh.recentHosts": String(data: try! JSONSerialization.data(
            withJSONObject: (0..<80).map { "host\($0)" }), encoding: .utf8)!])
        XCTAssertEqual(AntigravityAppSettings.sshDestinations(many).count, 32)
    }

    func testAntigravityHostsComeFirstAndShareRowsWithPacerHosts() {
        let value = hosts(["gpu", "lab@10.0.0.2", "bad host", "gpu"], pacer: [codex("build"), codex("gpu")])
        XCTAssertEqual(value.candidates.map(\.id), [ConnectionSource.sshPrefix + "gpu", value.candidates[1].id, ConnectionSource.sshPrefix + "build"])
        // The shared host keeps Pacer's target, so one row shows every module.
        XCTAssertEqual(value.candidates[0].name, "GPU"); XCTAssertEqual(value.candidates[0].home, "~/.codex")
        let destination = value.candidates[1]
        XCTAssertEqual(destination.sshDestination, "lab@10.0.0.2"); XCTAssertEqual(destination.name, "lab@10.0.0.2")
        XCTAssertTrue(destination.alias.hasPrefix("antigravity-")); XCTAssertTrue(ConnectionSource.isSSHSourceID(destination.id))
        XCTAssertEqual(AntigravityRemoteHosts.target("lab@10.0.0.2"), destination, "The same destination keeps its ID")
        XCTAssertEqual(value.listed, [value.candidates[0].id, destination.id])
        // A Desktop destination is matched by where it goes.
        let managed = RemoteActivityTarget(id: ConnectionSource.managedSSHPrefix + "abc", name: "Lab", alias: "abc", home: "~/.codex",
                                           sshDestination: "lab@10.0.0.2")
        XCTAssertEqual(hosts(["lab@10.0.0.2"], pacer: [managed]).candidates.map(\.id), [managed.id])
    }

    func testSwitchesLimitAndOneMachineUnderSeveralNames() {
        var twin = codex("gpu-ip"); twin.sameMachineIDs = [ConnectionSource.sshPrefix + "gpu"]
        let value = hosts((0..<10).map { "h\($0)" }, pacer: [codex("gpu"), twin], off: [ConnectionSource.sshPrefix + "h1"])
        XCTAssertEqual(value.candidates.count, 11, "The twin is read once, under the first name")
        XCTAssertFalse(value.candidates.contains { $0.id == twin.id })
        XCTAssertEqual(value.targets.count, SSHHostMonitoring.sourceLimit)
        XCTAssertFalse(value.targets.contains { $0.id == ConnectionSource.sshPrefix + "h1" })
        XCTAssertEqual(value.targets.first?.id, ConnectionSource.sshPrefix + "h0")
        XCTAssertEqual(hosts([], pacer: []), AntigravityRemoteHosts())
    }

    func testRemotePageShowsListedHostsAndOtherHostsOnlyWhereAntigravityIsFound() {
        let value = hosts(["gpu", "down", "empty", "off"], pacer: [codex("build"), codex("lab")], off: [ConnectionSource.sshPrefix + "off"])
        let id = { ConnectionSource.sshPrefix + $0 }
        let statuses: [String: RuntimeStreamStatus] = [
            id("gpu"): status(connected: true, found: true), id("down"): status(failed: true), id("empty"): status(found: false),
            id("build"): status(found: false), id("lab"): status(connected: true, found: true)]
        let visible = value.visible(statuses)
        XCTAssertEqual(Set(visible.keys), [id("gpu"), id("down"), id("empty"), id("lab")], "A host without Antigravity it does not list stays quiet")
        let rows = SSHHost.hosts(codex: nil, unavailableCodex: [], claude: nil, claudeAliases: [], configured: [], configuring: [], failed: [],
                                 antigravity: visible, antigravityHosts: value, monitoring: .init(offIDs: [id("off")]))
        func state(_ alias: String) -> SSHHost.State? { rows.first { $0.id == id(alias) }?.modules.first { $0.provider == .antigravity }?.state }
        XCTAssertEqual(state("gpu"), .connected); XCTAssertEqual(rows.first { $0.id == id("gpu") }?.modules.first?.sessions, 2)
        XCTAssertEqual(state("down"), .retrying); XCTAssertEqual(state("empty"), .paused)
        XCTAssertEqual(state("off"), .notMonitored); XCTAssertEqual(state("lab"), .connected)
        XCTAssertNil(state("build"))
        XCTAssertTrue(ConnectionSource.hasSSHFailure(in: [visible]))
        // A host Antigravity lists waits while its helper starts.
        let starting = SSHHost.hosts(codex: nil, unavailableCodex: [], claude: nil, claudeAliases: [], configured: [], configuring: [], failed: [],
                                     antigravity: [:], antigravityHosts: value)
        XCTAssertEqual(starting.first { $0.id == id("gpu") }?.modules.map(\.state), [.waiting])
        XCTAssertNil(starting.first { $0.id == id("build") })
        // The page and its summary read the same hosts.
        let page = ConnectionPagePresentation(enabledProviders: [.antigravity], statuses: [.antigravity: statuses], hostsOnly: true,
                                              antigravityHosts: value, monitoring: .init(offIDs: [id("off")]))
        XCTAssertEqual(Set(page.hosts.map(\.id)), [id("gpu"), id("down"), id("empty"), id("off"), id("lab")])
        XCTAssertEqual(page.state, "retrying")
    }
}
