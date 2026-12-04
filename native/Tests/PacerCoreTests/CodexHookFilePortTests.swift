import Foundation
import XCTest
@testable import PacerCore

private protocol HookFileFixture: PlatformFileSystem {}

extension HookFileFixture {
    func replace(_ url: URL, with data: Data) -> Bool { XCTFail("Unexpected write"); return false }
    func entries(in directory: URL) throws -> [URL] { XCTFail("Unexpected listing"); return [] }
}

// Each instance is confined to one synchronous test.
private final class HookMetadataFixture: HookFileFixture, @unchecked Sendable {
    let before: PlatformFileMetadata
    let after: PlatformFileMetadata
    private(set) var readLimits: [Int] = []
    private(set) var followedLinks: [Bool] = []

    init(change: Int64?, afterChange: Int64? = nil, regular: Bool = true) {
        func metadata(_ ticks: Int64?) -> PlatformFileMetadata {
            .init(identity: "fixture-file", size: 2, modified: Date(timeIntervalSince1970: 10),
                  created: nil, isRegularFile: regular, changeTicks: ticks)
        }
        before = metadata(change)
        after = metadata(afterChange ?? change)
    }

    func metadata(_ url: URL, followingSymbolicLinks: Bool) -> PlatformFileMetadata? {
        followedLinks.append(followingSymbolicLinks)
        return readLimits.isEmpty ? before : after
    }

    func read(_ url: URL, offset: UInt64, maximumBytes: Int) throws -> Data {
        readLimits.append(maximumBytes)
        return Data([1, 2])
    }
}

private struct HookHandleFixture: HookFileFixture {
    func metadata(_ url: URL, followingSymbolicLinks: Bool) -> PlatformFileMetadata? {
        XCTFail("The host validates the open handle")
        return nil
    }
    func read(_ url: URL, offset: UInt64, maximumBytes: Int) throws -> Data {
        XCTFail("The handle reader must receive the call")
        return Data()
    }
    func readRegularFile(_ url: URL, maximumBytes: Int) throws -> Data {
        XCTAssertEqual(maximumBytes, 4)
        return Data([3, 4])
    }
}

final class CodexHookFilePortTests: XCTestCase {
    private let file = FileManager.default.temporaryDirectory.appendingPathComponent("synthetic-hook-file")

    func testRegularReadUsesTheHostOverrideOrChecksBothMetadataSnapshots() throws {
        XCTAssertEqual(try CodexHookBytes.read(file, files: HookHandleFixture(), maximum: 4), Data([3, 4]))
        let stable = HookMetadataFixture(change: 10)
        XCTAssertEqual(try CodexHookBytes.read(file, files: stable, maximum: 2), Data([1, 2]))
        XCTAssertEqual(stable.readLimits, [3])
        XCTAssertEqual(stable.followedLinks, [false, false])
        let changed = HookMetadataFixture(change: 10, afterChange: 11)
        XCTAssertThrowsError(try CodexHookBytes.read(file, files: changed, maximum: 2))
        XCTAssertEqual(changed.readLimits, [3])
        let special = HookMetadataFixture(change: nil, regular: false)
        XCTAssertThrowsError(try CodexHookBytes.read(file, files: special, maximum: 2))
        XCTAssertTrue(special.readLimits.isEmpty)
        XCTAssertEqual(special.followedLinks, [false])
        let large = HookMetadataFixture(change: nil)
        XCTAssertThrowsError(try CodexHookBytes.read(file, files: large, maximum: 1))
        XCTAssertTrue(large.readLimits.isEmpty)
    }

    func testChangeTimeInvalidatesVerificationAndCapabilityWithIdenticalSizeAndMtime() throws {
        let f = try HookCoordinatorFixture(self)
        func identity(_ ticks: Int64?) throws -> CodexExecutableIdentity {
            try XCTUnwrap(CodexExecutableIdentity.read(file, files: HookMetadataFixture(change: ticks), platform: f.platform.executables))
        }
        let first = try identity(101), second = try identity(102)
        XCTAssertEqual(first.modifiedTicks, second.modifiedTicks)
        XCTAssertEqual(first.size, second.size)
        XCTAssertEqual(first.fileIdentity, second.fileIdentity)
        XCTAssertEqual(second.changeTicks, 102)
        XCTAssertNotEqual(first, second)

        let p = f.profile
        let saved = try p.inspector.fingerprint(home: p.home, executable: first, hookSet: p.set, host: p.facts)
        try p.store.save(supportsCompaction: true, for: first)
        XCTAssertNil(try p.store.supportsCompaction(for: second))
        XCTAssertEqual(p.inspector.check(home: p.home, executable: second, hookSet: p.set, stored: saved, host: p.facts),
                       .needsVerification(.fingerprintChanged))

        let legacy = try identity(nil)
        let bytes = try JSONEncoder().encode(legacy)
        let keys = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertNil(keys["changeTicks"])
        XCTAssertEqual(try JSONDecoder().decode(CodexExecutableIdentity.self, from: bytes), legacy)
    }
}
