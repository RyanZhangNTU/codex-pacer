import XCTest
@testable import PacerCore

final class HistoryPricingFeedTests: XCTestCase {
    private let signature = Data(repeating: 7, count: 64)

    private func table(_ edits: [(String, String)] = []) throws -> Data {
        let path = try XCTUnwrap(L10n.sharedResourceBundle.url(forResource: "history-pricing-v1", withExtension: "json"))
        var text = try String(contentsOf: path, encoding: .utf8)
        for (key, replacement) in edits {
            XCTAssertNotNil(text.range(of: key), key)
            text = text.replacingOccurrences(of: key, with: replacement)
        }
        return Data(text.utf8)
    }

    /// The bundled table's revision moved to another day.
    private func revision(_ day: String) throws -> (String, String) {
        (#""revision": "\#(try HistoryPricing.bundled().revision)""#, #""revision": "\#(day)""#)
    }

    private func signed(_ body: Data, signature: Data? = nil) -> Data {
        Data((HistoryPricingFeed.marker + (signature ?? self.signature).base64EncodedString() + "\n").utf8) + body
    }

    private func accept(_ file: Data, current: HistoryPricing? = nil) throws -> HistoryPricing {
        let bundled = try HistoryPricing.bundled()
        return try HistoryPricingFeed.accept(file, bundled: bundled, current: current ?? bundled) { [signature] in
            $0 == signature && $1 == (try? self.body(file))
        }
    }

    private func body(_ file: Data) throws -> Data {
        let newline = try XCTUnwrap(file.firstIndex(of: 0x0A))
        return Data(file[file.index(after: newline)...])
    }

    private func rejection(_ file: Data, current: HistoryPricing? = nil) -> HistoryPricingFeed.Rejection? {
        do { _ = try accept(file, current: current); return nil } catch { return error as? HistoryPricingFeed.Rejection }
    }

    func testAcceptsANewerSignedTableThatAddsAModel() throws {
        let newer = try table([
            revision("2027-01-05"),
            (#""ids": ["claude-haiku-4-5"]"#, #""ids": ["claude-haiku-4-5", "claude-haiku-4-6"]"#)
        ])
        let accepted = try accept(signed(newer))
        XCTAssertEqual(accepted.revision, "2027-01-05")
        XCTAssertTrue(accepted.modelIDs.contains("claude/claude-haiku-4-6"))
        XCTAssertTrue(try HistoryPricing.bundled().modelIDs.isSubset(of: accepted.modelIDs))
    }

    func testRejectsUnsignedForgedInvalidStaleAndShrunkTables() throws {
        let newer = try table([revision("2027-01-05")])
        XCTAssertEqual(rejection(newer), .unsigned)
        XCTAssertEqual(rejection(Data("pacer-pricing-ed25519:AAAA\n".utf8) + newer), .unsigned)
        XCTAssertEqual(rejection(signed(newer, signature: Data(repeating: 7, count: 63))), .unsigned)
        XCTAssertEqual(rejection(signed(newer + Data(repeating: 0x20, count: HistoryPricingFeed.maximumBytes))), .unsigned)
        XCTAssertEqual(rejection(signed(newer, signature: Data(repeating: 8, count: 64))), .signature)
        XCTAssertEqual(rejection(signed(newer.dropLast(3))), .invalid)
        XCTAssertEqual(rejection(signed(try table())), .stale)
        // The day before, with every price checked by then.
        XCTAssertEqual(rejection(signed(try table([("2026-12-23", "2026-12-21"), ("2026-12-22", "2026-12-21")]))), .stale)
        let installed = try accept(signed(newer))
        XCTAssertEqual(rejection(signed(newer), current: installed), .stale)
        XCTAssertEqual(rejection(signed(try table([
            revision("2027-01-05"),
            (#""ids": ["claude-sonnet-4-6", "claude-sonnet-4-5"]"#, #""ids": ["claude-sonnet-4-6"]"#)
        ]))), .dropsModels)
    }

    func testInstalledTableIsCurrentUntilCleared() throws {
        defer { HistoryPricing.use(nil) }
        let bundled = try HistoryPricing.bundled()
        XCTAssertEqual(try HistoryPricing.current().revision, bundled.revision)
        HistoryPricing.use(try accept(signed(try table([revision("2027-01-05")]))))
        XCTAssertEqual(try HistoryPricing.current().revision, "2027-01-05")
        HistoryPricing.use(nil)
        XCTAssertEqual(try HistoryPricing.current().revision, bundled.revision)
    }
}
