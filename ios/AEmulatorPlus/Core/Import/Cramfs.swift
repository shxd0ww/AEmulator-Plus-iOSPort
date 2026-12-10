// CramFS reader: the read-only filesystem used by older recovery ramdisks and vendor partitions.
import Foundation

final class CramfsReader: ReadableFileSystem {
    private struct Inode {
        var mode: UInt32
        var size: UInt32
        var nameLength: Int
        var offset: UInt32
        var isDirectory: Bool { (mode & 0xF000) == 0x4000 }
    }

    private let handle: FileHandle
    private let size: Int64
    private let labelText: String?
    let kind = "cramfs"

    var label: String? { labelText }
    var byteCount: Int64 { size }

    init?(_ url: URL) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        guard let head = try? handle.read(upToCount: 76), head.count >= 76 else { return nil }
        guard head.matches([0x45, 0x3D, 0xCD, 0x28]) else { return nil }
        self.handle = handle
        size = Int64(head.u32(at: 4))
        let name = head.string(at: 48, length: 16)
        labelText = name.isEmpty ? nil : name
    }

    deinit { try? handle.close() }

    private func read(at offset: UInt64, count: Int) -> [UInt8] {
        guard count > 0 else { return [] }
        try? handle.seek(toOffset: offset)
        return [UInt8]((try? handle.read(upToCount: count)) ?? Data())
    }

    private func inode(_ bytes: [UInt8], at offset: Int) -> Inode {
        let mode = UInt32(bytes.u16(at: offset))
        let size = UInt32(bytes.u32(at: offset + 4) & 0x00FF_FFFF)
        let packed = bytes.u32(at: offset + 8)
        let nameLength = Int(packed & 0x3F)
        let dataOffset = (packed >> 6) << 2
        return Inode(mode: mode, size: size, nameLength: nameLength, offset: dataOffset)
    }

    private func entries(of inode: Inode) -> [(name: String, inode: Inode)] {
        guard inode.isDirectory, inode.size > 0 else { return [] }
        let data = read(at: UInt64(inode.offset), count: Int(inode.size))
        var result: [(String, Inode)] = []
        var cursor = 0
        while cursor + 12 <= data.count {
            let entry = self.inode(data, at: cursor)
            if entry.nameLength == 0 { break }
            let nameLength = entry.nameLength * 4
            cursor += 12
            guard cursor + nameLength <= data.count else { break }
            let name = data.string(at: cursor, length: nameLength)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
            cursor += nameLength
            if name == "." || name == ".." { continue }
            result.append((name, entry))
        }
        return result
    }

    func list() throws -> [FsNode] {
        let root = inode(read(at: 0, count: 76), at: 64)
        var nodes: [FsNode] = []
        var stack: [(String, Inode)] = [("", root)]
        while let (prefix, current) = stack.popLast() {
            for (name, child) in entries(of: current) {
                let path = prefix.isEmpty ? name : prefix + "/" + name
                nodes.append(FsNode(path: path, isDirectory: child.isDirectory,
                                    size: child.isDirectory ? 0 : Int64(child.size),
                                    mode: child.mode, mtime: nil))
                if child.isDirectory { stack.append((path, child)) }
                if nodes.count > 200_000 { throw FsError.corrupt("too many entries") }
            }
        }
        return nodes
    }

    private func data(of inode: Inode) throws -> [UInt8] {
        guard !inode.isDirectory else { return [] }
        let blockSize = 4096
        let blockCount = (Int(inode.size) + blockSize - 1) / blockSize
        guard blockCount > 0 else { return [] }
        let pointerBytes = read(at: UInt64(inode.offset), count: (blockCount + 1) * 4)
        guard pointerBytes.count >= (blockCount + 1) * 4 else { throw FsError.corrupt("cramfs block table") }
        var pointers: [Int] = []
        for index in 0...blockCount { pointers.append(Int(pointerBytes.u32(at: index * 4))) }
        var result: [UInt8] = []
        result.reserveCapacity(Int(inode.size))
        for index in 0..<blockCount {
            let start = pointers[index]
            let end = pointers[index + 1]
            guard end > start else { continue }
            let raw = read(at: UInt64(inode.offset) + UInt64(start), count: end - start)
            let expected = min(blockSize, Int(inode.size) - index * blockSize)
            if raw.count == expected {
                result.append(contentsOf: raw) // stored block
                continue
            }
            var out = [UInt8](repeating: 0, count: blockSize)
            var outLength = uLongf(blockSize)
            let status = raw.withUnsafeBufferPointer { input in
                out.withUnsafeMutableBufferPointer { output in
                    uncompress(output.baseAddress, &outLength, input.baseAddress, uLong(raw.count))
                }
            }
            if status == Z_OK {
                result.append(contentsOf: out[0..<Int(outLength)])
            } else {
                result.append(contentsOf: raw)
            }
        }
        return Array(result.prefix(Int(inode.size)))
    }

    func copyFile(_ path: String, to destination: URL, progress: ((Int64) -> Void)?) throws {
        let root = inode(read(at: 0, count: 76), at: 64)
        var current = root
        for component in path.split(separator: "/") {
            guard let match = entries(of: current).first(where: { $0.name == String(component) }) else {
                throw FsError.corrupt("missing \(path)")
            }
            current = match.inode
        }
        let data = try data(of: current)
        try Data(data).write(to: destination)
        progress?(Int64(data.count))
    }
}
