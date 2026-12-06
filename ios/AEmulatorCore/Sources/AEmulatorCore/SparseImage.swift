import Foundation

public enum SparseImageError: Error, LocalizedError {
    case badMagic
    case truncated
    case unsupportedVersion(UInt16, UInt16)
    case chunkOverrun
    case tooLarge

    public var errorDescription: String? {
        switch self {
        case .badMagic: return "This is not an Android sparse image."
        case .truncated: return "The sparse image is truncated."
        case .unsupportedVersion(let major, let minor): return "Unsupported sparse image version \(major).\(minor)."
        case .chunkOverrun: return "A sparse chunk overruns the image."
        case .tooLarge: return "The expanded sparse image is too large."
        }
    }
}

/// Expands Android sparse images (magic 0xED26FF3A) to a raw disk image.
/// The result is capped so a malicious header cannot exhaust memory.
public enum SparseImage {
    private static let magic: UInt32 = 0xED26_FF3A
    private static let rawChunk: UInt16 = 0xCAC1
    private static let fillChunk: UInt16 = 0xCAC2
    private static let dontCareChunk: UInt16 = 0xCAC3
    private static let crcChunk: UInt16 = 0xCAC4
    public static let maxOutput = 8 * 1024 * 1024 * 1024

    public static func expand(_ data: Data, limit: Int = maxOutput) throws -> Data {
        guard data.count >= 28, data.le32(0) == magic else { throw SparseImageError.badMagic }
        let major = data.le16(4)
        let minor = data.le16(6)
        guard major == 1 else { throw SparseImageError.unsupportedVersion(major, minor) }
        let headerSize = Int(data.le16(8))
        let chunkHeaderSize = Int(data.le16(10))
        let blockSize = Int(data.le32(12))
        let totalBlocks = Int(data.le32(16))
        let totalChunks = Int(data.le32(20))
        guard headerSize >= 28, chunkHeaderSize >= 12, blockSize > 0 else { throw SparseImageError.truncated }
        let outputSize = totalBlocks * blockSize
        guard outputSize >= 0, outputSize <= limit else { throw SparseImageError.tooLarge }

        var output = Data()
        output.reserveCapacity(outputSize)
        var offset = headerSize
        for _ in 0..<totalChunks {
            guard offset + chunkHeaderSize <= data.count else { throw SparseImageError.truncated }
            let type = data.le16(offset)
            let chunkBlocks = Int(data.le32(offset + 4))
            let chunkSize = Int(data.le32(offset + 8))
            guard chunkSize >= chunkHeaderSize, offset + chunkSize <= data.count else { throw SparseImageError.truncated }
            let payloadSize = chunkBlocks * blockSize
            switch type {
            case rawChunk:
                guard chunkSize - chunkHeaderSize >= payloadSize else { throw SparseImageError.chunkOverrun }
                output.append(data.subdata(in: (offset + chunkHeaderSize)..<(offset + chunkHeaderSize + payloadSize)))
            case fillChunk:
                guard chunkSize - chunkHeaderSize >= 4 else { throw SparseImageError.chunkOverrun }
                let value = data.le32(offset + chunkHeaderSize)
                let bytes = withUnsafeBytes(of: value.littleEndian) { Array($0) }
                var filled = Data(capacity: payloadSize)
                while filled.count < payloadSize { filled.append(contentsOf: bytes.prefix(min(4, payloadSize - filled.count))) }
                output.append(filled)
            case dontCareChunk:
                output.append(Data(count: payloadSize))
            case crcChunk:
                break
            default:
                break
            }
            offset += chunkSize
        }
        guard output.count == outputSize else { throw SparseImageError.truncated }
        return output
    }
}
