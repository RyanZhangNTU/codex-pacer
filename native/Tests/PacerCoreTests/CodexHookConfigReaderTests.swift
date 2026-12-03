import Foundation
import XCTest
@testable import PacerCore

final class CodexHookConfigReaderTests: XCTestCase {
    private let stop = "pacer-hooks@codex-pacer-hooks:hooks/hooks.json:stop:0:0"

    private func parse(_ text: String) throws -> CodexHookConfig {
        try CodexHookConfigReader.parse(Data(text.utf8)).get()
    }

    private func assertUnsupported(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(CodexHookConfigReader.parse(Data(text.utf8)), .failure(.unsupportedConfig), text, file: file, line: line)
    }

    func testKeysFollowTheInstalledEventsAndHandlerIndices() {
        let legacy = ["user_prompt_submit", "stop", "interrupt", "permission_request", "subagent_start", "subagent_stop", "session_end"]
        func keys(_ names: [String]) -> Set<String> {
            Set(names.map { "pacer-hooks@codex-pacer-hooks:hooks/hooks.json:\($0):0:0" })
        }
        XCTAssertEqual(Set(CodexHookSet.legacy.stateKeys), keys(legacy))
        XCTAssertEqual(Set(CodexHookSet.full.stateKeys), keys(legacy + ["pre_compact", "post_compact"]))
    }

    func testWindowsLiteralPathQuotedKeysEscapesAndCRLF() throws {
        let document = #"""
        [ 'features' ] # optional feature flags
        'plugins' = true
        [plugins . "pacer-hooks@codex-pacer-hooks"]
        "en\u0061bled" = true
        ["marketplaces".'codex-pacer-hooks']
        source_type = "loc\u0061l"
        source = '\\?\C:\Users\u\.codex\pacer\codex-hooks\marketplace'
        auto_update = false
        [hooks.state.'pacer-hooks@codex-pacer-hooks:hooks/hooks.json:stop:0:0']
        trusted_hash = "a#b\t\\\"\b\f\r\n\U0001F680" # the first hash is inside quotes
        trusted_content_hash = 'C:\future\hash#1'
        """#
        let config = try parse(document.replacingOccurrences(of: "\n", with: "\r\n"))
        XCTAssertNil(config.hooks)
        XCTAssertEqual(config.plugins, true)
        XCTAssertEqual(config.pluginEnabled, true)
        XCTAssertEqual(config.sourceType, "local")
        XCTAssertEqual(config.source, #"\\?\C:\Users\u\.codex\pacer\codex-hooks\marketplace"#)
        XCTAssertEqual(config.autoUpdate, false)
        XCTAssertEqual(config.trust[stop]?.trustedHash, "a#b\t\\\"\u{8}\u{c}\r\n🚀")
        XCTAssertEqual(config.trust[stop]?.trustedContentHash, #"C:\future\hash#1"#)
    }

    func testTableHeadersInsideUnrelatedCompositeValuesStayInsideTheirValues() throws {
        let fake = "[hooks.state.'\(stop)']\ntrusted_hash = 'fake'"
        let document = "[other]\nnotes = \"\"\"\n\(fake)\n\"\"\"\"\n" +
            "nested = [ # [plugins]\n {\n text = '''\n\(fake)\n''', # }\n },\n [1, 2, {quoted = '#]'}],\n]\n" +
            "date = 2026-12-03 12:30:00Z\n[features]\nhooks = true"
        let config = try parse(document)
        XCTAssertTrue(config.trust.isEmpty)
        XCTAssertEqual(config.hooks, true)
        XCTAssertNil(config.pluginEnabled)
    }

    func testUnsupportedDefinitionsNeverProduceAPartialProjection() {
        let plugin = "[plugins.'pacer-hooks@codex-pacer-hooks']\n"
        let trust = "[hooks.state.'\(stop)']\n"
        for document in [
            "features.plugins = true", "[features]\nplugins.subfield = true", "[features.plugins]",
            "plugins = {}", "[plugins]\n'pacer-hooks@codex-pacer-hooks' = { enabled = true }",
            "[hooks]\nstate = {}", "[hooks.state]\n'\(stop)'.enabled = true",
            "[[hooks]]", "[[hooks.state]]", "[[hooks.state.'\(stop)']]", "[[marketplaces.'codex-pacer-hooks']]",
            "[plugins]\n[plugins]", "[features]\nhooks = true\n'hooks' = false",
            plugin + "enabled = true\n" + plugin, plugin + "enabled = 'true'", plugin + "extra = true",
            "[marketplaces.codex-pacer-hooks]\nauto_update = 1", "[marketplaces.codex-pacer-hooks.extra]",
            trust + "trusted_hash = ''", trust + "trusted_content_hash = true", trust + "scope = 'user'",
            trust + "enabled = true\n'enabled' = false",
            "[hooks.state.'\(stop.replacingOccurrences(of: ":stop:", with: ":new_event:"))']",
            "[hooks.state.'\(stop.dropLast())1']", "[hooks.state.'\(stop)'.extra]",
            #"["other\uD800"]"#, #"["other\q"]"#, "[features]\nhooks = true\n[other]\ns = \"\\q\"",
            "[other]\ns = \"\"\"not closed\n" + trust, "[other]\na = [1,\n" + trust, "a = {x = 1",
            "[features]\nplugins = true\ntrailing garbage", "[features]\nhooks = true\r[other]"
        ] { assertUnsupported(document) }
    }

    func testUnrelatedDottedKeysAndValuesKeepTheProjection() throws {
        let document = """
        model = "fixture"
        tools.web_search = true
        [features]
        context_management.experimental_mode = "auto"
        "context_management".limits.max = 3
        hooks = true
        plugins = true
        [mcp_servers.fixture]
        command = "fixture"
        env = { FIXTURE_TOKEN_NAME = "x", nested = { list = [1, 2] } }
        args = ['''
        multi
        ''', "two"]
        [profiles.quiet]
        features.hooks = false
        [model_providers.fixture]
        base_url = "http://localhost:1"
        [[skills.config]]
        name = "a"
        [[skills.config]]
        name = "b"
        [plugins]
        "other@market".enabled = false
        [plugins."pacer-hooks@codex-pacer-hooks"]
        enabled = true
        [marketplaces.codex-pacer-hooks]
        source_type = "local"
        source = "/home/u/.codex/pacer/codex-hooks/marketplace"
        [hooks.state."\(stop)"]
        trusted_hash = "a"
        trusted_content_hash = "b"
        """
        let config = try parse(document)
        XCTAssertEqual(config.hooks, true)
        XCTAssertEqual(config.plugins, true)
        XCTAssertEqual(config.pluginEnabled, true)
        XCTAssertEqual(config.sourceType, "local")
        XCTAssertEqual(config.trust[stop]?.trustedHash, "a")
        XCTAssertEqual(config.trust[stop]?.trustedContentHash, "b")
        for reserved in ["hooks", "codex_hooks", "plugins"] {
            assertUnsupported("[features]\n\(reserved).sub = true")
            assertUnsupported("features.\(reserved).sub = true")
        }
        assertUnsupported("[features]\nhooks = true\n[other]\n[plugins]\n'pacer-hooks@codex-pacer-hooks'.enabled = false")
        assertUnsupported("hooks.state.'\(stop)'.enabled = false")
    }

    func testBoundAndUTF8AreCheckedBeforeReturningMissingFields() throws {
        let limit = CodexHookConfigReader.maximumBytes
        var document = Data(repeating: 0x20, count: limit)
        XCTAssertNil(try CodexHookConfigReader.parse(document).get().pluginEnabled)
        document.append(0x20)
        XCTAssertEqual(CodexHookConfigReader.parse(document), .failure(.unsupportedConfig))
        XCTAssertEqual(CodexHookConfigReader.parse(Data([0x23, 0xff])), .failure(.unsupportedConfig))
    }

    func testDigestUsesLengthsAndDistinguishesAbsentFlagsAndEmptyStrings() throws {
        let market = "[marketplaces.codex-pacer-hooks]\n"
        let first = try parse(market + "source_type = 'a+'\nsource = 'b'")
        let second = try parse(market + "source_type = 'a'\nsource = '+b'")
        XCTAssertNotEqual(first.digest(for: .legacy), second.digest(for: .legacy))
        XCTAssertNotEqual(try parse("").digest(for: .legacy), try parse(market + "source = ''").digest(for: .legacy))
        XCTAssertNotEqual(try parse("").digest(for: .legacy), try parse("[features]\nplugins = false").digest(for: .legacy))
        XCTAssertNotEqual(try parse("").digest(for: .legacy), try parse(market + "auto_update = false").digest(for: .legacy))
    }

    func testPaddedStateAndRegistrationKeysCannotBeProjected() {
        for padded in [" \(stop)", "\(stop)\t", "\u{2003}\(stop)"] {
            assertUnsupported("[hooks.state.'\(stop)']\nenabled = true\n[hooks.state.'\(padded)']\nenabled = false")
            assertUnsupported("[hooks.state]\n'\(padded)'.enabled = false")
        }
        assertUnsupported("[plugins.' \(CodexHookPlugin.id)']\nenabled = false")
        assertUnsupported("[marketplaces.'\(CodexHookPlugin.market) ']\nsource_type = 'local'")
    }

    func testRootProfileIsRejectedButNestedProfileKeysAreUnrelated() throws {
        assertUnsupported("model = 'fixture'\n'profile' = 'quiet'\n[profiles.quiet.features]\nhooks = false")
        assertUnsupported("profile.name = 'quiet'")
        XCTAssertTrue(try parse("[other]\nprofile = 'quiet'\n[features]\nhooks = true").hooks == true)
    }

    func testDuplicateHeadersOutsideTheProjectionInvalidateTheDocument() throws {
        assertUnsupported("[other.child]\na = 1\n[features]\nhooks = true\n[other.'child']\nb = 2")
        assertUnsupported("[[item]]\n[item.options]\n[item.options]")
        assertUnsupported("[other]\n[[other]]")
        _ = try parse("[[item]]\n[item.options]\na = 1\n[[item]]\n[item.options]\na = 2")
        _ = try parse("[other.child]\n[other]")
    }

    func testOnlyLocalDrivePathsMatchWindowsMarketplace() {
        let dir = URL(fileURLWithPath: "/C:/Users/u/.codex/pacer/codex-hooks/marketplace", isDirectory: true)
        let tail = #"Users\u\.codex\pacer\codex-hooks\marketplace"#
        XCTAssertTrue(CodexHookPathRule.windows.matches(#"\\?\c:\"# + tail.uppercased(), dir))
        XCTAssertTrue(CodexHookPathRule.windows.matches("C:/" + tail.replacingOccurrences(of: "\\", with: "/"), dir))
        for source in [#"\\server\share\"# + tail, #"\\?\UNC\server\share\"# + tail, #"\\.\C:\"# + tail,
                       #"\\?\GLOBALROOT\Device\C:\"# + tail, #"C:\temp\..\"# + tail,
                       #"C:\"# + tail + ":stream", #"C:"# + tail, #"C:\Users2\"# + tail] {
            XCTAssertFalse(CodexHookPathRule.windows.matches(source, dir), source)
        }
        #if !os(Windows)
        let posix = URL(fileURLWithPath: "/home/u/marketplace", isDirectory: true)
        XCTAssertTrue(CodexHookPathRule.macOS.matches("/home/u/./marketplace/", posix))
        XCTAssertFalse(CodexHookPathRule.macOS.matches("/home/U/marketplace", posix))
        #endif
    }
}
