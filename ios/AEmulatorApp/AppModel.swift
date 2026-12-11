import Foundation
import Combine
import AEmulatorCore

enum LibraryLayout: String, CaseIterable, Identifiable {
    case list
    case grid

    var id: String { rawValue }
    var title: String { self == .list ? "List" : "Grid" }
    var symbol: String { self == .list ? "list.bullet" : "square.grid.2x2" }
}

/// App-wide state for the shell. The library starts empty on purpose: nothing
/// is preloaded, and ROMs only appear after an import from the ROM gallery.
@MainActor
final class AppModel: ObservableObject {
    @Published var library: RomLibrary {
        didSet { persistLibrary() }
    }
    @Published var theme: Aetheme
    @Published var renderer: RendererBackend {
        didSet { rendererPref.backend = renderer }
    }
    @Published var layout: LibraryLayout = .list
    @Published var isGalleryPresented = false
    @Published var activeRom: Rom?
    @Published var isImporting = false
    @Published var importError: String?
    @Published var catalog: [CatalogVariant] = []
    @Published var downloads: [Int: DownloadProgress] = [:]
    @Published var engineKind: EngineKind {
        didSet { UserDefaults.standard.set(engineKind.rawValue, forKey: Self.engineKindKey) }
    }

    private static let engineKindKey = "AEmulator.engineKind"
    private let rendererPref = RendererPreference()
    private let store = RomStore()
    private let libraryStore: RomLibraryStore
    private let downloader = RomDownloader()
    private var downloadTasks: [Int: Int] = [:]
    private var didLoadLibrary = false
    let qemu = QemuRunner()

    init(
        library: RomLibrary? = nil,
        theme: Aetheme = ThemePresets.sunset,
        renderer: RendererBackend? = nil,
        engineKind: EngineKind? = nil
    ) {
        let libraryStore = RomLibraryStore()
        self.libraryStore = libraryStore
        self.library = library ?? libraryStore.load() ?? RomLibrary()
        self.theme = theme
        self.renderer = renderer ?? RendererPreference().backend
        self.engineKind = engineKind
            ?? UserDefaults.standard.string(forKey: Self.engineKindKey).flatMap(EngineKind.init(rawValue:))
            ?? .system
        didLoadLibrary = true
        loadCatalog()
    }

    private func persistLibrary() {
        guard didLoadLibrary else { return }
        try? libraryStore.save(library)
    }

    private var engine: EmulatorEngine {
        switch engineKind {
        case .system: return QemuSystemEngine()
        case .remote: return RemoteEngine()
        case .userMode: return UserModeEngine()
        }
    }

    var engineAvailability: EngineAvailability { engine.availability }

    // MARK: Launching

    func launch(_ rom: Rom) {
        activeRom = rom
    }

    /// Starts a ROM. Returns `nil` when the engine accepted it, or a
    /// user-facing reason when it could not start.
    func start(_ rom: Rom) -> String? {
        if let reason = engine.availability.unavailableReason {
            return reason
        }
        guard engineKind == .system else {
            return "The selected engine is not available in this build."
        }
        guard rom.format == .androidX86ISO || rom.format == .recoveryZip else {
            return "This build boots Android-x86 ISO and CWM/TWRP ZIP images. \(rom.format.displayName) support is not wired to the engine yet."
        }
        guard let url = romURL(for: rom) else {
            return "The ROM file is missing from the library."
        }
        qemu.start(romURL: url, format: rom.format, settings: rom.settings)
        return nil
    }

    func romURL(for rom: Rom) -> URL? {
        guard let fileName = rom.fileName else { return nil }
        return store.directory.appendingPathComponent(fileName)
    }

    // MARK: Importing

    func importRoms(from urls: [URL]) {
        guard !urls.isEmpty else { return }
        isImporting = true
        importError = nil
        let store = self.store

        Task.detached(priority: .userInitiated) {
            var imported: [Rom] = []
            var failures: [String] = []

            for url in urls {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }

                do {
                    let handle = try FileHandle(forReadingFrom: url)
                    let magic = [UInt8](handle.readData(ofLength: 512))
                    try? handle.close()

                    let format = FirmwareFormat.detect(fileName: url.lastPathComponent, magic: magic)
                    guard format != .unknown else {
                        failures.append("\(url.lastPathComponent): unrecognised firmware format")
                        continue
                    }

                    let stored = try store.store(url)
                    let report = try? RomInspector.inspect(url: stored, format: format)
                    if let report { try? report.write(to: stored.appendingPathExtension("rom_report.json")) }
                    imported.append(
                        Rom(
                            name: url.deletingPathExtension().lastPathComponent,
                            format: format,
                            fileName: stored.lastPathComponent,
                            compatTier: report?.compatibility,
                            compatSummary: report?.summary,
                            compatReport: report
                        )
                    )
                } catch {
                    failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
                }
            }

            let added = imported
            let failed = failures
            await MainActor.run {
                added.forEach { self.library.addRom($0) }
                self.isImporting = false
                if !failed.isEmpty {
                    self.importError = failed.joined(separator: "\n")
                }
            }
        }
    }

    // MARK: Catalog

    private func loadCatalog() {
        let url = Bundle.main.url(forResource: "rom-catalog", withExtension: "json")
            ?? Bundle.main.url(forResource: "rom-catalog", withExtension: "json", subdirectory: "Resources")
        guard let url, let data = try? Data(contentsOf: url),
              let document = try? RomCatalogDocument.decode(data)
        else {
            catalog = []
            return
        }
        catalog = document.grouped()
    }

    /// Downloads a catalog entry into the ROM directory and reports the real
    /// byte counts as they arrive.
    func download(_ entry: CatalogEntry) {
        guard let url = entry.url else {
            importError = "This catalog entry has no usable download link."
            return
        }
        guard downloads[entry.id]?.phase != .downloading else { return }

        downloads[entry.id] = DownloadProgress(
            phase: .downloading,
            receivedBytes: 0,
            totalBytes: entry.fileSizeBytes
        )

        let taskID = downloader.start(url: url, suggestedName: entry.suggestedFileName) { [weak self] event in
            Task { @MainActor in
                self?.handleDownload(event, entry: entry)
            }
        }
        downloadTasks[entry.id] = taskID
    }

    func cancelDownload(_ entry: CatalogEntry) {
        guard let taskID = downloadTasks.removeValue(forKey: entry.id) else { return }
        downloader.cancel(taskID: taskID)
    }

    private func handleDownload(_ event: RomDownloader.Event, entry: CatalogEntry) {
        switch event {
        case .progress(let received, let total):
            var state = downloads[entry.id] ?? DownloadProgress()
            state.phase = .downloading
            state.receivedBytes = received
            if let total { state.totalBytes = total }
            downloads[entry.id] = state

        case .finished(let temporary):
            downloadTasks[entry.id] = nil
            do {
                let stored = try store.adopt(temporary, preferredName: entry.suggestedFileName)
                let format = FirmwareFormat.detect(fileName: stored.lastPathComponent)
                let report = try? RomInspector.inspect(url: stored, format: format)
                if let report { try? report.write(to: stored.appendingPathExtension("rom_report.json")) }
                let rom = Rom(name: entry.name, format: format, fileName: stored.lastPathComponent,
                              compatTier: report?.compatibility, compatSummary: report?.summary,
                              compatReport: report)
                library.addRom(rom)
                var state = downloads[entry.id] ?? DownloadProgress()
                state.phase = .completed
                if let total = state.totalBytes { state.receivedBytes = total }
                downloads[entry.id] = state
            } catch {
                downloads[entry.id] = DownloadProgress(
                    phase: .failed,
                    message: error.localizedDescription
                )
            }

        case .failed(let message):
            downloadTasks[entry.id] = nil
            if message == "Cancelled" {
                downloads[entry.id] = nil
            } else {
                var state = downloads[entry.id] ?? DownloadProgress()
                state.phase = .failed
                state.message = message
                downloads[entry.id] = state
            }
        }
    }

    // MARK: Library edits

    /// Applying a preset keeps the current theme's identity so the editor is stable.
    func applyPreset(_ preset: Aetheme) {
        var next = preset
        next.id = theme.id
        theme = next
    }

    func addFolder(named name: String) {
        library.addFolder(named: name)
    }

    func updateRom(_ rom: Rom) {
        library.updateRom(rom)
        if activeRom?.id == rom.id {
            activeRom = rom
        }
    }

    func moveToFolder(_ romID: UUID, folder: UUID?) {
        library.moveRomToFolder(romID, folderID: folder)
    }

    /// Reorder inside one section (a folder, or the root). `offsets` are relative
    /// to the section's rows.
    func move(within section: [Rom], fromOffsets: IndexSet, toOffset: Int) {
        guard let source = fromOffsets.first, section.indices.contains(source) else { return }
        let rom = section[source]
        let destination = toOffset > source ? toOffset - 1 : toOffset
        library.moveRom(id: rom.id, toFolder: rom.folderID, at: destination)
    }
}

/// Copies imported ROMs into the app container, because the file picker's URL
/// is temporary.
struct RomStore: Sendable {
    let directory: URL

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        directory = docs.appendingPathComponent("ROMs", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func store(_ source: URL) throws -> URL {
        let base = source.deletingPathExtension().lastPathComponent
        let ext = source.pathExtension
        var candidate = directory.appendingPathComponent(source.lastPathComponent)
        var counter = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            let name = ext.isEmpty ? "\(base) \(counter)" : "\(base) \(counter).\(ext)"
            candidate = directory.appendingPathComponent(name)
            counter += 1
        }
        try FileManager.default.copyItem(at: source, to: candidate)
        return candidate
    }

    func adopt(_ temporary: URL, preferredName: String) throws -> URL {
        let name = preferredName.isEmpty ? "rom" : preferredName
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var candidate = directory.appendingPathComponent(name)
        var counter = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            let next = ext.isEmpty ? "\(base) \(counter)" : "\(base) \(counter).\(ext)"
            candidate = directory.appendingPathComponent(next)
            counter += 1
        }
        try FileManager.default.moveItem(at: temporary, to: candidate)
        return candidate
    }
}
