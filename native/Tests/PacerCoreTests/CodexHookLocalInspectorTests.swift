import Foundation
import XCTest
@testable import PacerCore
#if canImport(PacerMacSupport)
import PacerMacSupport
typealias HookStorage = MacClaudeHookStorage
#else
import PacerEngineSupport
typealias HookStorage = WindowsLocalProfileStorage
#endif

struct InspectionFiles: CodexHookInspectionFiles {
    let base = TestFileSystem()
    var denyListing = false
    var denyConfigRead = false
    func metadata(_ url: URL, followingSymbolicLinks: Bool) -> PlatformFileMetadata? {
        base.metadata(url, followingSymbolicLinks: followingSymbolicLinks)
    }
    func read(_ url: URL, offset: UInt64, maximumBytes: Int) throws -> Data {
        if denyConfigRead, url.lastPathComponent == "config.toml" { throw CocoaError(.fileReadNoPermission) }
        return try base.read(url, offset: offset, maximumBytes: maximumBytes)
    }
    func entries(in directory: URL) throws -> [URL] { try base.entries(in: directory) }
    func replace(_ url: URL, with data: Data) -> Bool { base.replace(url, with: data) }
    func namesIncludingHidden(in directory: URL, limit: Int) throws -> Set<String> {
        if denyListing { throw CocoaError(.fileReadNoPermission) }
        return Set(try FileManager.default.contentsOfDirectory(atPath: directory.path).prefix(limit))
    }
}

struct HookProfile: Sendable {
    let home: URL
    let set: CodexHookSet
    let executable = CodexExecutableIdentity(normalizedPath: "fixture/codex", size: 10, modifiedTicks: 17, fileIdentity: "1", version: nil)
    let facts = CodexHookHostFacts(launcherSHA256: String(repeating: "a", count: 64), launcherUsable: true, runtimeAvailable: true,
                                  programSHA256: String(repeating: "b", count: 64), policySnapshot: Data())
    let files = InspectionFiles()
    #if os(Windows)
    let paths = CodexHookPathRule.windows
    #else
    let paths = CodexHookPathRule.macOS
    #endif
    var inspector: CodexHookLocalInspector { .init(files: files, paths: paths) }
    var store: CodexHookVerificationStore { .init(home: home, files: files, storage: HookStorage()) }
    var layout: CodexHookPlugin.Layout { .init(home: home) }
    var config: URL { home.appendingPathComponent("config.toml") }
    var version: URL { layout.cachedHooks.deletingLastPathComponent().deletingLastPathComponent() }
    var cachedManifest: URL { version.appendingPathComponent(".codex-plugin/plugin.json") }

    var tables: [String] {
        #if os(Windows)
        let source = #"\\?\"# + layout.root.path.replacingOccurrences(of: "/", with: "\\").lowercased()
        #else
        let source = layout.root.path
        #endif
        return [
            "[features]\nhooks = true\nplugins = true",
            "[plugins.\"pacer-hooks@codex-pacer-hooks\"]\nenabled = true",
            "[marketplaces.codex-pacer-hooks]\nsource_type = 'local'\nsource = '\(source)'"
        ] + set.stateKeys.map { key in
            "[hooks.state.'\(key)']\ntrusted_hash = 'handler#\(key)'\ntrusted_content_hash = 'content'"
        }
    }

    func write(_ bytes: Data, _ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: url)
    }

    func populate(legacyFixture: String?) throws {
        try write(CodexHookPlugin.ownerMarker, layout.owner)
        if let legacyFixture {
            let directory = try XCTUnwrap(Bundle.module.resourceURL).appendingPathComponent("CodexHookFixtures")
            for (name, url) in [("marketplace", layout.marketplace), ("plugin", layout.manifest), (legacyFixture, layout.hooks)] {
                try write(Data(contentsOf: directory.appendingPathComponent(name + ".json")), url)
            }
        } else {
            for file in try CodexHookPlugin.files(set: set, command: "fixture-hook", commandWindows: nil) {
                try write(file.data, layout.root.appendingPathComponent(file.relativePath))
            }
        }
        try write(Data(contentsOf: layout.hooks), layout.cachedHooks)
        try write(Data(contentsOf: layout.manifest), cachedManifest)
        try write(Data(tables.joined(separator: "\r\n").utf8), config)
    }

    func candidate() throws -> CodexHookFingerprint {
        try inspector.fingerprint(home: home, executable: executable, hookSet: set, host: facts)
    }
    func check(_ stored: CodexHookFingerprint?) -> CodexHookLocalCheck {
        inspector.check(home: home, executable: executable, hookSet: set, stored: stored, host: facts)
    }
}

final class CodexHookLocalInspectorTests: XCTestCase {
    private func profile(_ set: CodexHookSet = .full, legacyFixture: String? = nil) throws -> HookProfile {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { if FileManager.default.fileExists(atPath: home.path) { try FileManager.default.removeItem(at: home) } }
        let profile = HookProfile(home: home, set: set)
        try profile.populate(legacyFixture: legacyFixture)
        return profile
    }

    func testSevenAndNineEventProfilesVerifyAcrossUnrelatedConfigEdits() throws {
        for fixture in [nil, "posix", "windows"] as [String?] {
            let p = try profile(fixture == nil ? .full : .legacy, legacyFixture: fixture)
            XCTAssertEqual(p.check(nil), .needsVerification(.notYetVerified))
            let fingerprint = try p.candidate()
            XCTAssertEqual(p.check(fingerprint), .verified(fingerprint))
            let tables = p.tables.reversed().joined(separator: "\n\n# reordered\n")
            try p.write(Data(("[other]\nvalues = [{x = '#'}, 0.25]\n" + tables).utf8), p.config)
            XCTAssertEqual(p.check(fingerprint), .verified(fingerprint))
            XCTAssertFalse(FileManager.default.fileExists(atPath: p.home.appendingPathComponent("pacer/codex-hooks/verified-v1.json").path))
        }
    }

    func testLegacyHookFeatureAliasUsesTheSameEffectiveValueAndRejectsConflicts() throws {
        let p = try profile(), baseline = try p.candidate()
        let document = p.tables.joined(separator: "\n")
        let cases: [(String, CodexHookLocalCheck)] = [
            ("codex_hooks = true", .verified(baseline)),
            ("codex_hooks = false", .needsVerification(.fingerprintChanged)),
            ("codex_hooks = true\nhooks = true", .verified(baseline)),
            ("hooks = false\ncodex_hooks = false", .needsVerification(.fingerprintChanged)),
            ("hooks = true\ncodex_hooks = false", .cannotConfirm(.unsupportedConfig)),
            ("codex_hooks = false\nhooks = true", .cannotConfirm(.unsupportedConfig))
        ]
        for (features, expected) in cases {
            try p.write(Data(document.replacingOccurrences(of: "hooks = true", with: features).utf8), p.config)
            XCTAssertEqual(p.check(baseline), expected, features)
        }
    }

    func testUnusableLauncherWithMatchingBytesRequiresRepair() throws {
        let p = try profile(), baseline = try p.candidate()
        let unusable = CodexHookHostFacts(launcherSHA256: p.facts.launcherSHA256, launcherUsable: false, runtimeAvailable: true,
                                         programSHA256: p.facts.programSHA256, policySnapshot: p.facts.policySnapshot)
        func capture(_ host: CodexHookHostFacts) -> CodexHookLocalSnapshot {
            p.inspector.capture(home: p.home, executable: p.executable, stored: baseline, host: host)
        }
        XCTAssertEqual(capture(unusable).check, .needsRepair(.missingLauncher))
        XCTAssertNil(capture(unusable).candidate)
        XCTAssertNotEqual(capture(unusable).key, capture(p.facts).key)
    }

    func testOnlyInstalledStateKeysContributeToTheFingerprint() throws {
        let legacy = try profile(.legacy), full = try profile(.full)
        let baseline = try legacy.candidate(), fullBaseline = try full.candidate()
        let compaction = Set(CodexHookSet.full.stateKeys).subtracting(CodexHookSet.legacy.stateKeys)
        let extra = full.tables.filter { table in compaction.contains { table.hasPrefix("[hooks.state.'\($0)']") } }
        XCTAssertEqual(extra.count, 2)
        let legacyWithCompaction = (legacy.tables + extra).joined(separator: "\n")
        for document in [legacyWithCompaction, legacyWithCompaction + "\nenabled = false"] {
            try legacy.write(Data(document.utf8), legacy.config)
            XCTAssertEqual(legacy.check(baseline), .verified(baseline))
        }
        try full.write(Data((full.tables.joined(separator: "\n") + "\nenabled = false").utf8), full.config)
        XCTAssertEqual(full.check(fullBaseline), .needsVerification(.trustIncomplete))
        let unknown = "[hooks.state.'\(CodexHookPlugin.id):hooks/hooks.json:future_event:0:0']"
        try legacy.write(Data((legacyWithCompaction + "\n" + unknown).utf8), legacy.config)
        XCTAssertEqual(legacy.check(baseline), .cannotConfirm(.unsupportedConfig))
    }

    func testMissingAndDisabledTrustAndPluginDiscoveryFlags() throws {
        let p = try profile(), fingerprint = try p.candidate()
        let document = p.tables.joined(separator: "\n")
        let last = try XCTUnwrap(p.tables.last)
        let incomplete = CodexHookLocalCheck.needsVerification(.trustIncomplete)
        let changed = CodexHookLocalCheck.needsVerification(.fingerprintChanged)
        let cases = [
            (document + "\nenabled = false", incomplete),
            (String(document.dropLast("\ntrusted_content_hash = 'content'".count)), incomplete),
            (document.replacingOccurrences(of: "\ntrusted_hash = 'handler#\(p.set.stateKeys[0])'", with: ""), incomplete),
            (document.replacingOccurrences(of: last, with: ""), incomplete),
            (document.replacingOccurrences(of: "enabled = true", with: "enabled = false"), changed),
            (document.replacingOccurrences(of: "hooks = true", with: "hooks = false"), changed),
            (document.replacingOccurrences(of: "plugins = true", with: "plugins = false"), changed),
            (document.replacingOccurrences(of: "'local'", with: "'remote'"), changed),
            (document.replacingOccurrences(of: "\nsource = '", with: "\nsource = 'elsewhere/"), changed),
            (document + "\nunsupported = true", .cannotConfirm(.unsupportedConfig))
        ]
        for (content, expected) in cases {
            try p.write(Data(content.utf8), p.config)
            XCTAssertEqual(p.check(fingerprint), expected)
        }
    }

    func testManifestBytesAndCompleteCacheTreeAffectVerification() throws {
        let p = try profile(), baseline = try p.candidate()
        let original = try Data(contentsOf: p.cachedManifest)
        let altered = Data(String(decoding: original, as: UTF8.self).replacingOccurrences(of: "Task status", with: "Task Status").utf8)
        XCTAssertEqual(original.count, altered.count)
        try p.write(altered, p.cachedManifest)
        XCTAssertEqual(p.check(baseline), .needsVerification(.fingerprintChanged))
        let current = try p.candidate()
        XCTAssertEqual(current.cacheListingSHA256, baseline.cacheListingSHA256)
        XCTAssertNotEqual(current.cachedManifestSHA256, baseline.cachedManifestSHA256)
        try p.write(original, p.cachedManifest)
        for extra in ["extra", ".hidden", ".codex-plugin/.extra", "hooks/extra"] {
            let url = p.version.appendingPathComponent(extra)
            try p.write(Data(), url)
            XCTAssertEqual(p.check(baseline), .needsVerification(.fingerprintChanged), extra)
            try FileManager.default.removeItem(at: url)
        }
        for name in ["local", "2.0.0"] {
            let dir = p.version.deletingLastPathComponent().appendingPathComponent(name)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            XCTAssertEqual(p.check(baseline), .needsVerification(.fingerprintChanged), name)
            try FileManager.default.removeItem(at: dir)
        }
        try p.write(Data([32]) + Data(contentsOf: p.layout.hooks), p.layout.cachedHooks)
        XCTAssertEqual(p.check(baseline), .needsVerification(.fingerprintChanged))
        try FileManager.default.removeItem(at: p.cachedManifest)
        XCTAssertEqual(p.check(baseline), .needsRepair(.missingCache))
        try FileManager.default.removeItem(at: p.version.deletingLastPathComponent())
        XCTAssertEqual(p.check(baseline), .needsRepair(.missingCache))
    }

    func testOwnerMarkerAndMarketplaceMappingAreRequired() throws {
        let p = try profile(), fingerprint = try p.candidate()
        try p.write(Data("codex-pacer-hooks-v1".utf8), p.layout.owner)
        XCTAssertEqual(p.check(fingerprint), .needsVerification(.fingerprintChanged))
        try p.write(CodexHookPlugin.ownerMarker, p.layout.owner)
        let index = #"{"name":"codex-pacer-hooks","plugins":[{"name":"pacer-hooks","source":{"source":"local","path":"./other"}}]}"#
        try p.write(Data(index.utf8), p.layout.marketplace)
        XCTAssertEqual(p.check(fingerprint), .needsVerification(.fingerprintChanged))
        try p.write(Data("invalid JSON".utf8), p.layout.marketplace)
        XCTAssertEqual(p.check(fingerprint), .cannotConfirm(.unsupportedInput))
    }

    func testFingerprintCoversSourceBytesAndCacheFileSizes() throws {
        let p = try profile(), baseline = try p.candidate()
        let original = try Data(contentsOf: p.layout.manifest)
        try p.write(original + Data([10]), p.layout.manifest)
        let changedSource = try p.candidate()
        XCTAssertNotEqual(changedSource.marketplaceSHA256, baseline.marketplaceSHA256)
        XCTAssertEqual(changedSource.cachedManifestSHA256, baseline.cachedManifestSHA256)
        try p.write(original, p.layout.manifest)
        try p.write(original + Data([10]), p.cachedManifest)
        let changedCache = try p.candidate()
        XCTAssertNotEqual(changedCache.cacheListingSHA256, baseline.cacheListingSHA256)
        XCTAssertEqual(changedCache.marketplaceSHA256, baseline.marketplaceSHA256)
        try p.write(original, p.cachedManifest)
        let hooks = try Data(contentsOf: p.layout.hooks) + Data([10])
        try p.write(hooks, p.layout.hooks)
        try p.write(hooks, p.layout.cachedHooks)
        let changedHooks = try p.candidate()
        XCTAssertNotEqual(changedHooks.cachedHooksSHA256, baseline.cachedHooksSHA256)
        XCTAssertNotEqual(changedHooks.marketplaceSHA256, baseline.marketplaceSHA256)
        XCTAssertEqual(p.inspector.check(home: p.home, executable: p.executable, hookSet: .legacy, stored: baseline, host: p.facts),
                       .needsVerification(.fingerprintChanged))
    }

    func testHostFactsPolicyAndUnreadableFiles() throws {
        let p = try profile(), fingerprint = try p.candidate()
        func check(_ launcher: String?, _ runtime: Bool, _ program: String?, policy: Data = Data()) -> CodexHookLocalCheck {
            let facts = CodexHookHostFacts(launcherSHA256: launcher, launcherUsable: launcher != nil, runtimeAvailable: runtime, programSHA256: program, policySnapshot: policy)
            return p.inspector.check(home: p.home, executable: p.executable, hookSet: p.set, stored: fingerprint, host: facts)
        }
        XCTAssertEqual(check(nil, true, fingerprint.programSHA256), .needsRepair(.missingLauncher))
        XCTAssertEqual(check(fingerprint.launcherSHA256, false, fingerprint.programSHA256), .needsRepair(.missingRuntime))
        XCTAssertEqual(check(fingerprint.launcherSHA256, true, nil), .needsRepair(.missingProgram))
        XCTAssertEqual(check(fingerprint.programSHA256, true, fingerprint.programSHA256), .needsVerification(.fingerprintChanged))
        XCTAssertEqual(check(fingerprint.launcherSHA256, true, fingerprint.launcherSHA256), .needsVerification(.fingerprintChanged))
        XCTAssertEqual(check(fingerprint.launcherSHA256, true, fingerprint.programSHA256, policy: Data([0])), .needsVerification(.fingerprintChanged))
        let denied = CodexHookLocalInspector(files: InspectionFiles(denyListing: true), paths: p.paths)
        XCTAssertEqual(denied.check(home: p.home, executable: p.executable, hookSet: p.set, stored: fingerprint, host: p.facts),
                       .cannotConfirm(.unreadableInput))
        try p.write(Data(repeating: 32, count: CodexHookConfigReader.maximumBytes + 1), p.config)
        XCTAssertEqual(p.check(fingerprint), .cannotConfirm(.unsupportedConfig))
    }

    func testStoreRoundTripCorruptionAndIndependentCapabilities() throws {
        let p = try profile(), store = p.store, baseline = try p.candidate()
        XCTAssertNil(try store.load())
        try store.save(baseline)
        XCTAssertEqual(try store.load(), baseline)
        let file = p.home.appendingPathComponent("pacer/codex-hooks/verified-v1.json")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        json["schemaVersion"] = 2
        try p.write(JSONSerialization.data(withJSONObject: json), file)
        XCTAssertNil(try store.load())
        try p.write(Data("{broken".utf8), file)
        XCTAssertNil(try store.load())
        try store.save(baseline)
        let other = CodexExecutableIdentity(normalizedPath: "fixture/codex", size: 11, modifiedTicks: 17, fileIdentity: "1", version: nil)
        XCTAssertNil(try store.supportsCompaction(for: other))
        try store.save(supportsCompaction: false, for: p.executable)
        try store.save(supportsCompaction: true, for: other)
        try store.remove()
        try store.remove()
        XCTAssertNil(try store.load())
        XCTAssertEqual(try p.store.supportsCompaction(for: p.executable), false)
        XCTAssertEqual(try p.store.supportsCompaction(for: other), true)
        try store.save(supportsCompaction: true, for: p.executable)
        XCTAssertEqual(try p.store.supportsCompaction(for: p.executable), true)
        let caps = p.home.appendingPathComponent("pacer/codex-hooks/capabilities-v1.json")
        for invalid in ["{broken", #"{"schemaVersion":2,"entries":[]}"#] {
            try p.write(Data(invalid.utf8), caps)
            XCTAssertNil(try store.supportsCompaction(for: p.executable))
            try store.save(supportsCompaction: false, for: p.executable)
            XCTAssertEqual(try store.supportsCompaction(for: p.executable), false)
        }
    }

    func testExecutableIdentityChangesWithSizeOrModificationTime() throws {
        let p = try profile(), url = p.home.appendingPathComponent("fixture-codex")
        let platform = FixtureExecutablePlatform()
        func identity() throws -> CodexExecutableIdentity {
            try XCTUnwrap(CodexExecutableIdentity.read(url, files: p.files, platform: platform))
        }
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        func setDate(_ value: Date) throws {
            try FileManager.default.setAttributes([.modificationDate: value], ofItemAtPath: url.path)
        }
        try p.write(Data([0]), url)
        try setDate(date)
        let original = try identity()
        XCTAssertNil(original.version)
        #if os(Windows)
        XCTAssertNotNil(original.changeTicks)
        #endif
        XCTAssertEqual(original.normalizedPath, url.path)
        try p.write(Data([0, 1]), url)
        try setDate(date)
        let larger = try identity()
        XCTAssertEqual(larger.modifiedTicks, original.modifiedTicks)
        XCTAssertNotEqual(larger.size, original.size)
        try setDate(date.addingTimeInterval(1))
        let newer = try identity()
        XCTAssertEqual(newer.size, larger.size)
        XCTAssertNotEqual(newer.modifiedTicks, larger.modifiedTicks)
        XCTAssertEqual(Set([original, larger, newer]).count, 3)
    }
}

struct FixtureExecutablePlatform: ExecutablePlatform {
    func executableIdentity(_ url: URL) -> String { url.path }
    func normalize(_ input: String, userHome: URL) -> String { input }
    func isAbsolutePath(_ path: String) -> Bool { false }
    func searchPaths(environment: [String: String], userHome: URL, applicationURLs: [URL]?, systemBinDirectories: [String]?) -> [ExecutableSearchPath] { [] }
    func isExecutableFile(_ url: URL) -> Bool { TestFileSystem().metadata(url, followingSymbolicLinks: true)?.isRegularFile == true }
    func selectionKind(_ url: URL) -> ExecutableSelectionKind? { nil }
    func selectionURLs(_ url: URL, isDirectory: Bool) -> [URL] { [] }
    func launchEnvironment(for executable: URL, inherited: [String: String], userHome: URL) -> [String: String] { [:] }
}
