// SquashFS 4 reader (system.sfs, recovery ramdisks, vendor images). Supports gzip, xz and lz4
// compression, which covers the images Android firmware ships.
import Foundation

final class SquashfsReader: ReadableFileSystem {
    private struct Superblock {
        var inodeCount: UInt32 = 0
        var blockSize: Int = 131072
        var fragmentCount: UInt32 = 0
        var compression: UInt16 = 1
        var rootInode: UInt64 = 0
        var bytesUsed: UInt64 = 0
        var inodeTableStart: UInt64 = 0
        var directoryTableStart: UInt64 = 0
        var fragmentTableStart: UInt64 = 0
    }

    private struct Inode {
        var type: UInt16 = 0
        var mode: UInt16 = 0
        var mtime: UInt32 = 0
        var number: UInt32 = 0
        var startBlock: UInt64 = 0
        var fileSize: UInt64 = 0
        var fragment: UInt32 = 0xFFFF_FFFF
        var fragmentOffset: UInt32 = 0
        var blockSizes: [UInt32] = []
        var dirStartBlock: UInt32 = 0
        var dirOffset: UInt16 = 0
        var dirSize: UInt32 = 0
    }

    private let handle: FileHandle
    private let sb: Superblock
    private var blockCache: [UInt64: (data: [UInt8], raw: Int)] = [:]
    private var fragmentCache: [UInt32: (start: UInt64, size: UInt32)] = [:]
    private var inodeCache: [UInt64: Inode] = [:]

    let kind = "squashfs"
    var label: String? { nil }
    var byteCount: Int64 { Int64(sb.bytesUsed) }

    init?(_ url: URL) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        guard let head = try? handle.read(upToCount: 96), head.count >= 96 else { return nil }
        guard head.matches([0x68, 0x73, 0x71, 0x73]) else { return nil }
        var superblock = Superblock()
        superblock.inodeCount = head.u32(at: 4)
        superblock.blockSize = Int(head.u32(at: 12))
        superblock.fragmentCount = head.u32(at: 16)
        superblock.compression = head.u16(at: 20)
        superblock.rootInode = head.u64(at: 32)
        superblock.bytesUsed = head.u64(at: 40)
        superblock.inodeTableStart = head.u64(at: 64)
        superblock.directoryTableStart = head.u64(at: 72)
        superblock.fragmentTableStart = head.u64(at: 80)
        self.handle = handle
        self.sb = superblock
    }

    deinit { try? handle.close() }

    // MARK: raw access

    private func read(at offset: UInt64, count: Int) -> [UInt8] {
        guard count > 0 else { return [] }
        try? handle.seek(toOffset: offset)
        let data = (try? handle.read(upToCount: count)) ?? Data()
        return [UInt8](data)
    }

    private func decompress(_ data: [UInt8], expected: Int) throws -> [UInt8] {
        switch sb.compression {
        case 1:
            var out = [UInt8](repeating: 0, count: max(expected, 1))
            var outLength = uLongf(out.count)
            let status = data.withUnsafeBufferPointer { input in
                out.withUnsafeMutableBufferPointer { output in
                    uncompress(output.baseAddress, &outLength, input.baseAddress, uLong(data.count))
                }
            }
            guard status == Z_OK else { throw FsError.corrupt("squashfs gzip block") }
            return Array(out[0..<Int(outLength)])
        case 3:
            return try Lzo.decompress(data, expected: expected)
        case 4:
            return try Xz.decompress(data)
        case 5:
            var out = [UInt8]()
            out.reserveCapacity(expected)
            try Lz4.decodeBlock(data[...], into: &out, expected: 0)
            return out
        case 6:
            throw FsError.unsupported("squashfs zstd image; repack with "
                + "`unsquashfs` + `mksquashfs -comp gzip` (Android images use gzip, xz or lz4)")
        default:
            throw FsError.unsupported("squashfs compression \(sb.compression)")
        }
    }

    /// A metadata block: two-byte header, bit 15 set when the block is stored uncompressed.
    private func metadataBlock(at offset: UInt64) throws -> (data: [UInt8], raw: Int) {
        if let cached = blockCache[offset] { return cached }
        let header = read(at: offset, count: 2)
        guard header.count == 2 else { throw FsError.corrupt("metadata header") }
        let word = UInt16(header[0]) | (UInt16(header[1]) << 8)
        let stored = (word & 0x8000) != 0
        // mksquashfs stores the on-disk length in the low 15 bits, not length - 1.
        let size = Int(word & 0x7FFF)
        let raw = read(at: offset + 2, count: size)
        guard raw.count == size else { throw FsError.corrupt("metadata block") }
        guard size > 0 else { throw FsError.corrupt("empty metadata block") }
        let data = stored ? raw : try decompress(raw, expected: 8192)
        if blockCache.count > 256 { blockCache.removeAll(keepingCapacity: true) }
        let result = (data: data, raw: size + 2)
        blockCache[offset] = result
        return result
    }

    private func metadataStream(start: UInt64, offset: Int, length: Int,
                                end: UInt64 = UInt64.max) throws -> [UInt8] {
        var result: [UInt8] = []
        var blockOffset = start
        var inner = offset
        while result.count < length && blockOffset + 2 <= end {
            let block = try metadataBlock(at: blockOffset)
            if inner < block.data.count {
                result.append(contentsOf: block.data[inner...])
            }
            blockOffset += UInt64(block.raw)
            inner = 0
            if block.data.isEmpty { break }
        }
        return Array(result.prefix(length))
    }

    // MARK: inodes

    private var inodeTableEnd: UInt64 {
        [sb.directoryTableStart, sb.fragmentTableStart]
            .filter { $0 > sb.inodeTableStart }
            .min() ?? sb.bytesUsed
    }

    private func inodeBytes(at reference: UInt64, length: Int) throws -> [UInt8] {
        let blockOffset = Int(reference >> 16)
        let innerOffset = Int(reference & 0xFFFF)
        let start = sb.inodeTableStart + UInt64(blockOffset)
        let available = max(Int(inodeTableEnd - start), 0)
        return try metadataStream(start: start, offset: innerOffset,
                                  length: min(length, available), end: inodeTableEnd)
    }

    private func inode(at reference: UInt64) throws -> Inode {
        if let cached = inodeCache[reference] { return cached }
        var bytes = try inodeBytes(at: reference, length: 64)
        guard bytes.count >= 16 else { throw FsError.corrupt("inode") }
        var inode = Inode()
        inode.type = bytes.u16(at: 0)
        inode.mode = bytes.u16(at: 2)
        inode.mtime = bytes.u32(at: 8)
        inode.number = bytes.u32(at: 12)

        // The block list lives past the fixed part, so read the inode again once its size is known.
        func reload(_ length: Int) throws {
            bytes = try inodeBytes(at: reference, length: length)
            guard bytes.count >= length else { throw FsError.corrupt("short inode") }
        }

        switch inode.type {
        case 1: // basic directory
            try reload(32)
            inode.dirStartBlock = bytes.u32(at: 16)
            inode.dirSize = UInt32(bytes.u16(at: 24))
            inode.dirOffset = bytes.u16(at: 26)
            inode.fileSize = UInt64(inode.dirSize)
        case 2: // basic file
            try reload(32)
            inode.startBlock = UInt64(bytes.u32(at: 16))
            inode.fragment = bytes.u32(at: 20)
            inode.fragmentOffset = bytes.u32(at: 24)
            inode.fileSize = UInt64(bytes.u32(at: 28))
            let count = blockCount(for: inode.fileSize, fragment: inode.fragment)
            try reload(32 + count * 4)
            inode.blockSizes = blockSizes(bytes, at: 32, count: count)
        case 3: // symlink
            try reload(24)
            inode.fileSize = UInt64(bytes.u32(at: 20))
        case 8: // extended directory
            try reload(40)
            inode.dirSize = bytes.u32(at: 20)
            inode.dirStartBlock = bytes.u32(at: 24)
            inode.dirOffset = bytes.u16(at: 32)
            inode.fileSize = UInt64(inode.dirSize)
        case 9: // extended file
            try reload(56)
            inode.startBlock = bytes.u64(at: 16)
            inode.fileSize = bytes.u64(at: 24)
            inode.fragment = bytes.u32(at: 40)
            inode.fragmentOffset = bytes.u32(at: 44)
            let count = blockCount(for: inode.fileSize, fragment: inode.fragment)
            try reload(56 + count * 4)
            inode.blockSizes = blockSizes(bytes, at: 56, count: count)
        default:
            break
        }
        if inodeCache.count > 4096 { inodeCache.removeAll(keepingCapacity: true) }
        inodeCache[reference] = inode
        return inode
    }

    private func blockCount(for fileSize: UInt64, fragment: UInt32) -> Int {
        let blockSize = UInt64(sb.blockSize)
        var count = Int(fileSize / blockSize)
        if fragment == 0xFFFF_FFFF && fileSize % blockSize != 0 { count += 1 }
        return count
    }

    private func blockSizes(_ bytes: [UInt8], at offset: Int, count: Int) -> [UInt32] {
        var sizes: [UInt32] = []
        sizes.reserveCapacity(count)
        for index in 0..<count {
            sizes.append(bytes.u32(at: offset + index * 4))
        }
        return sizes
    }

    // MARK: directories

    private struct DirEntry {
        let name: String
        let reference: UInt64
        let type: UInt16
    }

    private func directoryEntries(of inode: Inode) throws -> [DirEntry] {
        guard inode.dirSize > 3 else { return [] }
        let length = Int(inode.dirSize) - 3
        let data = try metadataStream(start: sb.directoryTableStart + UInt64(inode.dirStartBlock),
                                      offset: Int(inode.dirOffset), length: length,
                                      end: sb.bytesUsed)
        var entries: [DirEntry] = []
        var cursor = 0
        while cursor + 12 <= data.count {
            let count = Int(data.u32(at: cursor)) + 1
            let startBlock = data.u32(at: cursor + 4)
            cursor += 12
            for _ in 0..<count {
                guard cursor + 8 <= data.count else { return entries }
                let offset = data.u16(at: cursor)
                let nameSize = Int(data.u16(at: cursor + 6)) + 1
                let type = data.u16(at: cursor + 4)
                cursor += 8
                guard cursor + nameSize <= data.count else { return entries }
                let name = String(decoding: data[cursor..<(cursor + nameSize)], as: UTF8.self)
                cursor += nameSize
                entries.append(DirEntry(name: name,
                                        reference: (UInt64(startBlock) << 16) | UInt64(offset),
                                        type: type))
            }
        }
        return entries
    }

    private func children(of inode: Inode, prefix: String) throws -> [FsNode] {
        var nodes: [FsNode] = []
        for entry in try directoryEntries(of: inode) {
            if entry.name == "." || entry.name == ".." { continue }
            let child = try self.inode(at: entry.reference)
            let path = prefix.isEmpty ? entry.name : prefix + "/" + entry.name
            let isDirectory = entry.type == 1 || entry.type == 8
            nodes.append(FsNode(path: path, isDirectory: isDirectory,
                                size: isDirectory ? 0 : Int64(child.fileSize),
                                mode: UInt32(child.mode),
                                mtime: Date(timeIntervalSince1970: TimeInterval(child.mtime))))
            if isDirectory {
                nodes.append(contentsOf: try self.children(of: child, prefix: path))
            }
            if nodes.count > 200_000 { throw FsError.corrupt("too many entries") }
        }
        return nodes
    }

    func list() throws -> [FsNode] {
        let root = try inode(at: sb.rootInode)
        return try children(of: root, prefix: "")
    }

    // MARK: file data

    private func fragment(at index: UInt32) throws -> (start: UInt64, size: UInt32) {
        if let cached = fragmentCache[index] { return cached }
        guard sb.fragmentTableStart != 0, index < sb.fragmentCount else {
            throw FsError.corrupt("missing fragment \(index)")
        }
        // The fragment table starts with plain u64 pointers to the metadata blocks holding entries.
        let perBlock = 8192 / 16
        let indirectIndex = Int(index) / perBlock
        let pointerBytes = read(at: sb.fragmentTableStart + UInt64(indirectIndex * 8), count: 8)
        guard pointerBytes.count == 8 else { throw FsError.corrupt("fragment table") }
        let tableStart = pointerBytes.u64(at: 0)
        let within = Int(index) % perBlock
        let entryBytes = try metadataStream(start: tableStart, offset: within * 16, length: 16)
        guard entryBytes.count >= 16 else { throw FsError.corrupt("fragment entry") }
        let entry = (start: entryBytes.u64(at: 0), size: entryBytes.u32(at: 8))
        fragmentCache[index] = entry
        return entry
    }

    func copyFile(_ path: String, to destination: URL, progress: ((Int64) -> Void)?) throws {
        let root = try inode(at: sb.rootInode)
        guard let reference = try lookup(path, in: root) else { throw FsError.corrupt("missing \(path)") }
        let inode = try self.inode(at: reference)
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }

        var offset = inode.startBlock
        let blockSize = sb.blockSize
        var written: Int64 = 0
        for size in inode.blockSizes {
            let stored = size & 0x00FF_FFFF
            if stored == 0 {
                let zeros = [UInt8](repeating: 0, count: blockSize)
                try output.write(contentsOf: Data(zeros))
                written += Int64(blockSize)
                continue
            }
            let raw = read(at: offset, count: Int(stored))
            guard raw.count == Int(stored) else { throw FsError.corrupt("short data block") }
            let plain = (size & 0x0100_0000) != 0 ? raw : try decompress(raw, expected: blockSize)
            try output.write(contentsOf: Data(plain))
            written += Int64(plain.count)
            offset += UInt64(stored)
            progress?(written)
        }
        if inode.fragment != 0xFFFF_FFFF {
            let entry = try fragment(at: inode.fragment)
            let storedSize = Int(entry.size & 0x00FF_FFFF)
            let raw = read(at: entry.start, count: storedSize)
            let plain = (entry.size & 0x0100_0000) != 0 ? raw : try decompress(raw, expected: blockSize)
            let tail = Int(inode.fileSize) - Int(written)
            if tail > 0 && tail <= plain.count {
                let start = Int(inode.fragmentOffset)
                guard start + tail <= plain.count else { throw FsError.corrupt("fragment bounds") }
                try output.write(contentsOf: Data(plain[start..<(start + tail)]))
                written += Int64(tail)
            }
        }
        if written < Int64(inode.fileSize) {
            let padding = [UInt8](repeating: 0, count: Int(Int64(inode.fileSize) - written))
            try output.write(contentsOf: Data(padding))
        }
        progress?(written)
    }

    func linkTarget(of path: String) -> String? {
        guard let root = try? inode(at: sb.rootInode),
              let reference = try? lookup(path, in: root),
              let inode = try? self.inode(at: reference), inode.type == 3 || inode.type == 10
        else { return nil }
        let headerSize = inode.type == 3 ? 24 : 40
        let bytes = (try? inodeBytes(at: reference, length: headerSize + Int(inode.fileSize))) ?? []
        guard bytes.count >= headerSize + Int(inode.fileSize) else { return nil }
        let start = headerSize
        return String(decoding: bytes[start..<(start + Int(inode.fileSize))], as: UTF8.self)
    }

    private func lookup(_ path: String, in root: Inode) throws -> UInt64? {
        var current = root
        var reference: UInt64?
        for component in path.split(separator: "/") {
            guard let entry = try directoryEntries(of: current).first(where: { $0.name == String(component) })
            else { return nil }
            reference = entry.reference
            current = try inode(at: entry.reference)
        }
        return reference
    }
}
