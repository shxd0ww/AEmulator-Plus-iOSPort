// ROM catalog (RomCatalog.kt, CatalogLoader.kt): the fixed server list, its two formats (rom.list and the
// worker JSON), and downloads handed straight to the importer.
import SwiftUI

struct CatalogRom: Identifiable {
    let id = UUID()
    var name: String
    var version: String
    var device: String
    var status: Int
    var submittedBy: String
    var url: URL?
    var size: Int64 = 0
    var emulator: String = ""
    var notes: String = ""
}

struct CatalogSection: Identifiable {
    let id = UUID()
    var name: String
    var comment: String
    var roms: [CatalogRom]
    var categories: [String: [CatalogRom]] = [:]
}

enum RomCatalogParser {
    static let defaultSource = "https://rom-submissions.and-rew-mc7291.workers.dev/api/roms"

    static func parse(_ text: String) -> ([CatalogSection], [Int]) {
        var sections: [CatalogSection] = []
        var warnings: [Int] = []
        var started = false
        let lines = text.replacingOccurrences(of: "\u{FEFF}", with: "").split(separator: "\n", omittingEmptySubsequences: false)
        for (index, raw) in lines.enumerated() {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("#") { started = true; continue }
            started = true
            func validURL(_ value: String) -> URL? {
                let trimmed = value.trimmingCharacters(in: .whitespaces)
                guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
                      scheme == "http" || scheme == "https" else {
                    if !trimmed.isEmpty { warnings.append(index + 1) }
                    return nil
                }
                return url
            }
            if line.hasPrefix("[") {
                let fields = line.split(separator: ";", maxSplits: 2).map { $0.trimmingCharacters(in: .whitespaces) }
                guard fields.count == 3, fields[0].hasSuffix("]"), fields[0].count >= 3 else {
                    warnings.append(index + 1)
                    continue
                }
                sections.append(CatalogSection(name: String(fields[0].dropFirst().dropLast()),
                                               comment: fields[1], roms: [], categories: [:]))
                _ = validURL(fields[2])
            } else {
                let fields = line.split(separator: ";", maxSplits: 5).map { $0.trimmingCharacters(in: .whitespaces) }
                guard fields.count == 6, !fields[0].isEmpty else {
                    warnings.append(index + 1)
                    continue
                }
                let status = Int(fields[3]).map { (-1...2).contains($0) ? $0 : -1 } ?? -1
                if sections.isEmpty {
                    sections.append(CatalogSection(name: "", comment: "", roms: [], categories: [:]))
                }
                sections[sections.count - 1].roms.append(CatalogRom(name: fields[0], version: fields[1],
                                                                    device: fields[2], status: status,
                                                                    submittedBy: fields[4], url: validURL(fields[5])))
            }
        }
        return (sections, warnings)
    }

    static func parseJSON(_ data: Data) -> [CatalogSection]? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let roms = object["roms"] as? [[String: Any]] else { return nil }
        var sections: [CatalogSection] = []
        for entry in roms {
            let variant = (entry["variant"] as? String) ?? ""
            let category = (entry["version_category"] as? String) ?? ""
            var rom = CatalogRom(name: (entry["name"] as? String) ?? "",
                                 version: (entry["rom_version"] as? String) ?? "",
                                 device: (entry["device"] as? String) ?? "",
                                 status: 0,
                                 submittedBy: (entry["submitted_by"] as? String) ?? "",
                                 url: nil)
            rom.size = (entry["file_size_bytes"] as? NSNumber)?.int64Value ?? 0
            rom.emulator = (entry["emulator_version"] as? String) ?? ""
            rom.notes = (entry["notes"] as? String) ?? ""
            if let text = entry["download_url"] as? String,
               let url = URL(string: text), let scheme = url.scheme?.lowercased(),
               scheme == "http" || scheme == "https" {
                rom.url = url
            }
            if let index = sections.firstIndex(where: { $0.name == variant }) {
                if category.isEmpty {
                    sections[index].roms.append(rom)
                } else {
                    sections[index].categories[category, default: []].append(rom)
                }
            } else {
                var section = CatalogSection(name: variant, comment: "", roms: [], categories: [:])
                if category.isEmpty { section.roms.append(rom) } else { section.categories[category] = [rom] }
                sections.append(section)
            }
        }
        return sections
    }
}

struct RomCatalogView: View {
    @Environment(\.m3) private var m3
    var onClose: () -> Void
    @EnvironmentObject private var model: LibraryModel

    @State private var sections: [CatalogSection] = []
    @State private var warnings: [Int] = []
    @State private var loading = true
    @State private var error: String? = nil
    @State private var sectionIndex: Int? = nil
    @State private var category: String? = nil
    @State private var downloading: String? = nil
    @State private var downloadProgress: Double = 0

    var body: some View {
        M3Sheet(title: L("catalog_title"), subtitle: subtitle, onClose: onClose) {
            if loading {
                HStack(spacing: 12) { ProgressView(); Text(L("catalog_loading")).font(AppFont.bodyMedium) }
            } else if let error {
                Text(error).font(AppFont.bodyMedium).foregroundStyle(m3.error)
                M3Button(title: L("catalog_refresh"), icon: "arrow.clockwise", style: .tonal) { load() }
            } else {
                if !warnings.isEmpty {
                    Text(LF("catalog_warnings", warnings.count)).font(AppFont.bodySmall).foregroundStyle(m3.error)
                }
                if let index = sectionIndex {
                    sectionView(sections[index])
                } else {
                    ForEach(Array(sections.enumerated()), id: \.offset) { _, section in
                        M3ListRow(title: section.name.isEmpty ? L("catalog_roms") : section.name,
                                  subtitle: "\(count(section)) ROMs", icon: "folder") {
                            Image(systemName: "chevron.right").foregroundStyle(m3.onSurfaceVariant)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { sectionIndex = sections.firstIndex(where: { $0.id == section.id }) }
                    }
                }
                if let name = downloading {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(LF("catalog_downloading", name)).font(AppFont.bodyMedium)
                        M3Progress(value: downloadProgress)
                    }
                }
            }
        }
        .onAppear { if sections.isEmpty { load() } }
    }

    private var subtitle: String? {
        if let index = sectionIndex {
            if let category { return "\(sections[index].name) · \(category)" }
            return sections[index].name
        }
        return nil
    }

    private func count(_ section: CatalogSection) -> Int {
        section.roms.count + section.categories.values.reduce(0) { $0 + $1.count }
    }

    @ViewBuilder private func sectionView(_ section: CatalogSection) -> some View {
        if sectionIndex != nil && category != nil {
            M3Button(title: L("catalog_back"), icon: "chevron.left", style: .text) { category = nil }
        }
        if let category, let roms = section.categories[category] {
            ForEach(roms) { rom in romCard(rom) }
        } else {
            ForEach(Array(section.categories.keys.sorted()), id: \.self) { key in
                M3ListRow(title: key, subtitle: "\(section.categories[key]?.count ?? 0) ROMs", icon: "folder") {
                    Image(systemName: "chevron.right").foregroundStyle(m3.onSurfaceVariant)
                }
                .contentShape(Rectangle())
                .onTapGesture { self.category = key }
            }
            ForEach(section.roms) { rom in romCard(rom) }
            if section.roms.isEmpty && section.categories.isEmpty {
                Text(L("catalog_empty")).font(AppFont.bodyMedium).foregroundStyle(m3.onSurfaceVariant)
            }
        }
    }

    private func romCard(_ rom: CatalogRom) -> some View {
        M3Card(corner: AppShape.medium, padding: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(rom.name).font(AppFont.titleMedium)
                Text(rom.device).font(AppFont.bodySmall).foregroundStyle(m3.onSurfaceVariant)
                if !rom.version.isEmpty { Text(rom.version).font(AppFont.bodySmall) }
                if rom.size > 0 {
                    Text(ByteCountFormatter.string(fromByteCount: rom.size, countStyle: .file))
                        .font(AppFont.bodySmall).foregroundStyle(m3.onSurfaceVariant)
                }
                if !rom.emulator.isEmpty {
                    Text(LF("catalog_tested", rom.emulator)).font(AppFont.bodySmall).foregroundStyle(m3.onSurfaceVariant)
                }
                if !rom.notes.isEmpty { Text(rom.notes).font(AppFont.bodySmall) }
                if !rom.submittedBy.isEmpty {
                    Text(LF("catalog_by", rom.submittedBy)).font(AppFont.bodySmall).foregroundStyle(m3.onSurfaceVariant)
                }
                if let url = rom.url {
                    M3Button(title: L("catalog_download"), icon: "arrow.down.circle", style: .tonal) {
                        download(rom, url: url)
                    }
                } else {
                    Text(L("catalog_no_url")).font(AppFont.bodySmall).foregroundStyle(m3.error)
                }
            }
        }
    }

    private func load() {
        loading = true
        error = nil
        guard let url = URL(string: RomCatalogParser.defaultSource) else { return }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("AEmulator-Sunset-RomCatalog", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json, text/plain", forHTTPHeaderField: "Accept")
        URLSession.shared.dataTask(with: request) { data, _, failure in
            Task { @MainActor in
                loading = false
                guard let data else {
                    error = failure?.localizedDescription ?? L("catalog_error")
                    return
                }
                if let parsed = RomCatalogParser.parseJSON(data) {
                    sections = parsed
                    warnings = []
                } else if let text = String(data: data, encoding: .utf8), !text.hasPrefix("<") {
                    let parsed = RomCatalogParser.parse(text)
                    sections = parsed.0
                    warnings = parsed.1
                } else {
                    error = L("catalog_error")
                }
            }
        }.resume()
    }

    private func download(_ rom: CatalogRom, url: URL) {
        downloading = rom.name
        downloadProgress = 0
        let task = URLSession.shared.downloadTask(with: url) { local, _, failure in
            Task { @MainActor in
                defer { downloading = nil }
                guard let local, failure == nil else { return }
                let folder = model.store.firmwareFolder()
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                var name = rom.name.replacingOccurrences(of: "/", with: "-")
                if name.isEmpty { name = "rom" }
                if let ext = url.pathExtension.isEmpty ? nil : url.pathExtension { name += "." + ext }
                let destination = folder.appendingPathComponent(name)
                try? FileManager.default.removeItem(at: destination)
                do {
                    try FileManager.default.moveItem(at: local, to: destination)
                    model.importFiles([destination])
                    onClose()
                } catch {
                    self.error = error.localizedDescription
                }
            }
        }
        task.resume()
    }
}
