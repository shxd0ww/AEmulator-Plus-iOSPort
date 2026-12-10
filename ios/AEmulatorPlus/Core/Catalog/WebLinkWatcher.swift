// A hidden WKWebView used as the last resort of LinkResolver: pages that build their download link
// in JavaScript, need a cookie, or bounce through an interstitial are loaded here, off-screen, and
// the first navigation that looks like a file is handed back. The view never appears and nothing is
// handed to Safari or the share sheet.
import Foundation
#if canImport(WebKit)
import WebKit
#endif

#if canImport(WebKit)
@MainActor
final class WebLinkWatcher: NSObject, WKNavigationDelegate {
    private let start: URL
    private var webView: WKWebView?
    private var continuation: CheckedContinuation<URL, Error>?
    private var timeout: Task<Void, Never>?

    init(url: URL) {
        start = url
        super.init()
    }

    func run() async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            let configuration = WKWebViewConfiguration()
            configuration.defaultWebpagePreferences.allowsContentJavaScript = true
            let view = WKWebView(frame: .zero, configuration: configuration)
            view.navigationDelegate = self
            webView = view
            view.load(URLRequest(url: start))
            timeout = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 40 * 1_000_000_000)
                guard !Task.isCancelled else { return }
                self?.finish(.failure(LinkResolver.Failure.noFileOnPage(start.host ?? start.absoluteString)))
            }
        }
    }

    private func finish(_ result: Result<URL, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        timeout?.cancel()
        timeout = nil
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView = nil
        continuation.resume(with: result)
    }

    private func looksLikeFile(_ url: URL) -> Bool {
        if LinkResolver.hasFileExtension(url) { return true }
        let host = url.host?.lowercased() ?? ""
        return host.contains("mega.nz") || host.contains("mediafire.com") || host.contains("drive.google.com")
            || host.contains("androidfilehost.com") || host.contains("sourceforge.net")
            || host.contains("dl.google.com") || host.contains("archive.org")
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let url = navigationAction.request.url {
            if looksLikeFile(url) && url != start && !LinkResolver.isForbidden(url) {
                decisionHandler(.cancel)
                finish(.success(url))
                return
            }
            if LinkResolver.isForbidden(url) {
                decisionHandler(.cancel)
                finish(.failure(LinkResolver.Failure.forbidden(url.absoluteString)))
                return
            }
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // Pages that set window.location in script can be read back from the DOM.
        webView.evaluateJavaScript("document.location.href") { [weak self] value, _ in
            guard let self, let text = value as? String, let url = URL(string: text),
                  url != self.start, self.looksLikeFile(url) else { return }
            self.finish(.success(url))
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finish(.failure(error))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        finish(.failure(error))
    }
}
#endif
