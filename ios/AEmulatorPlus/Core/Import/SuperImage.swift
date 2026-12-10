// super.img: Android dynamic partitions (Android 10+). The image carries a liblp metadata table
// describing logical partitions, each a list of physical extents.
import Foundation

final class SuperImage {
    struct Partition {
        let name: String
        let attributes: UInt32
        let extents: [(startSector: UInt64, sectors: UInt64, isZero: Bool)]
        var size: Int64 { Int64(extents.reduce(0) { $0 + $1.sectors } * 512) }
    }

    private let handle: FileHandle
    let partitions: [Partition]
    let logicalBlockSize: Int
    let metadataVersion: (major: Int, minor: Int)

    init(url: URL) throws {
        let file = try FileHandle(forReadingFrom: url)
        handle = file
        func read(at offset: UInt64, count: Int) throws -> [UInt8] {
            try file.seek(toOffset: offset)
            return [UInt8](try file.read(upToCount: count) ?? Data())
        }

        let geometry = try read(at: 4096, count: 52)
        guard geometry.u32(at: 0) == 0x616C_4472 else {
            throw FsError.corrupt("super.img: bad geometry magic")
        }
        let metadataMaxSize = Int(geometry.u32(at: 40))
        let slotCount = Int(geometry.u32(at: 44))
        logicalBlockSize = Int(geometry.u32(at: 48))
        guard metadataMaxSize > 0, metadataMaxSize < 64 << 20, slotCount > 0 else {
            throw FsError.corrupt("super.img: bad geometry")
        }

        let slotStart: UInt64 = 4096 + 4096 * 2
        let header = try read(at: slotStart, count: 256)
        guard header.u32(at: 0) == 0x414C_5030 else {
            throw FsError.corrupt("super.img: bad metadata magic")
        }
        metadataVersion = (Int(header.u16(at: 4)), Int(header.u16(at: 6)))
        let tablesSize = Int(header.u32(at: 44))

        func descriptor(_ offset: Int) -> (offset: Int, count: Int, entrySize: Int) {
            (Int(header.u32(at: offset)), Int(header.u32(at: offset + 4)),
             Int(header.u32(at: offset + 8)))
        }
        let partitionTable = descriptor(80)
        let extentTable = descriptor(92)
        let deviceTable = descriptor(116)

        let tables = try read(at: slotStart + 256, count: max(tablesSize, 0))
        _ = metadataMaxSize

        func entry(_ table: (offset: Int, count: Int, entrySize: Int), _ index: Int) -> [UInt8] {
            let start = table.offset - 256 + index * table.entrySize
            guard start >= 0, start + table.entrySize <= tables.count else { return [] }
            return Array(tables[start..<(start + table.entrySize)])
        }

        var parsed: [Partition] = []
        for index in 0..<partitionTable.count {
            let bytes = entry(partitionTable, index)
            guard bytes.count >= 52 else { break }
            let name = bytes.string(at: 0, length: 36)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
            let attributes = bytes.u32(at: 36)
            let firstExtent = Int(bytes.u32(at: 40))
            let extentCount = Int(bytes.u32(at: 44))
            var extents: [(UInt64, UInt64, Bool)] = []
            for extentIndex in firstExtent..<(firstExtent + extentCount) {
                let extent = entry(extentTable, extentIndex)
                guard extent.count >= 24 else { break }
                let sectors = extent.u64(at: 0)
                let targetType = extent.u32(at: 8)
                let targetData = extent.u64(at: 12)
                extents.append((targetData, sectors, targetType == 1))
            }
            parsed.append(Partition(name: name, attributes: attributes, extents: extents))
        }
        partitions = parsed
        _ = deviceTable
    }

    deinit { try? handle.close() }

    func extract(_ partition: Partition, to destination: URL, progress: ((Double) -> Void)? = nil) throws {
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        let total = Double(max(partition.extents.count, 1))
        for (index, extent) in partition.extents.enumerated() {
            let length = Int(extent.sectors) * 512
            if extent.isZero {
                let zeros = [UInt8](repeating: 0, count: min(length, 1 << 20))
                var remaining = length
                while remaining > 0 {
                    let count = min(remaining, zeros.count)
                    try output.write(contentsOf: Data(zeros[0..<count]))
                    remaining -= count
                }
                continue
            }
            try handle.seek(toOffset: extent.startSector * 512)
            var remaining = length
            while remaining > 0 {
                let chunk = try handle.read(upToCount: min(remaining, 4 << 20)) ?? Data()
                if chunk.isEmpty { break }
                try output.write(contentsOf: chunk)
                remaining -= chunk.count
            }
            progress?(Double(index + 1) / total)
        }
    }
}
