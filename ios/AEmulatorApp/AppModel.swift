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
    @Published var library: RomLibrary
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
    @Published var isDownloading = false
    @Published var downloadStatus: String?

    private let rendererPref = RendererPreference()
    private let engine: EmulatorEngine
    private let store = RomStore()

    init(
        library: RomLibrary = RomLibrary(),
        theme: Aetheme = ThemePresets.sunset,
        renderer: RendererBackend? = nil,
        engine: EmulatorEngine = UnavailableEngine()
    ) {
        self.library = library
        self.theme = theme
        self.renderer = renderer ?? RendererPreference().backend
        self.engine = engine
        loadCatalog()
    }

    var engineAvailability: EngineAvailability { engine.availability }

    // MARK: Launching

    func launch(_ rom: Rom) {
        activeRom = rom
    }

    /// Starts a ROM. Returns `nil` when the engine accepted it, or a
    /// user-facing reason when it could not start.
    func start(_ rom: Rom) -> String? {
        do {
            try engine.start(rom: rom)
            return nil
        } catch let EmulatorError.engineUnavailable(reason) {
            return reason
        } catch {
            return error.localizedDescription
        }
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
                    imported.append(
                        Rom(
                            name: url.deletingPathExtension().lastPathComponent,
                            format: format,
                            fileName: stored.lastPathComponent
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

    /// Downloads a catalog entry into the ROM directory. Web-page links are
    /// rejected rather than saved as a bogus ROM.
    func download(_ entry: CatalogEntry) {
        guard let url = entry.url else {
            importError = "This catalog entry has no usable download link."
            return
        }
        guard !isDownloading else { return }
        isDownloading = true
        downloadStatus = "Downloading \(entry.name)…"
        let store = self.store

        Task {
            do {
                let (temporary, response) = try await URLSession.shared.download(from: url)
                let mime = (response as? HTTPURLResponse)?.mimeType?.lowercased() ?? ""
                if mime.contains("html") || mime.contains("json") || mime.contains("text") {
                    try? FileManager.default.removeItem(at: temporary)
                    await MainActor.run {
                        self.isDownloading = false
                        self.downloadStatus = nil
                        self.importError = "That link is a web page, not a ROM file."
                    }
                    return
                }
                let name = response.suggestedFilename ?? entry.suggestedFileName
                let stored = try store.adopt(temporary, preferredName: name)
                let format = FirmwareFormat.detect(fileName: stored.lastPathComponent)
                let rom = Rom(name: entry.name, format: format, fileName: stored.lastPathComponent)
                await MainActor.run {
                    self.library.addRom(rom)
                    self.isDownloading = false
                    self.downloadStatus = nil
                }
            } catch {
                await MainActor.run {
                    self.isDownloading = false
                    self.downloadStatus = nil
                    self.importError = error.localizedDescription
                }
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
