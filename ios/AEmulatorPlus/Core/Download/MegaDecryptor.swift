// MEGA serves file bytes encrypted with AES-128-CTR; the key and nonce come from the link fragment.
// The counter blocks are encrypted in ECB mode through CommonCrypto (CryptoKit has no CTR mode)
// and XORed with the file bytes.
import Foundation
#if canImport(CommonCrypto)
import CommonCrypto
#endif

enum MegaDecryptor {
    enum Failure: LocalizedError {
        case badKey
        case unavailable

        var errorDescription: String? {
            switch self {
            case .badKey: return "MEGA: bad key"
            case .unavailable: return "MEGA: AES is unavailable on this platform"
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

    /// Encrypts 16-byte blocks in ECB mode, which is what a CTR keystream needs.
    private static func ecb(key: Data, blocks: [Data]) throws -> [Data] {
        #if canImport(CommonCrypto)
        var context = CCCryptorRef(bitPattern: 0)
        let status = key.withUnsafeBytes { raw -> CCCryptorStatus in
            CCCryptorCreate(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionECBMode), raw.baseAddress, key.count, nil, &context)
        }
        guard status == kCCSuccess, let context else { throw Failure.unavailable }
        defer { CCCryptorRelease(context) }
        return try blocks.map { block in
            var output = Data(count: 16)
            var moved = 0
            let result = block.withUnsafeBytes { input in
                output.withUnsafeMutableBytes { out in
                    CCCryptorUpdate(context, input.baseAddress, 16, out.baseAddress, 16, &moved)
                }
            }
            guard result == kCCSuccess, moved == 16 else { throw Failure.unavailable }
            return output
        }
        #else
        throw Failure.unavailable
        #endif
    }

    /// Decrypts bytes that start at `offset` (a multiple of 16) of the encrypted stream.
    static func decryptBytes(_ data: Data, key: Data, nonce: Data, offset: UInt64) throws -> Data {
        guard key.count == 16, nonce.count >= 8, offset % 16 == 0 else { throw Failure.badKey }
        let blocks = (data.count + 15) / 16
        let counters = (0..<blocks).map { counterBlock(nonce: nonce, block: offset / 16 + UInt64($0)) }
        let stream = try ecb(key: key, blocks: counters)
        var plain = Data(capacity: data.count)
        for (index, byte) in data.enumerated() {
            let block = stream[index / 16]
            plain.append(byte ^ block[block.startIndex + index % 16])
        }
        return plain
    }

    static func decrypt(_ input: URL, to output: URL, key: Data, nonce: Data) throws {
        guard key.count == 16, nonce.count >= 8 else { throw Failure.badKey }
        FileManager.default.createFile(atPath: output.path, contents: nil)
        let sink = try FileHandle(forWritingTo: output)
        defer { try? sink.close() }
        let source = try FileHandle(forReadingFrom: input)
        defer { try? source.close() }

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
            let counters = (0..<blocks).map { offset in
                counterBlock(nonce: nonce, block: blockIndex + UInt64(offset))
            }
            let stream = try ecb(key: key, blocks: counters)
            var plain = Data(capacity: blocks * 16)
            for index in 0..<blocks {
                let encrypted = stream[index]
                let start = index * 16
                for offset in 0..<16 {
                    plain.append(pending[start + offset] ^ encrypted[encrypted.startIndex + offset])
                }
            }
            try sink.write(contentsOf: plain)
            blockIndex += UInt64(blocks)
            carry = Data(pending[(blocks * 16)...])
        }
        if !carry.isEmpty { try sink.write(contentsOf: carry) }
    }
}
