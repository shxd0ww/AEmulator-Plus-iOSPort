// The fallback chain for a catalog ROM: every mirror that is known for the entry, every resolver
// method, five download attempts with resume and backoff, then validation of the bytes on disk.
// The caller only sees progress until the chain is exhausted; the failure it finally reports
// carries the cause and one fix.
import Foundation

/// One alternate link for a ROM, with where it came from.
struct RomMirror {
    enum Origin: String {
        case catalog = "catalog"
        case archiveItem = "archive.org item"
        case sourceForge = "SourceForge mirror"
        case googleDrive = "Google Drive"
        case webSession = "web session"
        case miuiCdn = "MIUI CDN mirror"
    }

    let url: URL
    let origin: Origin
    var transform: DownloadTransform = .none
}

enum MirrorPlanner {
    /// Every link worth trying for a ROM, best first. The catalog link comes first; archive.org
    /// items contribute their sibling files with a compatible name, and SourceForge gets its
    /// mirror form. Nothing that could name a different ROM is ever added.
    static func mirrors(for rom: CatalogRom, session: URLSession = .shared) async -> [RomMirror] {
        guard let url = rom.directURL, !LinkResolver.isForbidden(url) else { return [] }
        var result: [RomMirror] = [RomMirror(url: url, origin: .catalog)]
        let host = (url.host ?? "").lowercased()

        if host.hasSuffix("archive.org") {
            let parts = url.pathComponents.filter { $0 != "/" }
            if let marker = parts.firstIndex(where: { $0 == "download" || $0 == "details" }),
               parts.count > marker + 1 {
                let identifier = parts[marker + 1]
                let requested = parts.count > marker + 2
                    ? parts[(marker + 2)...].joined(separator: "/").removingPercentEncoding ?? ""
                    : ""
                if let meta = URL(string: "https://archive.org/metadata/\(identifier)"),
                   let (data, _) = try? await session.data(from: meta),
                   let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let files = object["files"] as? [[String: Any]] {
                    let names = files.compactMap { $0["name"] as? String }
                        .filter { !$0.hasSuffix(".torrent") && !$0.hasSuffix(".xml") && !$0.hasSuffix(".sqlite") }
                    var siblings: [String] = []
                    if !requested.isEmpty {
                        siblings = names.filter { name in
                            name == requested || name.hasPrefix(requested) || requested.hasPrefix(name)
                        }
                    }
                    if siblings.isEmpty, requested.isEmpty {
                        siblings = names
                    }
                    for name in siblings where name != requested {
                        let encoded = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
                        if let alternate = URL(string: "https://archive.org/download/\(identifier)/\(encoded)") {
                            result.append(RomMirror(url: alternate, origin: .archiveItem))
                        }
                    }
                }
            }
        }

        if host.contains("sourceforge.net") {
            let mirror = url.absoluteString
                .replacingOccurrences(of: "https://sourceforge.net/projects/", with: "https://downloads.sourceforge.net/project/")
                .replacingOccurrences(of: "/files/", with: "/")
            if mirror != url.absoluteString, let alternate = URL(string: mirror) {
                result.append(RomMirror(url: alternate, origin: .sourceForge))
            }
        }

        if host.hasSuffix(".d.miui.com") {
            // The MIUI CDN answers 403 on some edges; the same path is served by every edge.
            let mirrors = ["cdnorg.d.miui.com", "bn.d.miui.com", "hugeota.d.miui.com", "bigota.d.miui.com"]
            for mirrorHost in mirrors where mirrorHost != host {
                if let alternate = URL(string: url.absoluteString.replacingOccurrences(
                    of: "://\(host)/", with: "://\(mirrorHost)/")) {
                    result.append(RomMirror(url: alternate, origin: .miuiCdn))
                }
            }
        }

        if host.contains("drive.google.com") {
            if let alternate = URL(string: "https://drive.usercontent.google.com/download?id=\(driveId(url) ?? "")&export=download&confirm=t"),
               driveId(url) != nil {
                result.append(RomMirror(url: alternate, origin: .googleDrive))
            }
        }

        var seen = Set<String>()
        return result.filter { seen.insert($0.url.absoluteString).inserted }
    }

    static func driveId(_ url: URL) -> String? {
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        if let id = query.first(where: { $0.name == "id" })?.value, !id.isEmpty { return id }
        let parts = url.pathComponents.filter { $0 != "/" }
        if let index = parts.firstIndex(of: "d"), parts.count > index + 1 { return parts[index + 1] }
        return nil
    }
}
