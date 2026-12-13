// Archive support for the firmware importer: raw-deflate (zlib), ZIP, TAR/TAR.MD5 and Android sparse images.
// Everything here is real parsing/decoding — no placeholders.
import Foundation

// MARK: - zlib raw deflate

final class RawInflater {
    private var stream = z_stream()

    init?() {
        guard inflateInit2_(&stream, -15, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            return nil
        }
    }

    deinit { inflateEnd(&stream) }

    /// Inflates one chunk. Returns nil on a corrupt stream.
    func update(_ input: Data) -> Data? {
        guard !input.isEmpty else { return Data() }
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 1 << 16)
        let result: Int32 = input.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: Bytef.self).baseAddress else { return Z_DATA_ERROR }
            stream.next_in = UnsafeMutablePointer(mutating: base)
            stream.avail_in = uInt(input.count)
            var status: Int32 = Z_OK
            while true {
                let produced: Int = buffer.withUnsafeMutableBytes { out in
                    stream.next_out = out.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(out.count)
                    status = inflate(&stream, Z_NO_FLUSH)
                    return out.count - Int(stream.avail_out)
                }
                if produced > 0 { output.append(contentsOf: buffer[0..<produced]) }
                if status == Z_STREAM_END { break }
                if status != Z_OK && status != Z_BUF_ERROR { break }
                if stream.avail_in == 0 && produced < buffer.count { break }
            }
            return status
        }
        guard result == Z_OK || result == Z_STREAM_END || result == Z_BUF_ERROR else { return nil }
        return output
    }

    static func decompress(_ data: Data, expectedSize: Int? = nil) -> Data? {
        guard let inflater = RawInflater() else { return nil }
        var out = Data()
        var offset = 0
        let chunk = 1 << 20
        while offset < data.count {
            let end = min(offset + chunk, data.count)
            guard let part = inflater.update(data.subdata(in: offset..<end)) else { return nil }
            out.append(part)
            offset = end
        }
        if let expectedSize, out.count != expectedSize { return nil }
        return out
    }

    static func checksum(_ data: Data) -> UInt32 {
        var crc = uLong(crc32(0, nil, 0))
        data.withUnsafeBytes { raw in
            if let base = raw.bindMemory(to: Bytef.self).baseAddress {
                crc = crc32(crc, base, uInt(data.count))
            }
        }
        return UInt32(truncatingIfNeeded: crc)
    }
}

// MARK: - Little-endian helpers

extension Data {
    func u16(at offset: Int) -> UInt16 {
        guard offset + 2 <= count else { return 0 }
        return withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt16.self) }
    }

    func u32(at offset: Int) -> UInt32 {
        guard offset + 4 <= count else { return 0 }
        return withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
    }

    func u64(at offset: Int) -> UInt64 {
        guard offset + 8 <= count else { return 0 }
        return withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self) }
    }

    func string(at offset: Int, length: Int) -> String {
        guard offset < count else { return "" }
        let end = Swift.min(offset + length, count)
        let slice = subdata(in: offset..<end)
        let trimmed = slice.prefix { $0 != 0 }
        return String(data: trimmed, encoding: .utf8) ?? String(decoding: trimmed, as: UTF8.self)
    }

    func matches(_ bytes: [UInt8], at offset: Int = 0) -> Bool {
        guard offset + bytes.count <= count else { return false }
        return self[offset..<(offset + bytes.count)].elementsEqual(bytes)
    }
}

// MARK: - Output file with sparse writing

final class ImageWriter {
    private let handle: FileHandle
    private(set) var position: Int64 = 0
    private var lastWrite: Int64 = 0

    init?(url: URL) {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: url) else { return nil }
        self.handle = handle
    }

    func write(_ data: Data) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            try writeBytes(base.assumingMemoryBound(to: UInt8.self), count: data.count)
        }
    }

    /// Writes the buffer, leaving holes for zero blocks (images stay sparse on disk). Sparseness
    /// is kept at block granularity and the writes are coalesced, because splitting every run of
    /// non-zero bytes into its own write costs one system call per run and turns a two gigabyte
    /// partition into millions of them.
    func writeBytes(_ bytes: UnsafePointer<UInt8>, count: Int) throws {
        let block = Self.sparseBlock
        var index = 0
        while index < count {
            let length = min(block, count - index)
            guard !Self.isZero(bytes + index, count: length) else {
                position += Int64(length)
                index += length
                continue
            }
            var end = index + length
            while end < count, end - index < Self.sparseRun {
                let next = min(block, count - end)
                guard !Self.isZero(bytes + end, count: next) else { break }
                end += next
            }
            try handle.seek(toOffset: UInt64(position))
            try handle.write(contentsOf: Data(bytes: bytes + index, count: end - index))
            position += Int64(end - index)
            lastWrite = position
            index = end
        }
    }

    private static let sparseBlock = 4096
    private static let sparseRun = 1 << 20
    private static let zeroPage = [UInt8](repeating: 0, count: 4096)

    private static func isZero(_ bytes: UnsafePointer<UInt8>, count: Int) -> Bool {
        if count == zeroPage.count { return memcmp(bytes, zeroPage, count) == 0 }
        for index in 0..<count where bytes[index] != 0 { return false }
        return true
    }

    func skip(_ count: Int) {
        position += Int64(count)
    }

    /// Moves the sparse cursor; used by transfer lists that address output blocks directly.
    func seek(to offset: Int64) {
        position = offset
    }

    /// Absolute write for metadata blocks (does not advance the sparse position).
    func write(_ data: Data, at offset: Int64) throws {
        try handle.seek(toOffset: UInt64(offset))
        try handle.write(contentsOf: data)
        if offset + Int64(data.count) > lastWrite { lastWrite = offset + Int64(data.count) }
        if offset + Int64(data.count) > position { position = offset + Int64(data.count) }
    }

    /// Extends the image to the full partition size so a filesystem that expects trailing space
    /// (ext4 group tables, sparse tails) still mounts.
    func truncate(to size: Int64) throws {
        guard size > max(position, lastWrite) else { return }
        try handle.truncate(atOffset: UInt64(size))
        position = size
        lastWrite = size
    }

    func finish() throws {
        try handle.truncate(atOffset: UInt64(max(position, lastWrite)))
        try handle.close()
    }

    func close() throws {
        try handle.close()
    }
}

// MARK: - ZIP

struct ZipEntry {
    let name: String
    let method: UInt16
    let compressedSize: Int
    let uncompressedSize: Int
    let localOffset: Int
    let isDirectory: Bool
}

final class ZipArchive {
    let url: URL
    private let data: Data
    private(set) var entries: [ZipEntry] = []

    init?(url: URL) {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count > 22 else { return nil }
        self.url = url
        self.data = data
        guard parseDirectory() else { return nil }
    }

    private func parseDirectory() -> Bool {
        var eocd = -1
        let lowest = max(0, data.count - 66_000)
        var i = data.count - 22
        while i >= lowest {
            if data.u32(at: i) == 0x0605_4B50 { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else { return false }
        var count = Int(data.u16(at: eocd + 10))
        var dirOffset = Int(data.u32(at: eocd + 16))
        if count == 0xFFFF || dirOffset == 0xFFFF_FFFF {
            // zip64 end of central directory locator sits right before the EOCD
            let locator = eocd - 20
            if locator >= 0, data.u32(at: locator) == 0x0706_4B50 {
                let z64 = Int(data.u64(at: locator + 8))
                if z64 >= 0, data.u32(at: z64) == 0x0606_4B50 {
                    count = Int(data.u64(at: z64 + 32))
                    dirOffset = Int(data.u64(at: z64 + 48))
                }
            }
        }
        // Bytes in front of the archive shift every offset; the directory ends where the end record starts.
        var prefix = 0
        if eocd >= 20, data.u32(at: eocd - 20) != 0x0706_4B50 {
            prefix = max(0, eocd - (dirOffset + Int(data.u32(at: eocd + 12))))
        }
        dirOffset += prefix
        var cursor = dirOffset
        for _ in 0..<count {
            guard cursor + 46 <= data.count, data.u32(at: cursor) == 0x0201_4B50 else { break }
            let method = data.u16(at: cursor + 10)
            var compressed = Int(data.u32(at: cursor + 20))
            var uncompressed = Int(data.u32(at: cursor + 24))
            let nameLen = Int(data.u16(at: cursor + 28))
            let extraLen = Int(data.u16(at: cursor + 30))
            let commentLen = Int(data.u16(at: cursor + 32))
            let external = data.u32(at: cursor + 38)
            var local = Int(data.u32(at: cursor + 42))
            var name = data.string(at: cursor + 46, length: nameLen)
            if nameLen > 0 {
                let raw = data.subdata(in: (cursor + 46)..<(cursor + 46 + nameLen))
                if let utf8 = String(data: raw, encoding: .utf8) { name = utf8 }
            }
            // zip64 extra field
            if compressed == 0xFFFF_FFFF || uncompressed == 0xFFFF_FFFF || local == 0xFFFF_FFFF {
                var extra = cursor + 46 + nameLen
                let extraEnd = extra + extraLen
                while extra + 4 <= extraEnd {
                    let id = data.u16(at: extra)
                    let size = Int(data.u16(at: extra + 2))
                    if id == 0x0001 {
                        var p = extra + 4
                        if uncompressed == 0xFFFF_FFFF, p + 8 <= extraEnd { uncompressed = Int(data.u64(at: p)); p += 8 }
                        if compressed == 0xFFFF_FFFF, p + 8 <= extraEnd { compressed = Int(data.u64(at: p)); p += 8 }
                        if local == 0xFFFF_FFFF, p + 8 <= extraEnd { local = Int(data.u64(at: p)); p += 8 }
                        break
                    }
                    extra += 4 + size
                }
            }
            local += prefix
            let directory = name.hasSuffix("/") || (external & 0x10) != 0
            entries.append(ZipEntry(name: name, method: method, compressedSize: compressed,
                                    uncompressedSize: uncompressed, localOffset: local, isDirectory: directory))
            cursor += 46 + nameLen + extraLen + commentLen
        }
        return !entries.isEmpty
    }

    func entry(named name: String) -> ZipEntry? {
        entries.first { $0.name == name || $0.name == "system/" + name }
    }

    /// Streams one entry into `output`. One handle per entry: reopening per chunk turns a large
    /// member into thousands of open/write/close cycles.
    func extract(_ entry: ZipEntry, to output: URL) throws {
        FileManager.default.createFile(atPath: output.path, contents: nil)
        let handle = try FileHandle(forWritingTo: output)
        defer { try? handle.close() }
        try extract(entry) { chunk in
            try handle.write(contentsOf: chunk)
        }
    }

    func extract(_ entry: ZipEntry, sink: (Data) throws -> Void) throws {
        let local = entry.localOffset
        guard local + 30 <= data.count, data.u32(at: local) == 0x0403_4B50 else {
            throw ImportError.corrupt("ZIP local header for \(entry.name)")
        }
        let nameLen = Int(data.u16(at: local + 26))
        let extraLen = Int(data.u16(at: local + 28))
        let start = local + 30 + nameLen + extraLen
        let end = start + entry.compressedSize
        guard end <= data.count else { throw ImportError.corrupt("ZIP entry \(entry.name) is truncated") }
        let payload = data.subdata(in: start..<end)
        switch entry.method {
        case 0:
            try sink(payload)
        case 8:
            guard let inflater = RawInflater() else { throw ImportError.corrupt("zlib") }
            var offset = 0
            let chunk = 1 << 20
            while offset < payload.count {
                let stop = min(offset + chunk, payload.count)
                guard let part = inflater.update(payload.subdata(in: offset..<stop)) else {
                    throw ImportError.corrupt("deflate stream of \(entry.name)")
                }
                if !part.isEmpty { try sink(part) }
                offset = stop
            }
        default:
            throw ImportError.unsupported("ZIP compression method \(entry.method) (\(entry.name))")
        }
    }

    func read(_ entry: ZipEntry, limit: Int = 8 << 20) throws -> Data {
        var out = Data()
        try extract(entry) { chunk in
            if out.count < limit { out.append(chunk.prefix(limit - out.count)) }
        }
        return out
    }

    /// Extracts every entry below `destination`, guarding against path traversal.
    func extractAll(to destination: URL) throws {
        let root = destination.standardizedFileURL.path
        for entry in entries {
            let target = destination.appendingPathComponent(entry.name).standardizedFileURL
            guard target.path.hasPrefix(root) else { continue }
            if entry.isDirectory {
                try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
                continue
            }
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try extract(entry, to: target)
        }
    }
}

// MARK: - TAR

struct TarEntry {
    let name: String
    let size: Int
    let type: Character
    let linkName: String
    let dataOffset: Int
    let mode: Int
}

final class TarArchive {
    private let data: Data
    private(set) var entries: [TarEntry] = []

    init?(url: URL) {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        self.data = data
        guard parse() else { return nil }
    }

    init?(data: Data) {
        self.data = data
        guard parse() else { return nil }
    }

    private func octal(_ offset: Int, _ length: Int) -> Int {
        let text = data.string(at: offset, length: length).trimmingCharacters(in: CharacterSet(charactersIn: " \0"))
        return Int(text, radix: 8) ?? 0
    }

    private func parse() -> Bool {
        var offset = 0
        var longName: String?
        var paxPath: String?
        var count = 0
        while offset + 512 <= data.count {
            let block = data.subdata(in: offset..<(offset + 512))
            if block.allSatisfy({ $0 == 0 }) { break }
            var name = data.string(at: offset, length: 100)
            let size = octal(offset + 124, 12)
            let typeChar = Character(UnicodeScalar(data.count > offset + 156 ? data[offset + 156] : 48))
            let magic = data.string(at: offset + 257, length: 6)
            let prefix = magic.hasPrefix("ustar") ? data.string(at: offset + 345, length: 155) : ""
            let link = data.string(at: offset + 157, length: 100)
            if !prefix.isEmpty { name = prefix + "/" + name }
            let dataOffset = offset + 512
            switch typeChar {
            case "L":
                longName = data.string(at: dataOffset, length: size)
                offset = dataOffset + ((size + 511) / 512) * 512
                continue
            case "x":
                paxPath = TarArchive.paxPath(in: data.subdata(in: dataOffset..<min(dataOffset + size, data.count)))
                offset = dataOffset + ((size + 511) / 512) * 512
                continue
            case "g":
                offset = dataOffset + ((size + 511) / 512) * 512
                continue
            default:
                break
            }
            if let longName { name = longName; self.longNameConsumed = true }
            if let paxPath { name = paxPath }
            longName = nil
            paxPath = nil
            entries.append(TarEntry(name: name, size: size, type: typeChar, linkName: link,
                                    dataOffset: dataOffset, mode: octal(offset + 100, 8)))
            count += 1
            offset = dataOffset + ((size + 511) / 512) * 512
        }
        return count > 0
    }

    private var longNameConsumed = false

    private static func paxPath(in data: Data) -> String? {
        var offset = 0
        while offset < data.count {
            guard let space = data[offset..<min(offset + 8, data.count)].firstIndex(of: 0x20) else { return nil }
            let lengthText = String(decoding: data[offset..<space], as: UTF8.self)
            guard let length = Int(lengthText), length > 0, offset + length <= data.count else { return nil }
            let record = data.subdata(in: (space + 1)..<(offset + length - 1))
            let text = String(decoding: record, as: UTF8.self)
            if text.hasPrefix("path=") { return String(text.dropFirst(5)) }
            offset += length
        }
        return nil
    }

    func extract(_ entry: TarEntry, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let end = min(entry.dataOffset + entry.size, data.count)
        try data.subdata(in: entry.dataOffset..<end).write(to: url, options: .atomic)
    }

    func read(_ entry: TarEntry) -> Data {
        let end = min(entry.dataOffset + entry.size, data.count)
        return data.subdata(in: entry.dataOffset..<end)
    }

    func extractAll(to destination: URL) throws {
        let root = destination.standardizedFileURL.path
        for entry in entries {
            let target = destination.appendingPathComponent(entry.name).standardizedFileURL
            guard target.path.hasPrefix(root) else { continue }
            switch entry.type {
            case "5":
                try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            case "2":
                try? FileManager.default.removeItem(at: target)
                try? FileManager.default.createSymbolicLink(atPath: target.path, withDestinationPath: entry.linkName)
            case "0", "\0", "7":
                try extract(entry, to: target)
            default:
                continue
            }
        }
    }
}

// MARK: - Android sparse images

enum AndroidSparse {
    static let magic: UInt32 = 0xED26_FF3A

    static func isSparse(_ data: Data) -> Bool {
        data.count > 28 && data.u32(at: 0) == magic
    }

    /// Converts a sparse image to a raw one, writing holes for DONT_CARE chunks.
    @discardableResult
    static func unsparse(_ input: URL, to output: URL) throws -> Int64 {
        guard let data = try? Data(contentsOf: input, options: .mappedIfSafe), isSparse(data) else {
            throw ImportError.corrupt("not an Android sparse image")
        }
        guard let writer = ImageWriter(url: output) else { throw ImportError.io("cannot create \(output.path)") }
        let blockSize = Int(data.u32(at: 12))
        let totalChunks = Int(data.u32(at: 20))
        var offset = Int(data.u16(at: 8)) // file header size
        var produced: Int64 = 0
        let buffer = [UInt8](repeating: 0, count: blockSize)
        for _ in 0..<totalChunks {
            guard offset + 12 <= data.count else { break }
            let type = data.u16(at: offset)
            let chunkBlocks = Int(data.u32(at: offset + 4))
            let chunkTotal = Int(data.u32(at: offset + 8))
            let body = offset + Int(data.u16(at: 10))
            let bytes = chunkBlocks * blockSize
            switch type {
            case 0xCAC1: // raw
                guard body + bytes <= data.count else { throw ImportError.corrupt("sparse raw chunk") }
                data.subdata(in: body..<(body + bytes)).withUnsafeBytes { raw in
                    if let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) {
                        try? writer.writeBytes(base, count: bytes)
                    }
                }
                produced += Int64(bytes)
            case 0xCAC2: // fill
                guard body + 4 <= data.count else { throw ImportError.corrupt("sparse fill chunk") }
                let value = data.u32(at: body)
                var block = Data()
                var word = value
                let wordData = withUnsafeBytes(of: &word) { Data($0) }
                while block.count < blockSize { block.append(wordData) }
                let fill = block.prefix(blockSize)
                for _ in 0..<chunkBlocks {
                    try writer.write(Data(fill))
                    produced += Int64(blockSize)
                }
            case 0xCAC3: // don't care
                writer.skip(bytes)
                produced += Int64(bytes)
            case 0xCAC4: // crc32
                break
            default:
                throw ImportError.unsupported("sparse chunk type \(String(type, radix: 16))")
            }
            offset += chunkTotal
        }
        try writer.finish()
        return produced
    }

    static func blockSize(_ data: Data) -> Int {
        Int(data.u32(at: 12))
    }

    static func isRawExt4(_ data: Data) -> Bool {
        data.count > 1080 && data.u16(at: 1080) == 0xEF53
    }
}
