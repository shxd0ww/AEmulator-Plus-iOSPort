import Foundation

/// One catalog entry: a ROM that can be downloaded, not a file that is present
/// on disk. Mirrors the upstream `GET /api/roms` payload.
public struct CatalogEntry: Identifiable, Codable, Equatable, Sendable {
    public let id: Int
    public let variant: String
    public let versionCategory: String
    public let name: String
    public let romVersion: String
    public let device: String
    public let submittedBy: String
    public let downloadURL: String?
    public let fileSizeBytes: Int64?
    public let emulatorVersion: String?
    public let notes: String?

    enum CodingKeys: String, CodingKey {
        case id, variant, name, device, notes
        case versionCategory = "version_category"
        case romVersion = "rom_version"
        case submittedBy = "submitted_by"
        case downloadURL = "download_url"
        case fileSizeBytes = "file_size_bytes"
        case emulatorVersion = "emulator_version"
    }

    public init(
        id: Int,
        variant: String,
        versionCategory: String,
        name: String,
        romVersion: String,
        device: String,
        submittedBy: String,
        downloadURL: String?,
        fileSizeBytes: Int64?,
        emulatorVersion: String?,
        notes: String?
    ) {
        self.id = id
        self.variant = variant
        self.versionCategory = versionCategory
        self.name = name
        self.romVersion = romVersion
        self.device = device
        self.submittedBy = submittedBy
        self.downloadURL = downloadURL
        self.fileSizeBytes = fileSizeBytes
        self.emulatorVersion = emulatorVersion
        self.notes = notes
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(Int.self, forKey: .id) ?? 0
        variant = try c.decodeIfPresent(String.self, forKey: .variant) ?? ""
        versionCategory = try c.decodeIfPresent(String.self, forKey: .versionCategory) ?? ""
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        romVersion = try c.decodeIfPresent(String.self, forKey: .romVersion) ?? ""
        device = try c.decodeIfPresent(String.self, forKey: .device) ?? ""
        submittedBy = try c.decodeIfPresent(String.self, forKey: .submittedBy) ?? ""
        downloadURL = try c.decodeIfPresent(String.self, forKey: .downloadURL)
        fileSizeBytes = try c.decodeIfPresent(Int64.self, forKey: .fileSizeBytes)
        emulatorVersion = try c.decodeIfPresent(String.self, forKey: .emulatorVersion)
        notes = try c.decodeIfPresent(String.self, forKey: .notes)
    }

    /// Plain `http(s)` link with a host, matching the upstream validation.
    public var url: URL? {
        guard let raw = downloadURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host?.isEmpty == false,
              url.user == nil
        else { return nil }
        return url
    }

    public var displaySize: String? {
        guard let bytes = fileSizeBytes, bytes > 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    public var suggestedFileName: String {
        if let url, !url.lastPathComponent.isEmpty {
            return url.lastPathComponent
        }
        let base = name.isEmpty ? "rom" : name
        return base.replacingOccurrences(of: "/", with: "-")
    }
}

public struct CatalogCategory: Identifiable, Equatable, Sendable {
    public var id: String { name }
    public let name: String
    public let roms: [CatalogEntry]

    public init(name: String, roms: [CatalogEntry]) {
        self.name = name
        self.roms = roms
    }

    public var displayName: String { name.isEmpty ? "Other" : name }
}

public struct CatalogVariant: Identifiable, Equatable, Sendable {
    public var id: String { name }
    public let name: String
    public let categories: [CatalogCategory]

    public init(name: String, categories: [CatalogCategory]) {
        self.name = name
        self.categories = categories
    }

    public var romCount: Int { categories.reduce(0) { $0 + $1.roms.count } }
}

/// The bundled snapshot of the upstream catalog. Decoding tolerates missing
/// fields; grouping preserves the order the server sent.
public struct RomCatalogDocument: Codable, Equatable, Sendable {
    public let roms: [CatalogEntry]

    public init(roms: [CatalogEntry]) {
        self.roms = roms
    }

    public static func decode(_ data: Data) throws -> RomCatalogDocument {
        try JSONDecoder().decode(RomCatalogDocument.self, from: data)
    }

    public func grouped() -> [CatalogVariant] {
        var variantOrder: [String] = []
        var categoryOrder: [String: [String]] = [:]
        var byVariant: [String: [String: [CatalogEntry]]] = [:]

        for rom in roms {
            if byVariant[rom.variant] == nil {
                byVariant[rom.variant] = [:]
                variantOrder.append(rom.variant)
            }
            if byVariant[rom.variant]?[rom.versionCategory] == nil {
                byVariant[rom.variant]?[rom.versionCategory] = []
                categoryOrder[rom.variant, default: []].append(rom.versionCategory)
            }
            byVariant[rom.variant]?[rom.versionCategory]?.append(rom)
        }

        return variantOrder.map { variant in
            let categories = (categoryOrder[variant] ?? []).map { category in
                CatalogCategory(name: category, roms: byVariant[variant]?[category] ?? [])
            }
            return CatalogVariant(name: variant, categories: categories)
        }
    }
}
