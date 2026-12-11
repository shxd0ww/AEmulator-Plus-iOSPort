import Foundation

public struct TarEntry: Sendable, Equatable {
    public let name: String
    public let size: Int
    public let mode: UInt32
    public let type: Character
    public let data: Data

    public var isDirectory: Bool { type == "5" || name.hasSuffix("/") }
}

public enum TarArchiveError: Error, LocalizedError {
    case truncated
    case invalidHeader(Int)

    public var errorDescription: String? {
        switch self {
        case .truncated: return "The tar archive is truncated."
        case .invalidHeader(let offset): return "Invalid tar header at offset \(offset)."
        }
    }
}

/// Minimal ustar reader used by the compatibility inspector. It deliberately
/// rejects links and devices; only regular files and directories are exposed.
public enum TarArchive {
    public static func parse(_ data: Data) throws -> [TarEntry] {
        var raw = data
        if raw.count >= 2, raw[0] == 0x1F, raw[1] == 0x8B {
            raw = try Zlib.gunzip(raw)
        }
        var offset = 0
        var entries: [TarEntry] = []
        while offset + 512 <= raw.count {
            let header = raw.subdata(in: offset..<offset + 512)
            if header.allSatisfy({ $0 == 0 }) { break }
            let name = header.cString(at: 0, length: 100)
            guard !name.isEmpty else {
                throw TarArchiveError.invalidHeader(offset)
            }
            let prefix = header.cString(at: 345, length: 155)
            let fullName = prefix.isEmpty ? name : prefix + "/" + name
            let sizeText = header.cString(at: 124, length: 12)
            let size = Int(sizeText.trimmingCharacters(in: .whitespacesAndNewlines), radix: 8) ?? 0
            guard size >= 0 else { throw TarArchiveError.invalidHeader(offset) }
            let mode = UInt32(header.cString(at: 100, length: 8).trimmingCharacters(in: .whitespacesAndNewlines), radix: 8) ?? 0
            let type = Character(UnicodeScalar(header[156]))
            let start = offset + 512
            let end = start + size
            guard end <= raw.count else { throw TarArchiveError.truncated }
            if type == "0" || type == "\0" || type == "5" {
                entries.append(TarEntry(name: fullName, size: size, mode: mode, type: type, data: raw.subdata(in: start..<end)))
            }
            offset = (end + 511) / 512 * 512
        }
        return entries
    }
}
