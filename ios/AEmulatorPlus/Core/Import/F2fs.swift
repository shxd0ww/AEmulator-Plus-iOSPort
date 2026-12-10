// F2FS reader: userdata and cache images, plus system images on some vendors. Node address table,
// direct and single-indirect blocks, inline data and inline dentries are supported.
import Foundation

final class F2fsReader: ReadableFileSystem {
    private struct Inode {
        let number: UInt32
        let mode: UInt16
        let size: UInt64
        let inlineFlags: UInt8
        let addresses: [UInt32]
        let nodeIds: [UInt32]

        var isDirectory: Bool { (mode & 0xF000) == 0x4000 }
        // i_inline: 0x01 inline xattr, 0x02 inline data, 0x04 inline dentry, 0x08 data exists.
        var isInlineData: Bool { (inlineFlags & 0x02) != 0 }
        var isInlineDentry: Bool { (inlineFlags & 0x04) != 0 }
        var inlineXattrAddrs: Int { (inlineFlags & 0x01) != 0 ? 1 : 0 }
    }

    private struct DirEntry {
        let name: String
        let ino: UInt32
        let type: UInt8
    }

    private static let addressesPerInode = 923
    private static let inodeAddressOffset = 360
    private static let directorySlots = 214
    private static let dentryBitmapBytes = 27
    private static let dentryEntryBytes = 11
    private static let dentryNameSlot = 8
    private static let dentryReserved = 3

    private let handle: FileHandle
    private var blockSize = 4096
    private var blocksPerSegment = 512
    private var natBlockAddr = 0
    private var rootIno: UInt32 = 3
    private var volumeName: String?
    private var blockCount: UInt64 = 0

    let kind = "f2fs"

    var label: String? { volumeName }
    var byteCount: Int64 { Int64(blockCount) * Int64(blockSize) }

    init?(_ url: URL) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        try? handle.seek(toOffset: 1024)
        guard let head = try? handle.read(upToCount: 1152), head.count >= 1152 else { return nil }
        let bytes = [UInt8](head)
        guard bytes.u32(at: 0) == 0xF2F5_2010 else { return nil }
        let logBlockSize = Int(bytes.u32(at: 16))
        let logBlocksPerSegment = Int(bytes.u32(at: 20))
        guard logBlockSize >= 10, logBlockSize <= 16,
              logBlocksPerSegment >= 1, logBlocksPerSegment <= 16 else { return nil }
        self.handle = handle
        blockSize = 1 << logBlockSize
        blocksPerSegment = 1 << logBlocksPerSegment
        blockCount = bytes.u64(at: 36)
        natBlockAddr = Int(bytes.u32(at: 84))
        rootIno = bytes.u32(at: 96)
        // volume_name is 512 UTF-16LE code units.
        var units: [UInt16] = []
        var cursor = 124
        while cursor + 1 < min(bytes.count, 1148) {
            units.append(UInt16(bytes[cursor]) | (UInt16(bytes[cursor + 1]) << 8))
            cursor += 2
        }
        let name = String(decoding: units, as: UTF16.self)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
        volumeName = name.isEmpty ? nil : name
    }

    deinit { try? handle.close() }

    private func read(at offset: UInt64, count: Int) -> [UInt8] {
        guard count > 0 else { return [] }
        try? handle.seek(toOffset: offset)
        return [UInt8]((try? handle.read(upToCount: count)) ?? Data())
    }

    private func block(_ address: Int) -> [UInt8] {
        guard address > 0 else { return [] }
        return read(at: UInt64(address) * UInt64(blockSize), count: blockSize)
    }

    // MARK: node address table

    private var natEntriesPerBlock: Int { blockSize / 9 }

    private func natBlockAddress(_ nid: UInt32) -> Int {
        let blockOffset = Int(nid) / natEntriesPerBlock
        // One block per segment is reserved, so NAT blocks are not contiguous across segments.
        return natBlockAddr + (blockOffset << 1) - (blockOffset % blocksPerSegment)
    }

    private func nodeAddress(_ nid: UInt32) -> Int {
        let nat = block(natBlockAddress(nid))
        guard !nat.isEmpty else { return 0 }
        let offset = (Int(nid) % natEntriesPerBlock) * 9
        guard offset + 9 <= nat.count else { return 0 }
        return Int(nat.u32(at: offset + 5))
    }

    private func node(_ nid: UInt32) -> [UInt8] {
        block(nodeAddress(nid))
    }

    // MARK: inodes

    private func inode(_ number: UInt32) -> Inode? {
        let data = node(number)
        guard data.count >= F2fsReader.inodeAddressOffset + F2fsReader.addressesPerInode * 4 + 20 else {
            return nil
        }
        var addresses: [UInt32] = []
        addresses.reserveCapacity(F2fsReader.addressesPerInode)
        for index in 0..<F2fsReader.addressesPerInode {
            addresses.append(data.u32(at: F2fsReader.inodeAddressOffset + index * 4))
        }
        let nidOffset = F2fsReader.inodeAddressOffset + F2fsReader.addressesPerInode * 4
        var nodeIds: [UInt32] = []
        for index in 0..<5 { nodeIds.append(data.u32(at: nidOffset + index * 4)) }
        return Inode(number: number, mode: data.u16(at: 0), size: data.u64(at: 16),
                     inlineFlags: data.u8(at: 3), addresses: addresses, nodeIds: nodeIds)
    }

    /// The bytes that inline data, inline dentries and inline xattrs share: i_addr[] minus the
    /// leading xattr addresses.
    private func inlineArea(_ inode: Inode) -> [UInt8] {
        let data = node(inode.number)
        let start = F2fsReader.inodeAddressOffset + inode.inlineXattrAddrs * 4
        let length = F2fsReader.addressesPerInode * 4 - inode.inlineXattrAddrs * 4
        guard data.count >= start + length else { return [] }
        return Array(data[start..<(start + length)])
    }

    // MARK: file data

    private func dataBlocks(of inode: Inode) throws -> [Int] {
        let needed = Int((inode.size + UInt64(blockSize) - 1) / UInt64(blockSize))
        var blocks: [Int] = []
        blocks.reserveCapacity(needed)
        for index in 0..<min(needed, inode.addresses.count) {
            blocks.append(Int(inode.addresses[index]))
        }
        guard needed > inode.addresses.count else { return blocks }
        let perBlock = (blockSize - 24) / 4
        let directNode = node(inode.nodeIds[0])
        guard !directNode.isEmpty else { throw FsError.corrupt("f2fs missing direct node") }
        var index = inode.addresses.count
        var cursor = 0
        while index < needed && cursor < perBlock {
            blocks.append(Int(directNode.u32(at: cursor * 4)))
            index += 1
            cursor += 1
        }
        if needed > inode.addresses.count + perBlock {
            throw FsError.unsupported("f2fs double indirect file; only the first "
                + "\(inode.addresses.count + perBlock) blocks of \(inode.size) bytes are addressable")
        }
        return blocks
    }

    private func fileData(_ inode: Inode) throws -> [UInt8] {
        if inode.isInlineData { return Array(inlineArea(inode).prefix(Int(inode.size))) }
        var result: [UInt8] = []
        result.reserveCapacity(Int(inode.size))
        for address in try dataBlocks(of: inode) {
            if result.count >= Int(inode.size) { break }
            if address == 0 {
                result.append(contentsOf: [UInt8](repeating: 0, count: blockSize))
                continue
            }
            result.append(contentsOf: block(address))
        }
        return Array(result.prefix(Int(inode.size)))
    }

    // MARK: directories

    /// Directory block geometry: a full 4 KiB block holds 214 entries; the inline area holds as
    /// many as fit, so the counts are derived from its length.
    private struct DentryGeometry {
        let slots: Int
        let entryStart: Int
        let namesStart: Int
    }

    private func geometry(for length: Int, inline: Bool) -> DentryGeometry {
        if !inline {
            let start = F2fsReader.dentryBitmapBytes + F2fsReader.dentryReserved
            return DentryGeometry(slots: F2fsReader.directorySlots, entryStart: start,
                                  namesStart: start + F2fsReader.directorySlots * F2fsReader.dentryEntryBytes)
        }
        let perSlot = F2fsReader.dentryEntryBytes + F2fsReader.dentryNameSlot
        let slots = length * 8 / (perSlot * 8 + 1)
        let bitmap = (slots + 7) / 8
        return DentryGeometry(slots: slots, entryStart: bitmap,
                              namesStart: bitmap + slots * F2fsReader.dentryEntryBytes)
    }

    private func parseDentryBlock(_ data: [UInt8], inline: Bool = false) -> [DirEntry] {
        let geometry = self.geometry(for: data.count, inline: inline)
        let slots = geometry.slots
        let entryStart = geometry.entryStart
        let namesStart = geometry.namesStart
        guard slots > 0, data.count >= namesStart + slots * F2fsReader.dentryNameSlot else { return [] }
        var result: [DirEntry] = []
        for slot in 0..<slots {
            let isUsed = (data[slot / 8] & (1 << (slot % 8))) != 0
            if !isUsed { continue }
            let offset = entryStart + slot * F2fsReader.dentryEntryBytes
            let ino = data.u32(at: offset + 4)
            let nameLength = Int(data.u16(at: offset + 8))
            let type = data.u8(at: offset + 10)
            guard nameLength > 0, nameLength <= 255 else { continue }
            let nameOffset = namesStart + slot * F2fsReader.dentryNameSlot
            guard nameOffset + nameLength <= data.count else { continue }
            let name = String(decoding: data[nameOffset..<(nameOffset + nameLength)], as: UTF8.self)
            if name == "." || name == ".." { continue }
            result.append(DirEntry(name: name, ino: ino, type: type))
        }
        return result
    }

    private func directoryEntries(_ inode: Inode) throws -> [DirEntry] {
        if inode.isInlineDentry {
            return parseDentryBlock(inlineArea(inode), inline: true)
        }
        var entries: [DirEntry] = []
        for address in try dataBlocks(of: inode) where address != 0 {
            entries.append(contentsOf: parseDentryBlock(block(address)))
        }
        return entries
    }

    func list() throws -> [FsNode] {
        guard let root = inode(rootIno) else { throw FsError.corrupt("f2fs root inode") }
        var nodes: [FsNode] = []
        var stack: [(String, Inode)] = [("", root)]
        while let (prefix, current) = stack.popLast() {
            for entry in try directoryEntries(current) {
                guard let child = inode(entry.ino) else { continue }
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

    func copyFile(_ path: String, to destination: URL, progress: ((Int64) -> Void)?) throws {
        guard var current = inode(rootIno) else { throw FsError.corrupt("f2fs root inode") }
        for component in path.split(separator: "/") {
            let entries = try directoryEntries(current)
            guard let match = entries.first(where: { $0.name == String(component) }),
                  let next = inode(match.ino) else {
                throw FsError.corrupt("missing \(path)")
            }
            current = next
        }
        let data = try fileData(current)
        try Data(data).write(to: destination)
        progress?(Int64(data.count))
    }
}
