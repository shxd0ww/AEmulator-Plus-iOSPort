import XCTest
@testable import AEmulatorPlus

final class ModelTests: XCTestCase {
    func testSettingsDefaultsMatchTheAndroidSource() {
        let settings = VmSettings()
        XCTAssertEqual(settings.width, 540)
        XCTAssertEqual(settings.height, 960)
        XCTAssertEqual(settings.density, 240)
        XCTAssertTrue(settings.gpu)
        XCTAssertTrue(settings.jit)
        XCTAssertTrue(settings.netProxy)
        XCTAssertEqual(settings.navButtons, "back,home,recents,menu")
        XCTAssertTrue(settings.showNavBar)
        XCTAssertTrue(settings.radio)
        XCTAssertTrue(settings.fingerprint)
    }

    func testSettingsRoundTripAndMissingKeys() throws {
        var settings = VmSettings()
        settings.width = 1080
        settings.wifiSsid = "TestNet"
        let data = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(VmSettings.self, from: data)
        XCTAssertEqual(decoded.width, 1080)
        XCTAssertEqual(decoded.wifiSsid, "TestNet")
        let partial = Data("{\"width\":720}".utf8)
        let restored = try JSONDecoder().decode(VmSettings.self, from: partial)
        XCTAssertEqual(restored.width, 720)
        XCTAssertEqual(restored.height, 960)
        XCTAssertTrue(restored.gpu)
    }

    func testProcVersion() {
        var settings = VmSettings()
        XCTAssertTrue(settings.procVersion.contains("Linux version"))
        settings.kernel = "3.4.0"
        settings.kernelBranch = "perf"
        settings.kernelCommit = "1a2b3c4d"
        XCTAssertTrue(settings.procVersion.contains("3.4.0-perf-g1a2b3c4d"))
    }

    func testLibraryLayoutFolders() {
        var layout = LibraryLayout()
        let images = [
            GuestImage.make(name: "A", release: "4.4", api: 19, brand: "Samsung", model: "X",
                            skin: "TouchWiz", buildId: "", arch: .arm, settings: VmSettings(),
                            sizeBytes: 0, sourceName: "", dir: "/tmp/a", warnings: []),
            GuestImage.make(name: "B", release: "7.0", api: 24, brand: "Xiaomi", model: "Y",
                            skin: "MIUI", buildId: "", arch: .arm64, settings: VmSettings(),
                            sizeBytes: 0, sourceName: "", dir: "/tmp/b", warnings: []),
        ]
        layout.sync(images)
        XCTAssertEqual(layout.order.count, 2)
        let folder = layout.createFolder(name: "Old", rom: images[0].id)
        XCTAssertEqual(layout.folder(of: images[0].id)?.name, "Old")
        layout.move(images[1].id, toFolder: folder)
        XCTAssertEqual(layout.folder(of: images[1].id)?.roms.count, 2)
        layout.removeFromFolder(images[0].id)
        XCTAssertTrue(layout.order.contains(images[0].id))
        layout.deleteFolder(folder)
        XCTAssertEqual(layout.folders.count, 0)
    }

    func testGuestImageDisplayVersion() {
        let image = GuestImage.make(name: "Test", release: "4.4.2", api: 19, brand: "Samsung",
                                    model: "GT-I9505", skin: "TouchWiz", buildId: "KOT49H",
                                    arch: .arm, settings: VmSettings(), sizeBytes: 0,
                                    sourceName: "", dir: "/tmp/x", warnings: [])
        XCTAssertEqual(image.displayVersion, "Android 4.4.2 (API 19) (Build KOT49H)")
        XCTAssertEqual(image.engine, "qemu")
    }

    func testApiLevels() {
        XCTAssertEqual(BuildProp.api(forRelease: "2.3.7"), 10)
        XCTAssertEqual(BuildProp.api(forRelease: "4.0.4"), 14)
        XCTAssertEqual(BuildProp.api(forRelease: "4.4.2"), 19)
        XCTAssertEqual(BuildProp.api(forRelease: "5.1"), 22)
        XCTAssertEqual(BuildProp.api(forRelease: "8.1.0"), 27)
        XCTAssertEqual(BuildProp.api(forRelease: "13"), 33)
    }

    func testCatalogParsing() {
        let text = """
        # message of the day
        [HTC Sense];HTC firmware;https://example.com/htc
        Sense 3.6;4.0;HTC Desire;0;tester;https://example.com/a.zip
        bad line without fields
        """
        let parsed = RomCatalogParser.parse(text)
        XCTAssertEqual(parsed.0.count, 1)
        XCTAssertEqual(parsed.0[0].name, "HTC Sense")
        XCTAssertEqual(parsed.0[0].roms.count, 1)
        XCTAssertEqual(parsed.0[0].roms[0].device, "HTC Desire")
        XCTAssertEqual(parsed.1, [4])
    }
}
