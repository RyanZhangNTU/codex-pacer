import CryptoKit
import XCTest
@testable import PacerCore
@testable import PacerMacSupport

final class MacPricingUpdaterTests: XCTestCase {
    private let key = Curve25519.Signing.PrivateKey()
    private var root: URL!
    private let hosts = [URL(string: "https://first.test/table")!, URL(string: "https://second.test/table")!]

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-pricing-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func table(revision: String) throws -> Data {
        let path = try XCTUnwrap(L10n.sharedResourceBundle.url(forResource: "history-pricing-v1", withExtension: "json"))
        let text = try String(contentsOf: path, encoding: .utf8)
        let bundled = try HistoryPricing.bundled().revision
        return Data(text.replacingOccurrences(of: #""revision": "\#(bundled)""#, with: #""revision": "\#(revision)""#).utf8)
    }

    private func signed(_ body: Data, by signer: Curve25519.Signing.PrivateKey? = nil) throws -> Data {
        let signature = try (signer ?? key).signature(for: body)
        return Data((HistoryPricingFeed.marker + signature.base64EncodedString() + "\n").utf8) + body
    }

    private final class Recorder: @unchecked Sendable {
        let lock = NSLock()
        var requested: [URL] = []
        var installed: [String] = []
    }

    private func updater(_ recorder: Recorder, publicKey: String? = nil,
                         serve: @escaping @Sendable (URL) throws -> Data) -> MacPricingUpdater {
        MacPricingUpdater(root: root, publicKey: publicKey ?? key.publicKey.rawRepresentation.base64EncodedString(), urls: hosts,
                          fetch: { url in
                              recorder.lock.withLock { recorder.requested.append(url) }
                              return try serve(url)
                          },
                          install: { table in recorder.lock.withLock { recorder.installed.append(table.revision) } })
    }

    private var saved: URL { root.appendingPathComponent("Pricing/" + HistoryPricingFeed.fileName) }

    func testInstallsANewerSignedTableAndKeepsItForTheNextLaunch() async throws {
        let file = try signed(try table(revision: "2027-01-05"))
        let first = Recorder()
        let outcome = await updater(first) { _ in file }.check()
        XCTAssertEqual(outcome, .updated("2027-01-05"))
        XCTAssertEqual(first.requested, [hosts[0]])
        XCTAssertEqual(first.installed, ["2027-01-05"])
        XCTAssertEqual(try Data(contentsOf: saved), file)
        let mode = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: saved.path)[.posixPermissions] as? Int)
        XCTAssertEqual(mode & 0o777, 0o600)

        let relaunch = Recorder()
        let next = updater(relaunch) { _ in file }
        XCTAssertEqual(relaunch.installed, ["2027-01-05"])
        let again = await next.check()
        XCTAssertEqual(again, .current)
        XCTAssertEqual(relaunch.installed, ["2027-01-05"])
    }

    func testFallsBackToTheMirrorOnlyWhenTheFirstHostFails() async throws {
        let file = try signed(try table(revision: "2027-01-05"))
        let forged = try signed(try table(revision: "2027-01-06"), by: Curve25519.Signing.PrivateKey())
        let unchanged = try signed(try table(revision: HistoryPricing.bundled().revision))
        let mirror = hosts[1]
        let unreachable = Recorder()
        let fromMirror = await updater(unreachable) { url in
            guard url == mirror else { throw URLError(.cannotConnectToHost) }
            return file
        }.check()
        XCTAssertEqual(fromMirror, .updated("2027-01-05"))
        XCTAssertEqual(unreachable.requested, hosts)

        try FileManager.default.removeItem(at: saved)
        let tampered = Recorder()
        let afterForgery = await updater(tampered) { url in url == mirror ? file : forged }.check()
        XCTAssertEqual(afterForgery, .updated("2027-01-05"))
        XCTAssertEqual(tampered.requested, hosts)

        try FileManager.default.removeItem(at: saved)
        let current = Recorder()
        let atFirst = await updater(current) { _ in unchanged }.check()
        XCTAssertEqual(atFirst, .current)
        XCTAssertEqual(current.requested, [hosts[0]])
        XCTAssertTrue(current.installed.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: saved.path))
    }

    func testRejectsForgeriesAndNeedsTheAppKey() async throws {
        let forged = try signed(try table(revision: "2027-01-05"), by: Curve25519.Signing.PrivateKey())
        let recorder = Recorder()
        let outcome = await updater(recorder) { _ in forged }.check()
        XCTAssertEqual(outcome, .failed)
        XCTAssertTrue(recorder.installed.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: saved.path))

        let keyless = Recorder()
        let withoutKey = await updater(keyless, publicKey: "") { _ in forged }.check()
        XCTAssertEqual(withoutKey, .failed)
        XCTAssertTrue(keyless.requested.isEmpty)
    }

    func testDropsASavedTableTheAppHasCaughtUpWithOrThatWasAltered() throws {
        try FileManager.default.createDirectory(at: saved.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        for file in [try signed(try table(revision: HistoryPricing.bundled().revision)),
                     try signed(try table(revision: "2027-01-05"), by: Curve25519.Signing.PrivateKey())] {
            try file.write(to: saved)
            let recorder = Recorder()
            _ = updater(recorder) { _ in throw URLError(.notConnectedToInternet) }
            XCTAssertTrue(recorder.installed.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: saved.path))
        }
    }

    func testDownloadsOnlyOverHTTPSAndFollowsRedirectsWithinTheHost() async {
        do {
            _ = try await MacPricingUpdater.download(URL(string: "http://raw.githubusercontent.com/table")!)
            XCTFail("Plain HTTP must be refused")
        } catch {}
        XCTAssertTrue(MacPricingUpdater.followsRedirect(from: "raw.githubusercontent.com", to: URL(string: "https://RAW.githubusercontent.com/new/name")))
        XCTAssertFalse(MacPricingUpdater.followsRedirect(from: "raw.githubusercontent.com", to: URL(string: "http://raw.githubusercontent.com/x")))
        XCTAssertFalse(MacPricingUpdater.followsRedirect(from: "raw.githubusercontent.com", to: URL(string: "https://example.test/x")))
        XCTAssertFalse(MacPricingUpdater.followsRedirect(from: "raw.githubusercontent.com", to: nil))
        XCTAssertTrue(HistoryPricingFeed.urls.allSatisfy { $0.scheme == "https" && $0.lastPathComponent == HistoryPricingFeed.fileName })
    }
}
