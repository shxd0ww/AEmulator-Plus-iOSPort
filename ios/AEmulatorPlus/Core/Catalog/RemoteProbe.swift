// Reads just enough of a remote ROM to prove it is a usable archive before a gigabyte is
// downloaded: the container type, the entry that holds the system partition, and the magic of
// that partition. Everything works over HTTP range requests, so a 2 GB image costs a few hundred
// kilobytes to check. The same probe validates a finished download on disk.
import Foundation

/// A remote file read through HTTP range requests.
struct RemoteFile {
    let url: URL
    let size: Int64
    let contentType: String
    let acceptsRanges: Bool
    private let session: URLSession

    /// Archive.org answers 403 to a burst of range requests; the same URL succeeds a few seconds
    /// later. Only those hosts are retried on 403 - a Cloudflare challenge (samfw, forums) is a
    /// deliberate answer and is reported as such.
    static func isRateLimited(_ error: Error) -> Bool {
        if let probe = error as? ProbeError, case .status(let code, let url) = probe {
            let host = (url.host ?? "").lowercased()
            let archive = host == "archive.org" || host.hasSuffix(".archive.org")
            if code == 429 || code >= 500 { return true }
            return archive && code == 403
        }
        if let urlError = error as? URLError {
            return [.timedOut, .networkConnectionLost, .cannotConnectToHost, .dnsLookupFailed,
                    .notConnectedToInternet, .cannotFindHost].contains(urlError.code)
        }
        return false
    }

    static func open(_ url: URL, session: URLSession = .shared) async throws -> RemoteFile {
        var attempt = 0
        while true {
            do { return try await openOnce(url, session: session) }
            catch {
                attempt += 1
                guard attempt <= 3, isRateLimited(error) else { throw error }
                let seconds = Double(attempt * attempt) + Double.random(in: 0...1.5)
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            }
        }
    }

    private static func openOnce(_ url: URL, session: URLSession) async throws -> RemoteFile {
        var request = RemoteProbe.request(for: url)
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        request.timeoutInterval = 90
        var (bytes, response) = try await session.bytes(for: request)
        // A server that ignores the range answers 200 and starts streaming the whole file; reading
        // a handful of bytes and dropping the stream is what keeps a 3 GB probe cheap.
        var head = Data()
        for try await byte in bytes {
            head.append(byte)
            if head.count >= 8 { break }
        }
        if let code = (response as? HTTPURLResponse)?.statusCode, code == 403, url.scheme == "http",
           var upgraded = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            upgraded.scheme = "https"
            if let secure = upgraded.url {
                var retry = RemoteProbe.request(for: secure)
                retry.setValue("bytes=0-0", forHTTPHeaderField: "Range")
                retry.timeoutInterval = 90
                (bytes, response) = try await session.bytes(for: retry)
                head = Data()
                for try await byte in bytes {
                    head.append(byte)
                    if head.count >= 8 { break }
                }
            }
        }
        guard let http = response as? HTTPURLResponse else { throw ProbeError.notHTTP(url) }
        guard (200..<300).contains(http.statusCode) else { throw ProbeError.status(http.statusCode, url) }
        let contentType = http.value(forHTTPHeaderField: "Content-Type") ?? ""
        var size: Int64 = 0
        if let range = http.value(forHTTPHeaderField: "Content-Range"),
           let total = range.split(separator: "/").last, let value = Int64(total) {
            size = value
        } else if let length = http.value(forHTTPHeaderField: "Content-Length") {
            size = Int64(length) ?? 0
        }
        if size <= 1 { throw ProbeError.empty(url) }
        return RemoteFile(url: url, size: size, contentType: contentType,
                          acceptsRanges: http.statusCode == 206, session: session)
    }

    /// Reads up to `length` bytes at `offset`, retrying the rate-limited answers the same way
    /// `open` does: a probe issues several range reads and any one of them can be throttled.
    func read(offset: Int64, length: Int) async throws -> Data {
        var attempt = 0
        while true {
            do { return try await readOnce(offset: offset, length: length) }
            catch {
                attempt += 1
                guard attempt <= 3, RemoteFile.isRateLimited(error) else { throw error }
                let seconds = Double(attempt * attempt) + Double.random(in: 0...1.5)
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            }
        }
    }

    /// A server that ignores ranges (axisgsi and several mirrors answer 200 and stream the whole
    /// 3 GB) is read as a stream and stopped early, so a probe never pulls more than it needs.
    private func readOnce(offset: Int64, length: Int) async throws -> Data {
        guard length > 0 else { return Data() }
        let end = min(offset + Int64(length), size) - 1
        guard end >= offset else { return Data() }
        if !acceptsRanges && size > Int64(length) * 4 {
            return try await stream(offset: offset, length: length)
        }
        var request = RemoteProbe.request(for: url)
        request.setValue("bytes=\(offset)-\(end)", forHTTPHeaderField: "Range")
        request.timeoutInterval = 90
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw ProbeError.status((response as? HTTPURLResponse)?.statusCode ?? -1, url)
        }
        if http.statusCode == 200, offset > 0 {
            let start = Int(offset)
            guard data.count > start else { return Data() }
            return data.subdata(in: start..<min(data.count, start + length))
        }
        return data
    }
}

extension RemoteFile {
    /// Reads the first `length` bytes of a server that ignores range requests, then hangs up.
    func stream(offset: Int64, length: Int) async throws -> Data {
        var request = RemoteProbe.request(for: url)
        request.timeoutInterval = 90
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw ProbeError.status((response as? HTTPURLResponse)?.statusCode ?? -1, url)
        }
        var out = Data()
        out.reserveCapacity(length)
        let skip = Int(min(offset, 64 << 20))
        var index = 0
        for try await byte in bytes {
            if index < skip { index += 1; continue }
            out.append(byte)
            if out.count >= length { break }
        }
        return out
    }
}

enum ProbeError: LocalizedError {
    case notHTTP(URL)
    case status(Int, URL)
    case empty(URL)
    case html(URL)
    case unreadable(String)

    var errorDescription: String? {
        switch self {
        case .notHTTP(let url): return "not an HTTP response: \(url.host ?? url.absoluteString)"
        case .status(let code, let url): return "HTTP \(code) from \(url.host ?? url.absoluteString)"
        case .empty(let url): return "empty file at \(url.host ?? url.absoluteString)"
        case .html(let url): return "the link serves a web page, not a file: \(url.host ?? url.absoluteString)"
        case .unreadable(let why): return why
        }
    }
}

/// What the probe learned about a ROM.
struct ProbeResult {
    enum Container: String {
        case zip, tar, sevenZip, xz, gzip, lz4, bzip2, payload, rawImage, sparse, boot, rar, kdz, nbh, sin, updateApp, unknown
    }

    var container: Container = .unknown
    var systemEntry: String?
    /// ext4, erofs, f2fs, squashfs, cramfs, sparse, payload, super, boot or unknown.
    var systemMagic: String?
    var size: Int64 = 0
    var contentType = ""
    var note = ""

    /// True when a system partition was found and recognised.
    var ok: Bool { systemMagic != nil && systemMagic != "unknown" }
}

enum RemoteProbe {
    static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 "
        + "(KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    static let systemNames = [
        "system.img", "super.img", "payload.bin", "system.new.dat", "system.transfer.list",
        "system.ext4.img", "system_b.img", "system_a.img", "system.img.ext4",
    ]

    /// Every request: no transparent decompression (a ranged read of a .gz must not be decoded by
    /// the session), a browser user agent, and a referer for the hosts that check one.
    static func request(for url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let host = url.host {
            request.setValue("https://\(host)/", forHTTPHeaderField: "Referer")
        }
        return request
    }

    static func probe(_ url: URL, session: URLSession = .shared) async throws -> ProbeResult {
        let file = try await RemoteFile.open(url, session: session)
        return try await probe(file)
    }

    static func probe(_ file: RemoteFile) async throws -> ProbeResult {
        var result = ProbeResult(size: file.size, contentType: file.contentType)
        let head = try await file.read(offset: 0, length: 8192)
        if looksLikeHTML(head) { throw ProbeError.html(file.url) }
        let bytes = [UInt8](head)
        result.container = container(of: bytes, name: file.url.lastPathComponent)

        switch result.container {
        case .zip:
            let index = try await zipIndex(file)
            result.note = "\(index.count) entries"
            for pick in rankedEntries(index).prefix(8) {
                let magic = try await magicOfZipEntry(file, entry: pick)
                if let magic, magic != "unknown" {
                    result.systemEntry = pick.name
                    result.systemMagic = magic
                    break
                }
                if result.systemEntry == nil { result.systemEntry = pick.name }
            }
        case .tar:
            if let pick = try await tarEntry(file) {
                result.systemEntry = pick.name
                result.systemMagic = try await magicOfRawEntry(file, offset: pick.dataOffset, length: pick.size)
            }
        case .xz, .gzip, .lz4, .bzip2:
            result.systemMagic = try await magicOfCompressed(file, container: result.container)
            result.systemEntry = file.url.lastPathComponent
        case .payload:
            result.systemMagic = "payload"
            result.systemEntry = "payload.bin"
        case .sparse:
            result.systemMagic = "sparse"
            result.systemEntry = file.url.lastPathComponent
        case .boot:
            result.systemMagic = "boot"
            result.systemEntry = file.url.lastPathComponent
        case .rawImage:
            result.systemMagic = magic(of: bytes)
            result.systemEntry = file.url.lastPathComponent
        case .sevenZip:
            result.systemMagic = try await magicOfSevenZip(file)
            result.systemEntry = "7z"
        case .updateApp:
            result.systemMagic = "update.app"
            result.systemEntry = file.url.lastPathComponent
            result.note = "Huawei UPDATE.APP"
        case .rar, .kdz, .nbh, .sin:
            // Recognised container whose payload is only reachable after the full download.
            result.systemMagic = result.container.rawValue
            result.systemEntry = file.url.lastPathComponent
            result.note = "payload read after download"
        case .unknown:
            let hex = head.prefix(8).map { String(format: "%02x", $0) }.joined()
            result.note = "unrecognised header \(hex)"
        }
        return result
    }

    // MARK: sniffing

    static func looksLikeHTML(_ data: Data) -> Bool {
        let head = String(decoding: data.prefix(512), as: UTF8.self).lowercased()
        return head.contains("<!doctype html") || head.contains("<html") || head.contains("<head>")
    }

    static func container(of bytes: [UInt8], name: String) -> ProbeResult.Container {
        func has(_ pattern: [UInt8], at offset: Int = 0) -> Bool {
            guard bytes.count >= offset + pattern.count else { return false }
            return Array(bytes[offset..<(offset + pattern.count)]) == pattern
        }
        if has([0x50, 0x4B, 0x03, 0x04]) { return .zip }
        // Huawei UPDATE.APP: a 0x60 byte signed header, then the partition images.
        if has([0x55, 0xAA, 0x5A, 0xA5], at: 0x5C) { return .updateApp }
        // A raw flash dump starts with erased (zero) blocks; the importer carves the partitions out.
        if bytes.count >= 4096, !bytes.prefix(4096).contains(where: { $0 != 0 }) { return .rawImage }
        // A zip behind a vendor header (HTC CLICIMG: 256 bytes) is still a zip.
        if bytes.count > 262, has([0x50, 0x4B, 0x03, 0x04], at: 256) { return .zip }
        if has([0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00]) { return .xz }
        if has([0x1F, 0x8B]) { return .gzip }
        if has([0x04, 0x22, 0x4D, 0x18]) { return .lz4 }
        if has([0x42, 0x5A, 0x68]) { return .bzip2 }
        if has([0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]) { return .sevenZip }
        if has([0x3A, 0xFF, 0x26, 0xED]) { return .sparse }
        if has([0x52, 0x61, 0x72, 0x21, 0x1A, 0x07]) { return .rar }
        if has([0x28, 0x05, 0x00, 0x00, 0x24, 0x38, 0x22, 0x25]) { return .kdz }
        if has([0xB0, 0x43, 0xA5, 0x1E]) { return .nbh }
        if has([0x03, 0x53, 0x49, 0x4E]) { return .sin }
        if has(Array("MMCF".utf8)) { return .sin }
        if has(Array("ANDROID!".utf8)) { return .boot }
        if bytes.count > 262, Array(bytes[257..<262]) == Array("ustar".utf8) { return .tar }
        if name.lowercased().hasSuffix(".tar.md5") || name.lowercased().hasSuffix(".tar") { return .tar }
        if name.lowercased().hasSuffix(".iso") { return .rawImage }
        if name.lowercased().hasSuffix(".nbh") { return .nbh }
        if name.lowercased().hasSuffix(".kdz") || name.lowercased().hasSuffix(".dz") { return .kdz }
        if name.lowercased().hasSuffix(".rar") { return .rar }
        if name.lowercased().hasSuffix(".sin") || name.lowercased().hasSuffix(".ftf") { return .sin }
        if magic(of: bytes) != "unknown" { return .rawImage }
        if name.lowercased().hasSuffix(".img") || name.lowercased().hasSuffix(".bin") { return .rawImage }
        return .unknown
    }

    static func magic(of bytes: [UInt8]) -> String {
        func u32(_ offset: Int) -> UInt32 {
            guard offset + 4 <= bytes.count else { return 0 }
            return UInt32(bytes[offset]) | (UInt32(bytes[offset + 1]) << 8)
                | (UInt32(bytes[offset + 2]) << 16) | (UInt32(bytes[offset + 3]) << 24)
        }
        func u16(_ offset: Int) -> UInt16 {
            guard offset + 2 <= bytes.count else { return 0 }
            return UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
        }
        if u32(0) == 0x7371_7368 { return "squashfs" }
        if u32(0) == 0x28CD_3D45 { return "cramfs" }
        if u16(1080) == 0xEF53 { return "ext4" }
        if u32(1024) == 0xF2F5_2010 { return "f2fs" }
        if u32(1024) == 0xE0F5_E1E2 { return "erofs" }
        if u32(0) == 0xED26_FF3A { return "sparse" }
        if Array(bytes.prefix(4)) == Array("CrAU".utf8) { return "payload" }
        if Array(bytes.prefix(8)) == Array("ANDROID!".utf8) { return "boot" }
        return "unknown"
    }

    // MARK: zip

    struct RemoteZipEntry {
        let name: String
        let method: UInt16
        let compressedSize: Int
        let uncompressedSize: Int
        let localOffset: Int64
    }

    static func zipIndex(_ file: RemoteFile) async throws -> [RemoteZipEntry] {
        let tailLength = Int(min(file.size, 262_144))
        let tail = try await file.read(offset: file.size - Int64(tailLength), length: tailLength)
        var eocd = -1
        var index = tail.count - 22
        while index >= 0 {
            if tail.u32(at: index) == 0x0605_4B50 { eocd = index; break }
            index -= 1
        }
        guard eocd >= 0 else {
            throw ProbeError.unreadable("no ZIP directory in \(file.url.lastPathComponent)")
        }
        var count = Int(tail.u16(at: eocd + 10))
        var dirOffset = Int64(tail.u32(at: eocd + 16))
        var dirSize = Int(tail.u32(at: eocd + 12))
        if count == 0xFFFF || dirOffset == 0xFFFF_FFFF {
            let locator = eocd - 20
            if locator >= 0, tail.u32(at: locator) == 0x0706_4B50 {
                let z64 = Int64(tail.u64(at: locator + 8))
                if z64 >= 0, z64 < file.size {
                    let block = try await file.read(offset: z64, length: 56)
                    if block.count >= 56, block.u32(at: 0) == 0x0606_4B50 {
                        count = Int(block.u64(at: 32))
                        dirSize = Int(block.u64(at: 40))
                        dirOffset = Int64(block.u64(at: 48))
                    }
                }
            }
        }
        guard dirOffset > 0, dirSize > 0 else { throw ProbeError.unreadable("empty ZIP directory") }
        // Bytes in front of the archive (HTC CLICIMG puts a 256 byte header there) shift every offset:
        // the directory must end exactly where the end record starts.
        let eocdAbsolute = file.size - Int64(tail.count) + Int64(eocd)
        let prefix = max(0, eocdAbsolute - (dirOffset + Int64(dirSize)))
        dirOffset += prefix
        let dir = try await file.read(offset: dirOffset, length: min(dirSize, 8 << 20))
        var entries: [RemoteZipEntry] = []
        var cursor = 0
        for _ in 0..<count {
            guard cursor + 46 <= dir.count, dir.u32(at: cursor) == 0x0201_4B50 else { break }
            let method = dir.u16(at: cursor + 10)
            var compressed = Int(dir.u32(at: cursor + 20))
            var uncompressed = Int(dir.u32(at: cursor + 24))
            let nameLen = Int(dir.u16(at: cursor + 28))
            let extraLen = Int(dir.u16(at: cursor + 30))
            let commentLen = Int(dir.u16(at: cursor + 32))
            var local = Int64(dir.u32(at: cursor + 42))
            guard cursor + 46 + nameLen <= dir.count else { break }
            let name = String(decoding: dir.subdata(in: (cursor + 46)..<(cursor + 46 + nameLen)),
                              as: UTF8.self)
            if compressed == 0xFFFF_FFFF || uncompressed == 0xFFFF_FFFF || local == 0xFFFF_FFFF {
                var extra = cursor + 46 + nameLen
                let end = extra + extraLen
                while extra + 4 <= end {
                    let id = dir.u16(at: extra)
                    let size = Int(dir.u16(at: extra + 2))
                    if id == 0x0001 {
                        var p = extra + 4
                        if uncompressed == 0xFFFF_FFFF, p + 8 <= end {
                            uncompressed = Int(dir.u64(at: p)); p += 8
                        }
                        if compressed == 0xFFFF_FFFF, p + 8 <= end {
                            compressed = Int(dir.u64(at: p)); p += 8
                        }
                        if local == 0xFFFF_FFFF, p + 8 <= end {
                            local = Int64(dir.u64(at: p))
                        }
                        break
                    }
                    extra += 4 + size
                }
            }
            entries.append(RemoteZipEntry(name: name, method: method, compressedSize: compressed,
                                          uncompressedSize: uncompressed, localOffset: local + prefix))
            cursor += 46 + nameLen + extraLen + commentLen
        }
        return entries
    }

    /// Every entry that could hold a partition, best first.
    static func rankedEntries(_ entries: [RemoteZipEntry]) -> [RemoteZipEntry] {
        let files = entries.filter { !$0.name.hasSuffix("/") && $0.uncompressedSize > 0 }
        let names = systemNames
        let preferred = files.filter { file in
            let base = (file.name as NSString).lastPathComponent.lowercased()
            return names.contains(base)
        }
        let images = files.filter { $0.name.lowercased().hasSuffix(".img") }
            .sorted { $0.uncompressedSize > $1.uncompressedSize }
        let data = files.filter {
            let name = $0.name.lowercased()
            return name.hasSuffix(".dat") || name.hasSuffix(".bin") || name.hasSuffix(".dat.br")
                || name.hasSuffix(".sin") || name.hasSuffix(".ftf") || name.hasSuffix(".nbh")
                || name.hasSuffix(".iso") || name.hasSuffix(".sfs")
        }
        var seen = Set<String>()
        return (preferred + images + data).filter { seen.insert($0.name).inserted }
    }

    static func chooseEntry(_ entries: [RemoteZipEntry]) -> RemoteZipEntry? {
        let files = entries.filter { !$0.name.hasSuffix("/") && $0.uncompressedSize > 0 }
        for wanted in systemNames {
            if let hit = files.first(where: {
                ($0.name as NSString).lastPathComponent.lowercased() == wanted
            }) {
                return hit
            }
        }
        if let payload = files.first(where: { $0.name.lowercased().hasSuffix("payload.bin") }) {
            return payload
        }
        if let transfer = files.first(where: { $0.name.lowercased().hasSuffix("system.transfer.list") }) {
            return transfer
        }
        let images = files.filter { $0.name.lowercased().hasSuffix(".img") }
        return images.max(by: { $0.uncompressedSize < $1.uncompressedSize })
    }

    static func magicOfZipEntry(_ file: RemoteFile, entry: RemoteZipEntry) async throws -> String? {
        let header = try await file.read(offset: entry.localOffset, length: 30)
        guard header.count == 30, header.u32(at: 0) == 0x0403_4B50 else { return nil }
        let nameLen = Int(header.u16(at: 26))
        let extraLen = Int(header.u16(at: 28))
        let start = entry.localOffset + 30 + Int64(nameLen + extraLen)
        let wanted = min(entry.compressedSize, 2 << 20)
        let raw = try await file.read(offset: start, length: wanted)
        switch entry.method {
        case 0:
            return magic(of: [UInt8](raw))
        case 8:
            guard let inflated = RawInflater()?.update(raw) else { return nil }
            return magic(of: [UInt8](inflated))
        default:
            // bzip2 / lzma / zstd members: the directory is valid, the magic is checked on disk.
            return "unknown"
        }
    }

    // MARK: tar

    struct TarHit {
        let name: String
        let dataOffset: Int64
        let size: Int64
    }

    static func tarEntry(_ file: RemoteFile) async throws -> TarHit? {
        var offset: Int64 = 0
        var best: TarHit?
        var steps = 0
        while offset + 512 <= file.size, steps < 8192 {
            steps += 1
            let block = try await file.read(offset: offset, length: 512)
            guard block.count == 512 else { break }
            if block.prefix(512).allSatisfy({ $0 == 0 }) { break }
            let name = tarName(block)
            let size = tarSize(block)
            let dataOffset = offset + 512
            if size > 0 {
                let lower = name.lowercased()
                if lower.hasSuffix("system.img") || lower.hasSuffix("super.img")
                    || lower.hasSuffix("system.new.dat") || lower.hasSuffix("payload.bin") {
                    let hit = TarHit(name: name, dataOffset: dataOffset, size: size)
                    if lower.hasSuffix("system.img") { return hit }
                    if best == nil { best = hit }
                }
            }
            offset = dataOffset + ((size + 511) / 512) * 512
        }
        return best
    }

    static func tarName(_ block: Data) -> String {
        let raw = block.subdata(in: 0..<100)
        let name = String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        if block.count > 265, Array(block[257..<262]) == Array("ustar".utf8) {
            let prefixRaw = block.subdata(in: 345..<500)
            let prefix = String(decoding: prefixRaw.prefix(while: { $0 != 0 }), as: UTF8.self)
            if !prefix.isEmpty { return prefix + "/" + name }
        }
        return name
    }

    static func tarSize(_ block: Data) -> Int64 {
        let raw = block.subdata(in: 124..<136)
        if raw.first.map({ $0 & 0x80 != 0 }) == true {
            var value: Int64 = 0
            for byte in raw.dropFirst() { value = (value << 8) | Int64(byte) }
            return value
        }
        let text = String(decoding: raw.prefix(while: { $0 != 0 && $0 != 32 }), as: UTF8.self)
        return Int64(text, radix: 8) ?? 0
    }

    static func magicOfRawEntry(_ file: RemoteFile, offset: Int64, length: Int64) async throws -> String? {
        let size = Int(min(length, Int64(8192)))
        let data = try await file.read(offset: offset, length: size)
        return magic(of: [UInt8](data))
    }

    // MARK: compressed images

    static func magicOfCompressed(_ file: RemoteFile, container: ProbeResult.Container) async throws -> String? {
        let prefix = try await file.read(offset: 0, length: Int(min(file.size, Int64(8 << 20))))
        var out: [UInt8] = []
        let sink: (UnsafePointer<UInt8>, Int) -> Void = { pointer, count in
            if out.count < 4096 {
                out.append(contentsOf: UnsafeBufferPointer(start: pointer, count: count))
            }
        }
        do {
            switch container {
            case .xz: Xz.decodePrefix([UInt8](prefix), sink: sink)
            case .gzip:
                if let inflated = RawInflater()?.update(Data(prefix.dropFirst(10))) {
                    out = [UInt8](inflated.prefix(4096))
                }
            case .lz4: try Lz4.decompress([UInt8](prefix), sink: sink)
            case .bzip2: try Bzip2.decompress([UInt8](prefix), sink: sink)
            default: break
            }
        } catch {
            // A truncated prefix ends the stream early; what was decoded is enough for the magic.
        }
        guard !out.isEmpty else { return nil }
        return magic(of: out)
    }

    // MARK: 7z

    static func magicOfSevenZip(_ file: RemoteFile) async throws -> String? {
        let head = try await file.read(offset: 0, length: Int(min(file.size, Int64(4 << 20))))
        _ = head
        // A 7z header is at the tail of the file; the container is valid, the entry is checked
        // after the download.
        return "sevenzip"
    }
}
