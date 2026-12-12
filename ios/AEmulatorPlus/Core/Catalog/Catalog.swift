// The ROM catalog, mirroring RomCatalog.kt / CatalogLoader.kt in the Android app. Two bundled files
// keep the sources apart so neither can overwrite the other: catalog_aemulator.json is the original
// app's catalog (the ROM-submission worker, 13 variants with version folders) and catalog_xda.json is
// the XDA index thread, which the app shows as its own section. A copy in Documents wins, so the list
// can be edited on the device without a rebuild.
import Foundation
import Combine
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// One ROM. The original catalog's fields (name/romVersion/submittedBy/notes) and the thread's
/// fields (device/android/skin/status/comment) share one type, the way `CatalogRom` does on Android.
struct CatalogRom: Codable, Identifiable, Equatable {
    var id: String
    var name: String = ""
    var device: String = ""
    var android: String = ""
    var skin: String = ""
    /// 0 no boot, 1 issues, 2 works, anything else unknown (thread catalog only).
    var status: Int = -1
    var comment: String = ""
    var romVersion: String = ""
    var submittedBy: String = ""
    var emulatorVersion: String = ""
    var notes: String = ""
    var variant: String = ""
    var versionCategory: String = ""
    var size: Int64?
    var sha256: String?
    var url: String = ""
    var format: String?
    /// Other links for the same file, tried after the main link (catalog_*.json `mirrors`).
    var mirrors: [String]?

    var directURL: URL? {
        guard let parsed = URL(string: url), let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return nil }
        return parsed
    }

    var hasLink: Bool { directURL != nil }

    /// The name the file is saved under: the one the URL carries, else the ROM's own name.
    var downloadName: String {
        if let last = directURL?.lastPathComponent.removingPercentEncoding, !last.isEmpty, last != "/" {
            return last
        }
        let base = (name.isEmpty ? device : name).replacingOccurrences(of: " ", with: "-")
        return base + (format.map { "." + $0 } ?? ".zip")
    }

    var sizeLabel: String? {
        guard let size, size > 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }

    /// "Android 4.4.4 · 12.3 MB", the line under the device name on the original card.
    var versionLabel: String {
        var parts: [String] = []
        if !android.isEmpty { parts.append("Android " + android) }
        if !skin.isEmpty { parts.append(skin) }
        if let sizeLabel { parts.append(sizeLabel) }
        return parts.joined(separator: " · ")
    }

    init(id: String) { self.id = id }

    /// Tolerant decoding: a catalog file may leave out any field it has no value for.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        device = try c.decodeIfPresent(String.self, forKey: .device) ?? ""
        android = try c.decodeIfPresent(String.self, forKey: .android) ?? ""
        skin = try c.decodeIfPresent(String.self, forKey: .skin) ?? ""
        status = try c.decodeIfPresent(Int.self, forKey: .status) ?? -1
        comment = try c.decodeIfPresent(String.self, forKey: .comment) ?? ""
        romVersion = try c.decodeIfPresent(String.self, forKey: .romVersion) ?? ""
        submittedBy = try c.decodeIfPresent(String.self, forKey: .submittedBy) ?? ""
        emulatorVersion = try c.decodeIfPresent(String.self, forKey: .emulatorVersion) ?? ""
        notes = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
        variant = try c.decodeIfPresent(String.self, forKey: .variant) ?? ""
        versionCategory = try c.decodeIfPresent(String.self, forKey: .versionCategory) ?? ""
        size = try c.decodeIfPresent(Int64.self, forKey: .size)
        sha256 = try c.decodeIfPresent(String.self, forKey: .sha256)
        url = try c.decodeIfPresent(String.self, forKey: .url) ?? ""
        format = try c.decodeIfPresent(String.self, forKey: .format)
        mirrors = try c.decodeIfPresent([String].self, forKey: .mirrors)
    }

    /// Search covers everything the card shows.
    var searchText: String {
        [name, device, android, skin, romVersion, notes, submittedBy, variant, versionCategory]
            .joined(separator: " ").lowercased()
    }
}

struct CatalogSubsection: Codable, Identifiable {
    var name: String
    var roms: [CatalogRom] = []
    var id: String { name }

    init(name: String, roms: [CatalogRom] = []) {
        self.name = name
        self.roms = roms
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        roms = try c.decodeIfPresent([CatalogRom].self, forKey: .roms) ?? []
    }
}

struct CatalogSection: Codable, Identifiable {
    var name: String
    var comment: String = ""
    var source: String?
    var roms: [CatalogRom] = []
    var subsections: [CatalogSubsection] = []
    var id: String { name }

    init(name: String, comment: String = "", source: String? = nil,
         roms: [CatalogRom] = [], subsections: [CatalogSubsection] = []) {
        self.name = name
        self.comment = comment
        self.source = source
        self.roms = roms
        self.subsections = subsections
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        comment = try c.decodeIfPresent(String.self, forKey: .comment) ?? ""
        source = try c.decodeIfPresent(String.self, forKey: .source)
        roms = try c.decodeIfPresent([CatalogRom].self, forKey: .roms) ?? []
        subsections = try c.decodeIfPresent([CatalogSubsection].self, forKey: .subsections) ?? []
    }

    var romCount: Int { roms.count + subsections.reduce(0) { $0 + $1.roms.count } }
    var allRoms: [CatalogRom] { roms + subsections.flatMap(\.roms) }
}

struct CatalogFile: Codable {
    var version: Int
    var source: String
    var generated: String
    var sections: [CatalogSection]

    var romCount: Int { sections.reduce(0) { $0 + $1.romCount } }
}

@MainActor
final class CatalogStore: ObservableObject {
    static let shared = CatalogStore()

    /// The original app's catalog file name, and the XDA thread's. Kept apart on purpose.
    static let originalFile = "catalog_aemulator"
    static let xdaFile = "catalog_xda"

    @Published private(set) var original: CatalogFile?
    @Published private(set) var xda: CatalogFile?
    @Published private(set) var source: String = ""
    @Published private(set) var generated: String = ""
    @Published var error: String?

    init() {
        load()
    }

    /// The sections the Download ROMs screen lists: the original catalog first, then the XDA index
    /// as its own section, never merged into the originals.
    var sections: [CatalogSection] {
        var result = original?.sections ?? []
        if let xda {
            for section in xda.sections {
                result.append(CatalogSection(name: section.name,
                                             comment: section.comment,
                                             source: xda.source,
                                             roms: section.roms,
                                             subsections: section.subsections))
            }
        }
        return result
    }

    var allRoms: [CatalogRom] { sections.flatMap(\.allRoms) }

    var romCount: Int { sections.reduce(0) { $0 + $1.romCount } }

    var categoryCount: Int { sections.count }

    func roms(in section: CatalogSection, subsection: CatalogSubsection?) -> [CatalogRom] {
        subsection?.roms ?? section.roms
    }

    func rom(withId id: String) -> CatalogRom? { allRoms.first { $0.id == id } }

    /// Ranked search across both catalogs, the way CatalogSearch.kt scores hits.
    func search(_ query: String, limit: Int = 200) -> [CatalogRom] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return [] }
        var scored: [(Int, CatalogRom)] = []
        for rom in allRoms {
            let name = rom.name.lowercased()
            let device = rom.device.lowercased()
            var score = 0
            if name.hasPrefix(needle) { score += 8 }
            if device.hasPrefix(needle) { score += 6 }
            if name.contains(needle) { score += 4 }
            if device.contains(needle) { score += 3 }
            if rom.searchText.contains(needle) { score += 1 }
            if score > 0 { scored.append((score, rom)) }
        }
        return scored.sorted { lhs, rhs in
            lhs.0 == rhs.0 ? lhs.1.name.localizedCaseInsensitiveCompare(rhs.1.name) == .orderedAscending
                           : lhs.0 > rhs.0
        }.prefix(limit).map(\.1)
    }

    func editableURL(for file: String) -> URL {
        SharedFolders.shared.documents.appendingPathComponent(file + ".json")
    }

    func load() {
        var problems: [String] = []
        original = load(file: Self.originalFile, problems: &problems)
        xda = load(file: Self.xdaFile, problems: &problems)
        error = problems.isEmpty ? nil : problems.joined(separator: "\n")
        source = original?.source ?? ""
        generated = original?.generated ?? ""
    }

    private func load(file: String, problems: inout [String]) -> CatalogFile? {
        let editable = editableURL(for: file)
        var data: Data?
        if let local = try? Data(contentsOf: editable) {
            data = local
        } else if let bundled = Bundle.main.url(forResource: file, withExtension: "json") {
            data = try? Data(contentsOf: bundled)
        }
        guard let data, let parsed = try? JSONDecoder().decode(CatalogFile.self, from: data) else {
            problems.append("\(file).json: \(L("catalog_error"))")
            return nil
        }
        return parsed
    }

    /// Puts editable copies in Documents so the lists can be changed without a rebuild.
    func installEditableCopy() {
        for file in [Self.originalFile, Self.xdaFile] {
            let target = editableURL(for: file)
            guard !FileManager.default.fileExists(atPath: target.path),
                  let bundled = Bundle.main.url(forResource: file, withExtension: "json") else { continue }
            try? FileManager.default.copyItem(at: bundled, to: target)
        }
    }
}
