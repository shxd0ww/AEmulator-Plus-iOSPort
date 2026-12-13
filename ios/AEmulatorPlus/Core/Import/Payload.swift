// OTA payload.bin: the container of the images inside a full OTA ZIP (Android 7+ factory images,
// GSIs, LineageOS builds). Parses update_metadata.proto and extracts full operations.
import Foundation

final class PayloadFile {
    enum OperationType: UInt64 {
        case replace = 0
        case replaceBz = 1
        case move = 2
        case bsdiff = 3
        case sourceCopy = 4
        case sourceBsdiff = 5
        case zero = 6
        case discard = 7
        case replaceXz = 8
        case puffdiff = 9
        case brotliBsdiff = 10
        case zucchini = 11

        var name: String {
            switch self {
            case .replace: return "REPLACE"
            case .replaceBz: return "REPLACE_BZ"
            case .move: return "MOVE"
            case .bsdiff: return "BSDIFF"
            case .sourceCopy: return "SOURCE_COPY"
            case .sourceBsdiff: return "SOURCE_BSDIFF"
            case .zero: return "ZERO"
            case .discard: return "DISCARD"
            case .replaceXz: return "REPLACE_XZ"
            case .puffdiff: return "PUFFDIFF"
            case .brotliBsdiff: return "BROTLI_BSDIFF"
            case .zucchini: return "ZUCCHINI"
            }
        }

        var isFullReplace: Bool {
            self == .replace || self == .replaceBz || self == .replaceXz || self == .zero || self == .discard
        }
    }

    struct Extent {
        let startBlock: UInt64
        let numBlocks: UInt64
    }

    struct Operation {
        let type: OperationType
        let dataOffset: UInt64
        let dataLength: UInt64
        let extents: [Extent]
    }

    struct Partition {
        let name: String
        let size: UInt64
        let operations: [Operation]
        var blockCount: UInt64 { operations.reduce(0) { $0 + $1.extents.reduce(0) { $0 + $1.numBlocks } } }
        var isIncremental: Bool { operations.contains { !$0.type.isFullReplace } }
    }

    private let handle: FileHandle
    let partitions: [Partition]
    let blockSize: Int
    let dataStart: UInt64
    let version: UInt64

    init(url: URL) throws {
        handle = try FileHandle(forReadingFrom: url)
        let head = try handle.read(upToCount: 20) ?? Data()
        let bytes = [UInt8](head)
        guard bytes.count == 20, bytes.matches([0x43, 0x72, 0x41, 0x55]) else {
            throw FsError.corrupt("payload.bin: bad magic")
        }
        // The header is big-endian: CrAU, u64 version, u64 manifest size.
        func bigEndian64(_ offset: Int) -> UInt64 {
            var value: UInt64 = 0
            for index in offset..<(offset + 8) { value = (value << 8) | UInt64(bytes[index]) }
            return value
        }
        version = bigEndian64(4)
        guard version == 2 else {
            throw FsError.unsupported("payload.bin version \(version)")
        }
        let manifestSize = Int(bigEndian64(12))
        guard manifestSize > 0, manifestSize < 64 << 20 else {
            throw FsError.corrupt("payload.bin: manifest size \(manifestSize)")
        }
        // Two header layouts are in the wild: the signature size sits before the manifest (the
        // 7.x payloads) or after it (8.0 and later). The manifest itself tells which one this is.
        let extra = [UInt8](try handle.read(upToCount: 4) ?? Data())
        guard extra.count == 4 else { throw FsError.corrupt("payload.bin: short header") }
        var manifest = [UInt8](try handle.read(upToCount: manifestSize) ?? Data())
        if manifest.count == manifestSize, !Self.partitionNames(in: manifest).isEmpty {
            dataStart = 24 + UInt64(manifestSize) + UInt64(extra.u32(at: 0).byteSwapped)
        } else {
            try handle.seek(toOffset: 20)
            manifest = [UInt8](try handle.read(upToCount: manifestSize) ?? Data())
            guard manifest.count == manifestSize else { throw FsError.corrupt("payload.bin: short manifest") }
            let tail = [UInt8](try handle.read(upToCount: 4) ?? Data())
            guard tail.count == 4 else { throw FsError.corrupt("payload.bin: missing signature") }
            dataStart = 20 + UInt64(manifestSize) + 4 + UInt64(tail.u32(at: 0).byteSwapped)
        }

        var blockSizeValue = 4096
        var parsed: [Partition] = []
        try manifest.forEachProtoField { field, _, reader in
            switch field {
            case 3:
                blockSizeValue = Int(try reader.varint())
                return true
            case 13:
                parsed.append(try PayloadFile.parsePartition(try reader.lengthDelimited()))
                return true
            default:
                return false
            }
        }
        blockSize = blockSizeValue
        partitions = parsed
    }

    deinit { try? handle.close() }

    private static func partitionNames(in manifest: [UInt8]) -> [String] {
        var names: [String] = []
        try? manifest.forEachProtoField { field, _, reader in
            guard field == 13, let message = try? reader.lengthDelimited() else { return false }
            try? message.forEachProtoField { inner, _, innerReader in
                guard inner == 1, let name = try? innerReader.lengthDelimited().protoString() else { return false }
                names.append(name)
                return true
            }
            return true
        }
        return names
    }

    private static func parsePartition(_ message: [UInt8]) throws -> Partition {
        var name = ""
        var size: UInt64 = 0
        var operations: [Operation] = []
        try message.forEachProtoField { field, _, reader in
            switch field {
            case 1:
                name = try reader.lengthDelimited().protoString()
                return true
            case 7:
                let info = try reader.lengthDelimited()
                try info.forEachProtoField { infoField, _, infoReader in
                    if infoField == 1 {
                        size = try infoReader.varint()
                        return true
                    }
                    return false
                }
                return true
            case 8:
                operations.append(try PayloadFile.parseOperation(try reader.lengthDelimited()))
                return true
            default:
                return false
            }
        }
        return Partition(name: name, size: size, operations: operations)
    }

    private static func parseOperation(_ message: [UInt8]) throws -> Operation {
        var type: OperationType = .replace
        var dataOffset: UInt64 = 0
        var dataLength: UInt64 = 0
        var extents: [Extent] = []
        try message.forEachProtoField { field, _, reader in
            switch field {
            case 1:
                type = OperationType(rawValue: try reader.varint()) ?? .replace
                return true
            case 2:
                dataOffset = try reader.varint()
                return true
            case 3:
                dataLength = try reader.varint()
                return true
            case 6:
                let extent = try reader.lengthDelimited()
                var start: UInt64 = 0
                var blocks: UInt64 = 0
                try extent.forEachProtoField { extentField, _, extentReader in
                    switch extentField {
                    case 1: start = try extentReader.varint(); return true
                    case 2: blocks = try extentReader.varint(); return true
                    default: return false
                    }
                }
                extents.append(Extent(startBlock: start, numBlocks: blocks))
                return true
            default:
                return false
            }
        }
        return Operation(type: type, dataOffset: dataOffset, dataLength: dataLength, extents: extents)
    }

    /// Human readable checks used by the import report.
    func problems(of partition: Partition) -> [String] {
        var issues: [String] = []
        if partition.operations.isEmpty { issues.append("no install operations") }
        if partition.isIncremental {
            let types = Set(partition.operations.filter { !$0.type.isFullReplace }.map { $0.type.name })
            issues.append("incremental OTA operations (\(types.sorted().joined(separator: ", "))) need the source image")
        }
        let expected = partition.size
        let produced = partition.blockCount * UInt64(blockSize)
        if expected > 0 && produced < expected {
            issues.append("operations cover \(produced) bytes of \(expected)")
        }
        for operation in partition.operations {
            if operation.dataLength > 0 && operation.dataOffset > fileSize {
                issues.append("data offset past end of file")
                break
            }
        }
        return issues
    }

    private var fileSize: UInt64 {
        (try? handle.seekToEnd()) ?? 0
    }

    func extract(_ partition: Partition, to destination: URL, progress: ((Double) -> Void)? = nil) throws {
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }

        let total = Double(max(partition.operations.count, 1))
        for (index, operation) in partition.operations.enumerated() {
            try perform(operation, partition: partition, output: output)
            progress?(Double(index + 1) / total)
        }
    }

    private func perform(_ operation: Operation, partition: Partition, output: FileHandle) throws {
        var payload: [UInt8] = []
        if operation.type == .replace || operation.type == .replaceXz || operation.type == .replaceBz {
            guard operation.dataLength > 0 else { return }
            try handle.seek(toOffset: dataStart + operation.dataOffset)
            let blob = [UInt8](try handle.read(upToCount: Int(operation.dataLength)) ?? Data())
            guard blob.count == Int(operation.dataLength) else {
                throw FsError.corrupt("payload: short data blob")
            }
            switch operation.type {
            case .replace: payload = blob
            case .replaceXz: payload = try Xz.decompress(blob)
            case .replaceBz: payload = try Bzip2.decompress(blob)
            default: break
            }
        } else if !operation.type.isFullReplace {
            throw FsError.unsupported("payload: \(operation.type.name) operation in \(partition.name)")
        }

        var cursor = 0
        for extent in operation.extents {
            let offset = extent.startBlock * UInt64(blockSize)
            let length = Int(extent.numBlocks) * blockSize
            try output.seek(toOffset: offset)
            if operation.type == .zero || operation.type == .discard {
                let zeros = [UInt8](repeating: 0, count: min(length, 1 << 20))
                var remaining = length
                while remaining > 0 {
                    let count = min(remaining, zeros.count)
                    try output.write(contentsOf: Data(zeros[0..<count]))
                    remaining -= count
                }
                continue
            }
            guard cursor + length <= payload.count else {
                throw FsError.corrupt("payload: extent past decoded data")
            }
            try output.write(contentsOf: Data(payload[cursor..<(cursor + length)]))
            cursor += length
        }
    }
}
