// Writes a mountable ext2/3/4 image (block maps, filetype, sparse superblocks) from a directory tree.
// The layout matches what e2fsprogs produces closely enough for the Android ext4 driver; the image is
// written sparsely, so a 2 GB system image with 600 MB of files takes 600 MB on disk.
import Foundation

private struct OutInode {
    var number: UInt32
    var mode: UInt16
    var size: Int
    var blocks: [Int] = []
    var linkTarget: String? = nil
    var parent: UInt32 = 2
    var allocated: Int = 0
}

final class Ext4Builder {
    let blockSize = 4096
    let inodesPerGroup = 2048
    let inodeSize = 128
    private let blocksPerGroup = 8 * 4096
    private let uuid: [UInt8]
    private var pending: [Int: Data] = [:]

    init() {
        var generator = SystemRandomNumberGenerator()
        uuid = (0..<16).map { _ in UInt8.random(in: 0...255, using: &generator) }
    }

    @discardableResult
    func build(source: URL, destination: URL, volumeName: String = "system", extraDirs: [String] = []) throws -> Int64 {
        var nodes: [UInt32: OutInode] = [:]
        var dirs: [UInt32: [(name: String, inode: UInt32, type: UInt8)]] = [:]
        var fileData: [UInt32: Data] = [:]
        for number in 1...10 { nodes[UInt32(number)] = OutInode(number: UInt32(number), mode: 0, size: 0) }
        nodes[2] = OutInode(number: 2, mode: 0x41ED, size: 0)
        nodes[11] = OutInode(number: 11, mode: 0x41ED, size: 0, parent: 2)
        dirs[2] = [("lost+found", 11, 2)]
        dirs[11] = []
        var nextInode: UInt32 = 12

        func addDirectory(_ url: URL, parent: UInt32) throws {
            let entries = (try? FileManager.default.contentsOfDirectory(
                at: url, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles])) ?? []
            for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let name = entry.lastPathComponent
                let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                let number = nextInode
                nextInode += 1
                if values?.isSymbolicLink == true {
                    let target = (try? FileManager.default.destinationOfSymbolicLink(atPath: entry.path)) ?? ""
                    nodes[number] = OutInode(number: number, mode: 0xA1FF, size: target.utf8.count,
                                             linkTarget: target, parent: parent)
                    dirs[parent]?.append((name, number, 7))
                } else if values?.isDirectory == true {
                    nodes[number] = OutInode(number: number, mode: 0x41ED, size: 0, parent: parent)
                    dirs[number] = []
                    dirs[parent]?.append((name, number, 2))
                    try addDirectory(entry, parent: number)
                } else {
                    let data = (try? Data(contentsOf: entry, options: .mappedIfSafe)) ?? Data()
                    nodes[number] = OutInode(number: number, mode: 0x81A4, size: data.count, parent: parent)
                    fileData[number] = data
                    dirs[parent]?.append((name, number, 1))
                }
            }
        }
        try addDirectory(source, parent: 2)
        for dir in extraDirs {
            let number = nextInode
            nextInode += 1
            nodes[number] = OutInode(number: number, mode: 0x41ED, size: 0, parent: 2)
            dirs[number] = []
            dirs[2]?.append((dir, number, 2))
        }

        func indirectBlocks(for count: Int) -> Int {
            guard count > 12 else { return 0 }
            let per = blockSize / 4
            var extra = (count - 12 + per - 1) / per
            if count > 12 + per {
                let rest = count - 12 - per
                extra += (rest + per - 1) / per
                extra += (rest + per * per - 1) / (per * per)
            }
            return extra
        }

        var dataBlocks = 0
        for (_, data) in fileData {
            let count = (data.count + blockSize - 1) / blockSize
            dataBlocks += count + indirectBlocks(for: count)
        }
        for (_, entries) in dirs {
            var bytes = 16
            for entry in entries { bytes += 8 + ((entry.name.utf8.count + 3) & ~3) }
            dataBlocks += max(1, (bytes + blockSize - 1) / blockSize)
        }

        let inodeTableBlocks = (inodesPerGroup * inodeSize + blockSize - 1) / blockSize
        // A group carries one inode table of `inodesPerGroup` entries, so the group count has to
        // satisfy the file count as well as the data size — an image with more files than inodes
        // would otherwise be built with an inode table that cannot describe them.
        var groups = 1
        while groups < 65_536 {
            let gdt = (groups * 32 + blockSize - 1) / blockSize
            let meta = 1 + gdt + 2 + inodeTableBlocks
            let dataFits = groups * (blocksPerGroup - meta) >= dataBlocks + 16
            let inodesFit = Int(nextInode) <= groups * inodesPerGroup
            if dataFits && inodesFit { break }
            groups += 1
        }
        let gdtBlocks = (groups * 32 + blockSize - 1) / blockSize
        let perGroupMeta = 1 + gdtBlocks + 2 + inodeTableBlocks
        var totalBlocks = groups * blocksPerGroup
        if totalBlocks < 4096 { totalBlocks = 4096 }
        guard Int(nextInode) <= groups * inodesPerGroup else {
            throw ImportError.io("too many files for the image")
        }

        var metadata: [(start: Int, count: Int)] = []
        var inodeTables: [Int] = []
        for g in 0..<groups {
            let base = g * blocksPerGroup
            metadata.append((base, perGroupMeta))
            inodeTables.append(base + 1 + gdtBlocks + 2)
        }

        var cursor = 0
        func nextFreeBlock() -> Int {
            while cursor < totalBlocks {
                if let range = metadata.first(where: { cursor >= $0.start && cursor < $0.start + $0.count }) {
                    cursor = range.start + range.count
                    continue
                }
                let block = cursor
                cursor += 1
                return block
            }
            return -1
        }

        for number in nodes.keys.sorted() {
            guard var node = nodes[number] else { continue }
            if let target = node.linkTarget, target.utf8.count < 60 {
                node.size = target.utf8.count
                nodes[number] = node
                continue
            }
            if node.mode & 0xF000 == 0x8000 || node.linkTarget != nil {
                let data = fileData[number] ?? Data()
                let count = (data.count + blockSize - 1) / blockSize
                var dataBlocksList: [Int] = []
                for i in 0..<count {
                    let start = i * blockSize
                    let end = min(start + blockSize, data.count)
                    var chunk = data.subdata(in: start..<end)
                    if chunk.count < blockSize { chunk.append(Data(count: blockSize - chunk.count)) }
                    let block = nextFreeBlock()
                    guard block >= 0 else { throw ImportError.io("image is too small") }
                    dataBlocksList.append(block)
                    pending[block] = chunk
                }
                var table: [Int] = Array(dataBlocksList.prefix(12))
                var allocated = dataBlocksList.count
                let per = blockSize / 4
                if count > 12 {
                    let singleBlock = nextFreeBlock()
                    guard singleBlock >= 0 else { throw ImportError.io("image is too small") }
                    var single = Data(count: blockSize)
                    for j in 0..<min(count - 12, per) {
                        single.replaceSubrange(j * 4..<(j * 4 + 4), with: le32(UInt32(dataBlocksList[12 + j])))
                    }
                    pending[singleBlock] = single
                    table.append(singleBlock)
                    allocated += 1
                    if count > 12 + per {
                        let rest = count - 12 - per
                        let doubleCount = (rest + per - 1) / per
                        let doubleBlock = nextFreeBlock()
                        guard doubleBlock >= 0 else { throw ImportError.io("image is too small") }
                        var double = Data(count: blockSize)
                        for i in 0..<doubleCount {
                            var leaf = Data(count: blockSize)
                            for j in 0..<per {
                                let idx = 12 + per + i * per + j
                                if idx < dataBlocksList.count {
                                    leaf.replaceSubrange(j * 4..<(j * 4 + 4), with: le32(UInt32(dataBlocksList[idx])))
                                }
                            }
                            let leafBlock = nextFreeBlock()
                            guard leafBlock >= 0 else { throw ImportError.io("image is too small") }
                            pending[leafBlock] = leaf
                            double.replaceSubrange(i * 4..<(i * 4 + 4), with: le32(UInt32(leafBlock)))
                            allocated += 1
                        }
                        pending[doubleBlock] = double
                        table.append(doubleBlock)
                        allocated += 1
                    }
                }
                node.blocks = table
                node.allocated = allocated
                nodes[number] = node
            } else if node.mode & 0xF000 == 0x4000 {
                let packed = packDirectory(dirs[number] ?? [], inode: number, parent: node.parent)
                var blocks: [Int] = []
                for chunk in packed {
                    let block = nextFreeBlock()
                    guard block >= 0 else { throw ImportError.io("image is too small") }
                    blocks.append(block)
                    pending[block] = chunk
                }
                node.blocks = blocks
                node.allocated = blocks.count
                node.size = blocks.count * blockSize
                nodes[number] = node
            }
        }

        let usedBlocks = Set(pending.keys)
        var groupFreeBlocks = [Int](repeating: 0, count: groups)
        var groupFreeInodes = [Int](repeating: 0, count: groups)
        for g in 0..<groups {
            let base = g * blocksPerGroup
            var used = perGroupMeta
            for b in base..<(base + blocksPerGroup) where usedBlocks.contains(b) { used += 1 }
            groupFreeBlocks[g] = max(0, blocksPerGroup - used)
            groupFreeInodes[g] = inodesPerGroup
        }
        for number in nodes.keys {
            let g = (Int(number) - 1) / inodesPerGroup
            if g < groups { groupFreeInodes[g] -= 1 }
        }

        guard let writer = ImageWriter(url: destination) else { throw ImportError.io("cannot create \(destination.path)") }

        func put32(_ data: inout Data, _ offset: Int, _ value: UInt32) {
            data.replaceSubrange(offset..<(offset + 4), with: le32(value))
        }
        func put16(_ data: inout Data, _ offset: Int, _ value: UInt16) {
            data.replaceSubrange(offset..<(offset + 2), with: le16(value))
        }

        var sb = Data(count: 1024)
        put32(&sb, 0x00, UInt32(groups * inodesPerGroup))
        put32(&sb, 0x04, UInt32(totalBlocks))
        put32(&sb, 0x08, 0)
        put32(&sb, 0x0C, UInt32(groupFreeBlocks.reduce(0, +)))
        put32(&sb, 0x10, UInt32(groupFreeInodes.reduce(0, +)))
        put32(&sb, 0x14, 0)
        put32(&sb, 0x18, 2)
        put32(&sb, 0x1C, 2)
        put32(&sb, 0x20, UInt32(blocksPerGroup))
        put32(&sb, 0x24, UInt32(blocksPerGroup))
        put32(&sb, 0x28, UInt32(inodesPerGroup))
        let now = UInt32(Date().timeIntervalSince1970)
        put32(&sb, 0x2C, 0)
        put32(&sb, 0x30, now)
        put16(&sb, 0x34, 0)
        put16(&sb, 0x36, 0xFFFF)
        put16(&sb, 0x38, 0xEF53)
        put16(&sb, 0x3A, 1)
        put16(&sb, 0x3C, 1)
        put16(&sb, 0x3E, 0)
        put32(&sb, 0x40, now)
        put32(&sb, 0x44, 0)
        put32(&sb, 0x48, 0)
        put32(&sb, 0x4C, 1)
        put16(&sb, 0x50, 0)
        put16(&sb, 0x52, 0)
        put32(&sb, 0x54, 11)
        put16(&sb, 0x58, UInt16(inodeSize))
        put16(&sb, 0x5A, 0)
        put32(&sb, 0x5C, 0x0003) // SPARSE_SUPER | DIR_PREALLOC
        put32(&sb, 0x60, 0x0002) // FILETYPE
        put32(&sb, 0x64, 0)
        sb.replaceSubrange(0x68..<0x78, with: uuid)
        let nameBytes = Array(volumeName.utf8.prefix(15))
        sb.replaceSubrange(0x78..<(0x78 + nameBytes.count), with: nameBytes)
        put32(&sb, 0xEC, 0x0000_0001)
        sb.replaceSubrange(0xFC..<(0xFC + 1), with: [1])
        try writer.write(Data(count: 1024), at: 0)
        try writer.write(sb, at: 1024)
        try writer.write(Data(count: blockSize - 2048), at: 2048)

        var gdt = Data()
        for g in 0..<groups {
            let base = g * blocksPerGroup
            let blockBitmap = base + 1 + gdtBlocks
            gdt.append(le32(UInt32(blockBitmap)))
            gdt.append(le32(UInt32(blockBitmap + 1)))
            gdt.append(le32(UInt32(inodeTables[g])))
            gdt.append(le16(UInt16(max(0, groupFreeBlocks[g]))))
            gdt.append(le16(UInt16(max(0, groupFreeInodes[g]))))
            gdt.append(le16(0))
            gdt.append(le16(0))
            gdt.append(le32(0))
            gdt.append(Data(count: 12))
        }
        gdt.append(Data(count: max(0, gdtBlocks * blockSize - gdt.count)))
        try writer.write(gdt, at: Int64(blockSize))

        func hasSuper(_ group: Int) -> Bool {
            if group == 0 || group == 1 { return true }
            func power(_ base: Int) -> Bool {
                var value = base
                while value < group { value *= base }
                return value == group
            }
            return power(3) || power(5) || power(7)
        }

        for g in 0..<groups {
            let base = g * blocksPerGroup
            if g > 0 && hasSuper(g) {
                try writer.write(sb, at: Int64(base * blockSize))
                try writer.write(gdt, at: Int64((base + 1) * blockSize))
            }
            var blockBitmap = Data(count: blockSize)
            for i in 0..<blocksPerGroup {
                let block = base + i
                let inMeta = metadata.contains { block >= $0.start && block < $0.start + $0.count }
                if inMeta || usedBlocks.contains(block) {
                    blockBitmap[i / 8] |= UInt8(1 << (i % 8))
                }
            }
            try writer.write(blockBitmap, at: Int64((base + 1 + gdtBlocks) * blockSize))

            var inodeBitmap = Data(count: blockSize)
            for i in 0..<inodesPerGroup {
                if nodes[UInt32(g * inodesPerGroup + i + 1)] != nil {
                    inodeBitmap[i / 8] |= UInt8(1 << (i % 8))
                }
            }
            try writer.write(inodeBitmap, at: Int64((base + 2 + gdtBlocks) * blockSize))

            var table = Data(count: inodeTableBlocks * blockSize)
            for i in 0..<inodesPerGroup {
                guard let node = nodes[UInt32(g * inodesPerGroup + i + 1)] else { continue }
                table.replaceSubrange(i * inodeSize..<(i * inodeSize + inodeSize), with: encodeInode(node))
            }
            try writer.write(table, at: Int64(inodeTables[g] * blockSize))
        }

        for (block, data) in pending.sorted(by: { $0.key < $1.key }) {
            try writer.write(data, at: Int64(block * blockSize))
        }
        // The superblock declares the whole partition, so the file has to reach the end of it or a
        // reader that trusts `s_blocks_count` (and the carving check) sees a truncated image.
        try writer.truncate(to: Int64(totalBlocks) * Int64(blockSize))
        try writer.finish()
        return Int64(totalBlocks) * Int64(blockSize)
    }

    private func encodeInode(_ node: OutInode) -> Data {
        var data = Data(count: inodeSize)
        func put16(_ offset: Int, _ value: UInt16) {
            data.replaceSubrange(offset..<(offset + 2), with: le16(value))
        }
        func put32(_ offset: Int, _ value: UInt32) {
            data.replaceSubrange(offset..<(offset + 4), with: le32(value))
        }
        let now = UInt32(Date().timeIntervalSince1970)
        put16(0x00, node.mode)
        put16(0x02, 0)
        put32(0x04, UInt32(truncatingIfNeeded: node.size))
        put32(0x08, now)
        put32(0x0C, now)
        put32(0x10, now)
        put32(0x14, 0)
        put16(0x18, 0)
        put16(0x1A, node.mode & 0xF000 == 0x4000 ? 2 : 1)
        put32(0x1C, UInt32(max(node.allocated, node.blocks.count) * (blockSize / 512)))
        put32(0x20, 0)
        put32(0x24, 0)
        if let target = node.linkTarget, target.utf8.count < 60 {
            let bytes = Array(target.utf8.prefix(60))
            data.replaceSubrange(0x28..<(0x28 + bytes.count), with: bytes)
        } else {
            for (i, block) in node.blocks.prefix(15).enumerated() {
                put32(0x28 + i * 4, UInt32(block))
            }
        }
        return data
    }

    private func packDirectory(_ entries: [(name: String, inode: UInt32, type: UInt8)],
                               inode: UInt32, parent: UInt32) -> [Data] {
        var all: [(name: String, inode: UInt32, type: UInt8)] = [(".", inode, 2), ("..", parent, 2)]
        all.append(contentsOf: entries.sorted { $0.name < $1.name })
        var blocks: [Data] = []
        var current: [(name: String, inode: UInt32, type: UInt8)] = []
        var used = 0
        for entry in all {
            let need = 8 + ((entry.name.utf8.count + 3) & ~3)
            if used + need > blockSize && !current.isEmpty {
                blocks.append(renderDirBlock(current))
                current = []
                used = 0
            }
            current.append(entry)
            used += need
        }
        if !current.isEmpty { blocks.append(renderDirBlock(current)) }
        return blocks
    }

    private func renderDirBlock(_ entries: [(name: String, inode: UInt32, type: UInt8)]) -> Data {
        var data = Data()
        for (index, entry) in entries.enumerated() {
            let nameBytes = Array(entry.name.utf8)
            let base = 8 + ((nameBytes.count + 3) & ~3)
            let recLen = index == entries.count - 1 ? blockSize - data.count : base
            data.append(le32(entry.inode))
            data.append(le16(UInt16(recLen)))
            data.append(UInt8(nameBytes.count))
            data.append(entry.type)
            data.append(contentsOf: nameBytes)
            let pad = recLen - 8 - nameBytes.count
            if pad > 0 { data.append(Data(count: pad)) }
        }
        if data.count < blockSize { data.append(Data(count: blockSize - data.count)) }
        return data
    }
}

func le16(_ value: UInt16) -> Data {
    Data([UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF)])
}

func le32(_ value: UInt32) -> Data {
    Data([UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF),
          UInt8((value >> 16) & 0xFF), UInt8((value >> 24) & 0xFF)])
}

func le64(_ value: UInt64) -> Data {
    var data = Data()
    for i in 0..<8 { data.append(UInt8((value >> (8 * UInt64(i))) & 0xFF)) }
    return data
}
