// ext2/ext4 images: a reader (build.prop, file listing) and a writer that turns an unpacked
// firmware tree into a mountable system image. The writer emits the classic block-map layout
// (no extents, no journal) which every Android ext4 driver can mount, and it is sparse on disk.
import Foundation

enum ImportError: LocalizedError {
    case unsupported(String)
    case corrupt(String)
    case io(String)

    var errorDescription: String? {
        switch self {
        case .unsupported(let text): return "Unsupported firmware: \(text)"
        case .corrupt(let text): return "Damaged firmware: \(text)"
        case .io(let text): return "Storage error: \(text)"
        }
    }
}

// MARK: - Superblock

struct Ext4Superblock {
    var blockSize: Int
    var blocksCount: Int
    var inodesCount: Int
    var blocksPerGroup: Int
    var inodesPerGroup: Int
    var inodeSize: Int
    var firstDataBlock: Int
    var descSize: Int
    var featureIncompat: UInt32
    var volumeName: String?

    static func parse(_ data: Data) -> Ext4Superblock? {
        guard data.count >= 2048, data.u16(at: 1024 + 0x38) == 0xEF53 else { return nil }
        let logBlock = Int(data.u32(at: 1024 + 0x18))
        let blockSize = 1024 << logBlock
        let incompat = data.u32(at: 1024 + 0x60)
        let inodeSize = data.u16(at: 1024 + 0x58)
        let descSize = data.u16(at: 1024 + 0xFE)
        let name = data.string(at: 1024 + 0x78, length: 16).replacingOccurrences(of: "\0", with: "")
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        _ = trimmedName
        return Ext4Superblock(
            blockSize: blockSize,
            blocksCount: Int(data.u32(at: 1024 + 0x04)),
            inodesCount: Int(data.u32(at: 1024 + 0x00)),
            blocksPerGroup: Int(data.u32(at: 1024 + 0x20)),
            inodesPerGroup: Int(data.u32(at: 1024 + 0x28)),
            inodeSize: inodeSize == 0 ? 128 : Int(inodeSize),
            firstDataBlock: Int(data.u32(at: 1024 + 0x14)),
            descSize: descSize == 0 ? 32 : Int(descSize),
            featureIncompat: incompat,
            volumeName: trimmedName.isEmpty ? nil : trimmedName
        )
    }
}

struct Ext4DirEntry {
    let name: String
    let inode: UInt32
    let fileType: UInt8
}

// MARK: - Reader

final class Ext4Reader {
    let url: URL
    let sb: Ext4Superblock
    private let handle: FileHandle

    init?(url: URL) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        self.url = url
        self.handle = handle
        guard let head = try? handle.read(upToCount: 2048),
              let sb = Ext4Superblock.parse(head) else { return nil }
        self.sb = sb
    }

    deinit { try? handle.close() }

    private func read(offset: Int64, count: Int) -> Data {
        guard count > 0 else { return Data() }
        try? handle.seek(toOffset: UInt64(offset))
        return (try? handle.read(upToCount: count)) ?? Data()
    }

    func readBlock(_ block: Int) -> Data {
        read(offset: Int64(block) * Int64(sb.blockSize), count: sb.blockSize)
    }

    private func groupDescriptor(_ group: Int) -> (inodeTable: Int, flags: UInt16) {
        let tableBlock = sb.firstDataBlock + 1
        let offset = Int64(tableBlock) * Int64(sb.blockSize) + Int64(group * sb.descSize)
        let data = read(offset: offset, count: sb.descSize)
        let inodeTable = Int(data.u32(at: 0x08))
        let flags = data.u16(at: 0x12)
        return (inodeTable, flags)
    }

    func inode(_ number: UInt32) -> Data {
        guard number > 0 else { return Data() }
        let group = (Int(number) - 1) / sb.inodesPerGroup
        let index = (Int(number) - 1) % sb.inodesPerGroup
        let (table, _) = groupDescriptor(group)
        let offset = Int64(table) * Int64(sb.blockSize) + Int64(index * sb.inodeSize)
        return read(offset: offset, count: sb.inodeSize)
    }

    private func inodeBlocks(_ inode: Data) -> [Int] {
        let flags = inode.u32(at: 0x20)
        if flags & 0x0008_0000 != 0 { // EXT4_EXTENTS_FL
            return extentBlocks(inode)
        }
        var blocks: [Int] = []
        let size = Int64(inode.u32(at: 0x04)) | (Int64(inode.u32(at: 0x6C)) << 32)
        let needed = Int((size + Int64(sb.blockSize) - 1) / Int64(sb.blockSize))
        for i in 0..<12 where i < needed {
            blocks.append(Int(inode.u32(at: 0x28 + i * 4)))
        }
        func appendIndirect(_ block: Int, limit: Int) {
            guard block != 0 else { return }
            let data = readBlock(block)
            for i in 0..<(sb.blockSize / 4) where blocks.count < limit {
                let child = Int(data.u32(at: i * 4))
                if child != 0 { blocks.append(child) }
            }
        }
        if needed > 12 {
            appendIndirect(Int(inode.u32(at: 0x28 + 48)), limit: min(needed, 12 + sb.blockSize / 4))
        }
        if needed > 12 + sb.blockSize / 4 {
            let doubleIndirect = Int(inode.u32(at: 0x28 + 52))
            if doubleIndirect != 0 {
                let data = readBlock(doubleIndirect)
                for i in 0..<(sb.blockSize / 4) where blocks.count < needed {
                    appendIndirect(Int(data.u32(at: i * 4)), limit: needed)
                }
            }
        }
        if blocks.count > needed { blocks.removeLast(blocks.count - needed) }
        return blocks
    }

    private func extentBlocks(_ inode: Data) -> [Int] {
        var blocks: [Int] = []
        func walk(_ node: Data, depth: Int) {
            let entries = Int(node.u16(at: 2))
            let isIndex = node.u16(at: 6) > 0
            if isIndex {
                for i in 0..<min(entries, 4) {
                    let offset = 12 + i * 12
                    let leaf = Int(node.u32(at: offset + 4))
                    let leafHigh = Int(node.u16(at: offset + 8))
                    let child = leaf | (leafHigh << 32)
                    if child != 0 { walk(readBlock(child), depth: depth + 1) }
                }
            } else {
                for i in 0..<min(entries, 4) {
                    let offset = 12 + i * 12
                    let length = Int(node.u16(at: offset + 4))
                    let start = Int(node.u16(at: offset + 6)) << 32 | Int(node.u32(at: offset + 8))
                    guard length > 0 else { continue }
                    let count = length > 32768 ? length - 32768 : length
                    for j in 0..<count { blocks.append(start + j) }
                }
            }
        }
        let header = inode.subdata(in: 0x28..<(0x28 + 12))
        let root = header + inode.subdata(in: 0x28..<(0x28 + 48)).dropFirst(12)
        walk(root, depth: 0)
        return blocks
    }

    func readFile(_ inodeNumber: UInt32, limit: Int = 16 << 20) -> Data? {
        let node = inode(inodeNumber)
        guard !node.isEmpty else { return nil }
        let mode = node.u16(at: 0)
        guard mode & 0xF000 == 0x8000 || mode & 0xF000 == 0xA000 else { return nil }
        let size = Int(node.u32(at: 0x04)) | (Int(node.u32(at: 0x6C)) << 32)
        if mode & 0xF000 == 0xA000 && size < 60 { // fast symlink
            return node.subdata(in: 0x28..<(0x28 + min(size, 60)))
        }
        var out = Data()
        for block in inodeBlocks(node) {
            if out.count >= min(size, limit) { break }
            out.append(readBlock(block))
        }
        return out.prefix(min(size, limit))
    }

    func list(_ inodeNumber: UInt32) -> [Ext4DirEntry] {
        let node = inode(inodeNumber)
        guard !node.isEmpty, node.u16(at: 0) & 0xF000 == 0x4000 else { return [] }
        var entries: [Ext4DirEntry] = []
        for block in inodeBlocks(node) {
            let data = readBlock(block)
            var offset = 0
            while offset + 8 <= data.count {
                let child = data.u32(at: offset)
                let recLen = Int(data.u16(at: offset + 4))
                let nameLen = Int(data[offset + 6])
                let type = data.count > offset + 8 ? data[offset + 7] : 0
                if recLen < 8 { break }
                if child != 0, nameLen > 0, offset + 8 + nameLen <= data.count {
                    let name = data.string(at: offset + 8, length: nameLen)
                    if name != "." && name != ".." {
                        entries.append(Ext4DirEntry(name: name, inode: child, fileType: type))
                    }
                }
                offset += recLen
            }
        }
        return entries
    }

    /// Resolves a path such as "/system/build.prop" (leading slash optional).
    func inodeForPath(_ path: String) -> UInt32? {
        let parts = path.split(separator: "/").map(String.init)
        var current: UInt32 = 2
        for part in parts {
            guard let entry = list(current).first(where: { $0.name == part }) else { return nil }
            current = entry.inode
        }
        return current
    }

    func readFile(path: String) -> Data? {
        guard let inode = inodeForPath(path) else { return nil }
        return readFile(inode)
    }
}

