import Foundation

public struct SuperPartition: Sendable {
    public var name: String
    public var attributes: UInt32
    public var extents: [(sectors: UInt64, target: UInt64, type: UInt32)]
    public var byteSize: UInt64 { extents.reduce(0) { $0 + $1.sectors * 512 } }
}

public enum SuperImageError: Error, LocalizedError {
    case badGeometry
    case badMetadata
    case tooLarge
    case unsupportedTarget(UInt32)
    case multiDevice

    public var errorDescription: String? {
        switch self {
        case .badGeometry: return "This is not an Android super image."
        case .badMetadata: return "The super image metadata is malformed."
        case .tooLarge: return "The super image is too large."
        case .unsupportedTarget(let type): return "Unsupported logical extent type \(type)."
        case .multiDevice: return "This super image spans more than one block device; that is not supported yet."
        }
    }
}

/// Reads LP metadata and splits a `super.img` into raw logical partitions.
/// It does not mount or modify the image.
public enum SuperImage {
    public static let geometrySize = 4096
    public static let metadataStart = 8192
    public static let maxBytes = 32 * 1024 * 1024 * 1024

    public static func partitions(at url: URL) throws -> [SuperPartition] {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count >= metadataStart + 128, data.le32(0) == 0x616C_4467 else { throw SuperImageError.badGeometry }
        let metadataMax = Int(data.le32(40))
        let logicalBlock = Int(data.le32(48))
        guard metadataMax > 0, logicalBlock >= 512 else { throw SuperImageError.badGeometry }
        let headerOffset = metadataStart
        guard data.le32(headerOffset) == 0x414C_5030 else { throw SuperImageError.badMetadata }
        let headerSize = Int(data.le32(headerOffset + 8))
        let tableStart = headerOffset + headerSize
        let partitionsDesc = descriptor(data, headerOffset + 80)
        let extentsDesc = descriptor(data, headerOffset + 92)
        let blockDesc = descriptor(data, headerOffset + 116)
        guard partitionsDesc.entrySize >= 52, extentsDesc.entrySize >= 24 else { throw SuperImageError.badMetadata }
        if blockDesc.numEntries > 1 { throw SuperImageError.multiDevice }
        var result: [SuperPartition] = []
        for i in 0..<Int(partitionsDesc.numEntries) {
            let base = tableStart + Int(partitionsDesc.offset) + i * Int(partitionsDesc.entrySize)
            guard base + 52 <= data.count else { throw SuperImageError.badMetadata }
            let name = data.cString(at: base, length: 36)
            guard !name.isEmpty else { continue }
            let attributes = data.le32(base + 36)
            let firstExtent = Int(data.le32(base + 40))
            let count = Int(data.le32(base + 44))
            var extents: [(UInt64, UInt64, UInt32)] = []
            for j in 0..<count {
                let e = tableStart + Int(extentsDesc.offset) + (firstExtent + j) * Int(extentsDesc.entrySize)
                guard e + 24 <= data.count else { throw SuperImageError.badMetadata }
                let sectors = data.le64(e)
                let type = data.le32(e + 8)
                let target = data.le64(e + 12)
                guard type == 0 || type == 1 else { throw SuperImageError.unsupportedTarget(type) }
                extents.append((sectors, target, type))
            }
            result.append(SuperPartition(name: name, attributes: attributes, extents: extents))
        }
        return result
    }

    /// Writes each logical partition as a raw file in `directory`.
    @discardableResult
    public static func split(fileAt url: URL, to directory: URL) throws -> [URL] {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let parts = try partitions(at: url)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var outputs: [URL] = []
        for part in parts {
            let size = part.byteSize
            guard size > 0, size <= UInt64(maxBytes) else { throw SuperImageError.tooLarge }
            let out = directory.appendingPathComponent("\(part.name).img")
            FileManager.default.createFile(atPath: out.path, contents: nil)
            let handle = try FileHandle(forWritingTo: out)
            defer { try? handle.close() }
            try handle.truncate(atOffset: size)
            var logical: UInt64 = 0
            for extent in part.extents {
                let bytes = extent.sectors * 512
                if extent.type == 1 {
                    logical += bytes
                    continue
                }
                let offset = extent.target * 512
                guard offset + bytes <= UInt64(data.count) else { throw SuperImageError.badMetadata }
                let chunk = data.subdata(in: Int(offset)..<Int(offset + bytes))
                try handle.seek(toOffset: logical)
                try handle.write(contentsOf: chunk)
                logical += bytes
            }
            outputs.append(out)
        }
        return outputs
    }

    private static func descriptor(_ data: Data, _ offset: Int) -> (offset: UInt32, numEntries: UInt32, entrySize: UInt32) {
        (data.le32(offset), data.le32(offset + 4), data.le32(offset + 8))
    }
}
