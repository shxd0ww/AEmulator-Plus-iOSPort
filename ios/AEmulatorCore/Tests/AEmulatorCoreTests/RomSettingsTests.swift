import XCTest
@testable import AEmulatorCore

final class RomSettingsTests: XCTestCase {
    func testDisplayPresetsMatchAEmulatorPlus() {
        XCTAssertEqual(DisplayResolution.automatic.width, 0)
        XCTAssertEqual(DisplayResolution.portrait.count, 19)
        XCTAssertTrue(DisplayResolution.portrait.contains(DisplayResolution(width: 540, height: 960)))
        XCTAssertTrue(DisplayResolution.landscape.contains(DisplayResolution(width: 960, height: 540)))
        XCTAssertEqual(DisplayResolution.all.first, .automatic)
    }

    func testAspectRatioUsesConfiguredWidthAndHeight() {
        var settings = RomSettings()
        XCTAssertNil(settings.aspectRatio)
        settings.width = 540
        settings.height = 960
        XCTAssertEqual(settings.aspectRatio ?? 0, 0.5625, accuracy: 0.0001)
        XCTAssertEqual(settings.resolutionLabel, "540×960")
    }

    func testClampPullsValuesIntoRange() {
        var settings = RomSettings()
        settings.width = 1
        settings.height = 99_999
        settings.density = 10
        settings.refreshRate = 1
        settings.ramMB = 1
        settings.cpuCores = 99
        let clamped = settings.clamped()
        XCTAssertEqual(clamped.width, 240)
        XCTAssertEqual(clamped.height, 3840)
        XCTAssertEqual(clamped.density, 80)
        XCTAssertEqual(clamped.refreshRate, 10)
        XCTAssertEqual(clamped.ramMB, 256)
        XCTAssertEqual(clamped.cpuCores, 8)
    }

    func testLegacyRomDecodesWithoutSettings() throws {
        let rom = Rom(
            name: "Legacy",
            format: .recoveryZip,
            fileName: "legacy.zip",
            createdAt: Date(timeIntervalSince1970: 100)
        )
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(rom)) as? [String: Any]
        )
        object.removeValue(forKey: "settings")
        let data = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(Rom.self, from: data)
        XCTAssertEqual(decoded.name, "Legacy")
        XCTAssertEqual(decoded.settings, RomSettings())
    }

    func testLibraryStoreRoundTripsSettingsAndFolders() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("library-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }

        var settings = RomSettings()
        settings.width = 720
        settings.height = 1280
        settings.density = 320
        settings.ramMB = 2048
        settings.cpuCores = 4
        settings.keepScreenOn = false

        var library = RomLibrary()
        let rom = Rom(
            name: "Saved",
            format: .recoveryZip,
            fileName: "saved.zip",
            createdAt: Date(timeIntervalSince1970: 200),
            settings: settings
        )
        library.addRom(rom)
        let folder = library.addFolder(named: "Phones")
        library.moveRomToFolder(rom.id, folderID: folder.id)

        let store = RomLibraryStore(fileURL: url)
        try store.save(library)

        XCTAssertEqual(RomLibraryStore(fileURL: url).load(), library)
    }

    func testUpdateRomReplacesSettings() {
        var library = RomLibrary()
        var rom = Rom(name: "Before", format: .recoveryZip, fileName: "before.zip")
        library.addRom(rom)
        rom.name = "After"
        rom.settings.width = 1080
        rom.settings.height = 1920
        library.updateRom(rom)
        XCTAssertEqual(library.roms.first?.name, "After")
        XCTAssertEqual(library.roms.first?.settings.width, 1080)
        XCTAssertEqual(library.roms.first?.settings.height, 1920)
    }
}
