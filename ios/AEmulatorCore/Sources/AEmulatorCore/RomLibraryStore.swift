import Foundation

/// Saves the library beside the imported ROM files so a relaunch shows the
/// same ROMs, folders, order and per-ROM settings.
public struct RomLibraryStore: Sendable {
    public let fileURL: URL

    public init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
            return
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        self.fileURL = base
            .appendingPathComponent("AEmulator", isDirectory: true)
            .appendingPathComponent("library.json")
    }

    public func load() -> RomLibrary? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? JSONDecoder().decode(RomLibrary.self, from: data)
    }

    public func save(_ library: RomLibrary) throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(library).write(to: fileURL, options: .atomic)
    }
}
