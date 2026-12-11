import XCTest
@testable import AEmulatorCore

final class AethemeTests: XCTestCase {
    func testRGBAColorBridgesARGB() {
        let c = RGBAColor(argb: 0xFF3366CC)
        XCTAssertEqual(c.a, 0xFF)
        XCTAssertEqual(c.r, 0x33)
        XCTAssertEqual(c.g, 0x66)
        XCTAssertEqual(c.b, 0xCC)
        XCTAssertEqual(c.argb, 0xFF3366CC)
    }

    func testCodecRoundTripsExactly() throws {
        var theme = ThemePresets.holo
        theme.name = "My Holo"
        let data = try AethemeCodec.encode(theme)
        let back = try AethemeCodec.decode(data)
        XCTAssertEqual(back, theme)
    }

    func testValidateRejectsEmptyName() {
        var theme = ThemePresets.sunset
        theme.name = "   "
        XCTAssertThrowsError(try theme.validate()) { error in
            XCTAssertEqual(error as? AethemeError, .emptyName)
        }
    }

    func testValidateRejectsOutOfRangeScale() {
        var theme = ThemePresets.sunset
        theme.iconScale = 2.0
        XCTAssertThrowsError(try theme.validate()) { error in
            XCTAssertEqual(error as? AethemeError, .iconScaleOutOfRange(2.0))
        }
    }

    func testValidateRejectsFutureFormatVersion() {
        var theme = ThemePresets.sunset
        theme.formatVersion = Aetheme.currentFormatVersion + 1
        XCTAssertThrowsError(try theme.validate()) { error in
            XCTAssertEqual(
                error as? AethemeError,
                .unsupportedFormatVersion(Aetheme.currentFormatVersion + 1)
            )
        }
    }

    func testClampPullsValuesIntoRange() {
        var theme = ThemePresets.sunset
        theme.iconScale = 9
        theme.screenCorner = -40
        let clamped = theme.clamped()
        XCTAssertEqual(clamped.iconScale, 1.5)
        XCTAssertEqual(clamped.screenCorner, 0)
    }

    func testDecodeRejectsGarbage() {
        XCTAssertThrowsError(try AethemeCodec.decode(Data("not json".utf8)))
    }

    func testSuggestedFileNameIsSafe() {
        var theme = ThemePresets.sunset
        theme.name = "Sunset / Dark: v2"
        XCTAssertEqual(AethemeCodec.suggestedFileName(for: theme), "Sunset-Dark-v2.aetheme")
    }
}

final class ThemePresetTests: XCTestCase {
    func testAllSixPresetsExistAndValidate() throws {
        XCTAssertEqual(ThemePresets.all.count, 6)
        for preset in ThemePresets.all {
            XCTAssertNoThrow(try preset.validate(), "preset \(preset.name) must be valid")
        }
    }

    func testPresetNamesMatchTheEras() {
        XCTAssertEqual(
            ThemePresets.all.map(\.name),
            ["Original", "Sunset", "Gingerbread 2.x", "Honeycomb 3.x", "Holo 4.x", "Lollipop 5.x"]
        )
    }

    func testOriginalUsesSystemColours() {
        XCTAssertNil(ThemePresets.original.barColor)
        XCTAssertNil(ThemePresets.original.iconColor)
        XCTAssertTrue(ThemePresets.original.roundedBar)
    }

    func testHoloUsesGlowAndHalo() {
        XCTAssertTrue(ThemePresets.holo.pressGlow)
        XCTAssertTrue(ThemePresets.holo.halo)
    }
}

final class RomLibraryTests: XCTestCase {
    private func lib(_ names: [String]) -> RomLibrary {
        RomLibrary(roms: names.map { Rom(name: $0) })
    }

    func testReorderMovesRows() {
        var l = lib(["A", "B", "C"])
        l.moveRoms(fromOffsets: IndexSet(integer: 2), toOffset: 0)
        XCTAssertEqual(l.roms.map(\.name), ["C", "A", "B"])
    }

    func testMoveRomIntoFolderAndBack() {
        var l = lib(["A", "B"])
        let folder = l.addFolder(named: "KitKat")
        l.moveRomToFolder(l.roms[0].id, folderID: folder.id)
        XCTAssertEqual(l.roms(in: folder.id).map(\.name), ["A"])
        XCTAssertEqual(l.roms(in: nil).map(\.name), ["B"])
        l.moveRomToFolder(l.roms[0].id, folderID: nil)
        XCTAssertEqual(l.roms(in: folder.id).count, 0)
        XCTAssertEqual(l.roms(in: nil).count, 2)
    }

    func testMoveRomToFolderAtSpecificIndex() {
        var l = lib(["A", "B", "C"])
        let folder = l.addFolder(named: "F")
        l.moveRom(id: l.roms[0].id, toFolder: folder.id, at: 0) // A -> F
        l.moveRom(id: l.roms.first { $0.name == "C" }!.id, toFolder: folder.id, at: 0)
        XCTAssertEqual(l.roms(in: folder.id).map(\.name), ["C", "A"])
    }

    func testDeletingFolderRehomesRomsToRoot() {
        var l = lib(["A", "B"])
        let folder = l.addFolder(named: "F")
        l.moveRomToFolder(l.roms[0].id, folderID: folder.id)
        l.deleteFolder(folder.id)
        XCTAssertTrue(l.folders.isEmpty)
        XCTAssertEqual(l.roms(in: nil).count, 2)
    }

    func testRenameFolder() {
        var l = lib([])
        let folder = l.addFolder(named: "Old")
        l.renameFolder(folder.id, to: "New")
        XCTAssertEqual(l.folder(named: "New")?.id, folder.id)
        XCTAssertNil(l.folder(named: "Old"))
    }

    func testLibraryRoundTripsThroughJSON() throws {
        var l = lib(["A", "B"])
        let folder = l.addFolder(named: "F")
        l.moveRomToFolder(l.roms[0].id, folderID: folder.id)
        let data = try JSONEncoder().encode(l)
        let back = try JSONDecoder().decode(RomLibrary.self, from: data)
        XCTAssertEqual(back, l)
    }
}

final class FirmwareFormatTests: XCTestCase {
    func testDetectionByFileName() {
        XCTAssertEqual(FirmwareFormat.detect(fileName: "android-x86_64-9.0-r2.iso"), .androidX86ISO)
        XCTAssertEqual(FirmwareFormat.detect(fileName: "twrp-3.7.zip"), .recoveryZip)
        XCTAssertEqual(FirmwareFormat.detect(fileName: "AP_G935F.tar.md5"), .odinTar)
        XCTAssertEqual(FirmwareFormat.detect(fileName: "hammerhead-factory.tgz"), .googleFactoryTgz)
        XCTAssertEqual(FirmwareFormat.detect(fileName: "system.img"), .systemImage)
        XCTAssertEqual(FirmwareFormat.detect(fileName: "system.new.dat.br"), .otaNewDatBr)
        XCTAssertEqual(FirmwareFormat.detect(fileName: "XT910.sbf"), .motorolaSbf)
        XCTAssertEqual(FirmwareFormat.detect(fileName: "SC9832.pac"), .spreadtrumPac)
        XCTAssertEqual(FirmwareFormat.detect(fileName: "RUU.nbh"), .htcNbh)
        XCTAssertEqual(FirmwareFormat.detect(fileName: "RUU_Super.exe"), .htcRuuexe)
        XCTAssertEqual(FirmwareFormat.detect(fileName: "mtd0.img"), .rawNand)
        XCTAssertEqual(FirmwareFormat.detect(fileName: "rawprogram0.bin"), .edlImage)
        XCTAssertEqual(FirmwareFormat.detect(fileName: "notes.txt"), .unknown)
    }

    func testMagicRefinesAmbiguousImage() {
        let sparse: [UInt8] = [0x3A, 0xFF, 0x26, 0xED, 0, 0]
        XCTAssertEqual(FirmwareFormat.detect(fileName: "userdata.img", magic: sparse), .sparseImage)
        XCTAssertEqual(FirmwareFormat.detect(fileName: "userdata.img"), .systemImage)
    }

    func testMagicFallbackForExtensionless() {
        let zip: [UInt8] = [0x50, 0x4B, 0x03, 0x04, 0]
        XCTAssertEqual(FirmwareFormat.detect(fileName: "payload", magic: zip), .recoveryZip)
        let gzip: [UInt8] = [0x1F, 0x8B, 0x08, 0]
        XCTAssertEqual(FirmwareFormat.detect(fileName: "payload", magic: gzip), .googleFactoryTgz)
    }

    func testExtensionlessExt4ImageIsSystemImage() {
        var b = [UInt8](repeating: 0, count: 2048)
        b[1080] = 0x53
        b[1081] = 0xEF
        XCTAssertEqual(FirmwareFormat.detect(fileName: "cached.rom", magic: b), .systemImage)
    }

    func testTarMagic() {
        var b = [UInt8](repeating: 0, count: 300)
        let ustar = Array("ustar".utf8)
        for (i, byte) in ustar.enumerated() { b[257 + i] = byte }
        XCTAssertEqual(FirmwareFormat.detect(fileName: "archive", magic: b), .odinTar)
    }

    func testAllFormatsHaveDisplayNames() {
        for f in FirmwareFormat.allCases {
            XCTAssertFalse(f.displayName.isEmpty)
        }
    }
}

final class RendererBackendTests: XCTestCase {
    func testCasesAndDefaults() {
        XCTAssertEqual(RendererBackend.allCases.count, 2)
        XCTAssertEqual(RendererBackend.defaultBackend, .angleMetal)
        XCTAssertTrue(RendererBackend.angleMetal.isDefault)
        XCTAssertFalse(RendererBackend.angleOpenGL.isDefault)
    }

    func testDisplayNamesMatchRequestedLabels() {
        XCTAssertEqual(RendererBackend.angleMetal.displayName, "ANGLE (Metal)")
        XCTAssertEqual(RendererBackend.angleOpenGL.displayName, "ANGLE (OpenGL)")
    }

    func testPlatformTypes() {
        XCTAssertEqual(RendererBackend.angleMetal.anglePlatformType, "EGL_PLATFORM_ANGLE_TYPE_METAL_ANGLE")
        XCTAssertEqual(RendererBackend.angleOpenGL.anglePlatformType, "EGL_PLATFORM_ANGLE_TYPE_OPENGL_ANGLE")
    }

    func testPreferencePersistsAndFallsBack() {
        let suite = "aemu.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let pref = RendererPreference(defaults: defaults)
        XCTAssertEqual(pref.backend, .angleMetal)
        pref.backend = .angleOpenGL
        XCTAssertEqual(pref.backend, .angleOpenGL)
        defaults.set("bogus", forKey: RendererPreference.defaultsKey)
        XCTAssertEqual(pref.backend, .angleMetal)
        defaults.removePersistentDomain(forName: suite)
    }
}

final class EngineKindTests: XCTestCase {
    func testOnlyFullSystemIsLocallyAvailable() {
        XCTAssertEqual(EngineKind.allCases, [.system, .remote, .userMode])
        XCTAssertTrue(EngineKind.system.isLocallyAvailable)
        XCTAssertFalse(EngineKind.remote.isLocallyAvailable)
        XCTAssertFalse(EngineKind.userMode.isLocallyAvailable)
    }

    func testEveryEngineHasAUserFacingTitleAndDetail() {
        for kind in EngineKind.allCases {
            XCTAssertFalse(kind.title.isEmpty)
            XCTAssertFalse(kind.detail.isEmpty)
        }
    }

    func testEngineKindRoundTripsThroughJSON() throws {
        for kind in EngineKind.allCases {
            let data = try JSONEncoder().encode(kind)
            XCTAssertEqual(try JSONDecoder().decode(EngineKind.self, from: data), kind)
        }
    }
}

final class EmulatorEngineTests: XCTestCase {
    func testUnavailableEngineReportsReason() {
        let engine = UnavailableEngine(reason: "not linked")
        XCTAssertFalse(engine.availability.isAvailable)
        XCTAssertEqual(engine.availability.unavailableReason, "not linked")
    }

    func testUnavailableEngineThrowsOnStart() {
        let engine = UnavailableEngine()
        XCTAssertThrowsError(try engine.start(rom: Rom(name: "TWRP"))) { error in
            guard case EmulatorError.engineUnavailable(let reason) = error else {
                return XCTFail("unexpected error: \(error)")
            }
            XCTAssertFalse(reason.isEmpty)
        }
    }

    func testEmptyLibraryIsEmpty() {
        let library = RomLibrary()
        XCTAssertTrue(library.roms.isEmpty)
        XCTAssertTrue(library.folders.isEmpty)
    }

    func testRomFileNameRoundTripsThroughJSON() throws {
        let rom = Rom(name: "TWRP 3.7", format: .recoveryZip, fileName: "twrp-3.7.zip")
        let data = try JSONEncoder().encode(rom)
        XCTAssertEqual(try JSONDecoder().decode(Rom.self, from: data), rom)
    }

    func testRomWithoutFileNameDecodesFromLegacyJSON() throws {
        let json = #"{"id":"\#(UUID().uuidString)","name":"Old","format":"unknown","createdAt":0}"#
        let rom = try JSONDecoder().decode(Rom.self, from: Data(json.utf8))
        XCTAssertNil(rom.fileName)
    }
}

final class RomCatalogTests: XCTestCase {
    private let json = """
    {"roms":[
      {"id":1,"variant":"Samsung","version_category":"5.x","name":"TouchWiz","rom_version":"5.0","device":"S4","submitted_by":"a","download_url":"https://example.com/s4.zip","file_size_bytes":1048576,"emulator_version":"0.0.0.3","notes":"n"},
      {"id":2,"variant":"Samsung","version_category":"4.x","name":"KitKat","rom_version":"4.4","device":"S3","submitted_by":"b","download_url":null,"file_size_bytes":null,"emulator_version":null,"notes":null},
      {"id":3,"variant":"HTC","version_category":"","name":"Sense","rom_version":"1.0","device":"Desire","submitted_by":"c","download_url":"javascript:alert(1)","file_size_bytes":0,"emulator_version":null,"notes":null}
    ]}
    """

    func testGroupingPreservesOrderAndCounts() throws {
        let doc = try RomCatalogDocument.decode(Data(json.utf8))
        let variants = doc.grouped()
        XCTAssertEqual(variants.map(\.name), ["Samsung", "HTC"])
        XCTAssertEqual(variants[0].categories.map(\.name), ["5.x", "4.x"])
        XCTAssertEqual(variants[0].romCount, 2)
        XCTAssertEqual(variants[1].categories.map(\.displayName), ["Other"])
        XCTAssertEqual(variants[1].romCount, 1)
    }

    func testURLAcceptsOnlyPlainWebLinks() throws {
        let doc = try RomCatalogDocument.decode(Data(json.utf8))
        XCTAssertEqual(doc.roms[0].url?.host, "example.com")
        XCTAssertNil(doc.roms[1].url)
        XCTAssertNil(doc.roms[2].url)
    }

    func testDisplaySizeAndSuggestedFileName() throws {
        let doc = try RomCatalogDocument.decode(Data(json.utf8))
        XCTAssertNotNil(doc.roms[0].displaySize)
        XCTAssertNil(doc.roms[2].displaySize)
        XCTAssertEqual(doc.roms[0].suggestedFileName, "s4.zip")
    }

    func testDecodingToleratesMissingFields() throws {
        let doc = try RomCatalogDocument.decode(Data(#"{"roms":[{"name":"Bare"}]}"#.utf8))
        XCTAssertEqual(doc.roms.count, 1)
        XCTAssertEqual(doc.roms[0].name, "Bare")
        XCTAssertEqual(doc.roms[0].variant, "")
    }
}

final class DownloadProgressTests: XCTestCase {
    func testFractionAndPercent() {
        let p = DownloadProgress(receivedBytes: 25, totalBytes: 100)
        XCTAssertEqual(p.fraction, 0.25)
        XCTAssertEqual(p.percent, 25)
    }

    func testFractionNilWithoutUsableTotal() {
        XCTAssertNil(DownloadProgress(receivedBytes: 10).fraction)
        XCTAssertNil(DownloadProgress(receivedBytes: 10, totalBytes: 0).fraction)
        XCTAssertNil(DownloadProgress(receivedBytes: 10, totalBytes: -5).fraction)
    }

    func testClampsOverrun() {
        let p = DownloadProgress(receivedBytes: 150, totalBytes: 100)
        XCTAssertEqual(p.fraction, 1)
        XCTAssertEqual(p.percent, 100)
    }

    func testPercentRounds() {
        XCTAssertEqual(DownloadProgress(receivedBytes: 1, totalBytes: 3).percent, 33)
        XCTAssertEqual(DownloadProgress(receivedBytes: 2, totalBytes: 3).percent, 67)
    }
}
