// Turns a catalog link into the file it points at, inside the app. Every ROM link the catalogs
// carry is handled here: direct files, archive.org items, Google Drive, MEGA, MediaFire,
// AndroidFileHost, SourceForge, GitHub releases, Samsung firmware pages, the AE forum file host,
// XDA threads and plain blog pages. Nothing in this file opens a browser or the share sheet; when a
// host needs JavaScript or cookies the last resort is a hidden WKWebView that stays in the app.
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(WebKit)
import WebKit
#endif

enum HostStrategy: String, CaseIterable {
    case direct
    case archiveItem
    case drive
    case mega
    case mediaFire
    case androidFileHost
    case sourceForge
    case samsungFirmware
    case aeForum
    case xdaThread
    case blogPage
    case htmlScrape
    case webView
}

/// What the downloader has to do with the bytes after they arrive.
enum DownloadTransform: Equatable {
    case none
    /// MEGA: AES-128-CTR with the key and nonce from the link's fragment.
    case mega(key: Data, nonce: Data)
}

struct LinkResolution {
    let url: URL
    let strategy: HostStrategy
    let transform: DownloadTransform
    let note: String?
}

enum LinkResolver {
    enum Failure: LocalizedError {
        case unresolved(String)
        case forbidden(String)
        case noFileOnPage(String)
        /// The host only hands out the file to a real browser session (cookies, JS, interstitial).
        case needsWebView(String)

        var errorDescription: String? {
            switch self {
            case .unresolved(let host): return "\(L("dl_error_unresolved")) \(host)"
            case .forbidden(let url): return "\(L("dl_error_forbidden")) \(url)"
            case .noFileOnPage(let host): return "\(L("dl_error_no_file")) \(host)"
            case .needsWebView(let host): return "\(L("dl_error_no_file")) \(host)"
            }
        }
    }

    /// The AEmulator Plus repository is never a ROM. Any link pointing at it is a catalog bug.
    static func isForbidden(_ url: URL) -> Bool {
        let host = url.host?.lowercased() ?? ""
        guard host == "github.com" || host == "www.github.com" else { return false }
        return url.path.lowercased().hasPrefix("/somerandomusernam2/aemulator-plus")
    }

    static let fileExtensions: Set<String> = [
        "zip", "tar", "tgz", "gz", "xz", "bz2", "7z", "rar", "img", "bin", "ftf", "tar.md5",
        "md5", "simg", "iso", "lz4", "zst", "payload", "apk", "ozip", "kdz", "tot", "dz",
    ]

    static func hasFileExtension(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return !ext.isEmpty && fileExtensions.contains(ext)
    }

    /// Hosts that serve the file at the URL they are given.
    private static let directHosts = [
        "dl.google.com", "dl-ssl.google.com", "android.googleapis.com", "storage.googleapis.com",
        "cdnorg.d.miui.com", "bn.d.miui.com", "bigota.d.miui.com", "ultimateota.d.miui.com",
        "mirrors-hmd-1.lolinet.com", "droidbasement.com", "dl1.samsony.net", "dosdude1.com",
        "s-config.com", "www.s-config.com", "fireos-tablet-src.s3.amazonaws.com",
        "axisgsi.dolbaeb.me", "firmware.center", "objects.githubusercontent.com",
    ]

    /// The strategy for a link, decided from the URL alone so it can be checked without network.
    static func strategy(for url: URL) -> HostStrategy {
        let host = url.host?.lowercased() ?? ""
        let path = url.path.lowercased()
        if isForbidden(url) { return .webView }
        // A Wayback replay (`/web/<stamp>if_/<original>`) serves the archived bytes directly.
        if host.hasPrefix("web.archive.org"), path.hasPrefix("/web/") { return .direct }
        if host.hasSuffix("archive.org") || host.hasSuffix("archive.org:443") {
            // Item pages, and download URLs whose file name was mangled by a stripped signature,
            // need the metadata lookup; a plain /download/<id>/<file.zip> is the file itself.
            if path.hasPrefix("/details/") { return .archiveItem }
            // Every /download/ URL goes through the metadata lookup: stale file names and
            // stripped signature tails are repaired there, and a missing file is reported early.
            return .archiveItem
        }
        if host.contains("drive.google.com") || host.contains("drive.usercontent.google.com") {
            return .drive
        }
        if host.hasSuffix("mega.nz") || host.hasSuffix("mega.co.nz") { return .mega }
        if host.contains("mediafire.com") { return .mediaFire }
        if host.contains("androidfilehost.com") { return .androidFileHost }
        if host.contains("sourceforge.net") { return .sourceForge }
        if host.contains("samfw.com") { return .samsungFirmware }
        if host.contains("aeforum.uxazuu.space") { return .aeForum }
        if host.contains("xdaforums.com") || host.contains("forum.xda-developers.com") { return .xdaThread }
        if host.contains("stockrom.net") { return .blogPage }
        if directHosts.contains(host) { return .direct }
        if host.contains("github.com") && path.contains("/releases/download/") { return .direct }
        if hasFileExtension(url) { return .direct }
        return .htmlScrape
    }

    static var session: URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 120
        config.httpAdditionalHeaders = [
            // Desktop UA: file hosts (MediaFire, SourceForge, samfw) serve their direct links only
            // to desktop browsers; the mobile page hides them behind JavaScript.
            "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
                + "(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36",
            "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
            "Accept-Language": "en-US,en;q=0.9",
        ]
        return URLSession(configuration: config)
    }

    /// Resolves a ROM's link to the file it names. Never returns the repository, never opens a
    /// browser: when a host only answers a real browser session, a hidden WKWebView does the work
    /// (unless `allowWebView` is false, which the catalog audit uses to report such hosts).
    static func resolve(_ rom: CatalogRom, allowWebView: Bool = true) async throws -> LinkResolution {
        guard let url = rom.directURL else { throw Failure.unresolved(rom.name) }
        if isForbidden(url) { throw Failure.forbidden(url.absoluteString) }
        do {
            return try await resolveOnce(url)
        } catch let failure as Failure {
            switch failure {
            case .forbidden, .unresolved:
                throw failure
            case .noFileOnPage, .needsWebView:
                guard allowWebView else { throw Failure.needsWebView(url.host ?? url.absoluteString) }
                return try await webViewResolve(url)
            }
        }
    }

    static func resolveOnce(_ url: URL) async throws -> LinkResolution {
        // pixeldrain: /u/<id> is the page, /api/file/<id> is the file.
        if (url.host ?? "").lowercased().hasSuffix("pixeldrain.com") {
            let parts = url.pathComponents.filter { $0 != "/" }
            if parts.count >= 2, parts[0] == "u",
               let file = URL(string: "https://pixeldrain.com/api/file/\(parts[1])?download") {
                return LinkResolution(url: file, strategy: .direct, transform: .none, note: nil)
            }
            return LinkResolution(url: url, strategy: .direct, transform: .none, note: nil)
        }
        switch strategy(for: url) {
        case .direct:
            return LinkResolution(url: url, strategy: .direct, transform: .none, note: nil)
        case .archiveItem:
            return LinkResolution(url: try await archiveFile(for: url), strategy: .archiveItem,
                                  transform: .none, note: nil)
        case .drive:
            return LinkResolution(url: try await driveFile(for: url), strategy: .drive,
                                  transform: .none, note: nil)
        case .mega:
            return try await megaFile(for: url)
        case .mediaFire:
            return LinkResolution(url: try await scrape(url, patterns: [
                #"(https://download[0-9]*\.mediafire\.com/[^"'<>\\ ]+)"#,
                ##"href="(https?://[^"]*mediafire\.com/file/[^"]*)"##,
            ], host: "mediafire.com"), strategy: .mediaFire, transform: .none, note: nil)
        case .androidFileHost:
            let file = try await scrape(url, patterns: [
                #"(https://[a-z0-9.-]*androidfilehost\.com/[^"'<>\\ ]+)"#,
                #"window\.location\.href\s*=\s*'([^']+)'"#,
                #"id="download_button"[^>]*href="([^"]+)""#,
            ], host: "androidfilehost.com")
            return LinkResolution(url: file, strategy: .androidFileHost, transform: .none, note: nil)
        case .sourceForge:
            return LinkResolution(url: try await sourceForgeFile(for: url), strategy: .sourceForge,
                                  transform: .none, note: nil)
        case .samsungFirmware:
            let file = try await scrape(url, patterns: [
                #"(https://[^"'<>\\ ]*samfw\.com/[^"'<>\\ ]*/download[^"'<>\\ ]*)"#,
                #"(https://dl\.samfw\.com/[^"'<>\\ ]+)"#,
                #"(https://[^"'<>\\ ]+\.(?:zip|tar\.md5|rar|7z))"#,
            ], host: "samfw.com")
            return LinkResolution(url: file, strategy: .samsungFirmware, transform: .none, note: nil)
        case .aeForum:
            if let hosted = try await hostedLink(on: url) { return hosted }
            let file = try await scrape(url, patterns: [
                #"(https?://[^"'<>\\ ]+/d/[0-9]+/file[^"'<>\\ ]*)"#,
                #"(https?://[^"'<>\\ ]+\.(?:zip|tar|gz|img|bin|7z|rar))"#,
            ], host: "aeforum.uxazuu.space")
            return LinkResolution(url: file, strategy: .aeForum, transform: .none, note: nil)
        case .xdaThread:
            if let hosted = try await hostedLink(on: url) { return hosted }
            let file = try await scrape(url, patterns: [
                #"(https://[^"'<>\\ ]*xdaforums\.com/attachments/[^"'<>\\ ]+)"#,
                ##"href="(https?://[^"]+\.(?:zip|tar\.md5|img|bin|7z|rar|gz))""##,
            ], host: "xdaforums.com")
            return LinkResolution(url: file, strategy: .xdaThread, transform: .none, note: nil)
        case .blogPage, .htmlScrape:
            if let hosted = try await hostedLink(on: url) { return hosted }
            let file = try await scrape(url, patterns: [
                ##"href="(https?://[^"]+\.(?:zip|tar\.md5|tar|tgz|gz|img|bin|7z|rar|ftf|kdz|ozip))""##,
                #"(https?://[^"'<>\\ ]+\.(?:zip|tar\.md5|tar|tgz|gz|img|bin|7z|rar|ftf|kdz|ozip))"#,
            ], host: url.host ?? "")
            return LinkResolution(url: file, strategy: strategy(for: url), transform: .none, note: nil)
        case .webView:
            throw Failure.needsWebView(url.host ?? url.absoluteString)
        }
    }

    // MARK: archive.org

    /// archive.org item metadata: the real file names live there. Catalog links often carry a
    /// mangled name (a signature glued onto the extension), so the requested name is matched by
    /// prefix against the item's files.
    static func archiveFile(for url: URL) async throws -> URL {
        let parts = url.pathComponents.filter { $0 != "/" }
        guard let marker = parts.firstIndex(where: { $0 == "download" || $0 == "details" }),
              parts.count > marker + 1 else { throw Failure.unresolved("archive.org") }
        let identifier = parts[marker + 1]
        let requested = parts.count > marker + 2
            ? (parts[(marker + 2)...].joined(separator: "/").removingPercentEncoding ?? "")
            : ""
        guard let metaURL = URL(string: "https://archive.org/metadata/\(identifier)") else {
            throw Failure.unresolved("archive.org")
        }
        let (data, _) = try await session.data(from: metaURL)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let files = object["files"] as? [[String: Any]] else {
            throw Failure.unresolved("archive.org")
        }
        let named = files.compactMap { file -> (String, Int64)? in
            guard let name = file["name"] as? String, hasFileExtension(URL(fileURLWithPath: name)) else { return nil }
            return (name, Int64((file["size"] as? String) ?? "") ?? 0)
        }
        guard let name = archiveMatch(requested: requested, files: named) else {
            throw Failure.noFileOnPage("archive.org")
        }
        let encoded = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
        guard let resolved = URL(string: "https://archive.org/download/\(identifier)/\(encoded)") else {
            throw Failure.unresolved("archive.org")
        }
        return resolved
    }

    /// The catalog carries names whose signature tail was stripped into the path, and a few stale
    /// names. The file is picked by its stem: exact, then prefix, then similarity, then size.
    static func archiveMatch(requested: String, files: [(String, Int64)]) -> String? {
        guard !files.isEmpty else { return nil }
        let want = archiveStem(requested)
        if want.isEmpty { return files.max(by: { $0.1 < $1.1 })?.0 }
        var best: (String, Double, Int64)?
        for file in files {
            let have = archiveStem(file.0)
            guard !have.isEmpty else { continue }
            var score = 0.0
            if have == want {
                score = 100
            } else if have.hasPrefix(want) || want.hasPrefix(have) {
                score = 90
            } else {
                let ratio = archiveSimilarity(want, have)
                score = ratio >= 0.72 ? ratio * 80 : 0
            }
            if score == 0 { continue }
            if best == nil || score > best!.1 || (score == best!.1 && file.1 > best!.2) {
                best = (file.0, score, file.1)
            }
        }
        return best?.0 ?? files.max(by: { $0.1 < $1.1 })?.0
    }

    /// `dir/name.ext<signature junk>` becomes `name.ext`.
    static func archiveStem(_ value: String) -> String {
        let base = value.split(separator: "/").last.map(String.init) ?? value
        let lowered = base.lowercased()
        for ext in [".tar.md5", ".zip", ".rar", ".7z", ".img", ".tar", ".tgz", ".gz", ".xz",
                    ".ftf", ".kdz", ".bin", ".nbh", ".iso", ".md5", ".sfs", ".lz4", ".br"] {
            if let range = lowered.range(of: ext) {
                let end = lowered.distance(from: lowered.startIndex, to: range.upperBound)
                return String(base.prefix(end))
            }
        }
        return base
    }

    /// Dice coefficient over the alphanumerics, so stripped signatures and case do not matter.
    static func archiveSimilarity(_ lhs: String, _ rhs: String) -> Double {
        func grams(_ value: String) -> [String: Int] {
            let letters = value.lowercased().filter { $0.isLetter || $0.isNumber }
            guard letters.count > 2 else { return [String(letters): 1] }
            var out: [String: Int] = [:]
            let chars = Array(letters)
            for index in 0..<(chars.count - 1) {
                let gram = String(chars[index...index + 1])
                out[gram, default: 0] += 1
            }
            return out
        }
        let a = grams(lhs), b = grams(rhs)
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        var shared = 0
        for (gram, count) in a { shared += min(count, b[gram] ?? 0) }
        let total = a.values.reduce(0, +) + b.values.reduce(0, +)
        return total == 0 ? 0 : Double(2 * shared) / Double(total)
    }

    // MARK: Google Drive

    static func driveFile(for url: URL) async throws -> URL {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var id = components?.queryItems?.first(where: { $0.name == "id" })?.value
        if id == nil {
            let parts = url.pathComponents
            if let index = parts.firstIndex(of: "d"), parts.count > index + 1 { id = parts[index + 1] }
        }
        guard let fileId = id else { throw Failure.unresolved("drive.google.com") }
        // The confirmation page (large files, virus scan warning) is a form whose hidden inputs
        // carry the one-time uuid that drive.usercontent.google.com wants; posting the form is not
        // allowed, the same fields go in the query string.
        let page = "https://drive.google.com/uc?export=download&id=\(fileId)"
        guard let start = URL(string: page) else { throw Failure.unresolved("drive.google.com") }
        let (data, _) = try await session.data(from: start)
        let text = String(decoding: data.prefix(65536), as: UTF8.self)
        var items: [URLQueryItem] = []
        var seen = Set<String>()
        for (name, value) in hiddenInputs(text) where seen.insert(name).inserted {
            items.append(URLQueryItem(name: name, value: value))
        }
        if items.isEmpty {
            if let confirm = firstMatch(text, pattern: "confirm=([0-9A-Za-z_-]+)") {
                items = [URLQueryItem(name: "id", value: fileId),
                         URLQueryItem(name: "export", value: "download"),
                         URLQueryItem(name: "confirm", value: confirm)]
            } else {
                return start   // small files skip the confirmation page
            }
        }
        if !items.contains(where: { $0.name == "id" }) {
            items.insert(URLQueryItem(name: "id", value: fileId), at: 0)
        }
        if !items.contains(where: { $0.name == "export" }) {
            items.append(URLQueryItem(name: "export", value: "download"))
        }
        components = URLComponents(string: "https://drive.usercontent.google.com/download")
        components?.queryItems = items
        guard let resolved = components?.url else { throw Failure.unresolved("drive.google.com") }
        return resolved
    }

    /// Every hidden field of the first form on the page, in order.
    static func hiddenInputs(_ html: String) -> [(String, String)] {
        guard let regex = try? NSRegularExpression(
            pattern: "<input[^>]*type=\"hidden\"[^>]*name=\"([^\"]+)\"[^>]*value=\"([^\"]*)\"",
            options: [.caseInsensitive]) else { return [] }
        let range = NSRange(html.startIndex..<html.endIndex, in: html)
        return regex.matches(in: html, range: range).compactMap { match in
            guard match.numberOfRanges == 3,
                  let name = Range(match.range(at: 1), in: html),
                  let value = Range(match.range(at: 2), in: html) else { return nil }
            return (String(html[name]), String(html[value]))
        }
    }

    // MARK: MEGA

    /// MEGA hands out an encrypted URL for the file id; the key lives in the link fragment.
    static func megaFile(for url: URL) async throws -> LinkResolution {
        let parts = url.pathComponents.filter { $0 != "/" }
        guard let marker = parts.firstIndex(of: "file"), parts.count > marker + 1 else {
            throw Failure.unresolved("mega.nz")
        }
        let fileId = parts[marker + 1]
        let fragment = url.fragment ?? ""
        guard let key = decodeMegaKey(fragment) else { throw Failure.unresolved("mega.nz") }
        guard let api = URL(string: "https://g.api.mega.co.nz/cs?id=0&n=\(fileId)") else {
            throw Failure.unresolved("mega.nz")
        }
        var request = URLRequest(url: api)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [["a": "g", "g": 1, "p": fileId]])
        let (data, _) = try await session.data(for: request)
        guard let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              let first = array.first, let address = first["g"] as? String,
              var fileURL = URL(string: address) else {
            throw Failure.unresolved("mega.nz")
        }
        // The API hands out http:// storage links; App Transport Security refuses them and the
        // servers answer https as well.
        if fileURL.scheme == "http", var parts = URLComponents(url: fileURL, resolvingAgainstBaseURL: false) {
            parts.scheme = "https"
            fileURL = parts.url ?? fileURL
        }
        return LinkResolution(url: fileURL, strategy: .mega,
                              transform: .mega(key: key.key, nonce: key.nonce), note: nil)
    }

    /// The link fragment is base64url of the 16-byte key followed by the 8-byte nonce.
    static func decodeMegaKey(_ fragment: String) -> (key: Data, nonce: Data)? {
        // base64url; `_` is a valid character of the key, so nothing may be cut at it.
        var text = fragment.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        if let hash = text.firstIndex(of: "#") { text = String(text[..<hash]) }
        while text.count % 4 != 0 { text += "=" }
        guard let data = Data(base64Encoded: text) else { return nil }
        let bytes = [UInt8](data)
        if bytes.count >= 32 {
            // A file key is eight 32-bit words: the AES key is words 0-3 xor words 4-7, the CTR
            // nonce is words 4-5.
            let key = (0..<16).map { bytes[$0] ^ bytes[$0 + 16] }
            return (Data(key), Data(bytes[16..<24]))
        }
        guard bytes.count >= 24 else { return nil }
        return (Data(bytes[0..<16]), Data(bytes[16..<24]))
    }

    // MARK: pages that link to a file host

    /// Hosts a page can hand the download to, in the order they are tried.
    static let fileHostPatterns: [String] = [
        ##"href="(https?://pixeldrain\.com/u/[A-Za-z0-9]+)""##,
        ##"href="(https?://mega\.nz/file/[^"#]+#[^"]+)""##,
        ##"href="(https?://(?:www\.)?mediafire\.com/(?:file|download)/[^"]+)""##,
        ##"href="(https?://drive\.google\.com/file/d/[^"]+)""##,
        ##"href="(https?://(?:www\.)?androidfilehost\.com/\?fid=[0-9]+)""##,
        ##"href="(https?://(?:www\.)?sourceforge\.net/projects/[^"]+/download)""##,
        ##"href="(https?://archive\.org/download/[^"]+)""##,
    ]

    /// The first file-host link on a page that resolves to a file. The page is fetched with a
    /// desktop UA; links are tried in order and a host that fails hands over to the next.
    static func hostedLink(on page: URL) async throws -> LinkResolution? {
        var request = URLRequest(url: page)
        request.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse).map({ $0.statusCode < 400 }) ?? true else { return nil }
        let html = String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "&amp;", with: "&")
        var found: [URL] = []
        for pattern in fileHostPatterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            for match in regex.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
                if match.numberOfRanges > 1, let range = Range(match.range(at: 1), in: html),
                   let link = URL(string: String(html[range])), !found.contains(link) { found.append(link) }
            }
        }
        for link in found where !isForbidden(link) && link.host != page.host {
            if let resolved = try? await resolveOnce(link) { return resolved }
        }
        return nil
    }

    // MARK: SourceForge

    static func sourceForgeFile(for url: URL) async throws -> URL {
        var text = url.absoluteString
        if !text.hasSuffix("/download") { text += text.hasSuffix("/") ? "download" : "/download" }
        guard let download = URL(string: text) else { throw Failure.unresolved("sourceforge.net") }
        // SourceForge answers a browser with a "your download will start" page, and a download
        // client with a redirect to the mirror that holds the file: ask as a download client, with
        // HEAD so the file itself is not fetched here.
        var head = URLRequest(url: download)
        head.httpMethod = "HEAD"
        head.setValue("curl/8.4.0", forHTTPHeaderField: "User-Agent")
        head.setValue("*/*", forHTTPHeaderField: "Accept")
        if let (_, headResponse) = try? await session.data(for: head),
           let http = headResponse as? HTTPURLResponse, http.statusCode < 400, let final = http.url,
           final.host?.contains("sourceforge.net") == true,
           !(http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased().contains("text/html") {
            return final
        }
        var request = URLRequest(url: download)
        request.setValue("text/html", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, let final = http.url, hasFileExtension(final) {
            return final
        }
        let html = String(decoding: data, as: UTF8.self)
        if let link = firstMatch(html, pattern: #"(https?://[^"'<>\\ ]*sourceforge\.net/[^"'<>\\ ]*/download)"#),
           let resolved = URL(string: link) {
            return resolved
        }
        return download
    }

    // MARK: HTML scraping

    static func scrape(_ url: URL, patterns: [String], host: String) async throws -> URL {
        var request = URLRequest(url: url)
        request.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse {
            if http.statusCode == 404 { throw Failure.unresolved(host) }
            if let final = http.url, hasFileExtension(final), http.statusCode < 400 { return final }
            let type = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
            if type.contains("octet-stream") || type.contains("application/zip") {
                return http.url ?? url
            }
        }
        let text = String(decoding: data, as: UTF8.self)
        for pattern in patterns {
            if let match = firstMatch(text, pattern: pattern), let resolved = URL(string: match),
               !isForbidden(resolved) {
                return resolved
            }
        }
        throw Failure.noFileOnPage(host)
    }

    // MARK: hidden web view

    /// Last resort for pages that build their download link in JavaScript or need a cookie. The
    /// web view is never shown: it loads the page, watches for a navigation to a file URL and
    /// returns it.
    @MainActor
    static func webViewResolve(_ url: URL) async throws -> LinkResolution {
        #if canImport(WebKit)
        let watcher = WebLinkWatcher(url: url)
        let resolved = try await watcher.run()
        return LinkResolution(url: resolved, strategy: .webView, transform: .none, note: nil)
        #else
        throw Failure.unresolved(url.host ?? url.absoluteString)
        #endif
    }

    static func firstMatch(_ text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1, let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }
}
