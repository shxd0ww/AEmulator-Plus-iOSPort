import Foundation

public struct Rom: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var folderID: UUID?
    public var format: FirmwareFormat
    /// File name inside the app's ROM directory, once imported. `nil` for
    /// library entries that were added without a backing file.
    public var fileName: String?
    public var createdAt: Date
    public var settings: RomSettings
    /// Pre-boot compatibility tier from the read-only inspector. `nil` for
    /// library entries imported before the compat layer existed.
    public var compatTier: CompatTier?
    public var compatSummary: String?
    public var compatReport: RomReport?

    public init(
        id: UUID = UUID(),
        name: String,
        folderID: UUID? = nil,
        format: FirmwareFormat = .unknown,
        fileName: String? = nil,
        createdAt: Date = Date(),
        settings: RomSettings = RomSettings(),
        compatTier: CompatTier? = nil,
        compatSummary: String? = nil,
        compatReport: RomReport? = nil
    ) {
        self.id = id
        self.name = name
        self.folderID = folderID
        self.format = format
        self.fileName = fileName
        self.createdAt = createdAt
        self.settings = settings
        self.compatTier = compatTier
        self.compatSummary = compatSummary
        self.compatReport = compatReport
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, folderID, format, fileName, createdAt, settings, compatTier, compatSummary, compatReport
    }

    /// Libraries written before per-ROM settings existed still decode.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        folderID = try container.decodeIfPresent(UUID.self, forKey: .folderID)
        format = try container.decode(FirmwareFormat.self, forKey: .format)
        fileName = try container.decodeIfPresent(String.self, forKey: .fileName)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        settings = try container.decodeIfPresent(RomSettings.self, forKey: .settings) ?? RomSettings()
        compatTier = try container.decodeIfPresent(CompatTier.self, forKey: .compatTier)
        compatSummary = try container.decodeIfPresent(String.self, forKey: .compatSummary)
        compatReport = try container.decodeIfPresent(RomReport.self, forKey: .compatReport)
    }
}

public struct RomFolder: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var name: String

    public init(id: UUID = UUID(), name: String) {
        self.id = id
        self.name = name
    }
}

/// The ROM library: a single ordered list of ROMs, plus named folders. A ROM with a
/// `nil` folder lives at the root. Ordering is the flat `roms` array; the grouped
/// view is derived from it, so drag-reorder and folders never disagree.
public struct RomLibrary: Codable, Equatable, Sendable {
    public private(set) var roms: [Rom]
    public private(set) var folders: [RomFolder]

    public init(roms: [Rom] = [], folders: [RomFolder] = []) {
        self.roms = roms
        self.folders = folders
    }

    // MARK: ROMs

    public mutating func addRom(_ rom: Rom) {
        roms.append(rom)
    }

    public mutating func removeRom(id: UUID) {
        roms.removeAll { $0.id == id }
    }

    public mutating func updateRom(_ rom: Rom) {
        guard let index = roms.firstIndex(where: { $0.id == rom.id }) else { return }
        roms[index] = rom
    }

    /// Classic-list drag: move rows in the flat ordered list. This mirrors
    /// `RangeReplaceableCollection.move(fromOffsets:toOffset:)` without pulling in SwiftUI.
    public mutating func moveRoms(fromOffsets source: IndexSet, toOffset destination: Int) {
        let moving = source.sorted().map { roms[$0] }
        for i in source.sorted(by: >) { roms.remove(at: i) }
        let removedBefore = source.filter { $0 < destination }.count
        let insertAt = min(max(destination - removedBefore, 0), roms.count)
        roms.insert(contentsOf: moving, at: insertAt)
    }

    /// Move one ROM to a position inside a folder (or the root when `folderID` is nil).
    public mutating func moveRom(id: UUID, toFolder folderID: UUID?, at index: Int) {
        guard let from = roms.firstIndex(where: { $0.id == id }) else { return }
        var rom = roms.remove(at: from)
        rom.folderID = folderID
        let targets = roms.indices.filter { roms[$0].folderID == folderID }
        let insertAt = targets.isEmpty ? roms.count : targets[min(index, targets.count - 1)]
        roms.insert(rom, at: insertAt)
    }

    /// Move a ROM into a folder (appended), or back to the root when `folderID` is nil.
    public mutating func moveRomToFolder(_ romID: UUID, folderID: UUID?) {
        guard let i = roms.firstIndex(where: { $0.id == romID }) else { return }
        roms[i].folderID = folderID
    }

    public func roms(in folderID: UUID?) -> [Rom] {
        roms.filter { $0.folderID == folderID }
    }

    // MARK: Folders

    @discardableResult
    public mutating func addFolder(named name: String) -> RomFolder {
        let folder = RomFolder(name: name)
        folders.append(folder)
        return folder
    }

    public mutating func renameFolder(_ id: UUID, to name: String) {
        guard let i = folders.firstIndex(where: { $0.id == id }) else { return }
        folders[i].name = name
    }

    /// Deleting a folder returns its ROMs to the root rather than destroying them.
    public mutating func deleteFolder(_ id: UUID) {
        folders.removeAll { $0.id == id }
        for i in roms.indices where roms[i].folderID == id {
            roms[i].folderID = nil
        }
    }

    public func folder(named name: String) -> RomFolder? {
        folders.first { $0.name == name }
    }
}
