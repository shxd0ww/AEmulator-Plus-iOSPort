import Foundation

public struct ZipEntry: Sendable {
    public let name: String
    public let compressedSize: Int
    public let uncompressedSize: Int
    public let compressionMethod: UInt16
    public let localHeaderOffset: Int
    public let externalAttributes: UInt32
    public let isDirectory: Bool
    public let isEncrypted: Bool
}

public enum ZipArchiveError: Error, LocalizedError {
    case notAZip
    case zip64Unsupported
    case corrupt(String)
    case encrypted(String)
    case unsupportedCompression(UInt16, String)
    case io(String)

    public var errorDescription: String? {
        switch self {
        case .notAZip: return "This file is not a ZIP archive."
        case .zip64Unsupported: return "ZIP64 archives are not supported yet."
        case .corrupt(let what): return "The ZIP archive is corrupt (\(what))."
        case .encrypted(let name): return "The ZIP entry \(name) is encrypted."
        case .unsupportedCompression(let method, let name): return "ZIP compression method \(method) is not supported for \(name)."
        case .io(let message): return message
        }
    }
}

public struct ZipArchive {
    private let data: Data
    public let entries: [ZipEntry]
    private let byName: [String: ZipEntry]

    public init(url: URL) throws {
        do {
            self = try ZipArchive(data: try Data(contentsOf: url, options: .mappedIfSafe))
        } catch let error as ZipArchiveError {
            throw error
        } catch {
            throw ZipArchiveError.io(error.localizedDescription)
        }
    }

    public init(data: Data) throws {
        guard data.count >= 22 else { throw ZipArchiveError.notAZip }
        let start = Swift.max(0, data.count - 22 - 65_535)
        var eocd = -1
        var cursor = data.count - 22
        while cursor >= start {
            if data.le32(cursor) == 0x0605_4B50 {
                eocd = cursor
                break
            }
            cursor -= 1
        }
        guard eocd >= 0 else { throw ZipArchiveError.notAZip }

        let total = Int(data.le16(eocd + 10))
        let directoryOffset = Int(data.le32(eocd + 16))
        if total == 0xFFFF || directoryOffset == 0xFFFF_FFFF {
            throw ZipArchiveError.zip64Unsupported
        }

        var offset = directoryOffset
        var parsed: [ZipEntry] = []
        var index: [String: ZipEntry] = [:]
        for _ in 0..<total {
            guard data.le32(offset) == 0x0201_4B50 else {
                throw ZipArchiveError.corrupt("central directory")
            }
            let flags = data.le16(offset + 8)
            let method = data.le16(offset + 10)
            let compressed = Int(data.le32(offset + 20))
            let uncompressed = Int(data.le32(offset + 24))
            let nameLength = Int(data.le16(offset + 28))
            let extraLength = Int(data.le16(offset + 30))
            let commentLength = Int(data.le16(offset + 32))
            let external = data.le32(offset + 38)
            let local = Int(data.le32(offset + 42))
            guard offset + 46 + nameLength <= data.count else {
                throw ZipArchiveError.corrupt("entry name")
            }
            let name = String(
                data: data.subdata(in: (offset + 46)..<(offset + 46 + nameLength)),
                encoding: .utf8
            ) ?? ""
            let normalized = ZipArchive.normalize(name)
            let isDirectory = normalized.hasSuffix("/") || ((external >> 16) & 0xF000) == 0x4000
            let entry = ZipEntry(
                name: normalized,
                compressedSize: compressed,
                uncompressedSize: uncompressed,
                compressionMethod: method,
                localHeaderOffset: local,
                externalAttributes: external,
                isDirectory: isDirectory,
                isEncrypted: (flags & 1) != 0
            )
            parsed.append(entry)
            index[normalized.lowercased()] = entry
            offset += 46 + nameLength + extraLength + commentLength
        }

        self.data = data
        self.entries = parsed
        self.byName = index
    }

    public func entry(named name: String) -> ZipEntry? {
        byName[ZipArchive.normalize(name).lowercased()]
    }

    public func data(for entry: ZipEntry) throws -> Data {
        if entry.isEncrypted { throw ZipArchiveError.encrypted(entry.name) }
        let offset = entry.localHeaderOffset
        guard data.le32(offset) == 0x0403_4B50 else {
            throw ZipArchiveError.corrupt("local header \(entry.name)")
        }
        let nameLength = Int(data.le16(offset + 26))
        let extraLength = Int(data.le16(offset + 28))
        let start = offset + 30 + nameLength + extraLength
        guard start + entry.compressedSize <= data.count else {
            throw ZipArchiveError.corrupt("data \(entry.name)")
        }
        let compressed = data.subdata(in: start..<(start + entry.compressedSize))
        switch entry.compressionMethod {
        case 0:
            return compressed
        case 8:
            return try Zlib.inflateRaw(compressed, expectedSize: entry.uncompressedSize)
        default:
            throw ZipArchiveError.unsupportedCompression(entry.compressionMethod, entry.name)
        }
    }

    static func normalize(_ name: String) -> String {
        var result = name.replacingOccurrences(of: "\\", with: "/")
        while result.hasPrefix("./") { result.removeFirst(2) }
        while result.hasPrefix("/") { result.removeFirst() }
        return result
    }
}
