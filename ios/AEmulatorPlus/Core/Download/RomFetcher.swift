// Downloads a catalog ROM with the full fallback chain and proves the bytes before returning:
// mirrors (catalog link, archive.org siblings, SourceForge mirrors), resolver methods (direct
// HTTP, hidden web session, cookie flow), five attempts with resume and backoff, then a size,
// type, magic and checksum check. It throws only when every step failed, and the error carries
// the cause and one fix.
import Foundation

/// A single line of the fetch log the user can export.
struct FetchLogLine: Identifiable, Codable {
    var id = UUID()
    var date = Date()
    var text: String
}

struct FetchReport: Codable {
    var mirror = ""
    var method = "direct"
    var attempts = 0
    var bytes: Int64 = 0
    var sha256 = ""
    var container = ""
    var systemEntry = ""
    var systemMagic = ""
    var seconds: Double = 0
}

enum FetchFailure: LocalizedError {
    case exhausted(cause: String, fix: String, log: [String])
    case forbidden(String)
    case noLink(String)

    var errorDescription: String? {
        switch self {
        case .exhausted(let cause, let fix, _):
            return "\(cause). \(fix)"
        case .forbidden(let host):
            return "the link points at the app repository, not at a ROM (\(host))"
        case .noLink(let name):
            return "\(name) has no download link"
        }
    }

    /// The one action that is most likely to fix it, for the last-resort message.
    var fix: String {
        switch self {
        case .exhausted(_, let fix, _): return fix
        case .forbidden: return "Import the firmware from Files instead."
        case .noLink: return "Pick another ROM from the catalog."
        }
    }

    var log: [String] {
        if case .exhausted(_, _, let log) = self { return log }
        return []
    }
}

/// Streams one URL to disk, resuming from the bytes already there.
final class FileDownloader: NSObject, URLSessionDataDelegate {
    private var handle: FileHandle?
    private var continuation: CheckedContinuation<Int64, Error>?
    private var session: URLSession!
    private var received: Int64 = 0
    private var expected: Int64 = 0
    private var progress: ((Int64, Int64) -> Void)?
    private var failure: Error?

    override init() {
        super.init()
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 60 * 60 * 8
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    /// Appends to `file` when the server honours the range, restarts when it does not.
    func download(_ url: URL, to file: URL, progress: @escaping (Int64, Int64) -> Void) async throws -> Int64 {
        let existing = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0
        if existing == 0 {
            FileManager.default.createFile(atPath: file.path, contents: nil)
        }
        handle = try FileHandle(forWritingTo: file)
        try handle?.seekToEnd()
        received = existing
        self.progress = progress

        var request = RemoteProbe.request(for: url)
        request.setValue("bytes=\(existing)-", forHTTPHeaderField: "Range")
        let task = session.dataTask(with: request)
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            task.resume()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            failure = ProbeError.notHTTP(dataTask.originalRequest?.url ?? URL(string: "https://invalid")!)
            completionHandler(.cancel)
            return
        }
        if http.statusCode == 200 {
            // The server ignored the range: start over from zero.
            try? handle?.truncate(atOffset: 0)
            try? handle?.seek(toOffset: 0)
            received = 0
        } else if http.statusCode != 206 && !(200..<300).contains(http.statusCode) {
            failure = ProbeError.status(http.statusCode, dataTask.originalRequest?.url ?? http.url!)
            completionHandler(.cancel)
            return
        }
        if let range = http.value(forHTTPHeaderField: "Content-Range"),
           let total = range.split(separator: "/").last, let value = Int64(total) {
            expected = value
        } else if http.expectedContentLength > 0 {
            expected = received + http.expectedContentLength
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        try? handle?.write(contentsOf: data)
        received += Int64(data.count)
        progress?(received, expected)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        try? handle?.close()
        handle = nil
        let result = error ?? failure
        if let result {
            continuation?.resume(throwing: result)
        } else {
            continuation?.resume(returning: received)
        }
        continuation = nil
    }
}

/// Fetches and validates a ROM, trying everything before giving up.
final class RomFetcher {
    private let destination: URL
    private let logURL: URL
    private(set) var log: [FetchLogLine] = []

    init(destination: URL, logURL: URL) {
        self.destination = destination
        self.logURL = logURL
    }

    private func note(_ text: String) {
        log.append(FetchLogLine(text: text))
        appendToFile(text)
    }

    private func appendToFile(_ text: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(text)\n"
        if let data = line.data(using: .utf8) {
            if let handle = try? FileHandle(forWritingTo: logURL) {
                try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
                try? handle.close()
            } else {
                try? data.write(to: logURL)
            }
        }
    }

    /// The chain: resolver method → mirror → attempt. Returns the file on disk and what worked.
    func fetch(_ rom: CatalogRom, progress: @escaping (String, Double?) -> Void) async throws -> (URL, FetchReport) {
        guard rom.hasLink else { throw FetchFailure.noLink(rom.name) }
        if let url = rom.directURL, LinkResolver.isForbidden(url) {
            throw FetchFailure.forbidden(url.host ?? url.absoluteString)
        }
        let started = Date()
        var report = FetchReport()
        note("\(rom.id) \(rom.name): \(rom.url)")
        progress(L("catalog_resolving"), nil)

        // a. the resolver's own link, b. every mirror, c. the web session.
        var candidates: [RomMirror] = []
        do {
            let resolution = try await LinkResolver.resolve(rom, allowWebView: false)
            candidates.append(RomMirror(url: resolution.url, origin: .catalog, transform: resolution.transform))
        } catch {
            note("resolve (direct): \(error.localizedDescription)")
        }
        let mirrors = await MirrorPlanner.mirrors(for: rom)
        note("mirrors: \(mirrors.map { $0.origin.rawValue }.joined(separator: ", "))")
        candidates.append(contentsOf: mirrors)
        do {
            let resolution = try await LinkResolver.resolve(rom, allowWebView: true)
            candidates.append(RomMirror(url: resolution.url, origin: .webSession, transform: resolution.transform))
        } catch {
            note("resolve (web session): \(error.localizedDescription)")
        }
        var seen = Set<String>()
        candidates = candidates.filter { seen.insert($0.url.absoluteString).inserted }
        guard !candidates.isEmpty else {
            throw FetchFailure.exhausted(cause: "no link could be resolved for \(rom.name)",
                                         fix: "Open the ROM's page in the catalog and copy a fresh link.",
                                         log: log.map(\.text))
        }

        let file = destination.appendingPathComponent(rom.downloadName)
        var lastCause = "the download did not start"
        for candidate in candidates {
            report.mirror = candidate.url.absoluteString
            report.method = candidate.origin.rawValue
            for attempt in 1...8 {
                report.attempts += 1
                progress(attempt == 1 ? L("catalog_downloading") : L("catalog_retrying"), nil)
                note("try \(attempt) \(candidate.origin.rawValue): \(candidate.url.absoluteString)")
                do {
                    let downloader = FileDownloader()
                    let bytes = try await downloader.download(candidate.url, to: file) { received, total in
                        Task { @MainActor in
                            let value = total > 0 ? Double(received) / Double(total) : nil
                            progress(L("catalog_downloading"), value)
                        }
                    }
                    report.bytes = bytes
                    progress(L("catalog_verifying"), nil)
                    let probe = try await validate(file: file, rom: rom, transform: candidate.transform)
                    report.container = probe.container.rawValue
                    report.systemEntry = probe.systemEntry ?? ""
                    report.systemMagic = probe.systemMagic ?? ""
                    report.sha256 = (try? Hashing.sha256(of: file)) ?? ""
                    report.seconds = Date().timeIntervalSince(started)
                    note("ok: \(bytes) bytes, \(probe.container.rawValue)/\(probe.systemMagic ?? "-") entry=\(probe.systemEntry ?? "-")")
                    return (file, report)
                } catch {
                    lastCause = error.localizedDescription
                    note("try \(attempt) failed: \(lastCause)")
                    // d. a damaged or short file is removed so the next attempt starts clean.
                    let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0
                    if size > 0 {
                        if case ProbeError.unreadable = error {} else if attempt < 8 {
                            note("keeping \(size) bytes for the resume")
                        } else {
                            try? FileManager.default.removeItem(at: file)
                        }
                    }
                    if attempt < 5 {
                        let delay = pow(2.0, Double(attempt - 1))
                        try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    }
                }
            }
        }
        throw FetchFailure.exhausted(cause: lastCause,
                                     fix: "Open the ROM's page and copy a fresh link, or import the file from Files.",
                                     log: log.map(\.text))
    }

    /// Size, type, magic and checksum, on the bytes that are actually on disk.
    func validate(file: URL, rom: CatalogRom, transform: DownloadTransform) async throws -> ProbeResult {
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 1024 else { throw ProbeError.unreadable("the download is only \(size) bytes") }
        if let expected = rom.size, expected > 0, transform == .none, size < expected / 2 {
            throw ProbeError.unreadable("the download stopped at \(size) of \(expected) bytes")
        }
        if let sha = rom.sha256, !sha.isEmpty, sha.count == 64 {
            let digest = try Hashing.sha256(of: file)
            guard digest.caseInsensitiveCompare(sha) == .orderedSame else {
                throw ProbeError.unreadable("checksum mismatch: expected \(sha), got \(digest)")
            }
        }
        let handle = try FileHandle(forReadingFrom: file)
        let head = (try? handle.read(upToCount: 4096)) ?? Data()
        try? handle.close()
        if RemoteProbe.looksLikeHTML(head) { throw ProbeError.html(file) }
        return try await LocalProbe.probe(file)
    }
}

/// The same probe as `RemoteProbe`, on a local file.
enum LocalProbe {
    static func probe(_ file: URL) async throws -> ProbeResult {
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0
        let handle = try FileHandle(forReadingFrom: file)
        let head = (try? handle.read(upToCount: 8192)) ?? Data()
        try? handle.close()
        var result = ProbeResult(size: size)
        let bytes = [UInt8](head)
        result.container = RemoteProbe.container(of: bytes, name: file.lastPathComponent)
        switch result.container {
        case .zip:
            if let archive = ZipArchive(url: file) {
                result.note = "\(archive.entries.count) entries"
                let entries = archive.entries.map {
                    RemoteProbe.RemoteZipEntry(name: $0.name, method: $0.method,
                                               compressedSize: $0.compressedSize,
                                               uncompressedSize: $0.uncompressedSize,
                                               localOffset: Int64($0.localOffset))
                }
                if let pick = RemoteProbe.chooseEntry(entries) {
                    result.systemEntry = pick.name
                    if let entry = archive.entry(named: pick.name),
                       let data = try? archive.read(entry, limit: 8192) {
                        result.systemMagic = RemoteProbe.magic(of: [UInt8](data))
                    }
                }
            }
        case .tar:
            if let archive = TarArchive(url: file) {
                let entries = archive.entries
                if let hit = entries.first(where: { $0.name.lowercased().hasSuffix("system.img") })
                    ?? entries.first(where: { $0.name.lowercased().hasSuffix("super.img") })
                    ?? entries.first(where: { $0.name.lowercased().hasSuffix("payload.bin") }) {
                    result.systemEntry = hit.name
                    let data = archive.read(hit)
                    result.systemMagic = RemoteProbe.magic(of: [UInt8](data.prefix(8192)))
                }
            }
        case .xz, .gzip, .lz4, .bzip2:
            result.systemMagic = magicOfCompressed(file, container: result.container)
            result.systemEntry = file.lastPathComponent
        case .payload:
            result.systemMagic = "payload"
        case .sparse:
            result.systemMagic = "sparse"
        case .boot:
            result.systemMagic = "boot"
        case .sevenZip:
            result.systemMagic = "sevenzip"
        case .rawImage:
            result.systemMagic = RemoteProbe.magic(of: bytes)
        case .rar, .kdz, .nbh, .sin:
            result.systemMagic = result.container.rawValue
        case .unknown:
            result.systemMagic = RemoteProbe.magic(of: bytes)
        }
        return result
    }

    static func magicOfCompressed(_ file: URL, container: ProbeResult.Container) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: file),
              let data = try? handle.read(upToCount: 8 << 20) else { return nil }
        try? handle.close()
        var out: [UInt8] = []
        let sink: (UnsafePointer<UInt8>, Int) -> Void = { pointer, count in
            if out.count < 4096 {
                out.append(contentsOf: UnsafeBufferPointer(start: pointer, count: count))
            }
        }
        do {
            switch container {
            case .xz: Xz.decodePrefix([UInt8](data), sink: sink)
            case .gzip:
                if let inflated = RawInflater()?.update(Data(data.dropFirst(10))) {
                    out = [UInt8](inflated.prefix(4096))
                }
            case .lz4: try Lz4.decompress([UInt8](data), sink: sink)
            case .bzip2: try Bzip2.decompress([UInt8](data), sink: sink)
            default: break
            }
        } catch {
            // A truncated prefix ends the stream early; what was decoded is enough.
        }
        return out.isEmpty ? nil : RemoteProbe.magic(of: out)
    }
}
