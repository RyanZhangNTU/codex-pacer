import Foundation

/// How the host's OpenSSH spells and compares Include paths.
public struct SSHPathRules: Sendable {
    /// A backslash separates path components instead of escaping.
    public let backslashSeparates: Bool
    public let caseInsensitiveNames: Bool
    public init(backslashSeparates: Bool, caseInsensitiveNames: Bool) {
        self.backslashSeparates = backslashSeparates; self.caseInsensitiveNames = caseInsensitiveNames
    }
    public static let posix = Self(backslashSeparates: false, caseInsensitiveNames: false)
}

/// Include paths in a user file are relative to ~/.ssh, even in a nested Include.
struct SSHConfigurationSignature {
    private let includes = FileSignatureCache<[String]?>(maximumEntries: 256)
    let rules: SSHPathRules
    init(rules: SSHPathRules = .posix) { self.rules = rules }

    func signature(roots: [URL], userHome: URL) -> String? {
        var fields: [String] = []
        var visited = Set<URL>()
        func visit(_ url: URL, base: URL, depth: Int) -> Bool {
            let file = url.resolvingSymlinksInPath().standardizedFileURL
            fields.append(Self.stamp(file))
            guard visited.insert(file).inserted else { return true }
            guard visited.count <= 256, depth < 16 else { return false }
            guard FileManager.default.fileExists(atPath: file.path) else { return true }
            guard let patterns = includes.value(for: file, compute: {
                guard let attributes = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                      attributes.isRegularFile == true, let size = attributes.fileSize, size <= 1024 * 1024,
                      let config = try? String(contentsOf: file, encoding: .utf8) else { return nil }
                return config.split(whereSeparator: \.isNewline).flatMap(Self.includeArguments)
            }) else { return false }
            for input in patterns {
                let spelling = rules.backslashSeparates ? input.replacingOccurrences(of: "\\", with: "/") : input
                guard let pattern = Self.expandEnvironment(spelling.replacingOccurrences(of: "%d", with: userHome.path)) else { return false }
                // Host-dependent tokens must be expanded by OpenSSH.
                guard !pattern.contains("%") else { return false }
                let path = pattern.hasPrefix("~/") ? userHome.appendingPathComponent(String(pattern.dropFirst(2))).path :
                    (pattern as NSString).expandingTildeInPath
                guard !path.hasPrefix("~") else { return false }
                let target = (path as NSString).isAbsolutePath ? URL(fileURLWithPath: path) : base.appendingPathComponent(path)
                guard let matches = Self.matches(target, caseInsensitive: rules.caseInsensitiveNames) else { return false }
                for match in matches where !visit(match, base: base, depth: depth + 1) { return false }
            }
            return true
        }
        for root in roots {
            visited.removeAll()
            guard visit(root, base: root.deletingLastPathComponent(), depth: 0) else { return nil }
        }
        return CompletionDismissalStore.digest(fields)
    }

    private static func expandEnvironment(_ spelling: String) -> String? {
        var tail = spelling[...], result = ""
        while let start = tail.range(of: "${") {
            guard let end = tail[start.upperBound...].firstIndex(of: "}") else { return nil }
            let name = String(tail[start.upperBound..<end])
            guard let value = ProcessInfo.processInfo.environment[name] else { return nil }
            result += tail[..<start.lowerBound] + value
            tail = tail[tail.index(after: end)...]
        }
        return result + tail
    }

    private static func stamp(_ url: URL) -> String {
        let file = url.resolvingSymlinksInPath()
        let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
        let date = (attributes?[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate
        return "\(file.path)\0\(date?.bitPattern ?? 0):\(attributes?[.size] ?? ""):\(attributes?[.systemFileNumber] ?? "")"
    }

    private static func includeArguments(_ line: Substring) -> [String] {
        let line = line.drop(while: \.isWhitespace)
        let keyword = line.prefix { !$0.isWhitespace && $0 != "=" }
        guard keyword.lowercased() == "include" else { return [] }
        let rest = line.dropFirst(keyword.count).drop(while: { $0.isWhitespace || $0 == "=" })
        var words: [String] = [], word = "", quote: Character?, escaped = false
        for c in rest {
            if escaped {
                if !c.isWhitespace && c != "\\" && c != "\"" && c != "'" { word.append("\\") }
                word.append(c); escaped = false
            }
            else if c == "\\" { escaped = true }
            else if let end = quote { if c == end { quote = nil } else { word.append(c) } }
            else if c == "\"" || c == "'" { quote = c }
            else if c == "#" && word.isEmpty { break }
            else if c.isWhitespace { if !word.isEmpty { words.append(word); word = "" } }
            else { word.append(c) }
        }
        if !word.isEmpty { words.append(word) }
        return words
    }

    /// Expand a component at a time so adding the first file to an empty glob changes the signature.
    private static func matches(_ path: URL, caseInsensitive: Bool) -> [URL]? {
        let components = path.standardizedFileURL.pathComponents
        guard let start = components.firstIndex(where: { $0.contains { "*?[".contains($0) } }) else { return [path] }
        var prefix = path.standardizedFileURL
        for _ in components[start...] { prefix.deleteLastPathComponent() }
        var matches = [prefix]
        for component in components[start...] {
            if !component.contains(where: { "*?[".contains($0) }) {
                matches = matches.map { $0.appendingPathComponent(component) }
                continue
            }
            var pattern = "", chars = component[...]
            while let c = chars.popFirst() {
                if c == "*" { pattern += ".*" }
                else if c == "?" { pattern += "." }
                else if c == "[", let close = chars.firstIndex(of: "]") {
                    var group = String(chars[..<close])
                    if group.hasPrefix("!") { group = "^" + group.dropFirst() }
                    pattern += "[" + group + "]"
                    chars = chars[chars.index(after: close)...]
                } else { pattern += NSRegularExpression.escapedPattern(for: String(c)) }
            }
            let options: NSRegularExpression.Options = caseInsensitive ? [.caseInsensitive] : []
            guard let regex = try? NSRegularExpression(pattern: "^" + pattern + "\\z", options: options) else { return nil }
            var next: [URL] = []
            for dir in matches {
                guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { continue }
                for name in names where (!name.hasPrefix(".") || component.hasPrefix(".")) &&
                    regex.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil {
                    next.append(dir.appendingPathComponent(name))
                    if next.count > 256 { return nil }
                }
            }
            matches = next
        }
        return matches.sorted { $0.path < $1.path }
    }
}
