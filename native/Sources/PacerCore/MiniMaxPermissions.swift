import Foundation

/// The approval service logs the ask and its eventual settlement synchronously.
enum MiniMaxPermissions {
    static func logs(for turn: MiniMaxStore.Turn, root: URL, files: any PlatformFileSystem) -> [URL] {
        let directory = root.appendingPathComponent(turn.session, isDirectory: true)
        guard files.metadata(directory)?.isDirectory == true,
              let entries = try? files.entries(in: directory, maximum: 256) else { return [] }
        return entries.filter {
            $0.lastPathComponent.range(of: #"^runtime-[0-9]{2}-[0-9]{2}(\.[0-9]+)?\.log\z"#, options: .regularExpression) != nil
        }.compactMap { url -> (URL, Date)? in
            guard let stamp = files.metadata(url), stamp.isRegularFile, stamp.modified >= turn.start else { return nil }
            return (url, stamp.modified)
        }.sorted { $0.1 == $1.1 ? $0.0.lastPathComponent.localizedStandardCompare($1.0.lastPathComponent) == .orderedAscending : $0.1 < $1.1 }
            .suffix(4).map(\.0)
    }

    static func apply(_ urls: [URL], to turn: inout MiniMaxStore.Turn, files: any PlatformFileSystem) {
        var pending: [String: (Date, Bool)] = [:]
        for url in urls {
            guard let stamp = files.metadata(url), stamp.isRegularFile else { continue }
            let limit = 128 * 1024
            let offset = stamp.size > limit ? stamp.size - UInt64(limit) : 0
            guard let data = try? files.read(url, offset: offset, maximumBytes: limit), files.metadata(url) == stamp else { continue }
            // A missing prefix or a truncated shard can contain earlier resolutions.
            if offset > 0 { pending.removeAll() }
            let lines = data.split(separator: 10, omittingEmptySubsequences: false).dropLast().dropFirst(offset == 0 ? 0 : 1)
            let calendar = Calendar(identifier: .gregorian)
            let day = calendar.dateComponents(in: L10n.timeZone, from: stamp.modified)
            for line in lines where line.count <= 4096 {
                guard let split = line.firstIndex(of: 123), let header = String(data: line[..<split], encoding: .utf8),
                      header.range(of: #"^\[\d{2}:\d{2}:\d{2}\.\d{3}\] INFO: \[[^\]\r\n]*\](?: \[[^\]\r\n]*\])? permission\.(ask|resolved) \z"#,
                                   options: .regularExpression) != nil,
                      let fields = try? JSONFieldView.document(Data(line[split...]), maximumBytes: 4096)
                        .fields(["session_id","request_id","decision","tool_name"]),
                      fields["session_id"]?.matchesStringLiteral(turn.session) == true,
                      let request = CodexProgressEvidence.identifier(fields["request_id"]?.string(limit: 256)) else { continue }
                if header.hasSuffix(" permission.resolved ") { pending.removeValue(forKey: request); continue }
                guard fields["decision"]?.matchesStringLiteral("ask") == true else { continue }
                let time = header.dropFirst().prefix(12).split { ":.".contains($0) }.compactMap { Int($0) }
                guard time.count == 4 else { continue }
                var parts = DateComponents(timeZone: L10n.timeZone, year: day.year, month: day.month, day: day.day,
                                           hour: time[0], minute: time[1], second: time[2], nanosecond: time[3] * 1_000_000)
                // A day shard may have been touched after midnight. Its filename owns the date.
                let name = url.lastPathComponent.dropFirst(8)
                parts.month = Int(name.prefix(2)); parts.day = Int(name.dropFirst(3).prefix(2))
                guard let at = calendar.date(from: parts), at >= turn.start, at <= stamp.modified.addingTimeInterval(1), pending.count < 64 else { continue }
                pending[request] = (at, fields["tool_name"]?.matchesStringLiteral(CodexProgressEvidence.qualified) == true)
            }
        }
        for (key, value) in pending { turn.request(key, kind: .approval, at: value.0, progress: value.1) }
    }
}
