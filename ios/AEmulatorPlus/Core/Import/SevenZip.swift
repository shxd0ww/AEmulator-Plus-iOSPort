// 7z reader: the container Odin/Heimdall dumps and repacked firmwares are often shipped in.
// Supports the coder set that firmware archives use: Copy, LZMA, LZMA2, Delta, BCJ x86/ARM, and the
// encoded (compressed) header. Encrypted archives and BCJ2 report a clear error.
import Foundation

enum SevenZipError: LocalizedError {
    case corrupt(String)
    case unsupported(String)

    var errorDescription: String? {
        switch self {
        case .corrupt(let detail): return "7z: \(detail)"
        case .unsupported(let detail): return "7z: \(detail)"
        }
    }
}

struct SevenZipEntry {
    let name: String
    let isDirectory: Bool
    let size: Int64
    let crc: UInt32?
    let folderIndex: Int?
    let offsetInFolder: Int64
}

private struct SevenZipCoder {
    let id: [UInt8]
    let numIn: Int
    let numOut: Int
    let props: [UInt8]
}

private struct SevenZipFolder {
    var coders: [SevenZipCoder] = []
    var packedSizes: [UInt64] = []
    var unpackSizes: [UInt64] = []
    var crc: UInt32?
    var firstPackStream: Int = 0
    var numSubStreams: Int = 1
    var subSizes: [UInt64] = []
    var subCRCs: [UInt32?] = []
}

final class SevenZipArchive {
    private let url: URL
    private let handle: FileHandle
    private var packBase: UInt64 = 0
    private var mainStreams = Streams()
    private var folders: [SevenZipFolder] = []
    private(set) var entries: [SevenZipEntry] = []

    init(url: URL) throws {
        self.url = url
        handle = try FileHandle(forReadingFrom: url)
        let signature = try read(at: 0, count: 32)
        guard signature.count == 32, Array(signature[0..<6]) == [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C] else {
            throw SevenZipError.corrupt("bad signature")
        }
        let nextOffset = SevenZipArchive.le64(signature, 12)
        let nextSize = SevenZipArchive.le64(signature, 20)
        guard nextSize > 0, nextSize < 1 << 30 else { throw SevenZipError.corrupt("bad header size") }
        var header = try read(at: 32 + Int64(nextOffset), count: Int(nextSize))
        guard !header.isEmpty else { throw SevenZipError.corrupt("missing header") }
        if header[0] == 0x17 {
            header = try decodeEncodedHeader(header)
        }
        try parseHeader(header)
    }

    deinit {
        try? handle.close()
    }

    /// Coders, pack and unpack sizes per folder, for diagnostics and the import log.
    var folderSummary: String {
        folders.enumerated().map { index, folder in
            let coders = folder.coders.map { $0.id.map { String(format: "%02x", $0) }.joined() }
                .joined(separator: ",")
            return "folder \(index): coders [\(coders)] packs \(folder.packedSizes) "
                + "unpack \(folder.unpackSizes) subs \(folder.subSizes)"
        }.joined(separator: "\n")
    }

    private static func le64(_ bytes: [UInt8], _ offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in (0..<8).reversed() where offset + index < bytes.count {
            value = (value << 8) | UInt64(bytes[offset + index])
        }
        return value
    }

    private func read(at offset: Int64, count: Int) throws -> [UInt8] {
        try handle.seek(toOffset: UInt64(offset))
        let data = try handle.read(upToCount: count) ?? Data()
        return [UInt8](data)
    }

    // MARK: - numbers and bit vectors

    private struct Reader {
        let bytes: [UInt8]
        var pos = 0

        mutating func byte() throws -> UInt8 {
            guard pos < bytes.count else { throw SevenZipError.corrupt("unexpected end of header") }
            defer { pos += 1 }
            return bytes[pos]
        }

        mutating func bytes(_ count: Int) throws -> [UInt8] {
            guard count >= 0, pos + count <= bytes.count else {
                throw SevenZipError.corrupt("truncated header field")
            }
            defer { pos += count }
            return Array(bytes[pos..<(pos + count)])
        }

        mutating func u32() throws -> UInt32 {
            let value = try bytes(4)
            return UInt32(value[0]) | (UInt32(value[1]) << 8) | (UInt32(value[2]) << 16) | (UInt32(value[3]) << 24)
        }

        mutating func u64() throws -> UInt64 {
            let value = try bytes(8)
            var result: UInt64 = 0
            for index in (0..<8).reversed() {
                result = (result << 8) | UInt64(value[index])
            }
            return result
        }

        mutating func number() throws -> UInt64 {
            let first = try byte()
            var mask: UInt8 = 0x80
            var value: UInt64 = 0
            for index in 0..<8 {
                if first & mask == 0 {
                    value |= UInt64(first & (mask &- 1)) << (8 * index)
                    return value
                }
                value |= UInt64(try byte()) << (8 * index)
                mask >>= 1
            }
            return value
        }

        mutating func bitVector(count: Int) throws -> [Bool] {
            var bits: [Bool] = []
            bits.reserveCapacity(count)
            let byteCount = (count + 7) / 8
            let raw = try bytes(byteCount)
            for index in 0..<count {
                let byte = raw[index / 8]
                bits.append((byte & (0x80 >> UInt8(index % 8))) != 0)
            }
            return bits
        }
    }

    // MARK: - header parsing

    private func decodeEncodedHeader(_ header: [UInt8]) throws -> [UInt8] {
        var reader = Reader(bytes: header)
        guard try reader.byte() == 0x17 else { throw SevenZipError.corrupt("not an encoded header") }
        let streams = try parseStreamsInfo(&reader, packBase: 0)
        guard let folder = streams.folders.first else { throw SevenZipError.corrupt("empty encoded header") }
        return try decodeFolder(folder, streams: streams)
    }

    private struct Streams {
        var packBase: UInt64 = 0
        var packSizes: [UInt64] = []
        var folders: [SevenZipFolder] = []
        var subSizes: [[UInt64]] = []
        var subCRCs: [[UInt32?]] = []
    }

    private func parseStreamsInfo(_ reader: inout Reader, packBase: UInt64) throws -> Streams {
        var streams = Streams()
        streams.packBase = packBase
        var folderStreams: [SevenZipFolder] = []
        var packSizes: [UInt64] = []
        var subSizes: [[UInt64]] = []
        var subCRCs: [[UInt32?]] = []

        var done = false
        while !done {
            guard reader.pos < reader.bytes.count else { break }
            let id = try reader.byte()
            switch id {
            case 0x00:
                done = true
            case 0x06: // kPackInfo
                let base = try reader.number()
                streams.packBase = base
                let count = Int(try reader.number())
                let marker = try reader.byte()
                if marker == 0x09 { // kSize
                    for _ in 0..<count { packSizes.append(try reader.number()) }
                } else if marker != 0x00 {
                    throw SevenZipError.corrupt("pack sizes")
                }
                let next = try reader.byte()
                if next == 0x0A { // kCRC
                    let defined = try reader.byte()
                    var crcs: [UInt32] = []
                    if defined == 1 {
                        for _ in 0..<count { crcs.append(try reader.u32()) }
                    }
                    _ = try reader.byte() // end
                } else if next != 0x00 {
                    throw SevenZipError.corrupt("pack crc")
                }
            case 0x07: // kUnpackInfo
                let marker = try reader.byte()
                guard marker == 0x0B else { throw SevenZipError.corrupt("unpack folders") }
                let count = Int(try reader.number())
                let external = try reader.byte()
                guard external == 0 else { throw SevenZipError.unsupported("external folders") }
                for _ in 0..<count {
                    folderStreams.append(try parseFolder(&reader))
                }
                let next = try reader.byte()
                guard next == 0x0C else { throw SevenZipError.corrupt("unpack sizes") }
                for index in 0..<count {
                    var total = 0
                    for _ in 0..<folderStreams[index].coders.reduce(0, { $0 + $1.numOut }) {
                        let size = try reader.number()
                        folderStreams[index].unpackSizes.append(size)
                        total += 1
                    }
                    _ = total
                }
                let after = try reader.byte()
                if after == 0x0A {
                    let defined = try reader.byte()
                    var crcs: [UInt32] = []
                    if defined == 1 {
                        for _ in 0..<count { crcs.append(try reader.u32()) }
                    }
                    for index in 0..<count {
                        folderStreams[index].crc = index < crcs.count ? crcs[index] : nil
                    }
                    _ = try reader.byte()
                } else if after != 0x00 {
                    throw SevenZipError.corrupt("unpack crc")
                }
            case 0x08: // kSubStreamsInfo
                var sizes: [[UInt64]] = Array(repeating: [], count: folderStreams.count)
                var crcs: [[UInt32?]] = Array(repeating: [], count: folderStreams.count)
                var counts = [Int](repeating: 1, count: folderStreams.count)
                while true {
                    let subId = try reader.byte()
                    if subId == 0x00 { break }
                    if subId == 0x0D { // kNumUnpackStream
                        for index in 0..<folderStreams.count {
                            counts[index] = Int(try reader.number())
                        }
                    } else if subId == 0x09 { // kSize
                        for index in 0..<folderStreams.count {
                            let folder = folderStreams[index]
                            let total = folder.unpackSizes.last ?? 0
                            var sum: UInt64 = 0
                            var list: [UInt64] = []
                            for _ in 1..<max(counts[index], 1) {
                                let size = try reader.number()
                                list.append(size)
                                sum += size
                            }
                            if counts[index] > 0 { list.append(total - sum) }
                            sizes[index] = list
                        }
                    } else if subId == 0x0A { // kCRC
                        // A folder with one substream already has its CRC in UnpackInfo.
                        var digestCount = 0
                        for index in 0..<folderStreams.count {
                            if counts[index] == 1 && folderStreams[index].crc != nil { continue }
                            digestCount += counts[index]
                        }
                        let allDefined = try reader.byte()
                        var defined = [Bool](repeating: true, count: digestCount)
                        if allDefined == 0 {
                            defined = try reader.bitVector(count: digestCount)
                        }
                        for index in 0..<folderStreams.count {
                            crcs[index] = [UInt32?](repeating: nil, count: counts[index])
                        }
                        var cursor = 0
                        for index in 0..<folderStreams.count {
                            if counts[index] == 1 && folderStreams[index].crc != nil { continue }
                            for slot in 0..<counts[index] {
                                if cursor < defined.count && defined[cursor] {
                                    crcs[index][slot] = try reader.u32()
                                }
                                cursor += 1
                            }
                        }
                    } else {
                        throw SevenZipError.corrupt("substreams property \(subId)")
                    }
                }
                for index in 0..<folderStreams.count {
                    if sizes[index].isEmpty {
                        sizes[index] = [folderStreams[index].unpackSizes.last ?? 0]
                    }
                    if crcs[index].isEmpty {
                        crcs[index] = [folderStreams[index].crc]
                    }
                    folderStreams[index].numSubStreams = counts[index]
                    folderStreams[index].subSizes = sizes[index]
                    folderStreams[index].subCRCs = crcs[index]
                }
                subSizes = sizes
                subCRCs = crcs
            default:
                throw SevenZipError.corrupt("streams property \(id)")
            }
        }

        var cursor = 0
        for index in 0..<folderStreams.count {
            folderStreams[index].firstPackStream = cursor
            let packed = folderStreams[index].coders.reduce(0) { $0 + $1.numIn }
                - (folderStreams[index].coders.reduce(0) { $0 + $1.numOut } - 1)
            if cursor + packed <= packSizes.count {
                folderStreams[index].packedSizes = Array(packSizes[cursor..<(cursor + packed)])
            }
            cursor += packed
        }
        streams.folders = folderStreams
        streams.packSizes = packSizes
        streams.subSizes = subSizes
        streams.subCRCs = subCRCs
        return streams
    }

    private func parseFolder(_ reader: inout Reader) throws -> SevenZipFolder {
        var folder = SevenZipFolder()
        let coderCount = Int(try reader.number())
        guard coderCount > 0, coderCount < 32 else { throw SevenZipError.corrupt("coder count") }
        for _ in 0..<coderCount {
            let flags = try reader.byte()
            let idSize = Int(flags & 0x0F)
            let isComplex = (flags & 0x10) != 0
            let hasAttributes = (flags & 0x20) != 0
            let id = try reader.bytes(idSize)
            var numIn = 1
            var numOut = 1
            if isComplex {
                numIn = Int(try reader.number())
                numOut = Int(try reader.number())
            }
            var props: [UInt8] = []
            if hasAttributes {
                let size = Int(try reader.number())
                props = try reader.bytes(size)
            }
            folder.coders.append(SevenZipCoder(id: id, numIn: numIn, numOut: numOut, props: props))
        }
        let totalIn = folder.coders.reduce(0) { $0 + $1.numIn }
        let totalOut = folder.coders.reduce(0) { $0 + $1.numOut }
        guard totalOut > 0, totalIn >= totalOut - 1 else { throw SevenZipError.corrupt("coder streams") }
        for _ in 0..<(totalOut - 1) {
            _ = try reader.number() // input stream index
            _ = try reader.number() // output stream index
        }
        let packedStreams = totalIn - (totalOut - 1)
        if packedStreams > 1 {
            for _ in 0..<packedStreams {
                _ = try reader.number()
            }
        }
        return folder
    }

    private func parseHeader(_ header: [UInt8]) throws {
        var reader = Reader(bytes: header)
        guard try reader.byte() == 0x01 else { throw SevenZipError.corrupt("not a header") }
        var streams = Streams()
        var names: [String] = []
        var emptyStreams: [Bool] = []
        var emptyFiles: [Bool] = []
        var mtimes: [UInt64?] = []

        var done = false
        while !done {
            guard reader.pos < reader.bytes.count else { break }
            let id = try reader.byte()
            switch id {
            case 0x00:
                done = true
            case 0x02: // kArchiveProperties
                while true {
                    let prop = try reader.byte()
                    if prop == 0x00 { break }
                    let size = Int(try reader.number())
                    _ = try reader.bytes(size)
                }
            case 0x03: // kAdditionalStreamsInfo
                _ = try parseStreamsInfo(&reader, packBase: 0)
            case 0x04: // kMainStreamsInfo
                streams = try parseStreamsInfo(&reader, packBase: 0)
                folders = streams.folders
                packBase = streams.packBase
                mainStreams = streams
            case 0x05: // kFilesInfo
                let fileCount = Int(try reader.number())
                emptyStreams = [Bool](repeating: false, count: fileCount)
                emptyFiles = [Bool](repeating: false, count: fileCount)
                mtimes = [UInt64?](repeating: nil, count: fileCount)
                while true {
                    let prop = try reader.byte()
                    if prop == 0x00 { break }
                    let size = Int(try reader.number())
                    let propertyStart = reader.pos
                    switch prop {
                    case 0x0E: // kEmptyStream
                        emptyStreams = try reader.bitVector(count: fileCount)
                    case 0x0F: // kEmptyFile
                        let count = emptyStreams.filter { $0 }.count
                        let bits = try reader.bitVector(count: count)
                        var cursor = 0
                        for index in 0..<fileCount where emptyStreams[index] {
                            if cursor < bits.count { emptyFiles[index] = bits[cursor] }
                            cursor += 1
                        }
                    case 0x11: // kName
                        let external = try reader.byte()
                        guard external == 0 else { throw SevenZipError.unsupported("external names") }
                        var raw = try reader.bytes(size - 1)
                        if raw.count % 2 == 1 { raw.append(0) }
                        var current: [UInt8] = []
                        for index in stride(from: 0, to: raw.count, by: 2) {
                            let unit = UInt16(raw[index]) | (UInt16(raw[index + 1]) << 8)
                            if unit == 0 {
                                names.append(String(decoding: current, as: UTF8.self))
                                current = []
                            } else if unit < 0x80 {
                                current.append(UInt8(unit))
                            } else if unit < 0x800 {
                                current.append(UInt8(0xC0 | (unit >> 6)))
                                current.append(UInt8(0x80 | (unit & 0x3F)))
                            } else {
                                current.append(UInt8(0xE0 | (unit >> 12)))
                                current.append(UInt8(0x80 | ((unit >> 6) & 0x3F)))
                                current.append(UInt8(0x80 | (unit & 0x3F)))
                            }
                        }
                    case 0x14: // kMTime
                        let defined = try reader.bitVector(count: fileCount)
                        _ = try reader.byte() // external
                        for index in 0..<fileCount where defined[index] {
                            mtimes[index] = try reader.u64()
                        }
                    case 0x15: // kWinAttributes
                        let defined = try reader.bitVector(count: fileCount)
                        _ = try reader.byte() // external
                        for index in 0..<fileCount where defined[index] {
                            _ = try reader.u32()
                        }
                    default:
                        break
                    }
                    reader.pos = propertyStart + size
                }
            case 0x18: // kStartPos
                _ = try reader.u64()
                _ = try reader.u64()
            default:
                throw SevenZipError.corrupt("header property \(id)")
            }
        }

        var entries: [SevenZipEntry] = []
        var substream = 0
        var folderIndex = 0
        var offsetInFolder: Int64 = 0
        var substreamInFolder = 0
        for index in 0..<names.count {
            let name = names[index]
            let isEmptyStream = index < emptyStreams.count && emptyStreams[index]
            if isEmptyStream {
                let isDirectory = !(index < emptyFiles.count && emptyFiles[index])
                entries.append(SevenZipEntry(name: name, isDirectory: isDirectory, size: 0, crc: nil,
                                             folderIndex: nil, offsetInFolder: 0))
                continue
            }
            guard folderIndex < folders.count else {
                entries.append(SevenZipEntry(name: name, isDirectory: false, size: 0, crc: nil,
                                             folderIndex: nil, offsetInFolder: 0))
                continue
            }
            let folder = folders[folderIndex]
            let size = substreamInFolder < folder.subSizes.count ? folder.subSizes[substreamInFolder] : 0
            let crc = substreamInFolder < folder.subCRCs.count ? folder.subCRCs[substreamInFolder] : nil
            entries.append(SevenZipEntry(name: name, isDirectory: false, size: Int64(size),
                                         crc: crc, folderIndex: folderIndex, offsetInFolder: offsetInFolder))
            substream += 1
            offsetInFolder += Int64(size)
            substreamInFolder += 1
            if substreamInFolder >= folder.numSubStreams {
                folderIndex += 1
                substreamInFolder = 0
                offsetInFolder = 0
            }
        }
        self.entries = entries
    }

    // MARK: - decoding

    /// Pack streams follow the 32-byte signature header, then the pack position from kPackInfo.
    private func packedData(_ folder: SevenZipFolder, streams: Streams) throws -> [UInt8] {
        var offset = 32 + Int64(streams.packBase)
        for index in 0..<folder.firstPackStream where index < streams.packSizes.count {
            offset += Int64(streams.packSizes[index])
        }
        var data = [UInt8]()
        for size in folder.packedSizes {
            let bytes = try read(at: offset, count: Int(size))
            guard bytes.count == Int(size) else { throw SevenZipError.corrupt("short pack stream") }
            data.append(contentsOf: bytes)
            offset += Int64(size)
        }
        return data
    }

    private func decodeFolder(_ folder: SevenZipFolder, streams: Streams) throws -> [UInt8] {
        let packed = try packedData(folder, streams: streams)
        if folder.coders.count == 1 {
            return try decodeCoder(folder.coders[0], data: packed,
                                   expected: Int(folder.unpackSizes.last ?? 0))
        }
        guard folder.coders.count == 2 else {
            throw SevenZipError.unsupported("coder chain of \(folder.coders.count)")
        }
        // A filter (BCJ/Delta) followed by the compressor; decode the compressor first.
        let first = folder.coders[0]
        let second = folder.coders[1]
        let compressor = isFilter(first) ? second : first
        let filter = isFilter(first) ? first : second
        let intermediate = try decodeCoder(compressor, data: packed,
                                           expected: Int(folder.unpackSizes.last ?? 0))
        return try decodeCoder(filter, data: intermediate,
                               expected: Int(folder.unpackSizes.first ?? 0))
    }

    private func isFilter(_ coder: SevenZipCoder) -> Bool {
        coder.id == [0x03] || coder.id == [0x03, 0x03, 0x01, 0x03] || coder.id == [0x03, 0x03, 0x02, 0x05]
    }

    private func decodeCoder(_ coder: SevenZipCoder, data: [UInt8], expected: Int) throws -> [UInt8] {
        let id = coder.id
        if id == [0x00] { return data }
        if id == [0x21] {
            var out = [UInt8]()
            out.reserveCapacity(min(max(expected, 0), 64 << 20))
            let window = LzmaOutput(dictSize: 1 << 26) { pointer, count in
                out.append(contentsOf: UnsafeBufferPointer(start: pointer, count: count))
            }
            try Lzma2.decode(data, into: window)
            window.finish()
            return out
        }
        if id == [0x03, 0x01, 0x01] {
            guard coder.props.count >= 5 else { throw SevenZipError.corrupt("LZMA properties") }
            let props = LzmaDecoder.properties(from: coder.props[0])
            let dictionary = Int(UInt32(coder.props[1]) | (UInt32(coder.props[2]) << 8)
                                 | (UInt32(coder.props[3]) << 16) | (UInt32(coder.props[4]) << 24))
            var out = [UInt8]()
            let window = LzmaOutput(dictSize: max(dictionary, 4096)) { pointer, count in
                out.append(contentsOf: UnsafeBufferPointer(start: pointer, count: count))
            }
            let decoder = LzmaDecoder(output: window)
            decoder.setProperties(lc: props.lc, lp: props.lp, pb: props.pb)
            var chunk = data
            chunk.append(contentsOf: [UInt8](repeating: 0, count: 16))
            var range = RangeDecoder(chunk)
            try range.reset()
            try decoder.decode(&range, size: expected)
            window.finish()
            return out
        }
        if id == [0x03] {
            let distance = coder.props.first.map { Int($0) + 1 } ?? 1
            return LzmaFilters.delta(data, distance: distance)
        }
        if id == [0x03, 0x03, 0x01, 0x03] {
            return LzmaFilters.bcjX86(data)
        }
        if id == [0x03, 0x03, 0x02, 0x05] {
            return LzmaFilters.bcjArm(data)
        }
        if id == [0x03, 0x03, 0x01, 0x1B] {
            throw SevenZipError.unsupported("BCJ2")
        }
        if id == [0x06, 0xF1, 0x07, 0x01] {
            throw SevenZipError.unsupported("encrypted archive")
        }
        throw SevenZipError.unsupported("coder \(id.map { String(format: "%02x", $0) }.joined())")
    }

    private var folderCache: [Int: URL] = [:]

    private func folderFile(_ index: Int) throws -> URL {
        if let cached = folderCache[index] { return cached }
        let folder = folders[index]
        let data = try decodeFolder(folder, streams: mainStreams)
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("aemu-7z-\(UUID().uuidString)")
        try Data(data).write(to: temp)
        folderCache[index] = temp
        return temp
    }

    func extract(_ entry: SevenZipEntry, to destination: URL) throws {
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        guard !entry.isDirectory, let folderIndex = entry.folderIndex else {
            try Data().write(to: destination)
            return
        }
        let source = try folderFile(folderIndex)
        let handleIn = try FileHandle(forReadingFrom: source)
        defer { try? handleIn.close() }
        try handleIn.seek(toOffset: UInt64(entry.offsetInFolder))
        var remaining = Int(entry.size)
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let handleOut = try FileHandle(forWritingTo: destination)
        defer { try? handleOut.close() }
        while remaining > 0 {
            let chunk = try handleIn.read(upToCount: min(remaining, 4 << 20)) ?? Data()
            if chunk.isEmpty { break }
            try handleOut.write(contentsOf: chunk)
            remaining -= chunk.count
        }
    }

    func extractAll(to destination: URL, progress: ((String, Double) -> Void)? = nil) throws {
        for (index, entry) in entries.enumerated() {
            let target = destination.appendingPathComponent(entry.name)
            if entry.isDirectory {
                try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            } else {
                try extract(entry, to: target)
            }
            progress?(entry.name, Double(index + 1) / Double(max(entries.count, 1)))
        }
        for file in folderCache.values {
            try? FileManager.default.removeItem(at: file)
        }
        folderCache.removeAll()
    }

    func cleanup() {
        for file in folderCache.values {
            try? FileManager.default.removeItem(at: file)
        }
        folderCache.removeAll()
    }
}
