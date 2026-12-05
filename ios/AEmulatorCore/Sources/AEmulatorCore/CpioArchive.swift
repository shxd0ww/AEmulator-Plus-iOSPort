import Foundation

public struct CpioEntry: Sendable, Equatable {
    public var name: String
    public var mode: UInt32
    public var data: Data

    public init(name: String, mode: UInt32, data: Data) {
        self.name = name
        self.mode = mode
        self.data = data
    }
}

public enum CpioArchiveError: Error, LocalizedError {
    case invalidHeader(Int)
    case truncated

    public var errorDescription: String? {
        switch self {
        case .invalidHeader(let offset): return "Invalid cpio header at offset \(offset)."
        case .truncated: return "The cpio archive is truncated."
        }
    }
}

public enum CpioArchive {
    public static func parse(_ data: Data) throws -> [CpioEntry] {
        let bytes = [UInt8](data)
        var offset = 0
        var entries: [CpioEntry] = []

        while offset + 110 <= bytes.count {
            let magic = String(decoding: bytes[offset..<offset + 6], as: UTF8.self)
            guard magic == "070701" || magic == "070702" else {
                throw CpioArchiveError.invalidHeader(offset)
            }

            func hex(_ start: Int, _ length: Int) -> UInt32 {
                guard start + length <= bytes.count else { return 0 }
                return UInt32(String(decoding: bytes[start..<start + length], as: UTF8.self), radix: 16) ?? 0
            }

            let mode = hex(offset + 14, 8)
            let fileSize = Int(hex(offset + 54, 8))
            let nameSize = Int(hex(offset + 94, 8))
            guard nameSize > 0 else { throw CpioArchiveError.invalidHeader(offset) }
            let nameStart = offset + 110
            let nameEnd = nameStart + nameSize - 1
            guard nameEnd <= bytes.count else { throw CpioArchiveError.truncated }
            let name = String(decoding: bytes[nameStart..<nameEnd], as: UTF8.self)
            let dataStart = align4(nameStart + nameSize)
            let dataEnd = dataStart + fileSize
            guard dataEnd <= bytes.count else { throw CpioArchiveError.truncated }

            if name != "TRAILER!!!" {
                entries.append(CpioEntry(name: name, mode: mode, data: Data(bytes[dataStart..<dataEnd])))
            }
            offset = align4(dataEnd)
            if name == "TRAILER!!!" { break }
        }
        return entries
    }

    public static func write(_ entries: [CpioEntry]) -> Data {
        var output = Data()
        var inode: UInt32 = 1
        for entry in entries {
            let nameBytes = Array(entry.name.utf8) + [0]
            let header = String(
                format: "070701%08X%08X%08X%08X%08X%08X%08X%08X%08X%08X%08X%08X%08X",
                inode,
                entry.mode,
                0, 0, 1, 0,
                UInt32(entry.data.count),
                0, 0, 0, 0,
                UInt32(nameBytes.count),
                0
            )
            output.append(contentsOf: header.utf8)
            output.append(contentsOf: nameBytes)
            while output.count % 4 != 0 { output.append(0) }
            output.append(entry.data)
            while output.count % 4 != 0 { output.append(0) }
            inode += 1
        }

        let nameBytes = Array("TRAILER!!!".utf8) + [0]
        let header = String(
            format: "070701%08X%08X%08X%08X%08X%08X%08X%08X%08X%08X%08X%08X%08X",
            inode, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, UInt32(nameBytes.count), 0
        )
        output.append(contentsOf: header.utf8)
        output.append(contentsOf: nameBytes)
        while output.count % 4 != 0 { output.append(0) }
        return output
    }

    private static func align4(_ value: Int) -> Int {
        (value + 3) & ~3
    }
}
