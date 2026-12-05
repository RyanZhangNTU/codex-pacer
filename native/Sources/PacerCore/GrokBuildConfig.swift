import Foundation

/// Edits individual JSON members and array entries. In particular, a user's
/// hook commands, escape sequences, line endings and ordering survive a round trip.
struct GrokBuildConfig {
    var data: Data
    private let invalid = ClaudeHookInstaller.Failure.invalidSettings

    func value(_ path: [String]) throws -> JSONFieldView? {
        var view = try JSONFieldView.document(data, maximumBytes: 1 << 20)
        for key in path {
            guard let member = try members(view).first(where: { $0.key == key }) else { return nil }
            view = member.value
        }
        return view
    }

    private struct Member {
        let key: String
        let start: Int
        let value: JSONFieldView
    }

    private func members(_ object: JSONFieldView) throws -> [Member] {
        var result: [Member] = [], seen = Set<String>()
        var begin = object.range.lowerBound + 1
        try object.forEachField { key, value in
            guard seen.insert(key).inserted, let start = data[begin..<value.range.lowerBound].firstIndex(of: 34) else { throw invalid }
            result.append(Member(key: key, start: start, value: value))
            begin = value.range.upperBound
        }
        return result
    }

    private func encoded(_ value: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes])
    }

    /// Path components are fixed keys from the vendor schema.
    mutating func set(_ path: [String], to object: Any?) throws {
        guard let key = path.last, let parent = try value(Array(path.dropLast())) else { throw invalid }
        let fields = try members(parent)
        if let i = fields.firstIndex(where: { $0.key == key }) {
            let field = fields[i]
            if let object { data.replaceSubrange(field.value.range, with: try encoded(object)) }
            else {
                let range: Range<Int>
                if i > 0 { range = fields[i - 1].value.range.upperBound..<field.value.range.upperBound }
                else if fields.count > 1 { range = field.start..<fields[1].start }
                else { range = field.start..<field.value.range.upperBound }
                data.removeSubrange(range)
            }
        } else if let object {
            let start = parent.range.lowerBound + 1
            let prefix = fields.first.map { data[start..<$0.start] } ?? Data()
            let position = fields.last?.value.range.upperBound ?? start
            var new = Data()
            if !fields.isEmpty { new.append(44); new.append(prefix) }
            new.append(try encoded(key)); new.append(contentsOf: ": ".utf8); new.append(try encoded(object))
            data.replaceSubrange(position..<position, with: new)
        }
    }

    mutating func ensure(_ path: [String], empty: Any, created: inout Set<String>) throws {
        if try value(path) == nil {
            try set(path, to: empty)
            created.insert(path.joined(separator: "."))
        }
    }

    func equals(_ view: JSONFieldView, _ expected: [String: Any]) throws -> Bool {
        let obj = try JSONSerialization.jsonObject(with: data.subdata(in: view.range), options: [.fragmentsAllowed])
        // Foundation dictionary equality treats true and 1 as equal. A user's
        // edited JSON entry must keep its ownership, including the value types.
        return try encoded(obj) == encoded(expected)
    }

    mutating func editHook(_ path: [String], owned: [[String: Any]], install: [String: Any]?) throws {
        guard let array = try value(path) else { return }
        let items = try array.elements(maximumCount: 512)
        var kept = false
        for i in items.indices.reversed() {
            let item = items[i]
            guard item.isObject, let timeout = try item.fields(["timeout"])["timeout"]?.integer() else { continue }
            // Only the integer timeout varies by host or version. Keep the command,
            // fixed fields and their JSON types in the journal's ownership check.
            func matches(_ entry: [String: Any]) throws -> Bool {
                var candidate = entry
                candidate["timeout"] = timeout
                return try equals(item, candidate)
            }
            let isOwned = try owned.contains(where: matches)
            if let install, try matches(install) {
                guard isOwned else { throw ClaudeHookInstaller.Failure.changedSettings }
                if !kept, timeout == install["timeout"] as? Int { kept = true; continue }
            }
            guard isOwned else { continue }
            let lo = i == 0 ? item.range.lowerBound : items[i - 1].range.upperBound
            var hi = item.range.upperBound
            if i == 0, let next = data[hi...].firstIndex(where: { ![32,9,10,13].contains($0) }), data[next] == 44 { hi = next + 1 }
            data.removeSubrange(lo..<hi)
        }
        if let install, !kept, let array = try value(path) {
            let elements = try array.elements()
            let pos = elements.last?.range.upperBound ?? (array.range.lowerBound + 1)
            var bytes = Data()
            if !elements.isEmpty { bytes.append(44) }
            bytes.append(try encoded(install))
            data.replaceSubrange(pos..<pos, with: bytes)
        }
    }

    mutating func prune(_ path: [String], created: inout Set<String>) throws {
        let key = path.joined(separator: ".")
        guard created.contains(key), let item = try value(path) else { return }
        let empty = item.isObject ? try members(item).isEmpty : item.isArray ? try item.elements().isEmpty : false
        if empty { try set(path, to: nil); created.remove(key) }
    }
}
