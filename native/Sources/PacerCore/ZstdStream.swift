import CZstd
import Foundation

/// Decodes a Zstandard file piece by piece. Codex compresses a rollout it no
/// longer writes to into one frame, which can hold hundreds of megabytes, so
/// neither the file nor its text is ever in memory as a whole.
final class ZstdStream {
    enum Failure: Error { case corrupt }
    private let context: OpaquePointer
    private var output = [UInt8](repeating: 0, count: 256 << 10)
    /// Every frame so far has ended: more input can only start another one.
    private(set) var ended = true

    init() throws {
        guard let context = ZSTD_createDCtx() else { throw Failure.corrupt }
        self.context = context
        // The largest window the standard tool accepts too. Codex uses 2 MiB.
        guard ZSTD_isError(ZSTD_DCtx_setParameter(context, ZSTD_d_windowLogMax, 27)) == 0 else { throw Failure.corrupt }
    }
    deinit { ZSTD_freeDCtx(context) }

    /// Hands over the text of `data`, the next bytes of the file, in pieces
    /// that are valid only during the call.
    func decode(_ data: Data, _ piece: (UnsafeRawBufferPointer) throws -> Void) throws {
        guard !data.isEmpty else { return }
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            var input = ZSTD_inBuffer(src: raw.baseAddress, size: raw.count, pos: 0)
            var full = false
            // A full output buffer can leave text inside the decoder.
            while input.pos < input.size || full {
                try output.withUnsafeMutableBytes { buffer in
                    var out = ZSTD_outBuffer(dst: buffer.baseAddress, size: buffer.count, pos: 0)
                    let before = input.pos
                    let result = ZSTD_decompressStream(context, &out, &input)
                    guard ZSTD_isError(result) == 0 else { throw Failure.corrupt }
                    if out.pos > 0 || input.pos > before { ended = result == 0 }
                    full = out.pos == buffer.count && result != 0
                    if out.pos > 0 { try piece(UnsafeRawBufferPointer(rebasing: buffer[..<out.pos])) }
                }
            }
        }
    }

    /// The text at the start of a file, from its first bytes.
    static func beginning(of data: Data, limit: Int) -> Data {
        struct Enough: Error {}
        var text = Data()
        guard let stream = try? ZstdStream() else { return text }
        // What came out before a damaged or cut-off block still counts.
        try? stream.decode(data) { piece in
            text.append(contentsOf: piece.prefix(limit - text.count))
            if text.count >= limit { throw Enough() }
        }
        return text
    }
}
