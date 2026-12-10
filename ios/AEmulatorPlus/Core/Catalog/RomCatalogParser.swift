// The XDA "AEmulator ROMs index" thread, as the Android app's CatalogLoader.kt reads it: section
// headers in brackets, one `;`-separated row per ROM. Kept so the thread's text can be dropped in
// Documents/catalog.txt and used without converting it to JSON.
import Foundation

enum RomCatalogParser {
    struct Entry {
        var name: String
        var android: String
        var device: String
        var flags: Int
        var author: String
        var url: String
    }

    struct Section {
        var name: String
        var note: String
        var link: String
        var roms: [Entry]
    }

    /// Returns the sections in file order and the Android major versions they cover.
    static func parse(_ text: String) -> ([Section], [Int]) {
        var sections: [Section] = []
        var versions = Set<Int>()
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            let fields = line.split(separator: ";", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            if line.hasPrefix("[") {
                let name = (fields.first ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
                sections.append(Section(name: name,
                                        note: fields.count > 1 ? fields[1] : "",
                                        link: fields.count > 2 ? fields[2] : "",
                                        roms: []))
                continue
            }
            guard fields.count >= 6, !sections.isEmpty else { continue }
            let entry = Entry(name: fields[0], android: fields[1], device: fields[2],
                              flags: Int(fields[3]) ?? 0, author: fields[4], url: fields[5])
            sections[sections.count - 1].roms.append(entry)
            if let major = entry.android.split(separator: ".").first, let value = Int(major) {
                versions.insert(value)
            }
        }
        return (sections, versions.sorted())
    }

    /// Same rows as the JSON catalog, so the UI has one model for both formats.
    static func roms(from text: String) -> [CatalogRom] {
        var result: [CatalogRom] = []
        for section in parse(text).0 {
            for (index, entry) in section.roms.enumerated() {
                let direct = entry.url.lowercased().hasPrefix("http")
                result.append(CatalogRom(
                    id: "txt-\(section.name)-\(index)".replacingOccurrences(of: " ", with: "-"),
                    name: entry.name,
                    device: entry.device,
                    android: entry.android,
                    arch: nil,
                    size: nil,
                    sha256: nil,
                    url: direct ? entry.url : nil,
                    page: direct ? nil : (entry.url.isEmpty ? section.link : entry.url),
                    format: nil,
                    manual: !direct,
                    notes: section.note.isEmpty ? nil : section.note))
            }
        }
        return result
    }
}
