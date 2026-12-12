// One HTTP session for every ROM transfer, owned for the life of the process.
//
// The Android app opens a plain HttpURLConnection per request and never has a notion of a screen
// cancelling a download. On iOS a URLSession belongs to whoever created it, so a session created
// per attempt dies with its owner and takes the transfer with it. This is the single session the
// app uses instead: background-configured (a download keeps running while the app is suspended),
// browser user agent, cookies and referer carried across redirects, byte ranges for resume.
import Foundation

/// Receives the callbacks for one task of the shared session.
protocol HttpTaskHandler: AnyObject {
    func didWrite(_ task: URLSessionDownloadTask, bytesWritten: Int64,
                  totalWritten: Int64, totalExpected: Int64)
    func didFinishDownloading(_ task: URLSessionDownloadTask, to location: URL)
    func didComplete(_ task: URLSessionTask, error: Error?)
}

final class HttpSession: NSObject {
    static let shared = HttpSession()

    /// The user agent the Android app sends; file hosts throttle or refuse unknown clients.
    static let userAgent = "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 "
        + "(KHTML, like Gecko) Chrome/124.0.0.0 Mobile Safari/537.36"

    private(set) var session: URLSession!

    private let lock = NSLock()
    private var handlers: [Int: HttpTaskHandler] = [:]

    private override init() {
        let runningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        let config: URLSessionConfiguration
        if runningTests {
            // A background session needs an app container; the test bundle has none.
            config = URLSessionConfiguration.default
        } else {
            config = URLSessionConfiguration.background(withIdentifier: "app.aemu.plus.transfers")
            config.sessionSendsLaunchEvents = true
            config.isDiscretionary = false
        }
        config.waitsForConnectivity = true
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 60 * 60 * 12
        config.httpMaximumConnectionsPerHost = 6
        config.httpShouldSetCookies = true
        config.httpCookieAcceptPolicy = .always
        config.httpCookieStorage = HTTPCookieStorage.shared
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        super.init()
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    func register(_ handler: HttpTaskHandler, for task: URLSessionTask) {
        lock.lock(); handlers[task.taskIdentifier] = handler; lock.unlock()
    }

    func unregister(_ task: URLSessionTask) {
        lock.lock(); handlers.removeValue(forKey: task.taskIdentifier); lock.unlock()
    }

    fileprivate func handler(for task: URLSessionTask) -> HttpTaskHandler? {
        lock.lock(); defer { lock.unlock() }
        return handlers[task.taskIdentifier]
    }

    /// A request as the Android app sends it: browser headers, identity encoding so ranges stay exact.
    static func request(for url: URL, referer: URL? = nil) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        if let referer {
            request.setValue(referer.absoluteString, forHTTPHeaderField: "Referer")
        }
        return request
    }
}

extension HttpSession: URLSessionDownloadDelegate {
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        handler(for: downloadTask)?.didWrite(downloadTask, bytesWritten: bytesWritten,
                                             totalWritten: totalBytesWritten,
                                             totalExpected: totalBytesExpectedToWrite)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        handler(for: downloadTask)?.didFinishDownloading(downloadTask, to: location)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        handler(for: task)?.didComplete(task, error: error)
    }

    /// Redirects are followed, keeping the cookies the host handed out and sending the previous
    /// hop as the referer (MediaFire, SourceForge and archive.org mirrors check it).
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        var next = request
        next.setValue(HttpSession.userAgent, forHTTPHeaderField: "User-Agent")
        next.setValue("*/*", forHTTPHeaderField: "Accept")
        next.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let previous = task.currentRequest?.url {
            next.setValue(previous.absoluteString, forHTTPHeaderField: "Referer")
        }
        if let cookies = HTTPCookieStorage.shared.cookies(for: request.url ?? response.url ?? next.url!) {
            HTTPCookie.requestHeaderFields(with: cookies).forEach { next.setValue($0.value, forHTTPHeaderField: $0.key) }
        }
        completionHandler(next)
    }
}

/// A transfer error that says what actually happened, never "cancelled".
enum TransferError: LocalizedError {
    case http(Int, URL)
    case page(URL, String)
    case short(expected: Int64, got: Int64)
    case cancelled(URL)
    case network(String, URL)

    var errorDescription: String? {
        switch self {
        case .http(let code, let url):
            let host = url.host ?? url.absoluteString
            switch code {
            case 403: return "\(host) refused the request (HTTP 403: the host blocks direct downloads)"
            case 404: return "\(host) says the file is gone (HTTP 404)"
            case 429: return "\(host) is rate limiting (HTTP 429)"
            case 500...599: return "\(host) is having trouble (HTTP \(code))"
            default: return "\(host) answered HTTP \(code)"
            }
        case .page(let url, let type):
            return "\(url.host ?? url.absoluteString) sent a web page (\(type)), not the firmware file"
        case .short(let expected, let got):
            return "the transfer stopped at \(got) of \(expected) bytes"
        case .cancelled(let url):
            return "the connection to \(url.host ?? url.absoluteString) was cut before the file arrived"
        case .network(let why, let url):
            return "\(url.host ?? url.absoluteString): \(why)"
        }
    }

    /// Whether a fresh attempt (with resume) can succeed.
    var isRecoverable: Bool {
        switch self {
        case .http(let code, _): return code == 408 || code == 429 || (500...599).contains(code)
        case .short, .cancelled, .network: return true
        case .page: return false
        }
    }
}
