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

/// App-wide state for the shell. The emulator engine is not wired in yet; this
/// drives the library, theme editor and renderer preference that already work.
final class AppModel: ObservableObject {
    @Published var library: RomLibrary
    @Published var theme: Aetheme
    @Published var renderer: RendererBackend {
        didSet { rendererPref.backend = renderer }
    }
    @Published var layout: LibraryLayout = .list

    private let rendererPref = RendererPreference()

    init(
        library: RomLibrary = SampleData.library,
        theme: Aetheme = ThemePresets.sunset,
        renderer: RendererBackend? = nil
    ) {
        self.library = library
        self.theme = theme
        self.renderer = renderer ?? RendererPreference().backend
    }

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

enum SampleData {
    static var library: RomLibrary {
        var lib = RomLibrary()
        let kitkat = lib.addFolder(named: "KitKat")
        let jellybean = lib.addFolder(named: "Jelly Bean")

        lib.addRom(Rom(name: "Android 4.4 · Nexus 5", folderID: kitkat.id, format: .recoveryZip))
        lib.addRom(Rom(name: "Android 4.4 · Galaxy S4", folderID: kitkat.id, format: .odinTar))
        lib.addRom(Rom(name: "Android 4.1 · Galaxy Nexus", folderID: jellybean.id, format: .googleFactoryTgz))
        lib.addRom(Rom(name: "Android-x86 9.0", format: .androidX86ISO))
        lib.addRom(Rom(name: "HTC Desire HD RUU", format: .htcRuuexe))
        lib.addRom(Rom(name: "Recovery · TWRP 3.7", format: .recoveryZip))
        return lib
    }
}
