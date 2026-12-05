import CryptoKit
import Foundation

/// RFC 2104 over each host's one-shot SHA-256 provider.
enum HMACSHA256 {
    static func randomKey() -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }

    static func authenticationCode(message: Data, key: Data) -> Data {
        var block = key.count > 64 ? Array(SHA256.hash(data: key)) : Array(key)
        block += repeatElement(0, count: 64 - block.count)
        let inner = Array(SHA256.hash(data: block.map { $0 ^ 0x36 } + message))
        return Data(SHA256.hash(data: block.map { $0 ^ 0x5c } + inner))
    }
}
