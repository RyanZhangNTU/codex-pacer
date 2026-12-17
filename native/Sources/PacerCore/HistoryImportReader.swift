import Foundation

struct HistoryImportReadError: Error {}

/// A JSONL record can be much larger than the process budget. Keep the structure
/// and metadata on both sides of large strings, including trailing usage fields.
/// The regular parser still validates each projected document.
struct HistoryImportLine {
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
                if inString, data.count - start > 4096 { data.removeSubrange(start...) }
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

extension HistoryImportJob {
    private func readBytes(_ file: HistoryImportFile, offset: UInt64, count: Int) throws -> Data {
        let bytes: Data
        do {
            if let safe = sources.files as? any HistoryOriginalFiles {
                bytes = try safe.original(file.url, under: file.home, identity: file.info.identity, offset: offset, limit: count)
            } else {
                guard let meta = sources.files.metadata(file.url), meta.identity == file.info.identity,
                      meta.isRegularFile else { throw HistoryImportReadError() }
                bytes = try sources.files.read(file.url, offset: offset, maximumBytes: count)
            }
        } catch { throw HistoryImportReadError() }
        guard !bytes.isEmpty else { throw HistoryImportReadError() }
        return bytes
    }

    /// Some file systems supply no creation date. Only examine the first
    /// timestamp in a bounded prefix. Probes do not advance import progress.
    func firstTimestamp(in file: HistoryImportFile) -> Date? {
        let limit = 64 << 10
        guard let bytes = try? readBytes(file, offset: 0, count: min(limit, Int(file.info.size))) else { return nil }
        if file.provider == .deepseek {
            guard let frames = try? ZstdFrameDecoder.decode(bytes, maxDecodedBytes: limit, maxLineBytes: limit) else { return nil }
            for line in frames.lines {
                if let record = DeepSeekSessionLog.parse(line, light: true) { return record.at }
            }
            return nil
        }
        var start = bytes.startIndex
        while start < bytes.endIndex {
            let end = bytes[start...].firstIndex(of: 10) ?? bytes.endIndex
            if end == bytes.endIndex && bytes.count < file.info.size { break }
            if let document = try? JSONFieldView.document(Data(bytes[start..<end]), maximumBytes: limit),
               let fields = try? document.fields(["timestamp"]),
               let stamp = fields["timestamp"]?.string(limit: 80),
               let date = SessionActivity.parseDate(stamp) { return date }
            start = end + 1
        }
        return nil
    }

    func read(_ file: HistoryImportFile, parser: HistoryImportParser) throws {
        var offset = file.checkpoint.offset, boundary = offset, saved = offset
        var line = HistoryImportLine(), compressed = Data()
        while offset < file.info.size && !recorder.imports.stopping {
            try recorder.store.files.withImportBatch {
                let bytes: Data
                do { bytes = try readBytes(file, offset: offset, count: min(512 << 10, Int(file.info.size - offset))) }
                catch {
                    parser.finish()
                    try checkpoint(file, parser: parser, offset: boundary)
                    throw error
                }
                report(bytes: bytes.count)
                if file.provider == .deepseek {
                    compressed.append(bytes)
                    while !compressed.isEmpty && !recorder.imports.stopping {
                        guard let output = try? ZstdFrameDecoder.decode(compressed, maxFrames: 32, maxDecodedBytes: 4 << 20,
                                                                       maxLineBytes: 256 << 10) else { throw HistoryImportReadError() }
                        guard output.consumed > 0 else {
                            if compressed.count > 5 << 20 { throw HistoryImportReadError() }
                            break
                        }
                        for item in output.lines { parser.consume(item) }
                        if output.skippedFrames > 0 { parser.skipped["frame", default: 0] += output.skippedFrames }
                        boundary += UInt64(output.consumed)
                        compressed = Data(compressed.dropFirst(output.consumed))
                        if boundary < file.info.size, parser.count >= 512 {
                            try checkpoint(file, parser: parser, offset: boundary)
                            saved = boundary
                        }
                    }
                } else {
                    try bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                        var i = 0
                        while i < raw.count && !recorder.imports.stopping {
                            let end = HistoryImportLine.find(10, in: raw, from: i)
                            line.append(UnsafeRawBufferPointer(rebasing: raw[i..<end]), complete: end < raw.count)
                            if end == raw.count { break }
                            line.finish(parser)
                            i = end + 1
                            boundary = offset + UInt64(i)
                            if boundary < file.info.size, parser.count >= 512 || boundary - saved >= 32 << 20 {
                                try checkpoint(file, parser: parser, offset: boundary)
                                saved = boundary
                            }
                        }
                    }
                }
                offset += UInt64(bytes.count)
            }
        }
        // A stop on the final newline leaves no next read to close the
        // pending Claude response. Finish it before publishing an EOF offset.
        if !recorder.imports.stopping || boundary == file.info.size {
            if file.provider == .deepseek {
                if !compressed.isEmpty { parser.skipped["frame", default: 0] += 1 }
            } else { line.finish(parser) }
            parser.finish()
            boundary = offset
        }
        try checkpoint(file, parser: parser, offset: boundary)
    }
}
