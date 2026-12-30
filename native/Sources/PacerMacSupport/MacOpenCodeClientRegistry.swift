import Foundation
import Darwin
import PacerCore

/// Reads the tiny client-presence files written by Pacer's OpenCode TUI
/// companion. Each file names one terminal process and the session tabs it
/// currently hosts; a missing field or stale heartbeat is not evidence.
package enum MacOpenCodeClientRegistry {
    package static let heartbeatLifetime: TimeInterval = 5

    package static func holders(sessions: Set<String>, openCodeHome: URL, now: Date = Date()) -> [String: pid_t] {
        guard !sessions.isEmpty, openCodeHome.isFileURL else { return [:] }
        let directory = openCodeHome.appendingPathComponent("pacer/opencode/clients", isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil),
              entries.count <= 128 else { return [:] }
        let nowMilliseconds = now.timeIntervalSince1970 * 1000
        var chosen: [String: (pid: pid_t, updated: Double)] = [:]
        for url in entries where url.pathExtension == "json" && url.lastPathComponent.hasPrefix("tui-") {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  (attributes[.type] as? FileAttributeType) == .typeRegular,
                  let size = (attributes[.size] as? NSNumber)?.intValue, size > 2, size <= 64 * 1024,
                  let data = try? Data(contentsOf: url, options: [.mappedIfSafe]),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let pidNumber = object["pid"] as? NSNumber,
                  String(cString: pidNumber.objCType) != "c", String(cString: pidNumber.objCType) != "B",
                  let updated = (object["updatedAt"] as? NSNumber)?.doubleValue else { continue }
            let pidValue = pidNumber.int64Value
            guard pidValue > 1, pidValue <= Int64(Int32.max), let pid = pid_t(exactly: pidValue),
                  updated.isFinite, nowMilliseconds - updated >= -2000, nowMilliseconds - updated <= heartbeatLifetime * 1000,
                  !ProcessOwnership.hasExited(Int(pid)) else { continue }
            var listed = Set<String>()
            if let active = object["active"] as? String, active.utf8.count <= 256 { listed.insert(active) }
            if let array = object["sessions"] as? [String] {
                for session in array.prefix(64) where session.utf8.count <= 256 { listed.insert(session) }
            }
            for session in listed where sessions.contains(session) {
                if let previous = chosen[session], previous.updated >= updated { continue }
                chosen[session] = (pid, updated)
            }
        }
        return chosen.mapValues(\.pid)
    }
}
