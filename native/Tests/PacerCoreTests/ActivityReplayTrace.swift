import CryptoKit
import XCTest
@testable import PacerCore

#if CAPTURE_ACTIVITY_REPLAY
// Host call sites at 849fa500. Only the capture build needs these adapters.
extension ActivityApplicationState {
    func hostReferences(for provider: AgentProvider) -> [SessionActivity] { knownActivities(for: provider) }
    func preparedHiddenActivityIDs(_ visibility: ActivityVisibilityOptions) -> Set<String> { hiddenActivityIDs(visibility) }
}
extension ClaudeCodexDelegation.Ledger {
    var remoteActivities: [SessionActivity] { remote.flatMap(\.activities) }
}
#endif

extension ActivityApplicationState {
    mutating func replayPublication(at now: Date, retention: TimeInterval, visibility: ActivityVisibilityOptions,
                                    repeated: Bool) -> (update: ActivityApplicationUpdate, reused: Bool) {
        #if CAPTURE_ACTIVITY_REPLAY
        // Test repeat eligibility on a copy. Only full reconciliation may
        // advance the reference state or supply an expected publication.
        var probe = self
        let reused = repeated && probe.reconcileRepeatedRemote(at: now, retention: retention, visibility: visibility) != nil
        return (reconcile(at: now, retention: retention, visibility: visibility), reused)
        #else
        if repeated, let update = reconcileRepeatedRemote(at: now, retention: retention, visibility: visibility) {
            return (update, true)
        }
        return (reconcile(at: now, retention: retention, visibility: visibility), false)
        #endif
    }
}

/// Expected publications come from scripts/native/capture-activity-replay.sh.
/// Hash whole values, including private SessionActivity fields, without Swift's
/// randomized Hasher, reflected type addresses or rounded Date descriptions.
struct ActivityReplayTrace {
    private let name: String
    private var index = 0
    private let expected: [[String]]

    init(_ name: String) {
        self.name = name
        #if CAPTURE_ACTIVITY_REPLAY
        expected = []
        #else
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("PresentationTables/activity-849fa500-fd369996-\(L10n.language.rawValue).txt")
        do {
            expected = try String(contentsOf: url, encoding: .utf8).split(whereSeparator: \.isNewline)
                .map { $0.split(separator: " ").map(String.init) }.filter { $0.first == name }
        } catch {
            XCTFail("Cannot read activity replay for \(name): \(error)")
            expected = []
        }
        #endif
    }

    mutating func check(_ seconds: Double, _ update: ActivityApplicationUpdate, _ fields: [(String, Any)],
                        file: StaticString = #filePath, line: UInt = #line) {
        // Short synthetic IDs make missing rows and order differences readable.
        let ids = update.activities.map { $0.id.replacingOccurrences(of: "019a0000-0000-7000-8000-0000000000", with: "") }
        let frame = [name, String(seconds), "ids=" + ids.joined(separator: ","), "update=" + Self.digest(update)]
            + fields.map { $0.0 + "=" + Self.digest($0.1) }
        #if CAPTURE_ACTIVITY_REPLAY
        print("REPLAY", L10n.language.rawValue, frame.joined(separator: " "))
        #else
        defer { index += 1 }
        guard expected.indices.contains(index) else {
            XCTFail("Unexpected \(name) event at \(seconds)s", file: file, line: line)
            return
        }
        let row = expected[index]
        if row != frame {
            let differences = zip(row, frame).compactMap { $0 == $1 ? nil : "\($0) → \($1)" }
            XCTFail("\(name) at \(seconds)s differs from 849fa500 + fd369996 (\(row.count)/\(frame.count) fields) " +
                    differences.joined(separator: ", "), file: file, line: line)
        }
        #endif
    }

    func finish(file: StaticString = #filePath, line: UInt = #line) {
        #if !CAPTURE_ACTIVITY_REPLAY
        XCTAssertEqual(index, expected.count, "\(name) event count", file: file, line: line)
        #endif
    }

    private static func digest(_ value: Any) -> String {
        SHA256.hash(data: Data(encode(value).utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// Stored fields added after the capture. While unset they stay out of
    /// the digest, so the captured publications still apply; a value changes it.
    private static let addedSinceCapture: Set<String> = ["historyRoute", "historyThread"]
    private static func unsetSinceCapture(_ child: Mirror.Child) -> Bool {
        // The capture build predates HistorySpeed. Keep explicit tiers in the digest.
        if child.label == "speedMode" || child.label == "nextSpeedMode" {
            return String(describing: child.value) == "unspecified"
        }
        guard let label = child.label, addedSinceCapture.contains(label) else { return false }
        let mirror = Mirror(reflecting: child.value)
        return mirror.displayStyle == .optional && mirror.children.isEmpty
    }

    private static func encode(_ value: Any) -> String {
        let mirror = Mirror(reflecting: value)
        if mirror.displayStyle != .optional {
            switch value {
            case let date as Date: return "t\(date.timeIntervalSinceReferenceDate.bitPattern)"
            case let number as Double: return "d\(number.bitPattern)"
            case let url as URL: return encode(url.absoluteString)
            case let string as String: return "s\(string.utf8.count):\(string)"
            default: break
            }
        }
        if mirror.children.isEmpty { return String(describing: value) }
        var children = mirror.children.filter { !unsetSinceCapture($0) }.map { ($0.label ?? "") + "=" + encode($0.value) }
        // Only unordered containers may be sorted. Every array, including
        // arrays produced by dictionary traversal, retains its original order.
        if mirror.displayStyle == .dictionary || mirror.displayStyle == .set { children.sort() }
        return "[" + children.joined(separator: ",") + "]"
    }
}
