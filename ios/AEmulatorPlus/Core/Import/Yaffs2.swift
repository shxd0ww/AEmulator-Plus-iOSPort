// YAFFS2 reader: NAND dumps of old Samsung/MTK/HTC vendor images. Objects are reconstructed by
// scanning the per-chunk tags in the spare area; later chunks win, which matches YAFFS log semantics.
// Dumps made without the spare area, or with the tags erased, are read by walking the chunks in
// physical order, which is the order they were written in.
import Foundation

final class Yaffs2Reader: ReadableFileSystem {
    struct Layout {
        let pageSize: Int
        let spareSize: Int
        /// Offset of the packed tags inside the spare area, nil when the dump carries no tags.
        let tagOffset: Int?
        var chunkSize: Int { pageSize + spareSize }
    }

    private struct Object {
        var name: String
        var parent: UInt32
        var type: UInt32
        var chunks: [UInt32: [UInt8]]
        var size: Int
    }

    private let handle: FileHandle
    private let layout: Layout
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
        guard let layout = Yaffs2Reader.layout(of: url, size: fileSize) else { return nil }
        self.handle = handle
        self.layout = layout
    }

    deinit { try? handle.close() }

    static func looksLikeYaffs(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        return layout(of: url, size: size) != nil
    }

    /// Finds the page geometry and the tag placement of a dump. Android NAND uses 2 KiB pages with
    /// 64 byte spare areas or 4 KiB pages with 128; some tools drop the spare area entirely and a
    /// few erase the tags, so the first chunk is also accepted when it is a root object header.
    static func layout(of url: URL, size: UInt64) -> Layout? {
        guard size > 8192, let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let geometries = [(2048, 64), (4096, 128), (2048, 0), (4096, 0), (512, 16)]
        for (pageSize, spareSize) in geometries {
            let chunkSize = pageSize + spareSize
            // A carved partition can end with padding that is not a whole chunk.
            guard size / UInt64(chunkSize) >= 8 else { continue }
            try? handle.seek(toOffset: 0)
            guard let head = try? handle.read(upToCount: chunkSize * 4),
                  head.count == chunkSize * 4 else { continue }
            let bytes = [UInt8](head)
            let page = Array(bytes[0..<pageSize])
            let type = page.u32(at: 0)
            let parent = page.u32(at: 4)
            let name = Yaffs2Reader.name(of: page)
            let headerShaped = (1...5).contains(type) && parent >= 1 && parent < 1_000_000
                && (name.isEmpty || name.allSatisfy { $0.isASCII && !$0.isNewline })

            if spareSize > 0 {
                var offsets: [Int] = [0, 4, 16, 24, spareSize - 16]
                if spareSize >= 64 { offsets.append(40) }
                for offset in offsets where offset >= 0 && offset + 12 <= spareSize {
                    let objectID = bytes.u32(at: pageSize + offset)
                    let chunkID = bytes.u32(at: pageSize + offset + 4)
                    guard objectID == 1, chunkID == 0, headerShaped, type == 3 else { continue }
                    // The next chunk has to name a real object as well.
                    let nextID = bytes.u32(at: chunkSize + pageSize + offset)
                    if nextID >= 1 && nextID < 10_000_000 {
                        return Layout(pageSize: pageSize, spareSize: spareSize, tagOffset: offset)
                    }
                }
            }
            if headerShaped, type == 3, name.isEmpty {
                // No usable tags: the chunks are read in physical order.
                return Layout(pageSize: pageSize, spareSize: spareSize, tagOffset: nil)
            }
        }
        return nil
    }

    private func load() throws {
        if loaded { return }
        if let error = loadError { throw error }
        let chunk = layout.chunkSize
        let pageSize = layout.pageSize
        let total = Int(fileSize)
        var offset = 0
        var current: UInt32?
        var nextChunk: UInt32 = 1
        var synthetic: UInt32 = 2
        while offset + chunk <= total {
            try? handle.seek(toOffset: UInt64(offset))
            let bytes = [UInt8]((try? handle.read(upToCount: chunk)) ?? Data())
            guard bytes.count == chunk else { break }
            offset += chunk
            let data = Array(bytes[0..<pageSize])

            var objectID: UInt32 = 0
            var chunkID: UInt32 = 0
            var byteCount: UInt32 = 0
            if let tagOffset = layout.tagOffset {
                objectID = bytes.u32(at: pageSize + tagOffset)
                chunkID = bytes.u32(at: pageSize + tagOffset + 4)
                byteCount = bytes.u32(at: pageSize + tagOffset + 8)
                guard objectID > 0, objectID != 0xFFFF_FFFF, chunkID != 0xFFFF_FFFF else { continue }
            } else if Yaffs2Reader.isObjectHeader(data) {
                objectID = synthetic
                synthetic += 1
                chunkID = 0
            } else {
                guard let open = current else { continue }
                objectID = open
                chunkID = nextChunk
                nextChunk += 1
            }

            if chunkID == 0 {
                let type = data.u32(at: 0)
                let parent = data.u32(at: 4)
                let name = Yaffs2Reader.name(of: data)
                var object = objects[objectID] ?? Object(name: "", parent: 0, type: 0, chunks: [:], size: 0)
                object.name = name
                object.parent = parent
                object.type = type
                objects[objectID] = object
                current = objectID
                nextChunk = 1
            } else {
                var object = objects[objectID] ?? Object(name: "", parent: 0, type: 0, chunks: [:], size: 0)
                let valid = byteCount > 0 && byteCount <= UInt32(pageSize)
                    ? Array(data.prefix(Int(byteCount)))
                    : data
                object.chunks[chunkID] = valid
                object.size = max(object.size, (Int(chunkID) - 1) * pageSize + valid.count)
                objects[objectID] = object
                current = objectID
                if chunkID >= nextChunk { nextChunk = chunkID + 1 }
            }
        }
        loaded = true
    }

    private static func isObjectHeader(_ page: [UInt8]) -> Bool {
        let type = page.u32(at: 0)
        guard (1...5).contains(type) else { return false }
        let parent = page.u32(at: 4)
        guard parent >= 1, parent < 1_000_000 else { return false }
        let name = name(of: page)
        return name.isEmpty || name.allSatisfy { $0.isASCII && !$0.isNewline }
    }

    private static func name(of page: [UInt8]) -> String {
        let raw = page.string(at: 10, length: 256)
        return raw.split(separator: "\0", omittingEmptySubsequences: false).first.map(String.init) ?? ""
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
