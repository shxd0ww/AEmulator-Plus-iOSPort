// The shared folder the Android app keeps in internal storage (AppPrefs.sharedFolder / SAF tree).
// On iOS the equivalent is the app's Documents directory, exposed in Files because Info.plist sets
// UIFileSharingEnabled. The three folders and the bookmark are created on first launch: no prompt,
// no card, nothing to accept.
import Foundation

final class SharedFolders {
    static let shared = SharedFolders()

    private let defaults = UserDefaults.standard
    private let bookmarkKey = "shared_folder_bookmark"

    let documents: URL
    let roms: URL
    let systems: URL
    let downloads: URL

    private init() {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        documents = base
        roms = base.appendingPathComponent("ROMs", isDirectory: true)
        systems = base.appendingPathComponent("Systems", isDirectory: true)
        downloads = base.appendingPathComponent("Downloads", isDirectory: true)
        prepare()
    }

    /// Idempotent: creates the folders and stores the bookmark. Called at launch.
    func prepare() {
        for url in [documents, roms, systems, downloads] {
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        saveBookmark()
    }

    private func saveBookmark() {
        guard let data = try? documents.bookmarkData(options: [], includingResourceValuesForKeys: nil,
                                                     relativeTo: nil) else { return }
        defaults.set(data, forKey: bookmarkKey)
    }

    /// Resolves the stored bookmark, refreshing it when iOS reports it as stale.
    @discardableResult
    func resolveBookmark() -> URL? {
        guard let data = defaults.data(forKey: bookmarkKey) else {
            prepare()
            return documents
        }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil,
                                 bookmarkDataIsStale: &stale) else { return nil }
        if stale { saveBookmark() }
        return url
    }

    /// One folder per system inside Systems/, so the extracted ROM shows up in Files.
    func systemFolder(id: String) -> URL {
        let url = systems.appendingPathComponent(id, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
