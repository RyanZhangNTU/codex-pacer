import Foundation

enum HistoryImportReadError: Error { case unavailable, damaged }

/// A JSONL record can be much larger than the process budget. Keep the structure
/// and metadata on both sides of large strings, including trailing usage fields.
/// The regular parser still validates each projected document.
struct HistoryImportLine {
    var workBuddy = false
    private var data = Data()
    private var inString = false, escaped = false, oversized = false
    private var start = 0
    private let limit = 256 << 10

    mutating func append(_ bytes: UnsafeRawBufferPointer, complete: Bool) {
        guard !oversized else { return }
        if complete, data.isEmpty, bytes.count <= 4096 {
            data.append(contentsOf: bytes)
            return
        }
        var i = 0
        while i < bytes.count {
            let end = Self.find(34, in: bytes, from: i)
            if !inString || data.count - start <= 4096 {
                let length = min(end - i, inString ? 4097 : limit)
                if data.count + length >= limit { oversized = true; return }
                data.append(bytes.bindMemory(to: UInt8.self).baseAddress!.advanced(by: i), count: length)
            }
            if inString && end > i {
                var j = end
                while j > i, bytes[j - 1] == 92 { j -= 1 }
                escaped = (j == i && escaped) != ((end - j) % 2 == 1)
            }
            if end == bytes.count { break }
            if escaped { escaped = false }
            else {
                if inString, data.count - start > 4096 {
                    data.removeSubrange(start...)
                    // WorkBuddy checks for nonempty output. An escaped newline
                    // preserves presence but cannot name a project, model or ID.
                    if workBuddy { data.append(contentsOf: #"\n"#.utf8) }
                }
                inString.toggle()
                if inString { start = data.count + 1 }
            }
            if !inString || data.count - start <= 4096 { data.append(34) }
            i = end + 1
        }
    }

    mutating func finish(_ parser: HistoryImportParser) {
        if oversized { parser.skipped["oversized", default: 0] += 1 }
        else if !data.isEmpty { parser.consume(data) }
        data.removeAll(keepingCapacity: true)
        start = 0; escaped = false; oversized = false; inString = false
    }

    static func find(_ byte: UInt8, in bytes: UnsafeRawBufferPointer, from start: Int) -> Int {
        var i = start
        let target = SIMD16<UInt8>(repeating: byte)
        while i + 16 <= bytes.count {
            let v = bytes.loadUnaligned(fromByteOffset: i, as: SIMD16<UInt8>.self)
            if any(v .== target) { break }
            i += 16
        }
        while i < bytes.count && bytes[i] != byte { i += 1 }
        return i
    }
}

/// Feeds one log to a parser in bounded blocks.
struct HistoryImportReader {
    let files: any PlatformFileSystem
    let batch: any HistoryStorage
    let stopping: () -> Bool
    var report: (_ bytes: Int) -> Void = { _ in }

    func readBytes(_ file: HistoryImportFile, offset: UInt64, count: Int) throws -> Data {
        // Both hosts reject a block if a writer appends during the read.
        // The live reader owns everything beyond the size seen at discovery.
        for _ in 0..<3 {
            let bytes: Data
            do {
                if let safe = files as? any HistoryOriginalFiles {
                    bytes = try safe.original(file.url, under: file.home, identity: file.info.identity, offset: offset, limit: count)
                } else {
                    guard let meta = files.metadata(file.url), meta.identity == file.info.identity, meta.isRegularFile else { break }
                    bytes = try files.read(file.url, offset: offset, maximumBytes: count)
                }
            } catch let error as CocoaError where error.code == .fileReadUnknown && !stopping() { continue }
            catch { break }
            guard !bytes.isEmpty, let current = files.metadata(file.url), current.isRegularFile,
                  current.identity == file.info.identity, current.size >= file.info.size else { break }
            return bytes
        }
        throw HistoryImportReadError.unavailable
    }

    /// Some file systems supply no creation date. Only examine the first
    /// timestamp in a bounded prefix. Probes do not advance import progress.
    func firstTimestamp(in file: HistoryImportFile) -> Date? {
        guard file.provider != .antigravity else { return nil }
        let limit = 64 << 10, count = min(file.compressed ? 256 << 10 : limit, Int(file.info.size))
        guard var bytes = try? readBytes(file, offset: 0, count: count) else { return nil }
        if file.provider == .deepseek {
            guard let frames = try? ZstdFrameDecoder.decode(bytes, maxDecodedBytes: limit, maxLineBytes: limit) else { return nil }
            for line in frames.lines {
                if let record = DeepSeekSessionLog.parse(line, light: true) { return record.at }
            }
            return nil
        }
        if file.compressed { bytes = ZstdStream.beginning(of: bytes, limit: limit) }
        return Self.firstTimestamp(bytes, whole: file.compressed ? bytes.count < limit : bytes.count == file.info.size)
    }
    /// `whole`: the last line is complete even without a line break.
    static func firstTimestamp(_ bytes: Data, whole: Bool) -> Date? {
        var start = bytes.startIndex
        while start < bytes.endIndex {
            let end = bytes[start...].firstIndex(of: 10) ?? bytes.endIndex
            if end == bytes.endIndex && !whole { break }
            if let document = try? JSONFieldView.document(Data(bytes[start..<end]), maximumBytes: bytes.count),
               let fields = try? document.fields(["timestamp"]),
               let stamp = fields["timestamp"] {
                // WorkBuddy writes milliseconds.
                if let ms = stamp.integer(), ms > 0 { return ms.historyDate }
                if let date = stamp.string(limit: 80).flatMap(SessionActivity.parseDate) { return date }
            }
            start = end + 1
        }
        return nil
    }

    /// Antigravity keeps a conversation in a database, which is read at once.
    private func conversation(_ file: HistoryImportFile, since: Int) throws -> [HistoryObservation] {
        let folder = file.url.deletingLastPathComponent().deletingLastPathComponent(), cli = AntigravitySession.cliConversation(file.thread)
        let id = cli ?? file.thread, store = AntigravityStore(home: folder, files: files, owner: cli == nil ? .app : .cli)
        for _ in 0..<4 where !stopping() {
            do {
                var cursor: AntigravityHistoryCursor?
                let origin = try store.historyOrigin(id, longer: true)
                var history = AntigravityHistory(thread: file.thread, parent: origin.parent.map { cli == nil ? $0 : AntigravitySession.cli($0) },
                                                 project: origin.project, owner: store.owner)
                return history.consume(try store.history(id, from: &cursor, since: since, longer: true))
            } catch AntigravityStore.Failure.retrySoon {
                // Its program is opening or closing it.
                Thread.sleep(forTimeInterval: 0.25)
            } catch AntigravityStore.Failure.incompatible, is AntigravityWire.Failure {
                throw HistoryImportReadError.damaged
            } catch { break }
        }
        throw HistoryImportReadError.unavailable
    }

    /// `checkpoint` takes what the parser has gathered up to a position.
    func read(_ file: HistoryImportFile, parser: HistoryImportParser, checkpoint: (UInt64) throws -> Void) throws {
        guard file.provider != .antigravity else {
            parser.consume(try conversation(file, since: parser.since))
            report(Int(file.info.size))
            parser.finish()
            return try checkpoint(file.info.size)
        }
        var offset = file.checkpoint.offset
        // Positions in the text, which are those in the file unless it is compressed.
        var boundary = file.checkpoint.text ?? offset, saved = boundary, position = offset
        var line = HistoryImportLine(), compressed = Data()
        line.workBuddy = file.provider == .workbuddy || file.provider == .workbuddyAI
        func lines(_ raw: UnsafeRawBufferPointer, last: Bool) throws {
            defer { position += UInt64(raw.count) }
            // What an earlier run has read of a compressed file only passes by.
            var i = Int(min(UInt64(raw.count), boundary > position ? boundary - position : 0))
            while i < raw.count && !stopping() {
                let end = HistoryImportLine.find(10, in: raw, from: i)
                line.append(UnsafeRawBufferPointer(rebasing: raw[i..<end]), complete: end < raw.count)
                if end == raw.count { break }
                line.finish(parser)
                i = end + 1
                boundary = position + UInt64(i)
                if !last || i < raw.count, parser.count >= 512 || boundary - saved >= 32 << 20 ||
                    boundary == file.checkpoint.speedOnlyThrough {
                    try checkpoint(boundary)
                    saved = boundary
                }
            }
        }
        /// Keep what came before the damage.
        func damaged() throws -> Never {
            parser.finish()
            try checkpoint(boundary)
            throw HistoryImportReadError.damaged
        }
        let stream = file.compressed ? try? ZstdStream() : nil
        while offset < file.info.size && !stopping() {
            try batch.withImportBatch {
                guard let bytes = try? readBytes(file, offset: offset, count: min(512 << 10, Int(file.info.size - offset))) else {
                    // A pending reply can continue in the next block.
                    if boundary > saved { try checkpoint(boundary) }
                    throw HistoryImportReadError.unavailable
                }
                report(bytes.count)
                if file.compressed {
                    do {
                        try stream?.decode(bytes) { text in
                            try batch.withImportBatch { try lines(text, last: false) }
                        }
                    } catch is ZstdStream.Failure { try damaged() }
                } else if file.provider == .deepseek {
                    compressed.append(bytes)
                    while !compressed.isEmpty && !stopping() {
                        guard let output = try? ZstdFrameDecoder.decode(compressed, maxFrames: 32, maxDecodedBytes: 4 << 20,
                                                                       maxLineBytes: 256 << 10) else { try damaged() }
                        guard output.consumed > 0 else {
                            if compressed.count > 5 << 20 { try damaged() }
                            break
                        }
                        for item in output.lines { parser.consume(item) }
                        if output.skippedFrames > 0 { parser.skipped["frame", default: 0] += output.skippedFrames }
                        boundary += UInt64(output.consumed)
                        compressed = Data(compressed.dropFirst(output.consumed))
                        if boundary < file.info.size, parser.count >= 512 {
                            try checkpoint(boundary)
                            saved = boundary
                        }
                    }
                } else {
                    let last = offset + UInt64(bytes.count) == file.info.size
                    try bytes.withUnsafeBytes { try lines($0, last: last) }
                }
                offset += UInt64(bytes.count)
            }
        }
        // A stop on the final newline leaves no next read to close the
        // pending Claude response. Finish it before publishing an EOF offset.
        if !stopping() || !file.compressed && boundary == file.info.size {
            if file.compressed, stream?.ended != true { try damaged() }
            if file.provider == .deepseek {
                if !compressed.isEmpty { parser.skipped["frame", default: 0] += 1 }
            } else { line.finish(parser) }
            parser.finish()
            boundary = file.compressed ? position : offset
        }
        try checkpoint(boundary)
    }
}
