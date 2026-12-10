// MEGA serves file bytes encrypted with AES-128-CTR; the key and nonce come from the link fragment.
// CryptoKit has no CTR mode, so this builds the counter blocks and XORs them through AES-ECB.
import Foundation
import CryptoKit

enum MegaDecryptor {
    enum Failure: LocalizedError {
        case badKey

        var errorDescription: String? {
            switch self {
            case .badKey: return "MEGA: bad key"
            }
        }
    }

    /// Counter block: the 8-byte nonce followed by a 64-bit big-endian block counter from 0.
    static func counterBlock(nonce: Data, block: UInt64) -> Data {
        var out = Data(nonce.prefix(8))
        for index in 0..<8 {
            out.append(UInt8((block >> UInt64(56 - index * 8)) & 0xff))
        }
        return out
    }

    static func decrypt(_ input: URL, to output: URL, key: Data, nonce: Data) throws {
        guard key.count == 16, nonce.count >= 8 else { throw Failure.badKey }
        FileManager.default.createFile(atPath: output.path, contents: nil)
        let sink = try FileHandle(forWritingTo: output)
        defer { try? sink.close() }
        let source = try FileHandle(forReadingFrom: input)
        defer { try? source.close() }

        let cipher = try AES(key: SymmetricKey(data: key))
        var blockIndex: UInt64 = 0
        var carry = Data()
        let chunk = 1 << 16

        while true {
            let data = source.readData(ofLength: chunk)
            if data.isEmpty { break }
            let pending = carry + data
            let blocks = pending.count / 16
            guard blocks > 0 else {
                carry = pending
                continue
            }
            var stream = Data(capacity: blocks * 16)
            for _ in 0..<blocks {
                stream.append(try cipher.encrypt(counterBlock(nonce: nonce, block: blockIndex)))
                blockIndex += 1
            }
            var plain = Data(count: blocks * 16)
            for index in 0..<(blocks * 16) { plain[index] = pending[index] ^ stream[index] }
            try sink.write(contentsOf: plain)
            carry = Data(pending[(blocks * 16)...])
        }
        if !carry.isEmpty { try sink.write(contentsOf: carry) }
    }
}
