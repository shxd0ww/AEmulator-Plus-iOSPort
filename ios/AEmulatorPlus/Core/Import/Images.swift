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
    /// Rebuilds system.img from a `system.new.dat(.br)` plus its transfer list.
    static func rebuild(newDat: URL, transferList: URL, output: URL, progress: (Double) -> Void) throws -> Int64 {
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

        let commands = try String(contentsOf: transferList, encoding: .utf8)
            .split(separator: "\n").map(String.init)
        guard let input = try? FileHandle(forReadingFrom: source) else {
            throw ImportError.io("cannot read \(source.lastPathComponent)")
        }
        defer { try? input.close() }
        guard let writer = ImageWriter(url: output) else { throw ImportError.io("cannot create \(output.path)") }

        var sourceOffset: UInt64 = 0
        var totalNewBlocks = 0
        for line in commands {
            let parts = line.split(separator: " ")
            if parts.count == 2, parts[0] == "new" { totalNewBlocks += Int(parts[1]) ?? 0 }
        }
        var doneBlocks = 0
        let block = 4096

        for line in commands {
            let parts = line.split(separator: " ").map(String.init)
            if parts.isEmpty { continue }
            switch parts[0] {
            case "new", "zero", "erase":
                guard parts.count == 2, let count = Int(parts[1]) else { continue }
                let bytes = count * block
                if parts[0] == "new" {
                    var remaining = bytes
                    while remaining > 0 {
                        let chunk = min(remaining, 4 << 20)
                        try input.seek(toOffset: sourceOffset)
                        guard let data = try input.read(upToCount: chunk), !data.isEmpty else {
                            throw ImportError.corrupt("system.new.dat is shorter than its transfer list")
                        }
                        try writer.write(data)
                        sourceOffset += UInt64(data.count)
                        remaining -= data.count
                    }
                } else {
                    writer.skip(bytes)
                }
                doneBlocks += count
                progress(min(1.0, Double(doneBlocks) / Double(max(1, totalNewBlocks))))
            default:
                if parts.count == 2, let start = Int(parts[0]), let length = Int(parts[1]) {
                    // "start,len" ranges describe the final layout; the new/zero commands already emitted them
                    _ = start
                    _ = length
                }
            }
        }
        try writer.finish()
        return writer.position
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
    /// Finds the largest embedded ext4 or sparse image by streaming the file, so a 2 GB KDZ is
    /// searched in full without mapping it into memory.
    static func systemImage(from url: URL) throws -> Data? {
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let total = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        guard total > 0 else { return nil }
        let window: Int64 = 1 << 20
        var best: (offset: Int64, length: Int64)?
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
                let ext4 = buffer.u16(at: offset + 1080) == 0xEF53
                if sparse || ext4 {
                    let absolute = base + Int64(offset)
                    let length = sparse
                        ? Int64(sparseSize(buffer, at: offset))
                        : (total - absolute)
                    if best == nil || length > best!.length { best = (absolute, length) }
                    offset += 4096
                    continue
                }
                offset += 512
            }
            carry = Data(buffer.suffix(2048))
            position += Int64(chunk.count)
        }
        guard let range = best else { return nil }
        let length = min(range.length, total - range.offset)
        guard length > 8 << 20 else { return nil }
        try input.seek(toOffset: UInt64(range.offset))
        return try input.read(upToCount: Int(length))
    }

    /// Finds the largest embedded ext4 or sparse image in a proprietary container.
    static func systemImage(in data: Data) -> Data? {
        var best: Range<Int>? = nil
        let limit = data.count
        var offset = 0
        while offset + 2048 < limit {
            let sparse = data.u32(at: offset) == AndroidSparse.magic
            let ext4 = data.u16(at: offset + 1080) == 0xEF53
            if sparse || ext4 {
                let end = min(data.count, offset + (sparse ? sparseSize(data, at: offset) : data.count - offset))
                if best == nil || (end - offset) > (best!.count) { best = offset..<end }
                offset += 4096
                continue
            }
            offset += 512
        }
        guard let range = best else { return nil }
        return data.subdata(in: range)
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
