// YAFFS2 reader: NAND dumps of old Samsung/MTK vendor images. Objects are reconstructed by scanning
// the per-chunk tags in the spare area; later chunks win, which matches YAFFS log semantics.
import Foundation

final class Yaffs2Reader: ReadableFileSystem {
    private struct Object {
        var name: String
        var parent: UInt32
        var type: UInt32
        var chunks: [UInt32: [UInt8]]
        var size: Int
    }

    private let handle: FileHandle
    private let pageSize: Int
    private let spareSize: Int
    private let dataOffsetInPage: Int
    private var objects: [UInt32: Object] = [:]
    private var loaded = false
    private var loadError: Error?

    let kind = "yaffs2"

    var label: String? { nil }
    var byteCount: Int64 { Int64(fileSize) }

    private var fileSize: UInt64 = 0

    init?(_ url: URL) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        fileSize = (try? handle.seekToEnd()) ?? 0
        self.handle = handle
        // Android NAND dumps use 2 KiB pages with 64 byte spare areas, or 4 KiB with 128 bytes.
        if fileSize % 2112 == 0 && fileSize > 0 {
            pageSize = 2048
            spareSize = 64
        } else if fileSize % 4224 == 0 && fileSize > 0 {
            pageSize = 4096
            spareSize = 128
        } else if fileSize % 2112 == 0 {
            pageSize = 2048
            spareSize = 64
        } else {
            return nil
        }
        dataOffsetInPage = 0
    }

    deinit { try? handle.close() }

    static func looksLikeYaffs(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        guard size > 4096, size % 2112 == 0 || size % 4224 == 0 else { return false }
        let pageSize = size % 2112 == 0 ? 2048 : 4096
        let spareSize = pageSize == 2048 ? 64 : 128
        // The first chunk of the root object carries type 3 (directory) and object id 1.
        guard let head = try? handle.read(upToCount: pageSize + spareSize) else { return false }
        let bytes = [UInt8](head)
        let objectID = bytes.u32(at: pageSize)
        let chunkID = bytes.u32(at: pageSize + 4)
        let type = bytes.u32(at: 0)
        return objectID >= 1 && objectID < 1000 && chunkID == 0 && (type == 1 || type == 3)
    }

    private func load() throws {
        if loaded { return }
        if let error = loadError { throw error }
        let chunk = pageSize + spareSize
        let total = Int(fileSize)
        var offset = 0
        while offset + chunk <= total {
            try? handle.seek(toOffset: UInt64(offset))
            let bytes = [UInt8]((try? handle.read(upToCount: chunk)) ?? Data())
            guard bytes.count == chunk else { break }
            let objectID = bytes.u32(at: pageSize)
            let chunkID = bytes.u32(at: pageSize + 4)
            let byteCount = bytes.u32(at: pageSize + 8)
            offset += chunk
            guard objectID > 0, objectID != 0xFFFF_FFFF else { continue }
            let data = Array(bytes[dataOffsetInPage..<(dataOffsetInPage + pageSize)])
            if chunkID == 0 {
                let type = data.u32(at: 0)
                let parent = data.u32(at: 4)
                let nameLength = min(Int(data.u16(at: 8)), 255)
                let name = data.string(at: 10, length: nameLength)
                var object = objects[objectID] ?? Object(name: "", parent: 0, type: 0, chunks: [:], size: 0)
                object.name = name
                object.parent = parent
                object.type = type
                objects[objectID] = object
            } else if chunkID != 0xFFFF_FFFF {
                var object = objects[objectID] ?? Object(name: "", parent: 0, type: 0, chunks: [:], size: 0)
                let valid = byteCount > 0 && byteCount <= UInt32(pageSize)
                    ? Array(data.prefix(Int(byteCount)))
                    : data
                object.chunks[chunkID] = valid
                object.size = max(object.size, (Int(chunkID) - 1) * pageSize + valid.count)
                objects[objectID] = object
            }
        }
        loaded = true
    }

    private func path(of objectID: UInt32, depth: Int = 0) -> String {
        guard depth < 64, let object = objects[objectID] else { return "" }
        if object.parent == objectID || object.parent == 0 { return "" }
        let parent = path(of: object.parent, depth: depth + 1)
        return parent.isEmpty ? object.name : parent + "/" + object.name
    }

    func list() throws -> [FsNode] {
        try load()
        var nodes: [FsNode] = []
        for (id, object) in objects {
            guard id != 1, !object.name.isEmpty, object.type != 4 else { continue }
            let full = path(of: id)
            guard !full.isEmpty else { continue }
            let isDirectory = object.type == 3
            nodes.append(FsNode(path: full, isDirectory: isDirectory,
                                size: isDirectory ? 0 : Int64(object.size),
                                mode: nil, mtime: nil))
        }
        return nodes.sorted { $0.path < $1.path }
    }

    func copyFile(_ path: String, to destination: URL, progress: ((Int64) -> Void)?) throws {
        try load()
        guard let match = objects.first(where: { self.path(of: $0.key) == path }) else {
            throw FsError.corrupt("missing \(path)")
        }
        var data = [UInt8]()
        let keys = match.value.chunks.keys.sorted()
        for key in keys {
            guard let chunk = match.value.chunks[key] else { continue }
            data.append(contentsOf: chunk)
        }
        let trimmed = Array(data.prefix(match.value.size))
        try Data(trimmed).write(to: destination)
        progress?(Int64(trimmed.count))
    }
}
