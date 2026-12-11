import Foundation

/// A file or directory that belongs in the guest's `/system` partition.
public struct SystemImageEntry: Sendable, Equatable {
    public var path: String
    public var mode: UInt32
    public var size: Int
    public var isDirectory: Bool
    public var isSymlink: Bool
    public var uid: UInt32
    public var gid: UInt32
    public var symlinkTarget: String?
    public var inlineData: Data?

    public init(path: String, mode: UInt32, size: Int, isDirectory: Bool, isSymlink: Bool,
                uid: UInt32 = 0, gid: UInt32 = 0,
                symlinkTarget: String? = nil, inlineData: Data? = nil) {
        self.path = path
        self.mode = mode
        self.size = size
        self.isDirectory = isDirectory
        self.isSymlink = isSymlink
        self.uid = uid
        self.gid = gid
        self.symlinkTarget = symlinkTarget
        self.inlineData = inlineData
    }
}

public enum SystemImageError: Error, LocalizedError {
    case noEntries
    case tooManyFiles(Int)
    case imageTooLarge
    case fileReadFailed(String)
    case fileTooLarge(String)

    public var errorDescription: String? {
        switch self {
        case .noEntries: return "The ROM has no system files to put in an image."
        case .tooManyFiles(let count): return "The ROM has \(count) system files; this image builder supports at most 8192."
        case .imageTooLarge: return "The generated system image is larger than the ext2 limit."
        case .fileReadFailed(let path): return "Could not read \(path) from the ROM."
        case .fileTooLarge(let path): return "\(path) is too large for the system image."
        }
    }
}

/// Writes a small ext2 filesystem that Linux mounts through ext4. Android
/// expects an ext4 system partition, but ext2 is sufficient for a read-only
/// /system and the bundled kernel has CONFIG_EXT4_USE_FOR_EXT2.
public enum SystemImageBuilder {
    private static let blockSize = 4096
    private static let inodeSize = 256
    private static let blocksPerGroup = 32768
    private static let inodesPerGroup = 4096
    private static let firstNormalInode: UInt32 = 11
    private static let maxFiles = 8192

    private final class Node {
        let name: String
        let path: String
        var entry: SystemImageEntry?
        var inode: UInt32 = 0
        var parent: Node?
        var children: [Node] = []
        var dataBlocks: [UInt32] = []
        var indirectBlocks: [UInt32] = []
        var blocksUsed: Int { dataBlocks.count + indirectBlocks.count }

        init(name: String, path: String, entry: SystemImageEntry?) {
            self.name = name
            self.path = path
            self.entry = entry
        }

        var isDirectory: Bool { entry?.isDirectory ?? true }
        var isSymlink: Bool { entry?.isSymlink ?? false }
        var mode: UInt32 { entry?.mode ?? 0o040755 }
        var size: Int { entry?.size ?? 0 }
        var uid: UInt32 { entry?.uid ?? 0 }
        var gid: UInt32 { entry?.gid ?? 0 }
    }

    public static func build(
        entries: [SystemImageEntry],
        read: (SystemImageEntry) throws -> Data,
        to destination: URL,
        minimumBytes: Int = 0
    ) throws {
        guard !entries.isEmpty || minimumBytes > 0 else { throw SystemImageError.noEntries }
        guard entries.count <= maxFiles else { throw SystemImageError.tooManyFiles(entries.count) }

        let root = Node(name: "", path: "", entry: nil)
        root.inode = 2
        var nodes: [Node] = [root]
        var byPath: [String: Node] = ["": root]

        func normalized(_ path: String) -> String {
            path.split(separator: "/").map(String.init).joined(separator: "/")
        }

        func ensureDirectory(_ path: String) -> Node {
            if let existing = byPath[path] { return existing }
            let parts = path.split(separator: "/").map(String.init)
            let parentPath = parts.dropLast().joined(separator: "/")
            let parent = ensureDirectory(parentPath)
            let node = Node(name: parts.last ?? "", path: path, entry: nil)
            node.parent = parent
            parent.children.append(node)
            nodes.append(node)
            byPath[path] = node
            return node
        }

        for entry in entries {
            let path = normalized(entry.path)
            guard !path.isEmpty else { continue }
            if entry.isDirectory {
                let node = ensureDirectory(path)
                if node.entry == nil { node.entry = entry }
                continue
            }
            let parent = ensureDirectory(path.split(separator: "/").dropLast().joined(separator: "/"))
            let node = Node(
                name: path.split(separator: "/").last.map(String.init) ?? path,
                path: path,
                entry: entry
            )
            node.parent = parent
            parent.children.append(node)
            nodes.append(node)
            byPath[path] = node
        }

        var nextInode = firstNormalInode
        for node in nodes.dropFirst() {
            node.inode = nextInode
            nextInode += 1
        }

        var estimatedBlocks = 64
        for node in nodes {
            if node.isDirectory {
                estimatedBlocks += 1
            } else if node.isSymlink {
                estimatedBlocks += node.size > 60 ? 1 : 0
            } else {
                estimatedBlocks += (node.size + blockSize - 1) / blockSize
            }
        }
        // Reserve room for indirect blocks, directory growth and group
        // metadata. The exact block count is only known after allocation.
        estimatedBlocks = estimatedBlocks * 5 / 4 + 256
        if minimumBytes > 0 {
            estimatedBlocks = max(estimatedBlocks, (minimumBytes + blockSize - 1) / blockSize)
        }

        var groups = 1
        var totalBlocks = 0
        while true {
            let metadata = groups * (4 + (inodesPerGroup * inodeSize + blockSize - 1) / blockSize)
            totalBlocks = estimatedBlocks + metadata
            let needed = max(1, (totalBlocks + blocksPerGroup - 1) / blocksPerGroup)
            if needed <= groups { break }
            groups = needed
        }
        let inodeGroups = max(1, (nodes.count + inodesPerGroup - 1) / inodesPerGroup)
        if inodeGroups > groups {
            groups = inodeGroups
            let metadata = groups * (4 + (inodesPerGroup * inodeSize + blockSize - 1) / blockSize)
            totalBlocks = estimatedBlocks + metadata
        }
        guard totalBlocks <= 0xFFFF_FFFF else { throw SystemImageError.imageTooLarge }

        var blockUsed = [Bool](repeating: false, count: totalBlocks)
        var inodeUsed = [Bool](repeating: false, count: groups * inodesPerGroup)

        func markBlock(_ block: Int) {
            if block >= 0, block < blockUsed.count { blockUsed[block] = true }
        }
        func markInode(_ inode: UInt32) {
            let index = Int(inode - 1)
            if index >= 0, index < inodeUsed.count { inodeUsed[index] = true }
        }

        var dataStarts = [Int](repeating: 0, count: groups)
        for group in 0..<groups {
            let start = group * blocksPerGroup
            let inodeTableStart = start + 4
            let dataStart = inodeTableStart + (inodesPerGroup * inodeSize + blockSize - 1) / blockSize
            dataStarts[group] = dataStart
            for block in start..<min(dataStart, totalBlocks) { markBlock(block) }
        }
        for inode in 1...10 { markInode(UInt32(inode)) }
        for node in nodes { markInode(node.inode) }

        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
        guard fm.createFile(atPath: destination.path, contents: nil) else {
            throw SystemImageError.imageTooLarge
        }
        let image = try FileHandle(forWritingTo: destination)
        try image.truncate(atOffset: UInt64(totalBlocks * blockSize))

        func write(_ data: Data, at offset: Int) throws {
            try image.seek(toOffset: UInt64(offset))
            try image.write(contentsOf: data)
        }

        func le32(_ value: UInt32) -> Data {
            var little = value.littleEndian
            return Data(bytes: &little, count: 4)
        }

        func writeBlock(_ words: [UInt32], at block: Int) throws {
            var data = Data(count: blockSize)
            for (index, word) in words.enumerated() where index * 4 + 4 <= blockSize {
                data.replaceSubrange(index * 4..<index * 4 + 4, with: le32(word))
            }
            try write(data, at: block * blockSize)
        }

        var nextBlock = dataStarts[0]
        var groupCursor = 0
        func allocateBlock() throws -> UInt32 {
            while groupCursor < groups {
                let end = min((groupCursor + 1) * blocksPerGroup, totalBlocks)
                if nextBlock < end {
                    let block = nextBlock
                    nextBlock += 1
                    markBlock(block)
                    return UInt32(block)
                }
                groupCursor += 1
                if groupCursor < groups { nextBlock = dataStarts[groupCursor] }
            }
            throw SystemImageError.imageTooLarge
        }

        func allocateBlocks(_ count: Int) throws -> [UInt32] {
            var result: [UInt32] = []
            result.reserveCapacity(count)
            for _ in 0..<count { result.append(try allocateBlock()) }
            return result
        }

        func buildPointers(for node: Node, data: [UInt32]) throws -> [UInt32] {
            var pointers = [UInt32](repeating: 0, count: 15)
            let direct = min(12, data.count)
            for index in 0..<direct { pointers[index] = data[index] }
            var offset = direct
            if offset < data.count {
                let count = min(1024, data.count - offset)
                let indirect = try allocateBlock()
                node.indirectBlocks.append(indirect)
                var block = [UInt32](repeating: 0, count: 1024)
                for index in 0..<count { block[index] = data[offset + index] }
                try writeBlock(block, at: Int(indirect))
                pointers[12] = indirect
                offset += count
            }
            if offset < data.count {
                let outer = try allocateBlock()
                node.indirectBlocks.append(outer)
                var outerPointers = [UInt32](repeating: 0, count: 1024)
                var outerIndex = 0
                while offset < data.count {
                    let inner = try allocateBlock()
                    node.indirectBlocks.append(inner)
                    var innerPointers = [UInt32](repeating: 0, count: 1024)
                    let count = min(1024, data.count - offset)
                    for index in 0..<count { innerPointers[index] = data[offset + index] }
                    try writeBlock(innerPointers, at: Int(inner))
                    outerPointers[outerIndex] = inner
                    outerIndex += 1
                    offset += count
                }
                try writeBlock(outerPointers, at: Int(outer))
                pointers[13] = outer
            }
            if offset < data.count { throw SystemImageError.fileTooLarge(node.path) }
            return pointers
        }

        // Allocate and write regular file data. Directories are handled after
        // all inode numbers are known.
        for node in nodes where !node.isDirectory {
            if node.isSymlink {
                var targetData = node.entry?.symlinkTarget.map { Data($0.utf8) } ?? node.entry?.inlineData
                if targetData == nil { targetData = try read(node.entry!) }
                let target = targetData ?? Data()
                if target.count > 60 {
                    node.dataBlocks = try allocateBlocks((target.count + blockSize - 1) / blockSize)
                    for (index, block) in node.dataBlocks.enumerated() {
                        let start = index * blockSize
                        let end = min(start + blockSize, target.count)
                        try write(target.subdata(in: start..<end), at: Int(block) * blockSize)
                    }
                }
            } else {
                let count = (node.size + blockSize - 1) / blockSize
                node.dataBlocks = try allocateBlocks(count)
                var contents = node.entry?.inlineData
                if contents == nil { contents = try read(node.entry!) }
                let data = contents ?? Data()
                guard data.count >= node.size else { throw SystemImageError.fileReadFailed(node.path) }
                for (index, block) in node.dataBlocks.enumerated() {
                    let start = index * blockSize
                    let end = min(start + blockSize, node.size)
                    if start >= end { break }
                    try write(data.subdata(in: start..<end), at: Int(block) * blockSize)
                }
            }
        }

        for node in nodes where node.isDirectory {
            var items: [(String, UInt32, UInt8)] = [
                (".", node.inode, 2),
                ("..", node.parent?.inode ?? node.inode, 2)
            ]
            for child in node.children.sorted(by: { $0.name < $1.name }) {
                items.append((child.name, child.inode, child.isDirectory ? 2 : (child.isSymlink ? 7 : 1)))
            }
            var blocks: [UInt32] = []
            var block = Data(count: blockSize)
            var offset = 0
            var previousOffset = -1
            func closePreviousRecord() {
                guard previousOffset >= 0, previousOffset < blockSize else { return }
                let tail = blockSize - previousOffset
                block[previousOffset + 4] = UInt8(tail & 0xFF)
                block[previousOffset + 5] = UInt8((tail >> 8) & 0xFF)
            }
            for item in items {
                let nameBytes = Array(item.0.utf8)
                let recordLength = (8 + nameBytes.count + 3) & ~3
                guard recordLength <= blockSize, 8 + nameBytes.count <= blockSize else {
                    throw SystemImageError.fileTooLarge(item.0)
                }
                if offset + recordLength > blockSize {
                    closePreviousRecord()
                    let blockNumber = try allocateBlock()
                    try write(block, at: Int(blockNumber) * blockSize)
                    blocks.append(blockNumber)
                    block = Data(count: blockSize)
                    offset = 0
                    previousOffset = -1
                }
                block.replaceSubrange(offset..<offset + 4, with: le32(item.1))
                block[offset + 4] = UInt8(recordLength & 0xFF)
                block[offset + 5] = UInt8((recordLength >> 8) & 0xFF)
                block[offset + 6] = UInt8(nameBytes.count)
                block[offset + 7] = item.2
                block.replaceSubrange(offset + 8..<offset + 8 + nameBytes.count, with: Data(nameBytes))
                previousOffset = offset
                offset += recordLength
            }
            closePreviousRecord()
            let blockNumber = try allocateBlock()
            try write(block, at: Int(blockNumber) * blockSize)
            blocks.append(blockNumber)
            node.dataBlocks = blocks
        }

        for node in nodes {
            var pointers = [UInt32](repeating: 0, count: 15)
            var symlinkTarget: Data?
            if node.isSymlink, let entry = node.entry {
                symlinkTarget = entry.symlinkTarget.map { Data($0.utf8) }
                    ?? entry.inlineData
                    ?? (try? read(entry))
            }
            if node.isSymlink, let target = symlinkTarget, target.count <= 60 {
                var padded = Data(count: 60)
                padded.replaceSubrange(0..<target.count, with: target)
                for index in 0..<15 { pointers[index] = padded.uint32(at: index * 4) }
            } else if !node.dataBlocks.isEmpty {
                pointers = try buildPointers(for: node, data: node.dataBlocks)
            }
            let linkCount: UInt16 = node.isDirectory
                ? UInt16(2 + node.children.filter(\.isDirectory).count)
                : 1
            let inodeData = makeInode(
                mode: node.mode,
                uid: node.uid,
                gid: node.gid,
                size: node.isDirectory ? UInt32(node.dataBlocks.count * blockSize) : UInt32(node.size),
                links: linkCount,
                blocks: UInt32(node.blocksUsed * (blockSize / 512)),
                pointers: pointers
            )
            let inodeIndex = Int(node.inode - 1)
            let group = inodeIndex / inodesPerGroup
            let indexInGroup = inodeIndex % inodesPerGroup
            let tableStart = group * blocksPerGroup + 4
            try write(inodeData, at: tableStart * blockSize + indexInGroup * inodeSize)
        }

        let freeBlocks = blockUsed.filter { !$0 }.count
        let freeInodes = inodeUsed.filter { !$0 }.count
        var superblock = Data(count: 1024)
        func put16(_ offset: Int, _ value: UInt16) {
            superblock[offset] = UInt8(value & 0xFF)
            superblock[offset + 1] = UInt8((value >> 8) & 0xFF)
        }
        func put32(_ offset: Int, _ value: UInt32) {
            superblock.replaceSubrange(offset..<offset + 4, with: le32(value))
        }
        put32(0, UInt32(groups * inodesPerGroup))
        put32(4, UInt32(totalBlocks))
        put32(8, 0)
        put32(12, UInt32(freeBlocks))
        put32(16, UInt32(freeInodes))
        put32(20, 0)
        put32(24, 2)
        put32(28, 2)
        put32(32, UInt32(blocksPerGroup))
        put32(36, UInt32(blocksPerGroup))
        put32(40, UInt32(inodesPerGroup))
        put32(44, 0)
        put32(48, UInt32(Date().timeIntervalSince1970))
        put16(52, 0)
        put16(54, 0xFFFF)
        put16(56, 0xEF53)
        put16(58, 1)
        put16(60, 1)
        put16(62, 0)
        put32(64, UInt32(Date().timeIntervalSince1970))
        put32(68, 0)
        put32(72, 0)
        put32(76, 1)
        put16(80, 0)
        put16(82, 0)
        put32(84, firstNormalInode)
        put16(88, UInt16(inodeSize))
        put16(90, 0)
        put32(92, 0)
        put32(96, 0x0000_0002)
        put32(100, 0)
        withUnsafeBytes(of: UUID().uuid) { raw in
            superblock.replaceSubrange(104..<120, with: Data(raw))
        }
        var volume = Data(count: 16)
        volume.replaceSubrange(0..<9, with: Data("AEMULATOR".utf8))
        superblock.replaceSubrange(120..<136, with: volume)

        var groupDescriptors = Data()
        for group in 0..<groups {
            let start = group * blocksPerGroup
            let groupEnd = min(start + blocksPerGroup, totalBlocks)
            let usedInGroup = (start..<groupEnd).filter { blockUsed[$0] }.count
            let free = (groupEnd - start) - usedInGroup
            let inodeStart = group * inodesPerGroup
            let inodeEnd = min(inodeStart + inodesPerGroup, inodeUsed.count)
            let usedInodes = (inodeStart..<inodeEnd).filter { inodeUsed[$0] }.count
            var descriptor = Data(count: 32)
            descriptor.replaceSubrange(0..<4, with: le32(UInt32(start + 2)))
            descriptor.replaceSubrange(4..<8, with: le32(UInt32(start + 3)))
            descriptor.replaceSubrange(8..<12, with: le32(UInt32(start + 4)))
            descriptor[12] = UInt8(free & 0xFF)
            descriptor[13] = UInt8((free >> 8) & 0xFF)
            let freeInGroup = inodesPerGroup - usedInodes
            descriptor[14] = UInt8(freeInGroup & 0xFF)
            descriptor[15] = UInt8((freeInGroup >> 8) & 0xFF)
            let usedDirs = nodes.filter { $0.isDirectory && Int($0.inode - 1) / inodesPerGroup == group }.count
            descriptor[16] = UInt8(usedDirs & 0xFF)
            descriptor[17] = UInt8((usedDirs >> 8) & 0xFF)
            groupDescriptors.append(descriptor)
        }

        try write(superblock, at: 1024)
        try write(groupDescriptors, at: blockSize)

        for group in 0..<groups {
            let start = group * blocksPerGroup
            var blockBitmap = Data(count: blockSize)
            for block in start..<min(start + blocksPerGroup, totalBlocks) where blockUsed[block] {
                let index = block - start
                blockBitmap[index / 8] |= UInt8(1 << (index % 8))
            }
            let validBlocks = min(blocksPerGroup, totalBlocks - start)
            for bit in validBlocks..<(blockSize * 8) {
                blockBitmap[bit / 8] |= UInt8(1 << (bit % 8))
            }
            var inodeBitmap = Data(count: blockSize)
            let inodeStart = group * inodesPerGroup
            for inode in inodeStart..<min(inodeStart + inodesPerGroup, inodeUsed.count) where inodeUsed[inode] {
                let index = inode - inodeStart
                inodeBitmap[index / 8] |= UInt8(1 << (index % 8))
            }
            let validInodes = min(inodesPerGroup, inodeUsed.count - inodeStart)
            for bit in validInodes..<(blockSize * 8) {
                inodeBitmap[bit / 8] |= UInt8(1 << (bit % 8))
            }
            try write(blockBitmap, at: (start + 2) * blockSize)
            try write(inodeBitmap, at: (start + 3) * blockSize)
            if group > 0 {
                var backup = superblock
                backup[20] = UInt8(group & 0xFF)
                backup[21] = UInt8((group >> 8) & 0xFF)
                try write(backup, at: start * blockSize + 1024)
                try write(groupDescriptors, at: (start + 1) * blockSize)
            }
        }

        try image.synchronize()
        try image.close()
    }

    private static func makeInode(
        mode: UInt32,
        uid: UInt32,
        gid: UInt32,
        size: UInt32,
        links: UInt16,
        blocks: UInt32,
        pointers: [UInt32]
    ) -> Data {
        var inode = Data(count: 256)
        func put16(_ offset: Int, _ value: UInt16) {
            inode[offset] = UInt8(value & 0xFF)
            inode[offset + 1] = UInt8((value >> 8) & 0xFF)
        }
        func put32(_ offset: Int, _ value: UInt32) {
            inode[offset] = UInt8(value & 0xFF)
            inode[offset + 1] = UInt8((value >> 8) & 0xFF)
            inode[offset + 2] = UInt8((value >> 16) & 0xFF)
            inode[offset + 3] = UInt8((value >> 24) & 0xFF)
        }
        put16(0, UInt16(mode & 0xFFFF))
        put16(2, UInt16(uid & 0xFFFF))
        put32(4, size)
        let now = UInt32(Date().timeIntervalSince1970)
        put32(8, now)
        put32(12, now)
        put32(16, now)
        put32(20, 0)
        put16(24, UInt16(gid & 0xFFFF))
        put16(26, links)
        put32(28, blocks)
        put32(32, 0)
        for (index, pointer) in pointers.enumerated() where index < 15 {
            put32(40 + index * 4, pointer)
        }
        return inode
    }
}

private extension Data {
    func uint32(at offset: Int) -> UInt32 {
        guard offset + 4 <= count else { return 0 }
        return UInt32(self[offset])
            | (UInt32(self[offset + 1]) << 8)
            | (UInt32(self[offset + 2]) << 16)
            | (UInt32(self[offset + 3]) << 24)
    }
}
