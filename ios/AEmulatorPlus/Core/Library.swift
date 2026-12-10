// Library storage and the observable model that drives the home screen.
import Foundation
import SwiftUI

final class LibraryStore {
    let root: URL
    private let libraryFile: URL

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        root = base.appendingPathComponent("AEmulatorPlus", isDirectory: true)
        libraryFile = root.appendingPathComponent("library.json")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: vmRoot, withIntermediateDirectories: true)
        migrateLegacyMachines()
    }

    /// Machines used to live in Application Support. Move them into the shared Systems folder so
    /// their files are visible in Files, as the Android app's systems are.
    private func migrateLegacyMachines() {
        let legacy = root.appendingPathComponent("VMs", isDirectory: true)
        guard FileManager.default.fileExists(atPath: legacy.path) else { return }
        let entries = (try? FileManager.default.contentsOfDirectory(at: legacy, includingPropertiesForKeys: nil)) ?? []
        for entry in entries {
            let target = vmRoot.appendingPathComponent(entry.lastPathComponent, isDirectory: true)
            guard !FileManager.default.fileExists(atPath: target.path) else { continue }
            try? FileManager.default.moveItem(at: entry, to: target)
        }
        try? FileManager.default.removeItem(at: legacy)
    }

    /// Machines live in Documents/Systems/<id>, the shared folder the Files app shows.
    var vmRoot: URL { SharedFolders.shared.systems }

    func vmDirectory(for id: String) -> URL {
        vmRoot.appendingPathComponent(id, isDirectory: true)
    }

    /// Downloaded firmware lands in Documents/Downloads so it is visible in Files.
    func firmwareFolder() -> URL {
        SharedFolders.shared.downloads
    }

    private struct Payload: Codable {
        var images: [GuestImage]
        var layout: LibraryLayout
    }

    func load() -> ([GuestImage], LibraryLayout) {
        guard let data = try? Data(contentsOf: libraryFile),
              let payload = try? JSONDecoder().decode(Payload.self, from: data) else {
            return ([], LibraryLayout())
        }
        var images = payload.images
        // drop entries whose machine directory disappeared
        images.removeAll { !FileManager.default.fileExists(atPath: $0.dir) }
        var layout = payload.layout
        layout.sync(images)
        return (images, layout)
    }

    func save(images: [GuestImage], layout: LibraryLayout) {
        let payload = Payload(images: images, layout: layout)
        guard let data = try? JSONEncoder().encode(payload) else { return }
        try? data.write(to: libraryFile, options: .atomic)
    }

    func deleteFiles(_ image: GuestImage) {
        if !image.dir.isEmpty { try? FileManager.default.removeItem(atPath: image.dir) }
    }

    func firmwareFiles() -> [URL] {
        let folder = firmwareFolder()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return files.filter { !$0.hasDirectoryPath }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}

@MainActor
final class LibraryModel: ObservableObject {
    @Published var images: [GuestImage] = []
    @Published var layout = LibraryLayout()
    @Published var importState = ImportState()
    @Published var runningIds: Set<String> = []
    @Published var activeImage: GuestImage? = nil
    /// Set when a machine needed a repair, or could not be repaired, so the UI can say why.
    @Published var healMessage: String? = nil

    let store = LibraryStore()
    private var importTask: Task<Void, Never>?

    init() {
        let loaded = store.load()
        images = loaded.0
        layout = loaded.1
        DownloadManager.shared.onReady = { [weak self] item, url in
            self?.importFiles([url], download: item)
        }
    }

    func refresh() {
        let loaded = store.load()
        images = loaded.0
        layout = loaded.1
    }

    func save() { store.save(images: images, layout: layout) }

    // MARK: rows (folders + roms in the user's order)

    enum Row: Identifiable {
        case folder(LibFolder)
        case rom(GuestImage, folderId: String?)

        var id: String {
            switch self {
            case .folder(let folder): return "f:" + folder.id
            case .rom(let image, _): return "r:" + image.id
            }
        }
    }

    func rows() -> [Row] {
        var result: [Row] = []
        let byId = Dictionary(uniqueKeysWithValues: images.map { ($0.id, $0) })
        let inFolders = Set(layout.folders.flatMap(\.roms))
        for id in layout.order where !inFolders.contains(id) {
            if let image = byId[id] { result.append(.rom(image, folderId: nil)) }
        }
        for folder in layout.folders {
            result.append(.folder(folder))
            if folder.open {
                for id in folder.roms {
                    if let image = byId[id] { result.append(.rom(image, folderId: folder.id)) }
                }
            }
        }
        return result
    }

    // MARK: import

    func importFiles(_ urls: [URL], download: DownloadItem? = nil) {
        guard !urls.isEmpty else { return }
        guard !importState.active else {
            if let download { DownloadManager.shared.fail(download, message: L("import_busy")) }
            return
        }
        importState = ImportState(file: urls[0].lastPathComponent, active: true, step: L("import_start"))
        let settings = AppPrefs.shared.defaultsForNewSystems
        let store = self.store
        importTask = Task.detached(priority: .userInitiated) {
            var imported: [GuestImage] = []
            do {
                let importer = try FirmwareImporter()
                for url in urls {
                    let id = UUID().uuidString
                    let directory = store.vmDirectory(for: id)
                    let result = try importer.import(url: url, vmDirectory: directory, settings: settings) { step, progress in
                        Task { @MainActor in
                            self.importState.step = step
                            self.importState.progress = progress
                        }
                    }
                    imported.append(result.image)
                }
                await MainActor.run {
                    for image in imported {
                        self.images.append(image)
                        self.layout.sync(self.images)
                    }
                    self.importState.active = false
                    self.importState.progress = 1
                    self.importState.done = imported.last
                    self.importState.warnings = imported.last?.warnings ?? []
                    self.save()
                    if let download, let image = imported.last {
                        DownloadManager.shared.complete(download, machineId: image.id)
                    }
                }
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                await MainActor.run {
                    self.importState.active = false
                    self.importState.error = message
                    if let download { DownloadManager.shared.fail(download, message: message) }
                }
            }
        }
    }

    /// Opening a machine verifies it first and repairs it in place, so a damaged install never
    /// shows "Try again": it either heals silently or reports the exact cause once.
    func open(_ image: GuestImage) async {
        switch verify(image) {
        case .ok:
            activeImage = image
        case .repairable(let why):
            healMessage = LF("heal_repairing", why)
            if await repair(image) {
                healMessage = nil
                activeImage = images.first(where: { $0.id == image.id }) ?? image
            } else {
                healMessage = LF("heal_needs_source", why)
            }
        case .broken(let why):
            healMessage = why
        }
    }

    // MARK: health and self-heal

    enum Health {
        case ok
        case repairable(String)
        case broken(String)
    }

    /// A machine is healthy only when its system image still opens and carries a build.prop.
    func verify(_ image: GuestImage) -> Health {
        let directory = URL(fileURLWithPath: image.dir)
        let system = directory.appendingPathComponent("system.img")
        guard FileManager.default.fileExists(atPath: system.path) else {
            return .repairable("system.img is missing")
        }
        guard let fs = FileSystemFactory.open(system) else {
            return .repairable("system.img does not open as a filesystem")
        }
        let nodes: [FsNode]
        do { nodes = try fs.list() } catch { return .repairable("system.img: \(FirmwareInspector.describe(error))") }
        guard !nodes.isEmpty else { return .repairable("system.img is empty") }
        let paths = Set(nodes.map { $0.path })
        let hasBuildProp = ["build.prop", "system/build.prop", "system/system/build.prop"]
            .contains { paths.contains($0) }
        guard hasBuildProp else { return .repairable("system.img has no build.prop") }
        return .ok
    }

    /// Re-extracts a damaged machine from the archive it was installed from. Returns false when the
    /// archive is gone, which is the one case that needs the user.
    @discardableResult
    func repair(_ image: GuestImage) async -> Bool {
        let name = image.sourceName
        guard !name.isEmpty else { return false }
        let source = SharedFolders.shared.downloads.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: source.path) else { return false }
        guard let index = images.firstIndex(where: { $0.id == image.id }) else { return false }
        let directory = URL(fileURLWithPath: image.dir)
        let staging = directory.deletingLastPathComponent()
            .appendingPathComponent("repair-\(UUID().uuidString.prefix(6))")
        let settings = AppPrefs.shared.defaultsForNewSystems
        importState = ImportState(file: name, active: true, step: L("st_preparing"))
        let step: (String, Double?) -> Void = { text, value in
            Task { @MainActor in
                self.importState.step = text
                self.importState.progress = value
            }
        }
        do {
            let imported: FirmwareImporter.Result = try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        let importer = try FirmwareImporter()
                        let result = try importer.import(url: source, vmDirectory: staging,
                                                         settings: settings, progress: step)
                        continuation.resume(returning: result)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
            try? FileManager.default.removeItem(at: directory)
            try FileManager.default.moveItem(at: staging, to: directory)
            var restored = imported.image
            restored.id = image.id
            restored.name = image.name
            restored.dir = directory.path
            restored.sourceName = image.sourceName
            images[index] = restored
            save()
            importState = ImportState()
            return true
        } catch {
            try? FileManager.default.removeItem(at: staging)
            importState = ImportState()
            return false
        }
    }

    func cancelImport() {
        importTask?.cancel()
        importTask = nil
        importState.active = false
        importState.step = L("cancel")
    }

    func dismissImport() { importState = ImportState() }

    // MARK: machine operations

    func delete(_ image: GuestImage) {
        images.removeAll { $0.id == image.id }
        layout.order.removeAll { $0 == image.id }
        for index in layout.folders.indices { layout.folders[index].roms.removeAll { $0 == image.id } }
        store.deleteFiles(image)
        save()
    }

    func rename(_ image: GuestImage, to name: String) {
        guard let index = images.firstIndex(where: { $0.id == image.id }) else { return }
        images[index].name = name.trimmingCharacters(in: .whitespaces).isEmpty ? image.name : name
        save()
    }

    func updateSettings(_ image: GuestImage, settings: VmSettings, name: String) {
        guard let index = images.firstIndex(where: { $0.id == image.id }) else { return }
        images[index].settings = settings
        if !name.trimmingCharacters(in: .whitespaces).isEmpty { images[index].name = name }
        save()
    }

    func resetData(_ image: GuestImage) {
        let directory = URL(fileURLWithPath: image.dir)
        Task.detached(priority: .userInitiated) {
            let manager = FileManager.default
            try? manager.removeItem(at: directory.appendingPathComponent("data.img"))
            try? manager.removeItem(at: directory.appendingPathComponent("cache.img"))
            let tree = manager.temporaryDirectory.appendingPathComponent("reset-\(UUID().uuidString)")
            try? manager.createDirectory(at: tree, withIntermediateDirectories: true)
            for dir in ["app", "app-asec", "app-lib", "app-private", "dalvik-cache", "data", "misc", "property", "system", "user", "local"] {
                try? manager.createDirectory(at: tree.appendingPathComponent(dir), withIntermediateDirectories: true)
            }
            let builder = Ext4Builder()
            try? builder.build(source: tree, destination: directory.appendingPathComponent("data.img"), volumeName: "userdata")
            try? builder.build(source: tree, destination: directory.appendingPathComponent("cache.img"), volumeName: "cache")
            try? manager.removeItem(at: tree)
        }
    }

    /// A container: its own /data, card and settings, sharing the firmware's /system.
    func newMachine(from image: GuestImage, copyData: Bool, name: String) {
        let id = UUID().uuidString
        let directory = store.vmDirectory(for: id)
        let source = URL(fileURLWithPath: image.dir)
        Task.detached(priority: .userInitiated) {
            let manager = FileManager.default
            try? manager.createDirectory(at: directory, withIntermediateDirectories: true)
            for file in ["system.img", "boot.img", "kernel", "ramdisk", "dtb", "cmdline"] {
                let from = source.appendingPathComponent(file)
                if manager.fileExists(atPath: from.path) {
                    try? manager.copyItem(at: from, to: directory.appendingPathComponent(file))
                }
            }
            if copyData {
                for file in ["data.img", "cache.img"] {
                    let from = source.appendingPathComponent(file)
                    if manager.fileExists(atPath: from.path) {
                        try? manager.copyItem(at: from, to: directory.appendingPathComponent(file))
                    }
                }
            } else {
                let tree = manager.temporaryDirectory.appendingPathComponent("container-\(id)")
                try? manager.createDirectory(at: tree, withIntermediateDirectories: true)
                for dir in ["app", "app-asec", "app-lib", "app-private", "dalvik-cache", "data", "misc", "property", "system", "user", "local"] {
                    try? manager.createDirectory(at: tree.appendingPathComponent(dir), withIntermediateDirectories: true)
                }
                let builder = Ext4Builder()
                try? builder.build(source: tree, destination: directory.appendingPathComponent("data.img"), volumeName: "userdata")
                try? builder.build(source: tree, destination: directory.appendingPathComponent("cache.img"), volumeName: "cache")
                try? manager.removeItem(at: tree)
            }
            var container = image
            container.id = id
            container.dir = directory.path
            container.name = name.trimmingCharacters(in: .whitespaces).isEmpty ? image.name : name
            container.baseId = image.id
            container.createdAt = Date().timeIntervalSince1970 * 1000
            container.bootCount = 0
            container.lastBootMs = 0
            await MainActor.run {
                self.images.append(container)
                self.layout.sync(self.images)
                self.save()
            }
        }
    }

    // MARK: system images (the firmware part of a machine, stored on its own)

    struct SystemImage: Identifiable {
        let id: String
        let url: URL
        let bytes: Int64
        let modified: Date
    }

    var systemRoot: URL {
        let url = SharedFolders.shared.documents.appendingPathComponent("System", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func systemImages() -> [SystemImage] {
        let manager = FileManager.default
        let entries = (try? manager.contentsOfDirectory(at: systemRoot,
                                                       includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey])) ?? []
        var result: [SystemImage] = []
        for entry in entries {
            let values = try? entry.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey])
            let isDirectory = values?.isDirectory ?? false
            let bytes: Int64
            if isDirectory {
                bytes = directorySize(entry)
            } else {
                bytes = Int64(values?.fileSize ?? 0)
            }
            result.append(SystemImage(id: entry.lastPathComponent, url: entry, bytes: bytes,
                                      modified: values?.contentModificationDate ?? Date()))
        }
        return result.sorted { $0.modified > $1.modified }
    }

    /// Copies the firmware files of a machine into Documents/System so they can be reused, moved
    /// to a PC through Files, or booted by another machine.
    func moveToSystem(_ image: GuestImage, completion: @escaping (String?) -> Void) {
        let source = URL(fileURLWithPath: image.dir)
        let name = image.name.replacingOccurrences(of: "/", with: "-")
        let destination = systemRoot.appendingPathComponent(name, isDirectory: true)
        Task.detached(priority: .userInitiated) {
            let manager = FileManager.default
            do {
                try manager.createDirectory(at: destination, withIntermediateDirectories: true)
                for file in ["system.img", "boot.img", "kernel", "ramdisk", "dtb", "cmdline"] {
                    let from = source.appendingPathComponent(file)
                    guard manager.fileExists(atPath: from.path) else { continue }
                    let to = destination.appendingPathComponent(file)
                    if manager.fileExists(atPath: to.path) { try manager.removeItem(at: to) }
                    try manager.copyItem(at: from, to: to)
                }
                let info = destination.appendingPathComponent("source.txt")
                let stamp = ISO8601DateFormatter().string(from: Date())
                try? "Imported from \(image.sourceName) by AEmulator Plus\n\(stamp)\n"
                    .write(to: info, atomically: true, encoding: .utf8)
                await MainActor.run { completion(nil) }
            } catch {
                await MainActor.run { completion(error.localizedDescription) }
            }
        }
    }

    func deleteSystemImage(_ item: SystemImage) {
        try? FileManager.default.removeItem(at: item.url)
    }

    /// Dry run used by the import sheet: reports the container, partitions and filesystem.
    func inspect(_ url: URL) async -> FirmwareReport? {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        return await Task.detached(priority: .userInitiated) { () -> FirmwareReport? in
            guard let importer = try? FirmwareImporter() else { return nil }
            return try? importer.inspect(url: url) { _, _ in }
        }.value
    }

    private func directorySize(_ url: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(at: url,
                                                             includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in enumerator {
            total += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }

    func recordBoot(_ image: GuestImage, milliseconds: Int64) {
        guard let index = images.firstIndex(where: { $0.id == image.id }) else { return }
        images[index].lastBootMs = milliseconds
        images[index].bootCount += 1
        save()
    }

    // MARK: folders and ordering

    func createFolder(name: String, rom: String? = nil) {
        let fallback = name.trimmingCharacters(in: .whitespaces).isEmpty ? L("folder_default_name") : name
        _ = layout.createFolder(name: fallback, rom: rom)
        save()
    }

    func renameFolder(_ id: String, to name: String) {
        guard let index = layout.folders.firstIndex(where: { $0.id == id }) else { return }
        layout.folders[index].name = name.trimmingCharacters(in: .whitespaces).isEmpty ? layout.folders[index].name : name
        save()
    }

    func toggleFolder(_ id: String) {
        guard let index = layout.folders.firstIndex(where: { $0.id == id }) else { return }
        layout.folders[index].open.toggle()
        save()
    }

    func deleteFolder(_ id: String) {
        layout.deleteFolder(id)
        save()
    }

    func moveToFolder(_ rom: String, folder: String) {
        layout.move(rom, toFolder: folder)
        save()
    }

    func removeFromFolder(_ rom: String) {
        layout.removeFromFolder(rom)
        save()
    }

    func moveRom(_ rom: String, before target: String?) {
        layout.moveRom(rom, before: target)
        save()
    }
}

/// Shared app preferences (one instance for the whole app).
extension AppPrefs {
    static let shared = AppPrefs()
}
