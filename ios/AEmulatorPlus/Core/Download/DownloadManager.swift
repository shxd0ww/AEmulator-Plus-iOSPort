// Real downloads: a background URLSession that streams the file to disk, reports the bytes it has
// actually received, can be paused and resumed across launches, verifies the checksum and hands the
// file to the importer. Nothing here simulates progress.
import Foundation
import Combine
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum DownloadError: LocalizedError {
    case http(Int)
    case checksum(expected: String, actual: String)
    case empty

    var errorDescription: String? {
        switch self {
        case .http(let code):
            return "\(L("dl_error_http")) \(code)"
        case .checksum(let expected, let actual):
            return "\(L("dl_error_checksum"))\n\(expected)\n\(actual)"
        case .empty:
            return L("dl_error_empty")
        }
    }
}

enum DownloadPhase: Equatable {
    case queued
    case downloading
    case paused
    case verifying
    case extracting
    case finished(String)
    case failed(String)

    var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }

    var isActive: Bool {
        switch self {
        case .queued, .downloading, .verifying, .extracting: return true
        default: return false
        }
    }
}

final class DownloadItem: ObservableObject, Identifiable {
    let id: String
    let url: URL
    let fileName: String
    let expectedSha256: String?
    let romName: String
    let romId: String
    var transform: DownloadTransform = .none
    var attempts: Int = 0
    /// Set only when the user taps cancel; every other -999 is retried instead of shown.
    var cancelledByUser = false

    @Published var received: Int64 = 0
    @Published var total: Int64 = 0
    @Published var phase: DownloadPhase = .queued
    @Published var detail: String = ""
    /// Smoothed bytes per second, measured from the bytes URLSession reports.
    @Published var speed: Int64 = 0
    private var lastSample = Date()
    private var lastBytes: Int64 = 0

    /// Seconds left at the current speed, or nil while the size is unknown.
    var remaining: TimeInterval? {
        guard total > received, speed > 0 else { return nil }
        return Double(total - received) / Double(speed)
    }

    func sampleSpeed(_ bytes: Int64) {
        let now = Date()
        let elapsed = now.timeIntervalSince(lastSample)
        guard elapsed >= 0.5 else { return }
        let instant = Double(bytes - lastBytes) / elapsed
        speed = speed == 0 ? Int64(instant) : Int64(Double(speed) * 0.7 + instant * 0.3)
        lastSample = now
        lastBytes = bytes
    }

    var resumeData: Data?
    var task: URLSessionDownloadTask?

    init(id: String = UUID().uuidString, url: URL, fileName: String, expectedSha256: String?,
         romName: String, romId: String = "", transform: DownloadTransform = .none) {
        self.id = id
        self.url = url
        self.fileName = fileName
        self.expectedSha256 = expectedSha256
        self.romName = romName
        self.romId = romId
        self.transform = transform
    }

    var fraction: Double {
        guard total > 0 else { return 0 }
        return min(1, max(0, Double(received) / Double(total)))
    }

    var isPaused: Bool { phase == .paused }
}

final class DownloadManager: NSObject, ObservableObject {
    static let shared = DownloadManager(destination: SharedFolders.shared.downloads,
                                        backgroundIdentifier: "app.aemu.plus.downloads")

    @Published private(set) var items: [DownloadItem] = []

    /// Called on the main queue when a file is on disk and verified. The receiver imports it and
    /// then calls `complete(_:machineId:)` or `fail(_:message:)`.
    var onReady: ((DownloadItem, URL) -> Void)?

    private let destination: URL
    private let stateQueue = DispatchQueue(label: "app.aemu.downloads.state")
    private var session: URLSession!
    private var byTask: [Int: DownloadItem] = [:]
    private let indexFile: URL
    private(set) var isBackground = false

    var backgroundCompletion: (() -> Void)?

    init(destination: URL, backgroundIdentifier: String?) {
        self.destination = destination
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        try? FileManager.default.createDirectory(at: support.appendingPathComponent("AEmulatorPlus"),
                                                 withIntermediateDirectories: true)
        indexFile = support.appendingPathComponent("AEmulatorPlus/downloads.json")
        super.init()

        let config: URLSessionConfiguration
        if let identifier = backgroundIdentifier {
            config = URLSessionConfiguration.background(withIdentifier: identifier)
            config.sessionSendsLaunchEvents = true
            config.isDiscretionary = false
            isBackground = true
        } else {
            config = URLSessionConfiguration.ephemeral
        }
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 60 * 60 * 8
        config.httpMaximumConnectionsPerHost = 2
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        restore()
    }

    // MARK: public API

    @discardableResult
    func start(url: URL, fileName: String, sha256: String?, romName: String,
               romId: String = "", transform: DownloadTransform = .none) -> DownloadItem {
        let item = DownloadItem(url: url, fileName: sanitize(fileName), expectedSha256: sha256,
                                romName: romName, romId: romId, transform: transform)
        publish { self.items.append(item) }
        enqueue(item)
        return item
    }

    /// The catalog path: the full fallback chain runs behind one item, so the card only ever shows
    /// progress. It ends with the same verification and import hand-off as a plain download.
    @discardableResult
    func startChained(_ rom: CatalogRom) -> DownloadItem {
        let fallback = URL(string: "https://archive.org")!
        let item = DownloadItem(url: rom.directURL ?? fallback, fileName: sanitize(rom.downloadName),
                                expectedSha256: rom.sha256, romName: rom.name, romId: rom.id)
        publish {
            item.phase = .downloading
            item.detail = L("catalog_resolving")
            self.items.insert(item, at: 0)
        }
        let logURL = SharedFolders.shared.documents.appendingPathComponent("rom-download.log")
        let fetcher = RomFetcher(destination: destination, logURL: logURL)
        Task { @MainActor in
            do {
                let (file, report) = try await fetcher.fetch(rom) { step, value in
                    self.publish {
                        item.detail = step
                        if let value, item.total > 0 { item.received = Int64(Double(item.total) * value) }
                    }
                }
                self.publish {
                    item.detail = "\(report.container) \(report.systemMagic)"
                    item.total = report.bytes
                    item.received = report.bytes
                }
                self.adopt(item, file: file)
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                self.fail(item, message: message)
            }
        }
        return item
    }

    func pause(_ item: DownloadItem) {
        guard let task = item.task else { return }
        task.cancel { data in
            self.publish {
                item.resumeData = data
                item.phase = .paused
            }
            self.persist()
        }
    }

    func resume(_ item: DownloadItem) {
        guard item.phase == .paused else { return }
        enqueue(item)
    }

    /// Starts again from zero, for a failed download.
    func retry(_ item: DownloadItem) {
        item.resumeData = nil
        publish {
            item.received = 0
            item.total = 0
            item.detail = ""
        }
        enqueue(item)
    }

    func cancel(_ item: DownloadItem) {
        item.cancelledByUser = true
        item.task?.cancel()
        publish { item.phase = .failed(L("cancel")) }
        persist()
    }

    func remove(_ item: DownloadItem) {
        item.task?.cancel()
        publish { self.items.removeAll { $0.id == item.id } }
        persist()
    }

    func complete(_ item: DownloadItem, machineId: String) {
        publish {
            item.phase = .finished(machineId)
            item.detail = ""
        }
        persist()
    }

    func fail(_ item: DownloadItem, message: String) {
        publish { item.phase = .failed(message) }
        persist()
    }

    // MARK: internals

    private func sanitize(_ name: String) -> String {
        let cleaned = name.replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "firmware.zip" : cleaned
    }

    private func enqueue(_ item: DownloadItem) {
        let task: URLSessionDownloadTask
        if let data = item.resumeData, !data.isEmpty {
            task = session.downloadTask(withResumeData: data)
        } else {
            var request = URLRequest(url: item.url, cachePolicy: .reloadIgnoringLocalCacheData,
                                     timeoutInterval: 60)
            request.setValue(HttpSession.userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue("*/*", forHTTPHeaderField: "Accept")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            task = session.downloadTask(with: request)
        }
        item.task = task
        publish {
            item.phase = .downloading
            item.detail = ""
        }
        stateQueue.sync { byTask[task.taskIdentifier] = item }
        task.resume()
    }

    private func item(for task: URLSessionTask) -> DownloadItem? {
        stateQueue.sync { byTask[task.taskIdentifier] }
    }

    private func publish(_ block: @escaping () -> Void) {
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }

    private func uniqueDestination(for name: String) -> URL {
        try? FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        var target = destination.appendingPathComponent(name)
        var index = 1
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        while FileManager.default.fileExists(atPath: target.path) {
            let candidate = ext.isEmpty ? "\(base)-\(index)" : "\(base)-\(index).\(ext)"
            target = destination.appendingPathComponent(candidate)
            index += 1
        }
        return target
    }

    private func message(for error: Error) -> String {
        if let downloadError = error as? DownloadError {
            return downloadError.localizedDescription
        }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorNotConnectedToInternet: return L("dl_error_offline")
            case NSURLErrorTimedOut: return L("dl_error_timeout")
            case NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost: return L("dl_error_host")
            case NSURLErrorCancelled: return L("cancel")
            default: break
            }
        }
        return ns.localizedDescription
    }

    // MARK: persistence of paused downloads

    private struct Saved: Codable {
        var id: String
        var url: String
        var fileName: String
        var sha256: String?
        var romName: String
        var romId: String = ""
        var received: Int64
        var total: Int64
        var resumeData: Data?
    }

    private func persist() {
        let saved: [Saved] = items.compactMap { item in
            guard item.resumeData != nil || item.phase == .paused else { return nil }
            return Saved(id: item.id, url: item.url.absoluteString, fileName: item.fileName,
                         sha256: item.expectedSha256, romName: item.romName, romId: item.romId,
                         received: item.received, total: item.total, resumeData: item.resumeData)
        }
        guard let data = try? JSONEncoder().encode(saved) else { return }
        try? data.write(to: indexFile, options: .atomic)
    }

    private func restore() {
        guard let data = try? Data(contentsOf: indexFile),
              let saved = try? JSONDecoder().decode([Saved].self, from: data) else { return }
        var restored: [DownloadItem] = []
        for entry in saved {
            guard let url = URL(string: entry.url) else { continue }
            let item = DownloadItem(id: entry.id, url: url, fileName: entry.fileName,
                                    expectedSha256: entry.sha256, romName: entry.romName,
                                    romId: entry.romId)
            item.received = entry.received
            item.total = entry.total
            item.resumeData = entry.resumeData
            item.phase = .paused
            restored.append(item)
        }
        if !restored.isEmpty {
            publish { self.items.append(contentsOf: restored) }
        }
    }
}

extension DownloadManager: URLSessionDownloadDelegate {
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let item = item(for: downloadTask) else { return }
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : item.total
        publish {
            item.received = totalBytesWritten
            item.total = total
            item.sampleSpeed(totalBytesWritten)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let item = item(for: downloadTask) else { return }
        if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            try? FileManager.default.removeItem(at: location)
            fail(item, message: DownloadError.http(http.statusCode).localizedDescription)
            return
        }
        adopt(item, file: location)
    }

    /// Moves a finished file into place, checks it, and hands it to the importer.
    func adopt(_ item: DownloadItem, file: URL) {
        do {
            let target = uniqueDestination(for: item.fileName)
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.moveItem(at: file, to: target)
            if case .mega(let key, let nonce) = item.transform {
                let plain = target.deletingPathExtension().appendingPathExtension("mega-decrypted")
                try MegaDecryptor.decrypt(target, to: plain, key: key, nonce: nonce)
                try? FileManager.default.removeItem(at: target)
                try FileManager.default.moveItem(at: plain, to: target)
            }
            publish { item.phase = .verifying }
            let attributes = try? FileManager.default.attributesOfItem(atPath: target.path)
            let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
            guard size > 0 else { throw DownloadError.empty }
            let digest = try Hashing.sha256(of: target)
            if let expected = item.expectedSha256?.lowercased(), !expected.isEmpty, expected != digest {
                try? FileManager.default.removeItem(at: target)
                throw DownloadError.checksum(expected: expected, actual: digest)
            }
            publish {
                item.received = size
                item.total = size
                item.detail = "sha256 \(digest)"
                item.phase = .extracting
            }
            DispatchQueue.main.async { self.onReady?(item, target) }
        } catch {
            fail(item, message: message(for: error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let item = item(for: task), let error else { return }
        let ns = error as NSError
        if let data = ns.userInfo[NSURLSessionDownloadTaskResumeData] as? Data, !data.isEmpty {
            publish {
                item.resumeData = data
                item.phase = .paused
            }
            persist()
        } else if !item.phase.isFailed {
            // A dropped connection is retried a few times before the failure is shown.
            // -999 is what iOS reports when a task is torn down by the system (suspension, a
            // connection reset, a delegate that cancelled a body). Unless the user asked for it,
            // that is a retryable interruption, not an answer.
            let userAsked = item.cancelledByUser
            let retryable = !userAsked && (ns.domain == NSURLErrorDomain)
            if retryable, item.attempts < 5 {
                item.attempts += 1
                publish { item.phase = .queued }
                let delay = Double(item.attempts) * 2
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { self.enqueue(item) }
            } else if ns.code == NSURLErrorCancelled, !userAsked {
                fail(item, message: TransferError.cancelled(item.url).localizedDescription)
            } else {
                fail(item, message: message(for: error))
            }
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async {
            self.backgroundCompletion?()
            self.backgroundCompletion = nil
        }
    }
}
