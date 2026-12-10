// The ROM catalog: the XDA "AEmulator ROMs index" thread turned into an editable JSON file.
// The bundled copy is read-only; a copy in Documents/catalog.json wins when present so the list can
// be edited on the device (or replaced by a mirror list) without rebuilding the app.
import Foundation
import Combine
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct CatalogRom: Codable, Identifiable {
    var id: String
    var name: String
    var device: String
    var android: String
    var arch: String?
    var size: Int64?
    var sha256: String?
    var url: String?
    var page: String?
    var format: String?
    var manual: Bool?
    var notes: String?

    var directURL: URL? {
        guard let url, let parsed = URL(string: url), let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return nil }
        return parsed
    }

    var pageURL: URL? {
        guard let page, let parsed = URL(string: page) else { return nil }
        return parsed
    }

    var isManual: Bool { (manual ?? false) || directURL == nil }

    /// The file name the download is saved under: the real one from the URL when there is one.
    var downloadName: String {
        if let url, let last = URL(string: url)?.lastPathComponent, !last.isEmpty, last != "/" {
            return last
        }
        let base = name.replacingOccurrences(of: " ", with: "-")
        return base + (format.map { "." + $0 } ?? ".zip")
    }

    var versionLabel: String {
        var parts = ["Android " + android]
        if let arch, !arch.isEmpty { parts.append(arch) }
        if let size, size > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
        }
        return parts.joined(separator: " · ")
    }
}

struct CatalogFile: Codable {
    var version: Int
    var source: String
    var generated: String
    var roms: [CatalogRom]
}

@MainActor
final class CatalogStore: ObservableObject {
    static let shared = CatalogStore()

    @Published private(set) var roms: [CatalogRom] = []
    @Published private(set) var source: String = ""
    @Published private(set) var generated: String = ""
    @Published var error: String?

    var editableURL: URL { SharedFolders.shared.documents.appendingPathComponent("catalog.json") }

    init() {
        load()
    }

    var editableTextURL: URL { SharedFolders.shared.documents.appendingPathComponent("catalog.txt") }

    func load() {
        // The thread's text index wins when the user drops one in Documents.
        for candidate in [editableTextURL, Bundle.main.url(forResource: "catalog", withExtension: "txt")]
            .compactMap({ $0 }) {
            guard let text = try? String(contentsOf: candidate, encoding: .utf8) else { continue }
            let roms = RomCatalogParser.roms(from: text)
            guard !roms.isEmpty else { continue }
            error = nil
            self.roms = roms
            source = candidate.lastPathComponent
            generated = ""
            return
        }
        var data: Data?
        if let editable = try? Data(contentsOf: editableURL) {
            data = editable
        } else if let bundled = Bundle.main.url(forResource: "catalog", withExtension: "json") {
            data = try? Data(contentsOf: bundled)
        }
        guard let data, let file = try? JSONDecoder().decode(CatalogFile.self, from: data) else {
            error = L("catalog_error")
            return
        }
        error = nil
        roms = file.roms
        source = file.source
        generated = file.generated
    }

    /// Puts an editable copy in Documents so the list can be changed without a rebuild.
    func installEditableCopy() {
        guard !FileManager.default.fileExists(atPath: editableURL.path),
              let bundled = Bundle.main.url(forResource: "catalog", withExtension: "json") else { return }
        try? FileManager.default.copyItem(at: bundled, to: editableURL)
    }

    struct Section: Identifiable {
        let id: String
        let title: String
        let roms: [CatalogRom]
    }

    /// Grouped by Android generation, oldest first, the way the thread's index reads.
    var sections: [Section] {
        var buckets: [String: [CatalogRom]] = [:]
        for rom in roms {
            let major = rom.android.split(separator: ".").first.map(String.init) ?? "?"
            let key = major == "?" ? "?" : major
            buckets[key, default: []].append(rom)
        }
        let keys = buckets.keys.sorted { lhs, rhs in
            (Int(lhs) ?? 99) < (Int(rhs) ?? 99)
        }
        return keys.map { key in
            let title = key == "?" ? L("catalog_unknown_version") : "Android \(key).x"
            let sorted = (buckets[key] ?? []).sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            return Section(id: key, title: title, roms: sorted)
        }
    }
}

/// Turns a thread link into the file it points at: Google Drive's confirmation page, MediaFire's
/// signed link, PixelDrain's API and archive.org item pages all need a lookup first.
enum LinkResolver {
    enum Failure: LocalizedError {
        case unresolved(String)

        var errorDescription: String? {
            switch self {
            case .unresolved(let host): return "\(L("dl_error_unresolved")) \(host)"
            }
        }
    }

    private static var session: URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.httpAdditionalHeaders = ["User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AEmulatorPlus"]
        return URLSession(configuration: config)
    }

    static func resolve(_ rom: CatalogRom) async throws -> URL {
        guard let direct = rom.directURL else { throw Failure.unresolved(rom.page ?? rom.name) }
        let host = direct.host?.lowercased() ?? ""
        if host.contains("drive.google.com") || (host.contains("drive.usercontent.google.com")) {
            return try await resolveDrive(direct)
        }
        if host.contains("mediafire.com") {
            return try await resolveMediaFire(direct)
        }
        if host.contains("pixeldrain.com") && direct.path.contains("/u/") {
            let id = direct.lastPathComponent
            guard let url = URL(string: "https://pixeldrain.com/api/file/\(id)") else {
                throw Failure.unresolved(host)
            }
            return url
        }
        if host.contains("archive.org") && direct.path.hasPrefix("/details/") {
            return try await resolveArchiveItem(direct)
        }
        return direct
    }

    private static func resolveDrive(_ url: URL) async throws -> URL {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var id = components?.queryItems?.first(where: { $0.name == "id" })?.value
        if id == nil {
            // /file/d/<id>/view
            let parts = url.pathComponents
            if let index = parts.firstIndex(of: "d"), parts.count > index + 1 { id = parts[index + 1] }
        }
        guard let fileId = id else { throw Failure.unresolved("drive.google.com") }
        let base = "https://drive.usercontent.google.com/download?id=\(fileId)&export=download"
        guard let start = URL(string: base) else { throw Failure.unresolved("drive.google.com") }
        let (data, _) = try await session.data(from: start)
        let text = String(decoding: data.prefix(8192), as: UTF8.self)
        guard let confirm = firstMatch(text, pattern: "name=\"confirm\" value=\"([^\"]+)\"")
                ?? firstMatch(text, pattern: "confirm=([0-9A-Za-z_-]+)") else {
            // Small files skip the confirmation page and start immediately.
            return start
        }
        let uuid = firstMatch(text, pattern: "name=\"uuid\" value=\"([^\"]+)\"")
        components = URLComponents(string: base)
        var items = components?.queryItems ?? []
        items.append(URLQueryItem(name: "confirm", value: confirm))
        if let uuid { items.append(URLQueryItem(name: "uuid", value: uuid)) }
        components?.queryItems = items
        guard let resolved = components?.url else { throw Failure.unresolved("drive.google.com") }
        return resolved
    }

    private static func resolveMediaFire(_ url: URL) async throws -> URL {
        let (data, _) = try await session.data(from: url)
        let text = String(decoding: data, as: UTF8.self)
        guard let link = firstMatch(text, pattern: "(https://download[0-9]*\\.mediafire\\.com/[^\"'<>\\\\ ]+)"),
              let resolved = URL(string: link) else {
            throw Failure.unresolved("mediafire.com")
        }
        return resolved
    }

    private static func resolveArchiveItem(_ url: URL) async throws -> URL {
        let identifier = url.lastPathComponent
        guard let metaURL = URL(string: "https://archive.org/metadata/\(identifier)") else {
            throw Failure.unresolved("archive.org")
        }
        let (data, _) = try await session.data(from: metaURL)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let files = object["files"] as? [[String: Any]] else {
            throw Failure.unresolved("archive.org")
        }
        let candidates = files.compactMap { file -> (String, Int64)? in
            guard let name = file["name"] as? String, let sizeText = file["size"] as? String,
                  let size = Int64(sizeText), size > 1 << 20 else { return nil }
            let lower = name.lowercased()
            guard lower.hasSuffix(".zip") || lower.hasSuffix(".tar") || lower.hasSuffix(".gz")
                    || lower.hasSuffix(".img") || lower.hasSuffix(".ftf") || lower.hasSuffix(".7z") else { return nil }
            return (name, size)
        }
        guard let best = candidates.max(by: { $0.1 < $1.1 }) else { throw Failure.unresolved("archive.org") }
        let encoded = best.0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? best.0
        guard let resolved = URL(string: "https://archive.org/download/\(identifier)/\(encoded)") else {
            throw Failure.unresolved("archive.org")
        }
        return resolved
    }

    private static func firstMatch(_ text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1, let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }
}
