// Firmware containers: Android boot images, OTA payloads, HTC NBH, Motorola SBF, Spreadtrum PAC,
// Sony SIN/FTF, ISO 9660 images, gzip and build.prop metadata.
import Foundation

// MARK: - Android boot image

struct BootImage {
    var kernel: Data
    var ramdisk: Data
    var second: Data?
    var dtb: Data?
    var pageSize: Int
    var headerVersion: Int
    var cmdline: String

    static func parse(_ data: Data) -> BootImage? {
        guard data.count > 64, data.matches(Array("ANDROID!".utf8)) else { return nil }
        let kernelSize = Int(data.u32(at: 8))
        let ramdiskSize = Int(data.u32(at: 16))
        let secondSize = Int(data.u32(at: 24))
        let pageSize = Int(data.u32(at: 36))
        let headerVersion = Int(data.u32(at: 40))
        if headerVersion >= 3 {
            let v3Kernel = Int(data.u64(at: 8))
            let v3Ramdisk = Int(data.u64(at: 16))
            let v3Header = Int(data.u32(at: 20))
            guard v3Header > 0, v3Header <= 4096, data.count >= 4096 + v3Kernel + v3Ramdisk else { return nil }
            let kernel = data.subdata(in: 4096..<(4096 + v3Kernel))
            let ramdisk = data.subdata(in: (4096 + v3Kernel)..<(4096 + v3Kernel + v3Ramdisk))
            var cmdline = ""
            if data.count > 44 {
                let raw = data.subdata(in: 44..<min(44 + 1536, data.count))
                cmdline = String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
            return BootImage(kernel: kernel, ramdisk: ramdisk, second: nil, dtb: nil,
                             pageSize: 4096, headerVersion: headerVersion, cmdline: cmdline)
        }
        guard pageSize >= 512, pageSize <= 65536 else { return nil }
        var cmdline = data.string(at: 64, length: 512)
        if cmdline.isEmpty { cmdline = data.string(at: 608, length: 1024) }
        var offset = pageSize
        func take(_ size: Int) -> Data? {
            guard size > 0, offset + size <= data.count else { return nil }
            let slice = data.subdata(in: offset..<(offset + size))
            offset += ((size + pageSize - 1) / pageSize) * pageSize
            return slice
        }
        guard let kernel = take(kernelSize) else { return nil }
        guard let ramdisk = take(ramdiskSize) else { return nil }
        let second = take(secondSize)
        var dtb: Data? = nil
        if headerVersion >= 2, data.count > 1656 {
            let dtbSize = Int(data.u32(at: 1648))
            if dtbSize > 0, offset + dtbSize <= data.count {
                dtb = data.subdata(in: offset..<(offset + dtbSize))
            }
        }
        return BootImage(kernel: kernel, ramdisk: ramdisk, second: second, dtb: dtb,
                         pageSize: pageSize, headerVersion: headerVersion, cmdline: cmdline)
    }
}

// MARK: - OTA payloads

enum OtaPayload {
    struct Rebuild {
        var bytes: Int64
        /// Bytes the transfer list took from the payload, and the payload's own size.
        var consumed: Int64
        var sourceSize: Int64
    }

    /// Rebuilds system.img from a `system.new.dat(.br)` plus its transfer list.
    static func rebuild(newDat: URL, transferList: URL, output: URL,
                        progress: (Double) -> Void) throws -> Rebuild {
        let source: URL
        var temporary: URL? = nil
        let handle = try? FileHandle(forReadingFrom: newDat)
        let head = (try? handle?.read(upToCount: 8192)) ?? nil
        try? handle?.close()
        let kind = ImageFormats.kind(of: head ?? Data())
        if kind == .brotli || newDat.pathExtension == "br" {
            let raw = newDat.deletingPathExtension()
            let result = raw.path.withCString { output in
                newDat.path.withCString { input in
                    aemu_brotli_decompress_file(input, output)
                }
            }
            guard result == 0, FileManager.default.fileExists(atPath: raw.path) else {
                throw ImportError.corrupt("brotli payload \(newDat.lastPathComponent)")
            }
            source = raw
            temporary = raw
        } else if kind == .xz || kind == .lzma || kind == .gzip || kind == .lz4 || kind == .bzip2 {
            let raw = newDat.deletingPathExtension().appendingPathExtension("raw")
            if kind == .gzip {
                try Gzip.decompress(newDat, to: raw)
            } else {
                let data = [UInt8](try Data(contentsOf: newDat, options: .mappedIfSafe))
                FileManager.default.createFile(atPath: raw.path, contents: nil)
                let out = try FileHandle(forWritingTo: raw)
                defer { try? out.close() }
                let sink: (UnsafePointer<UInt8>, Int) -> Void = { pointer, count in
                    try? out.write(contentsOf: Data(bytes: pointer, count: count))
                }
                switch kind {
                case .xz, .lzma: try Xz.decompress(data, sink: sink)
                case .lz4: try Lz4.decompress(data, sink: sink)
                case .bzip2: try Bzip2.decompress(data, sink: sink)
                default: break
                }
            }
            source = raw
            temporary = raw
        } else {
            source = newDat
        }
        defer { if let temporary { try? FileManager.default.removeItem(at: temporary) } }
        guard let writer = ImageWriter(url: output) else { throw ImportError.io("cannot create \(output.path)") }

        // Some OTAs ship a complete filesystem in system.new.dat and keep the transfer list as
        // release metadata only; writing the list over it would shred the image.
        let probe = (try? FileHandle(forReadingFrom: source)).flatMap { handle -> Data? in
            defer { try? handle.close() }
            return try? handle.read(upToCount: 8192)
        } ?? Data()
        let sourceKind = ImageFormats.kind(of: probe)
        if [.ext4, .erofs, .sparse, .f2fs, .squashfs, .cramfs].contains(sourceKind) {
            try? writer.close()
            try? FileManager.default.removeItem(at: output)
            try FileManager.default.copyItem(at: source, to: output)
            progress(1)
            return Rebuild(bytes: fileSize(output), consumed: 0, sourceSize: fileSize(source))
        }

        let commands = try String(contentsOf: transferList, encoding: .utf8)
            .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard let input = try? FileHandle(forReadingFrom: source) else {
            throw ImportError.io("cannot read \(source.lastPathComponent)")
        }
        defer { try? input.close() }

        let block = 4096
        // Version 1 lists a "start len" pair per line and addresses the output directly. Version 2
        // and later write "<command> <count> <block,block,...>" where every listed block takes the
        // next run of blocks from the source, so the list is the destination, not the position.
        guard let version = Int(commands.first ?? "1") else {
            throw ImportError.corrupt("transfer list version of \(transferList.lastPathComponent)")
        }
        // The block count line is optional: some tools write only the version and then commands.
        let hasBlockCount = commands.count > 1 && Int(commands[1]) != nil
        let totalBlocks = hasBlockCount ? Int(commands[1]) ?? 0 : 0

        if version == 1 {
            for line in commands.dropFirst() {
                let numbers = line.split(separator: " ").compactMap { Int($0) }
                guard numbers.count >= 2 else { continue }
                try writer.seek(to: Int64(numbers[0]) * Int64(block))
                try copy(input, to: writer, bytes: numbers[1] * block)
            }
            try writer.finish()
            return Rebuild(bytes: writer.position, consumed: Int64((try? input.offsetInFile) ?? 0),
                           sourceSize: fileSize(source))
        }

        struct Command {
            let name: String
            let blocks: [Int]
            /// A lenient list writes "new <count>" with no block list; the blocks are then the next
            /// count blocks of the source, in order.
            let sequential: Int
        }
        var parsed: [Command] = []
        var zeroed = Set<Int>()
        for line in commands.dropFirst(hasBlockCount ? 2 : 1) {
            let parts = line.split(separator: " ").map(String.init)
            guard parts.count >= 2 else { continue }
            let numbers = parts[1].split(separator: ",").compactMap { Int($0) }
            guard let count = numbers.first, count >= 0 else { continue }
            let blocks = Array(numbers.dropFirst().prefix(count))
            switch parts[0] {
            case "new":
                parsed.append(Command(name: "new", blocks: blocks,
                                      sequential: blocks.isEmpty ? count : 0))
            case "zero", "erase":
                zeroed.formUnion(blocks)
            default:
                break
            }
        }

        var sourceOffset: UInt64 = 0
        var done = 0
        let total = max(1, parsed.reduce(0) { $0 + max($1.blocks.count, $1.sequential) })
        for command in parsed {
            if command.blocks.isEmpty, command.sequential > 0 {
                try copy(input, to: writer, bytes: command.sequential * block)
                done += command.sequential
                progress(min(1.0, Double(done) / Double(total)))
                continue
            }
            var index = 0
            while index < command.blocks.count {
                if zeroed.contains(command.blocks[index]) {
                    sourceOffset += UInt64(block)
                    index += 1
                    done += 1
                    continue
                }
                // Consecutive destination blocks become one write.
                var run = 1
                while index + run < command.blocks.count,
                      command.blocks[index + run] == command.blocks[index] + run,
                      !zeroed.contains(command.blocks[index + run]) {
                    run += 1
                }
                try writer.seek(to: Int64(command.blocks[index]) * Int64(block))
                try input.seek(toOffset: sourceOffset)
                var remaining = run * block
                while remaining > 0 {
                    guard let chunk = try input.read(upToCount: min(remaining, 4 << 20)), !chunk.isEmpty else {
                        throw ImportError.corrupt("system.new.dat is shorter than its transfer list")
                    }
                    try writer.write(chunk)
                    remaining -= chunk.count
                }
                sourceOffset += UInt64(run * block)
                index += run
                done += run
                progress(min(1.0, Double(done) / Double(total)))
            }
        }
        if totalBlocks > 0 { try writer.truncate(to: Int64(totalBlocks) * Int64(block)) }
        try writer.finish()
        return Rebuild(bytes: writer.position, consumed: Int64((try? input.offsetInFile) ?? 0),
                       sourceSize: fileSize(source))
    }

    private static func copy(_ input: FileHandle, to writer: ImageWriter, bytes: Int) throws {
        var remaining = bytes
        while remaining > 0 {
            guard let chunk = try input.read(upToCount: min(remaining, 4 << 20)), !chunk.isEmpty else {
                throw ImportError.corrupt("system.new.dat is shorter than its transfer list")
            }
            try writer.write(chunk)
            remaining -= chunk.count
        }
    }

    private static func fileSize(_ url: URL) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
    }
}

// MARK: - HTC NBH

enum NbhImage {
    static let magics: [UInt32] = [0x0FF0_A55A, 0x1EA5_43B0]

    static func isNbh(_ head: Data) -> Bool {
        head.count >= 12 && magics.contains(head.u32(at: 0))
    }

    /// Header and item geometry for both NBH dialects: the compact 16-byte table and the RUU
    /// table with 0x100-byte rows whose item type is an ASCII string.
    static func layout(_ head: Data) -> (base: Int, row: Int, count: Int, asciiType: Bool)? {
        guard head.count >= 12 else { return nil }
        switch head.u32(at: 0) {
        case 0x0FF0_A55A:
            let count = Int(head.u32(at: 4))
            return count > 0 && count < 64 ? (0x100, 16, count, false) : nil
        case 0x1EA5_43B0:
            let count = Int(head.u32(at: 8))
            return count > 0 && count < 64 ? (0x800, 0x100, count, true) : nil
        default:
            return nil
        }
    }

    /// Streams the system item out of an NBH without loading the whole file.
    static func extractSystem(from url: URL, to out: URL) throws -> URL? {
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        guard let head = try input.read(upToCount: 0x800 + 64 * 0x100),
              let geometry = layout(head) else { return nil }
        var pick: (offset: Int64, size: Int64)?
        for index in 0..<geometry.count {
            let base = geometry.base + index * geometry.row
            guard base + 16 <= head.count else { break }
            let offset = Int64(head.u32(at: base))
            let size = Int64(head.u32(at: base + 4))
            let type: UInt32 = head.u32(at: base + 8)
            let name = geometry.asciiType
                ? String(decoding: head[(base + 12)..<min(base + 28, head.count)], as: UTF8.self)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
                : head.string(at: base + 12, length: 4)
            guard offset > 0, size > 0 else { continue }
            let looksSystem = name.lowercased().contains("system") || type == 0x03 || type == 0x04
            if looksSystem, pick == nil || size > pick!.size { pick = (offset, size) }
        }
        guard let item = pick else { return nil }
        try? FileManager.default.removeItem(at: out)
        FileManager.default.createFile(atPath: out.path, contents: nil)
        let output = try FileHandle(forWritingTo: out)
        defer { try? output.close() }
        try input.seek(toOffset: UInt64(item.offset))
        var left = item.size
        while left > 0, let chunk = try input.read(upToCount: Int(min(left, 4 << 20))), !chunk.isEmpty {
            try output.write(contentsOf: chunk)
            left -= Int64(chunk.count)
        }
        return out
    }

    /// Extracts the OS (system) item of an HTC NBH/RUU image.
    static func extractSystem(_ data: Data) -> Data? {
        guard data.count > 0x300, data.u32(at: 0) == 0x0FF0_A55A else { return nil }
        let items = Int(data.u32(at: 4))
        guard items > 0, items < 64 else { return nil }
        var best: Data? = nil
        for i in 0..<items {
            let base = 0x100 + i * 16
            guard base + 16 <= data.count else { break }
            let offset = Int(data.u32(at: base))
            let size = Int(data.u32(at: base + 4))
            let type = data.u32(at: base + 8)
            let name = data.string(at: base + 12, length: 4).lowercased()
            guard offset > 0, size > 0, offset + size <= data.count else { continue }
            let payload = data.subdata(in: offset..<(offset + size))
            if name.contains("system") || type == 0x03 || type == 0x04 || AndroidSparse.isRawExt4(payload) || AndroidSparse.isSparse(payload) {
                if best == nil || payload.count > (best?.count ?? 0) { best = payload }
            }
        }
        return best
    }
}

// MARK: - Generic carving for SBF / PAC / SIN

enum CarvedImage {
    /// Finds YAFFS2 partitions inside a container. Old HTC and Samsung firmwares keep their
    /// partitions as raw NAND dumps behind a signed header, so the root object header is the only
    /// reliable marker. The first hit is the system partition on every image in the catalog.
    static func yaffsImages(in data: Data) -> [Data] {
        let geometries = [(2048, 64), (4096, 128), (2048, 0), (4096, 0)]
        var found: [Int] = []
        var offset = 0
        let limit = min(data.count, 512 << 20)
        while offset + 4096 < limit, found.count < 4 {
            if data.u32(at: offset) == 3, data.u32(at: offset + 4) == 1, data[offset + 10] == 0 {
                for (pageSize, spareSize) in geometries {
                    let chunk = pageSize + spareSize
                    guard offset + chunk * 4 <= data.count else { continue }
                    if isObjectHeader(data, at: offset + chunk) {
                        found.append(offset)
                        offset += chunk * 4
                        break
                    }
                }
            }
            offset += 256
        }
        return found.map { data.subdata(in: $0..<data.count) }
    }

    private static func isObjectHeader(_ data: Data, at offset: Int) -> Bool {
        guard offset + 266 <= data.count else { return false }
        let type = data.u32(at: offset)
        guard (1...5).contains(type) else { return false }
        let parent = data.u32(at: offset + 4)
        guard parent >= 1, parent < 1_000_000 else { return false }
        let name = data.string(at: offset + 10, length: 256).split(separator: "\0").first.map(String.init) ?? ""
        return name.allSatisfy { $0.isASCII && !$0.isNewline }
    }

    /// Partitions inside proprietary containers are not sector aligned: a Huawei UPDATE.APP puts
    /// the next section wherever the previous one ended, so the superblock can sit at any offset.
    /// The grid scan runs first, then a magic search picks up the packed containers.
    static let carveStep = 64
    static let ext4Magic = Data([0x53, 0xEF])
    static let sparseMagic = Data([0x3A, 0xFF, 0x26, 0xED])

    /// A `53 EF` pair on its own is common in compressed data, so a candidate also has to carry a
    /// plausible superblock: a block size exponent of at most 6 and a non-zero block count.
    static func looksLikeExt4(_ data: Data, at offset: Int) -> Bool {
        guard offset >= 0, offset + 1100 <= data.count else { return false }
        guard data.u16(at: offset + 1080) == 0xEF53 else { return false }
        let blockSizeExponent = data.u32(at: offset + 1024 + 24)
        let blocks = data.u32(at: offset + 1024 + 4)
        let inodes = data.u32(at: offset + 1024)
        let inodeSize = data.u16(at: offset + 1024 + 88)
        let revision = data.u32(at: offset + 1024 + 76)
        return blockSizeExponent <= 6 && blocks >= 1024
            && inodes >= 16 && inodes < 2_000_000
            && (inodeSize == 0 || [128, 256, 512, 1024].contains(Int(inodeSize)))
            && (revision == 0 || revision == 1)
    }

    /// Bytes an ext4 image declares it occupies, or nil when the buffer does not start with a
    /// plausible superblock.
    static func ext4ClaimedSize(_ data: Data) -> Int64? {
        guard data.count >= 1100, data.u16(at: 1080) == 0xEF53 else { return nil }
        let blockSizeExponent = data.u32(at: 1024 + 24)
        let blocks = data.u32(at: 1024 + 4)
        guard blockSizeExponent <= 6, blocks > 0 else { return nil }
        return Int64(blocks) << (10 + Int64(blockSizeExponent))
    }

    /// A carved partition whose superblock claims more blocks than the file holds came out of an
    /// upload that was cut short, so it cannot be mounted.
    static func isTruncated(_ image: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: image),
              let head = try? handle.read(upToCount: 2048) else { return false }
        try? handle.close()
        let size = (try? FileManager.default.attributesOfItem(atPath: image.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard let claimed = ext4ClaimedSize(head) else { return false }
        return claimed > size
    }

    private static func verifyNotTruncated(_ image: Data, available: Int64) throws {
        guard let claimed = ext4ClaimedSize(image), claimed > available else { return }
        throw ImportError.corrupt("the container is cut short: the system partition declares "
                                  + "\(claimed >> 20) MB but the file holds \(available >> 20) MB")
    }

    /// Every byte offset in `data` where a magic matches, mapped back to the start of the image.
    private static func magicHits(_ data: Data, magic: Data, header: Int) -> [Int] {
        var hits: [Int] = []
        var search = data.startIndex
        while let range = data.range(of: magic, in: search..<data.endIndex) {
            let hit = data.distance(from: data.startIndex, to: range.lowerBound) - header
            if hit >= 0 { hits.append(hit) }
            search = data.index(after: range.lowerBound)
        }
        return hits
    }

    /// Finds the largest embedded ext4 or sparse image by streaming the file, so a 2 GB KDZ is
    /// searched in full without mapping it into memory.
    static func systemImage(from url: URL) throws -> Data? {
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let total = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        guard total > 0 else { return nil }
        let window: Int64 = 1 << 20
        var best: (offset: Int64, length: Int64, truncated: Bool)?
        var carry = Data()
        var position: Int64 = 0
        while position < total {
            let want = Int(min(window, total - position))
            guard let chunk = try input.read(upToCount: want), !chunk.isEmpty else { break }
            var buffer = carry
            buffer.append(chunk)
            let base = position - Int64(carry.count)
            var offset = 0
            while offset + 2048 < buffer.count {
                let sparse = buffer.u32(at: offset) == AndroidSparse.magic
                if sparse || looksLikeExt4(buffer, at: offset) {
                    let absolute = base + Int64(offset)
                    let candidate = carveCandidate(buffer, at: offset, sparse: sparse, available: total - absolute)
                    if best == nil || prefer(candidate, over: (absolute, best!.length, best!.truncated)) {
                        best = (absolute, candidate.length, candidate.truncated)
                    }
                    offset += 4096
                    continue
                }
                offset += Self.carveStep
            }
            if best == nil {
                for hit in magicHits(buffer, magic: ext4Magic, header: 1080) where looksLikeExt4(buffer, at: hit) {
                    let absolute = base + Int64(hit)
                    let candidate = carveCandidate(buffer, at: hit, sparse: false, available: total - absolute)
                    if best == nil || prefer(candidate, over: (absolute, best!.length, best!.truncated)) {
                        best = (absolute, candidate.length, candidate.truncated)
                    }
                }
                for hit in magicHits(buffer, magic: sparseMagic, header: 0) where buffer.u32(at: hit) == AndroidSparse.magic {
                    let absolute = base + Int64(hit)
                    let candidate = carveCandidate(buffer, at: hit, sparse: true, available: total - absolute)
                    if best == nil || prefer(candidate, over: (absolute, best!.length, best!.truncated)) {
                        best = (absolute, candidate.length, candidate.truncated)
                    }
                }
            }
            carry = Data(buffer.suffix(2048))
            position += Int64(chunk.count)
        }
        guard let range = best else { return nil }
        let length = min(range.length, total - range.offset)
        guard length > 8 << 20 else { return nil }
        try input.seek(toOffset: UInt64(range.offset))
        let image = try input.read(upToCount: Int(length)) ?? Data()
        if range.truncated { try verifyNotTruncated(image, available: length) }
        return image
    }

    /// Finds the largest embedded ext4 or sparse image in a proprietary container.
    static func systemImage(in data: Data) throws -> Data? {
        var best: (range: Range<Int>, truncated: Bool)? = nil
        let limit = data.count
        var offset = 0
        while offset + 2048 < limit {
            let sparse = data.u32(at: offset) == AndroidSparse.magic
            if sparse || looksLikeExt4(data, at: offset) {
                let candidate = carveCandidate(data, at: offset, sparse: sparse, available: Int64(limit - offset))
                if best == nil || prefer(candidate, over: (Int64(offset), Int64(best!.range.count), best!.truncated)) {
                    best = (offset..<(offset + Int(candidate.length)), candidate.truncated)
                }
                offset += 4096
                continue
            }
            offset += Self.carveStep
        }
        if best == nil {
            for hit in magicHits(data, magic: ext4Magic, header: 1080) where looksLikeExt4(data, at: hit) {
                let candidate = carveCandidate(data, at: hit, sparse: false, available: Int64(limit - hit))
                if best == nil || prefer(candidate, over: (Int64(hit), Int64(best!.range.count), best!.truncated)) {
                    best = (hit..<(hit + Int(candidate.length)), candidate.truncated)
                }
            }
            for hit in magicHits(data, magic: sparseMagic, header: 0) where data.u32(at: hit) == AndroidSparse.magic {
                let candidate = carveCandidate(data, at: hit, sparse: true, available: Int64(limit - hit))
                if best == nil || prefer(candidate, over: (Int64(hit), Int64(best!.range.count), best!.truncated)) {
                    best = (hit..<(hit + Int(candidate.length)), candidate.truncated)
                }
            }
        }
        guard let range = best else { return nil }
        let image = data.subdata(in: range.range)
        if range.truncated { try verifyNotTruncated(image, available: Int64(range.range.count)) }
        return image
    }

    /// A partition that fits the container beats one that does not (the system partition is the
    /// largest image in a dump), and the larger of two fitting candidates wins.
    private static func prefer(_ candidate: (length: Int64, truncated: Bool),
                               over best: (offset: Int64, length: Int64, truncated: Bool)) -> Bool {
        if candidate.truncated != best.truncated { return !candidate.truncated }
        return candidate.length > best.length
    }

    /// How much of a candidate to carve: a sparse image states its size, an ext4 states its block
    /// count, and a partition that declares more than the container holds is cut short.
    private static func carveCandidate(_ data: Data, at offset: Int, sparse: Bool,
                                       available: Int64) -> (length: Int64, truncated: Bool) {
        if sparse {
            return (Int64(sparseSize(data, at: offset)), false)
        }
        guard let claimed = ext4ClaimedSize(data[offset...]) else { return (available, false) }
        return (min(claimed, available), claimed > available)
    }

    static func bootImage(in data: Data) -> Data? {
        var offset = 0
        while offset + 2048 < data.count {
            if data.matches(Array("ANDROID!".utf8), at: offset) {
                let pageSize = Int(data.u32(at: offset + 36))
                if pageSize >= 512 && pageSize <= 65536 {
                    return data.subdata(in: offset..<data.count)
                }
            }
            offset += 512
        }
        return nil
    }

    private static func sparseSize(_ data: Data, at offset: Int) -> Int {
        let blockSize = Int(data.u32(at: offset + 12))
        let totalBlocks = Int(data.u32(at: offset + 16))
        return min(data.count - offset, totalBlocks * blockSize + 1024)
    }
}

// MARK: - ISO 9660

enum IsoImage {
    /// Reads a file (system.img, system.sfs, install.img) out of an Android-x86 ISO.
    static func extract(_ names: [String], from data: Data) -> (String, Data)? {
        let sector = 2048
        guard data.count > sector * 20, data.string(at: sector * 16 + 1, length: 5) == "CD001" else { return nil }
        let rootRecord = sector * 16 + 156
        guard let rootExtent = extent(data, record: rootRecord) else { return nil }
        var queue: [(extent: Int, size: Int, isDirectory: Bool)] = [rootExtent]
        var visited = 0
        while !queue.isEmpty && visited < 512 {
            let directory = queue.removeFirst()
            visited += 1
            var offset = directory.extent * sector
            let end = min(data.count, offset + max(directory.size, sector))
            while offset + 33 < end {
                let length = Int(data[offset])
                if length == 0 { offset = ((offset / sector) + 1) * sector; continue }
                let nameLength = Int(data[offset + 32])
                if nameLength > 0 && offset + 33 + nameLength <= data.count {
                    var name = data.string(at: offset + 33, length: nameLength)
                    if name.hasSuffix(";1") { name = String(name.dropLast(2)) }
                    if let entry = extent(data, record: offset) {
                        if entry.isDirectory {
                            if name != "." && name != ".." { queue.append((entry.extent, entry.size, entry.isDirectory)) }
                        } else if names.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
                            let start = entry.extent * sector
                            let size = min(entry.size, data.count - start)
                            if size > 0 { return (name, data.subdata(in: start..<(start + size))) }
                        }
                    }
                }
                offset += length
            }
        }
        return nil
    }

    private static func extent(_ data: Data, record: Int) -> (extent: Int, size: Int, isDirectory: Bool)? {
        guard record + 33 < data.count else { return nil }
        let extent = Int(data.u32(at: record + 2))
        let size = Int(data.u32(at: record + 10))
        let flags = data[record + 25]
        guard extent > 0, size >= 0 else { return nil }
        return (extent, size, flags & 0x02 != 0)
    }
}

// MARK: - gzip

enum Gzip {
    static func decompress(_ url: URL, to destination: URL) throws {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
            throw ImportError.io("cannot read \(url.lastPathComponent)")
        }
        var stream = z_stream()
        guard inflateInit2_(&stream, 15 + 16, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw ImportError.io("zlib")
        }
        defer { inflateEnd(&stream) }
        guard let writer = ImageWriter(url: destination) else { throw ImportError.io("cannot create \(destination.path)") }
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        var status: Int32 = Z_OK
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: Bytef.self).baseAddress else { return }
            stream.next_in = UnsafeMutablePointer(mutating: base)
            stream.avail_in = uInt(data.count)
            while status == Z_OK || status == Z_BUF_ERROR {
                let produced: Int = buffer.withUnsafeMutableBytes { out in
                    stream.next_out = out.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(out.count)
                    status = inflate(&stream, Z_NO_FLUSH)
                    return out.count - Int(stream.avail_out)
                }
                if produced > 0 {
                    try? writer.write(Data(buffer[0..<produced]))
                }
                if status == Z_STREAM_END { break }
                if stream.avail_in == 0 && produced < buffer.count { break }
            }
        }
        try writer.finish()
        guard status == Z_STREAM_END || status == Z_OK else {
            throw ImportError.corrupt("gzip stream")
        }
    }
}

// MARK: - build.prop

enum BuildProp {
    static func parse(_ data: Data) -> [String: String] {
        var values: [String: String] = [:]
        let text = String(decoding: data, as: UTF8.self)
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            guard let equals = trimmed.firstIndex(of: "=") else { continue }
            let key = String(trimmed[..<equals]).trimmingCharacters(in: .whitespaces)
            let value = String(trimmed[trimmed.index(after: equals)...]).trimmingCharacters(in: .whitespaces)
            values[key] = value
        }
        return values
    }

    /// Metadata shown in the library, from a parsed build.prop (or an empty dictionary).
    struct Info {
        var release = "4.4"
        var api = 19
        var brand = "Android"
        var model = "Android"
        var buildId = ""
        var skin = "AOSP"
        var abi = "armeabi-v7a"
    }

    static func info(from values: [String: String]) -> Info {
        var info = Info()
        let release = values["ro.build.version.release"] ?? values["ro.build.version.release_or_codename"] ?? "4.4"
        info.release = release
        info.api = Int(values["ro.build.version.sdk"] ?? "") ?? api(forRelease: release)
        info.brand = values["ro.product.brand"] ?? values["ro.product.manufacturer"] ?? "Android"
        info.model = values["ro.product.model"] ?? values["ro.product.device"] ?? "Android"
        info.buildId = values["ro.build.id"] ?? ""
        info.abi = values["ro.product.cpu.abi"] ?? "armeabi-v7a"
        let manufacturer = (values["ro.product.manufacturer"] ?? "").lowercased()
        let brand = (values["ro.product.brand"] ?? "").lowercased()
        let build = (values["ro.build.display.id"] ?? "").lowercased()
        let fingerprint = (values["ro.build.fingerprint"] ?? "").lowercased()
        let all = [manufacturer, brand, build, fingerprint].joined(separator: " ")
        if all.contains("miui") || all.contains("xiaomi") { info.skin = "MIUI" }
        else if all.contains("touchwiz") || all.contains("samsung") { info.skin = "TouchWiz" }
        else if all.contains("sense") || all.contains("htc") { info.skin = "Sense" }
        else if all.contains("cyanogen") || all.contains("lineage") { info.skin = "CyanogenMod" }
        else if all.contains("flyme") || all.contains("meizu") { info.skin = "Flyme" }
        else if all.contains("emui") || all.contains("huawei") || all.contains("honor") { info.skin = "EMUI" }
        else if all.contains("coloros") || all.contains("oppo") || all.contains("realme") { info.skin = "ColorOS" }
        else if all.contains("funtouch") || all.contains("vivo") { info.skin = "Funtouch" }
        else if all.contains("xperia") || all.contains("sony") { info.skin = "Xperia" }
        else if all.contains("motoblur") || all.contains("motorola") { info.skin = "MotoBlur" }
        else if all.contains("hyperos") { info.skin = "HyperOS" }
        else { info.skin = "AOSP" }
        if values["ro.build.characteristics"]?.contains("tv") == true { info.skin = "Android TV" }
        if values["ro.build.characteristics"]?.contains("watch") == true || all.contains("wear") { info.skin = "Wear" }
        return info
    }

    static func api(forRelease release: String) -> Int {
        let parts = release.split(separator: ".").compactMap { Int($0) }
        let major = parts.first ?? 4
        switch major {
        case 1: return 1
        case 2: return parts.count > 1 && parts[1] >= 3 ? 10 : 8
        case 3: return parts.count > 1 && parts[1] >= 2 ? 13 : 11
        case 4:
            guard parts.count > 1 else { return 19 }
            switch parts[1] {
            case 0: return 14
            case 1: return 16
            case 2: return 17
            case 3: return 18
            default: return 19
            }
        case 5: return parts.count > 1 && parts[1] >= 1 ? 22 : 21
        case 6: return 23
        case 7: return parts.count > 1 && parts[1] >= 1 ? 25 : 24
        case 8: return parts.count > 1 && parts[1] >= 1 ? 27 : 26
        case 9: return 28
        case 10: return 29
        case 11: return 30
        case 12: return 31
        case 13: return 33
        case 14: return 34
        case 15: return 35
        case 16: return 36
        case 17: return 37
        default: return 19
        }
    }
}
