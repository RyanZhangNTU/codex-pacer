import Foundation
import SQLite3

/// Bytes a protobuf record is read from: a small in-memory value, or a SQLite
/// blob read on demand so large fields (prompts, outputs) are skipped unread.
protocol AntigravityWireSource: AnyObject {
    var count: Int { get }
    func byte(at offset: Int) throws -> UInt8
    func data(_ range: Range<Int>) throws -> Data
}

final class AntigravityWireData: AntigravityWireSource {
    private let value: Data
    init(_ value: Data) { self.value = value }
    var count: Int { value.count }
    func byte(at offset: Int) throws -> UInt8 {
        guard (0..<value.count).contains(offset) else { throw AntigravityWire.Failure.malformed }
        return value[value.startIndex + offset]
    }
    func data(_ range: Range<Int>) throws -> Data {
        guard range.lowerBound >= 0, range.upperBound <= value.count else { throw AntigravityWire.Failure.malformed }
        return value.subdata(in: value.startIndex + range.lowerBound..<value.startIndex + range.upperBound)
    }
}

/// An open SQLite blob inside the caller's read transaction, cached a page at a time.
final class AntigravityWireBlob: AntigravityWireSource {
    private let blob: OpaquePointer
    let count: Int
    private var chunk = [UInt8](repeating: 0, count: 4096)
    private var chunkStart = 0, chunkCount = 0

    /// Opens a column of the row with this rowid read-only. A missing row, a NULL
    /// value or a table without rowids opens nothing.
    init?(db: OpaquePointer, table: String, column: String, row: Int64, maximumBytes: Int) {
        var handle: OpaquePointer?
        guard sqlite3_blob_open(db, "main", table, column, row, 0, &handle) == SQLITE_OK, let handle else {
            sqlite3_blob_close(handle); return nil
        }
        let size = Int(sqlite3_blob_bytes(handle))
        guard size <= maximumBytes else { sqlite3_blob_close(handle); return nil }
        blob = handle; count = size
    }
    deinit { sqlite3_blob_close(blob) }

    func byte(at offset: Int) throws -> UInt8 {
        guard (0..<count).contains(offset) else { throw AntigravityWire.Failure.malformed }
        if offset < chunkStart || offset >= chunkStart + chunkCount {
            let length = min(chunk.count, count - offset)
            let result = chunk.withUnsafeMutableBytes { sqlite3_blob_read(blob, $0.baseAddress, Int32(length), Int32(offset)) }
            guard result == SQLITE_OK else { chunkCount = 0; throw AntigravityStore.Failure.retrySoon }
            chunkStart = offset; chunkCount = length
        }
        return chunk[offset - chunkStart]
    }

    func data(_ range: Range<Int>) throws -> Data {
        guard range.lowerBound >= 0, range.upperBound <= count else { throw AntigravityWire.Failure.malformed }
        var value = Data(count: range.count)
        guard !range.isEmpty else { return value }
        let result = value.withUnsafeMutableBytes {
            sqlite3_blob_read(blob, $0.baseAddress, Int32(range.count), Int32(range.lowerBound))
        }
        guard result == SQLITE_OK else { throw AntigravityStore.Failure.retrySoon }
        return value
    }
}

/// One level of a protobuf message. Only field headers are scanned; a caller
/// reads a value by naming its field number, so every other value (model input,
/// output, tool arguments and results) stays unread.
struct AntigravityWire {
    enum Failure: Error { case malformed }

    struct Field {
        let number: Int
        let wireType: UInt8
        let varint: UInt64
        let range: Range<Int>
    }

    let source: any AntigravityWireSource
    let fields: [Field]
    private let depth: Int

    init(_ source: any AntigravityWireSource) throws {
        try self.init(source, range: 0..<source.count, depth: 0)
    }

    init(_ data: Data) throws { try self.init(AntigravityWireData(data)) }

    private init(_ source: any AntigravityWireSource, range: Range<Int>, depth: Int) throws {
        guard depth <= 8 else { throw Failure.malformed }
        self.source = source; self.depth = depth
        var fields: [Field] = []
        var offset = range.lowerBound
        func varint() throws -> UInt64 {
            var value: UInt64 = 0
            for shift in stride(from: UInt64(0), to: 70, by: 7) {
                guard offset < range.upperBound else { throw Failure.malformed }
                let byte = try source.byte(at: offset)
                offset += 1
                guard shift < 63 || byte <= 1 else { throw Failure.malformed }
                value |= UInt64(byte & 0x7f) << shift
                if byte & 0x80 == 0 { return value }
            }
            throw Failure.malformed
        }
        while offset < range.upperBound {
            let key = try varint()
            let number = key >> 3, type = UInt8(key & 7)
            guard number > 0, number <= 536_870_911, fields.count < 4096 else { throw Failure.malformed }
            let start = offset
            switch type {
            case 0:
                fields.append(Field(number: Int(number), wireType: 0, varint: try varint(), range: start..<start))
            case 1, 5:
                let width = type == 1 ? 8 : 4
                guard range.upperBound - offset >= width else { throw Failure.malformed }
                offset += width
                fields.append(Field(number: Int(number), wireType: type, varint: 0, range: start..<offset))
            case 2:
                let length = try varint()
                guard length <= UInt64(range.upperBound - offset) else { throw Failure.malformed }
                let end = offset + Int(length)
                fields.append(Field(number: Int(number), wireType: 2, varint: 0, range: offset..<end))
                offset = end
            default: throw Failure.malformed
            }
        }
        self.fields = fields
    }

    /// A singular field. Encoders write one; a repeated one is refused.
    func field(_ number: Int) throws -> Field? {
        var found: Field?
        for field in fields where field.number == number {
            guard found == nil else { throw Failure.malformed }
            found = field
        }
        return found
    }

    func all(_ number: Int, maximumCount: Int) throws -> [Field] {
        let values = fields.filter { $0.number == number }
        guard values.count <= maximumCount else { throw Failure.malformed }
        return values
    }

    func unsigned(_ number: Int) throws -> UInt64? {
        guard let field = try field(number) else { return nil }
        guard field.wireType == 0 else { throw Failure.malformed }
        return field.varint
    }

    func integer(_ number: Int, in bounds: ClosedRange<Int> = 0...Int(Int32.max)) throws -> Int? {
        guard let value = try unsigned(number) else { return nil }
        guard value <= UInt64(Int.max), bounds.contains(Int(value)) else { throw Failure.malformed }
        return Int(value)
    }

    func message(_ number: Int) throws -> AntigravityWire? {
        guard let field = try field(number) else { return nil }
        return try message(field)
    }

    func message(_ field: Field) throws -> AntigravityWire {
        guard field.wireType == 2 else { throw Failure.malformed }
        return try AntigravityWire(source, range: field.range, depth: depth + 1)
    }

    func messages(_ number: Int, maximumCount: Int) throws -> [AntigravityWire] {
        try all(number, maximumCount: maximumCount).map(message)
    }

    /// A UTF-8 value up to `limit` bytes. A longer value is left unread.
    func string(_ number: Int, limit: Int) throws -> String? {
        guard let field = try field(number) else { return nil }
        return try string(field, limit: limit)
    }

    func string(_ field: Field, limit: Int) throws -> String? {
        guard field.wireType == 2 else { throw Failure.malformed }
        guard field.range.count <= limit else { return nil }
        return String(data: try source.data(field.range), encoding: .utf8)
    }

    /// Compares a value with a literal without decoding a longer one.
    func matches(_ number: Int, _ literal: String) throws -> Bool {
        guard let field = try field(number), field.wireType == 2 else { return false }
        let expected = Data(literal.utf8)
        guard field.range.count == expected.count else { return false }
        return try source.data(field.range) == expected
    }

    /// `google.protobuf.Timestamp`; values outside 2000–2100 are not evidence.
    func timestamp(_ number: Int) throws -> Date? {
        guard let value = try message(number) else { return nil }
        let seconds = Int64(bitPattern: try value.unsigned(1) ?? 0), nanos = try value.unsigned(2) ?? 0
        guard (946_684_800...4_102_444_800).contains(seconds), nanos < 1_000_000_000 else { return nil }
        return Date(timeIntervalSince1970: Double(seconds) + Double(nanos) / 1_000_000_000)
    }

    /// `google.protobuf.Duration`, non-negative and at most a day.
    func duration(_ number: Int) throws -> Double? {
        guard let value = try message(number) else { return nil }
        let seconds = Int64(bitPattern: try value.unsigned(1) ?? 0), nanos = try value.unsigned(2) ?? 0
        guard (0...86_400).contains(seconds), nanos < 1_000_000_000 else { return nil }
        return Double(seconds) + Double(nanos) / 1_000_000_000
    }

    /// A repeated unsigned field, packed or not.
    func unsignedList(_ number: Int, maximumCount: Int) throws -> [UInt64] {
        var values: [UInt64] = []
        for field in fields where field.number == number {
            if field.wireType == 0 {
                values.append(field.varint)
            } else if field.wireType == 2 {
                var offset = field.range.lowerBound
                while offset < field.range.upperBound {
                    var value: UInt64 = 0, done = false
                    for shift in stride(from: UInt64(0), to: 70, by: 7) {
                        guard offset < field.range.upperBound else { throw Failure.malformed }
                        let byte = try source.byte(at: offset)
                        offset += 1
                        guard shift < 63 || byte <= 1 else { throw Failure.malformed }
                        value |= UInt64(byte & 0x7f) << shift
                        if byte & 0x80 == 0 { done = true; break }
                    }
                    guard done else { throw Failure.malformed }
                    values.append(value)
                    guard values.count <= maximumCount else { throw Failure.malformed }
                }
            } else { throw Failure.malformed }
            guard values.count <= maximumCount else { throw Failure.malformed }
        }
        return values
    }
}
