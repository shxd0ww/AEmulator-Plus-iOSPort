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
    }

    var vmRoot: URL { root.appendingPathComponent("VMs", isDirectory: true) }

    func vmDirectory(for id: String) -> URL {
        vmRoot.appendingPathComponent(id, isDirectory: true)
    }

    func firmwareFolder() -> URL {
        root.appendingPathComponent("firmware", isDirectory: true)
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

    let store = LibraryStore()
    private var importTask: Task<Void, Never>?

    init() {
        let loaded = store.load()
        images = loaded.0
        layout = loaded.1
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

    func importFiles(_ urls: [URL]) {
        guard !urls.isEmpty, !importState.active else { return }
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
                }
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                await MainActor.run {
                    self.importState.active = false
                    self.importState.error = message
                }
            }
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
