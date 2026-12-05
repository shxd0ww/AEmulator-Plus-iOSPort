import Foundation

/// Downloads catalog ROMs and reports the byte counts URLSession actually
/// transfers. Nothing here is timed or simulated.
final class RomDownloader: NSObject, URLSessionDownloadDelegate {
    enum Event: Sendable {
        case progress(received: Int64, total: Int64?)
        case finished(URL)
        case failed(String)
    }

    private var session: URLSession!
    private var handlers: [Int: (Event) -> Void] = [:]
    private var names: [Int: String] = [:]
    private var tasks: [Int: URLSessionDownloadTask] = [:]
    private let lock = NSLock()

    override init() {
        super.init()
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60 * 60 * 6
        configuration.httpMaximumConnectionsPerHost = 4
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    @discardableResult
    func start(url: URL, suggestedName: String, handler: @escaping (Event) -> Void) -> Int {
        let task = session.downloadTask(with: url)
        lock.lock()
        handlers[task.taskIdentifier] = handler
        names[task.taskIdentifier] = suggestedName
        tasks[task.taskIdentifier] = task
        lock.unlock()
        task.resume()
        return task.taskIdentifier
    }

    func cancel(taskID: Int) {
        lock.lock()
        let task = tasks[taskID]
        lock.unlock()
        task?.cancel()
    }

    private func handler(for task: URLSessionTask) -> ((Event) -> Void)? {
        lock.lock()
        defer { lock.unlock() }
        return handlers[task.taskIdentifier]
    }

    private func name(for task: URLSessionTask) -> String {
        lock.lock()
        defer { lock.unlock() }
        return names[task.taskIdentifier] ?? "rom"
    }

    private func finish(_ task: URLSessionTask, event: Event) {
        lock.lock()
        let handler = handlers.removeValue(forKey: task.taskIdentifier)
        names.removeValue(forKey: task.taskIdentifier)
        tasks.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        handler?(event)
    }

    // MARK: URLSessionDownloadDelegate

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil
        handler(for: downloadTask)?(.progress(received: totalBytesWritten, total: total))
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let http = downloadTask.response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        let mime = http?.mimeType?.lowercased() ?? ""

        if status >= 400 || mime.contains("html") || mime.contains("json") || mime.contains("text") {
            try? FileManager.default.removeItem(at: location)
            let reason = status >= 400 ? "HTTP \(status)" : "That link is a web page, not a ROM file."
            finish(downloadTask, event: .failed(reason))
            return
        }

        let rawName = downloadTask.response?.suggestedFilename ?? name(for: downloadTask)
        let fileName = (rawName as NSString).lastPathComponent
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)

        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let destination = directory.appendingPathComponent(fileName.isEmpty ? "rom" : fileName)
            try FileManager.default.moveItem(at: location, to: destination)
            finish(downloadTask, event: .finished(destination))
        } catch {
            finish(downloadTask, event: .failed(error.localizedDescription))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        if (error as NSError).code == NSURLErrorCancelled {
            finish(task, event: .failed("Cancelled"))
        } else {
            finish(task, event: .failed(error.localizedDescription))
        }
    }
}
