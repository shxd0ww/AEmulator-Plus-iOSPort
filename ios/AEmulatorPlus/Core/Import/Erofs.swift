// EROFS reader (Android 13+ system images). Flat, inline and chunk-less layouts are decoded;
// compressed EROFS images report a precise error instead of returning wrong bytes.
import Foundation

final class ErofsReader: ReadableFileSystem {
    private struct Superblock {
        var blockSize: Int = 4096
        var rootNid: UInt16 = 0
        var blocks: UInt32 = 0
        var metaBlock: UInt32 = 0
        var featureIncompat: UInt32 = 0
        var volumeName: String?
    }

    private struct Inode {
        var format: UInt16
        var mode: UInt16
        var size: UInt64
        var rawBlock: UInt32
        var nid: UInt64
        var inodeOffset: Int
        var xattrCount: Int = 0
        var layout: Int { Int((format >> 1) & 0x7) }
        var isExtended: Bool { (format & 1) == 1 }
        var isDirectory: Bool { (mode & 0xF000) == 0x4000 }
        var inodeSize: Int { isExtended ? 64 : 32 }
        /// Inline data follows the inode and its inline xattr area.
        var xattrSize: Int { xattrCount == 0 ? 0 : (xattrCount - 1) * 4 + 12 }
    }

    private let handle: FileHandle
    private let sb: Superblock
    let kind = "erofs"

    var label: String? { sb.volumeName }
    var byteCount: Int64 { Int64(sb.blocks) * Int64(sb.blockSize) }

    init?(_ url: URL) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        try? handle.seek(toOffset: 1024)
        guard let head = try? handle.read(upToCount: 128), head.count >= 128 else { return nil }
        let bytes = [UInt8](head)
        guard bytes.u32(at: 0) == 0xE0F5_E1E2 else { return nil }
        var superblock = Superblock()
        superblock.blockSize = 1 << Int(bytes.u8(at: 12))
        superblock.rootNid = bytes.u16(at: 14)
        superblock.blocks = bytes.u32(at: 36)
        superblock.metaBlock = bytes.u32(at: 40)
        superblock.featureIncompat = bytes.u32(at: 80)
        let name = bytes.string(at: 64, length: 16)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
        superblock.volumeName = name.isEmpty ? nil : name
        self.handle = handle
        self.sb = superblock
    }

    deinit { try? handle.close() }

    private func read(at offset: UInt64, count: Int) -> [UInt8] {
        guard count > 0 else { return [] }
        try? handle.seek(toOffset: offset)
        return [UInt8]((try? handle.read(upToCount: count)) ?? Data())
    }

    /// nids count 32-byte inode slots from the metadata area: 128 slots per 4 KiB block.
    private var slotsPerBlock: UInt64 { UInt64(sb.blockSize / 32) }

    private func location(of nid: UInt64) -> (block: UInt64, offset: Int) {
        (UInt64(sb.metaBlock) + nid / slotsPerBlock, Int(nid % slotsPerBlock) * 32)
    }

    private func inode(_ nid: UInt64) throws -> Inode {
        let place = location(of: nid)
        let block = place.block
        let offset = place.offset
        let bytes = read(at: block * UInt64(sb.blockSize) + UInt64(offset), count: 128)
        guard bytes.count >= 32 else { throw FsError.corrupt("erofs inode") }
        let format = bytes.u16(at: 0)
        var inode = Inode(format: format, mode: bytes.u16(at: 4), size: 0,
                          rawBlock: bytes.u32(at: 16), nid: nid, inodeOffset: offset,
                          xattrCount: Int(bytes.u16(at: 2)))
        if inode.isExtended {
            inode.size = bytes.u64(at: 8)
        } else {
            inode.size = UInt64(bytes.u32(at: 8))
        }
        return inode
    }

    private func metadataBlock(_ block: UInt32) -> [UInt8] {
        read(at: UInt64(block) * UInt64(sb.blockSize), count: sb.blockSize)
    }

    /// Bytes of a file kept in the metadata block right after the inode.
    private func inlineStart(_ inode: Inode) -> UInt64 {
        let place = location(of: inode.nid)
        return place.block * UInt64(sb.blockSize)
            + UInt64(place.offset + inode.inodeSize + inode.xattrSize)
    }

    /// How many trailing bytes of a `FLAT_INLINE` file sit inline. Small files are inline whole;
    /// larger ones keep their head blocks at `raw_blkaddr` and only the last partial block here.
    private func inlineTail(_ inode: Inode) -> Int {
        let size = Int(inode.size)
        let capacity = sb.blockSize - (inode.inodeOffset + inode.inodeSize + inode.xattrSize)
        if size <= capacity { return size }
        let tail = size % sb.blockSize
        return tail == 0 ? sb.blockSize : tail
    }

    private func readRange(_ inode: Inode, offset: Int, count: Int) throws -> [UInt8] {
        guard count > 0, offset < Int(inode.size) else { return [] }
        let want = min(count, Int(inode.size) - offset)
        switch inode.layout {
        case 0: // flat plain
            return read(at: UInt64(inode.rawBlock) * UInt64(sb.blockSize) + UInt64(offset), count: want)
        case 2: // flat inline
            let tail = inlineTail(inode)
            let head = Int(inode.size) - tail
            if offset < head {
                let take = min(want, head - offset)
                return read(at: UInt64(inode.rawBlock) * UInt64(sb.blockSize) + UInt64(offset),
                            count: take)
            }
            let inner = offset - head
            return read(at: inlineStart(inode) + UInt64(inner), count: min(want, tail - inner))
        case 1, 3:
            throw FsError.unsupported("erofs compressed image (layout \(inode.layout)); "
                + "unpack with `fsck.erofs` or use an uncompressed image")
        default:
            throw FsError.unsupported("erofs layout \(inode.layout)")
        }
    }

    private func fileData(_ inode: Inode) throws -> [UInt8] {
        switch inode.layout {
        case 0, 2:
            return try readRange(inode, offset: 0, count: Int(inode.size))
        case 1, 3:
            throw FsError.unsupported("erofs compressed image (layout \(inode.layout)); "
                + "unpack with `fsck.erofs` or use an uncompressed image")
        default:
            throw FsError.unsupported("erofs layout \(inode.layout)")
        }
    }

    private struct DirEntry {
        let name: String
        let nid: UInt64
        let type: UInt8
    }

    private func entries(of inode: Inode) throws -> [DirEntry] {
        let data = try fileData(inode)
        var result: [DirEntry] = []
        let blockSize = sb.blockSize
        var blockStart = 0
        while blockStart < data.count {
            let blockEnd = min(blockStart + blockSize, data.count)
            let block = Array(data[blockStart..<blockEnd])
            var slots: [(nid: UInt64, nameOffset: Int, type: UInt8)] = []
            var pos = 0
            // The dirent array ends where the first name begins; names follow it in order.
            let limit = block.count >= 12 ? min(Int(block.u16(at: 8)), block.count) : block.count
            while pos + 12 <= limit {
                let nid = block.u64(at: pos)
                let nameOffset = Int(block.u16(at: pos + 8))
                let type = block.u8(at: pos + 10)
                if nameOffset == 0 || nameOffset > block.count { break }
                slots.append((nid, nameOffset, type))
                pos += 12
            }
            for (index, slot) in slots.enumerated() {
                let start = slot.nameOffset
                let end = index + 1 < slots.count ? slots[index + 1].nameOffset : block.count
                guard start < end, end <= block.count else { continue }
                let raw = block[start..<end]
                let name = String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
                if name.isEmpty || name == "." || name == ".." { continue }
                result.append(DirEntry(name: name, nid: slot.nid, type: slot.type))
            }
            blockStart += blockSize
        }
        return result
    }

    func list() throws -> [FsNode] {
        let root = try inode(UInt64(sb.rootNid))
        var nodes: [FsNode] = []
        var stack: [(String, Inode)] = [("", root)]
        while let (prefix, current) = stack.popLast() {
            for entry in try entries(of: current) {
                let child = try inode(entry.nid)
                let path = prefix.isEmpty ? entry.name : prefix + "/" + entry.name
                nodes.append(FsNode(path: path, isDirectory: child.isDirectory,
                                    size: child.isDirectory ? 0 : Int64(child.size),
                                    mode: UInt32(child.mode), mtime: nil))
                if child.isDirectory { stack.append((path, child)) }
                if nodes.count > 200_000 { throw FsError.corrupt("too many entries") }
            }
        }
        return nodes
    }

    private func resolve(_ path: String) throws -> Inode {
        var current = try inode(UInt64(sb.rootNid))
        for component in path.split(separator: "/") {
            guard let entry = try entries(of: current).first(where: { $0.name == String(component) })
            else { throw FsError.corrupt("missing \(path)") }
            current = try inode(entry.nid)
        }
        return current
    }

    /// Erofs symlinks are regular files whose data is the target path.
    func linkTarget(of path: String) -> String? {
        guard let node = try? resolve(path), (node.mode & 0xF000) == 0xA000,
              let data = try? fileData(node), !data.isEmpty else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    func copyFile(_ path: String, to destination: URL, progress: ((Int64) -> Void)?) throws {
        let current = try resolve(path)
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        let size = Int(current.size)
        var written = 0
        while written < size {
            let bytes = try readRange(current, offset: written, count: min(size - written, 4 << 20))
            guard !bytes.isEmpty else { throw FsError.corrupt("short read at \(written) of \(path)") }
            try output.write(contentsOf: Data(bytes))
            written += bytes.count
            progress?(Int64(written))
        }
    }
}
