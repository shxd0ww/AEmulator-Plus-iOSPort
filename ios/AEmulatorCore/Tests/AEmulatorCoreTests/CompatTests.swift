import XCTest
@testable import AEmulatorCore

final class CompatInspectorTests: XCTestCase {
    private var fixture: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/oem-trap.zip")
    }

    func testInspectsSyntheticSamsungFixture() throws {
        let report = try RomInspector.inspect(url: fixture)
        XCTAssertEqual(report.format, .recoveryZip)
        XCTAssertEqual(report.oem, .samsung)
        XCTAssertEqual(report.sdk, 34)
        XCTAssertEqual(report.architecture, .arm64)
        XCTAssertEqual(report.abi, "arm64-v8a")
        XCTAssertTrue(report.treble)
        XCTAssertTrue(report.forceEncryption)
        XCTAssertTrue(report.dmVerity)
        XCTAssertTrue(report.hasBootImage)
        XCTAssertTrue(report.initScripts.contains("system/etc/init/hw/init.rc"))
        XCTAssertTrue(report.fstabFiles.contains("system/vendor/etc/fstab.qcom"))
        XCTAssertEqual(report.compatibility, .untested)
        XCTAssertFalse(report.fingerprint.isEmpty)
        XCTAssertFalse(report.summary.isEmpty)
    }

    func testTarFactoryContainerIsInspectedAndAdapted() throws {
        let tar = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/oem-trap.tgz")
        let report = try RomInspector.inspect(url: tar)
        XCTAssertEqual(report.format, .googleFactoryTgz)
        XCTAssertEqual(report.oem, .samsung)
        XCTAssertEqual(report.sdk, 34)
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("aemu-tar-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: output) }
        let manifest = try BootGlueBuilder.build(romURL: tar, report: report, outputDirectory: output)
        XCTAssertEqual(manifest.report.format, .googleFactoryTgz)
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.appendingPathComponent("boot.json").path))
        XCTAssertTrue(manifest.disabledServices.contains { $0.name == "ril-daemon" })
    }

    func testReportRoundTripsWithoutRomContent() throws {
        let report = try RomInspector.inspect(url: fixture)
        let data = try JSONEncoder().encode(report)
        let back = try JSONDecoder().decode(RomReport.self, from: data)
        XCTAssertEqual(back, report)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("ro.product.brand=samsung"))
    }

    func testProfilesAndKernelAreDataDriven() throws {
        let report = try RomInspector.inspect(url: fixture)
        let profile = HardwareProfileStore.select(for: report)
        XCTAssertEqual(profile.architecture, .arm64)
        XCTAssertEqual(profile.machine, "virt")
        XCTAssertEqual(profile.gicVersion, 3)
        XCTAssertTrue(profile.qemuArguments(kernel: nil, initrd: nil, drives: [], serial: URL(fileURLWithPath: "/tmp/serial"), vncPort: 5901, append: "").contains("virt,gic-version=3"))

        let kernel = KernelMatrix.select(for: report)
        XCTAssertEqual(kernel.family, "gki-5.15")
        XCTAssertEqual(kernel.status, "build-on-demand")
        XCTAssertFalse(kernel.isAvailable)
    }

    func testBootGlueNeutralizesOemTraps() throws {
        let report = try RomInspector.inspect(url: fixture)
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("aemu-compat-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: output) }
        let manifest = try BootGlueBuilder.build(romURL: fixture, report: report, outputDirectory: output)

        XCTAssertTrue(FileManager.default.fileExists(atPath: output.appendingPathComponent("boot.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.appendingPathComponent("kernel").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.appendingPathComponent("rootfs/system/build.prop").path))
        XCTAssertTrue(manifest.disabledServices.contains { $0.name == "ril-daemon" })
        XCTAssertTrue(manifest.disabledServices.contains { $0.name == "vendor.camera-provider" })
        XCTAssertFalse(manifest.disabledServices.contains { $0.name == "surfaceflinger" })
        XCTAssertTrue(manifest.appliedPatches.contains { $0.contains("disallowed") })
        XCTAssertTrue(manifest.cmdline.contains("androidboot.selinux=permissive"))
        XCTAssertTrue(manifest.qemuArguments.contains("-kernel"))
        XCTAssertTrue(manifest.qemuArguments.contains("-virtfs"))
        XCTAssertEqual(manifest.profile.id, "android-aarch64-virt")
        XCTAssertEqual(manifest.kernel.family, "gki-5.15")
        XCTAssertTrue(manifest.warnings.contains { $0.contains("permissive") })

        let fstab = try String(contentsOf: output.appendingPathComponent("fstab.aemu"), encoding: .utf8)
        XCTAssertTrue(fstab.contains("# aemu removed"))
        XCTAssertFalse(fstab.contains("forceencrypt=ice"))
        let initRC = try String(contentsOf: output.appendingPathComponent("init.aemu.rc"), encoding: .utf8)
        XCTAssertTrue(initRC.contains("# aemu disabled: service ril-daemon"))
        XCTAssertTrue(initRC.contains("service surfaceflinger"))
    }
}

final class BootSupervisorTests: XCTestCase {
    func testKernelPanicIsClassifiedWithFixes() {
        let result = BootLogClassifier.classify(serial: "[ 1.0] Kernel panic - not syncing: VFS: Unable to mount root fs")
        XCTAssertEqual(result.failure, .kernelPanic)
        XCTAssertEqual(result.tier, .doesNotBoot)
        XCTAssertFalse(result.suggestedFixes.isEmpty)
    }

    func testDisplayInactiveIsClassified() {
        let result = BootLogClassifier.classify(serial: "Display output is not active.")
        XCTAssertEqual(result.failure, .displayInactive)
        XCTAssertTrue(result.suggestedFixes.contains { $0.id == "display-fallback" })
    }

    func testInitCrashLoopIsClassified() {
        let result = BootLogClassifier.classify(serial: "init: service 'ril-daemon' exited with status 1")
        XCTAssertEqual(result.failure, .initCrashLoop)
        XCTAssertTrue(result.suggestedFixes.contains { $0.id == "prune-services" })
    }

    func testBootCompletedAndFrameIsOnlySuccess() {
        let result = BootLogClassifier.classify(serial: "sys.boot_completed=1", bootCompleted: true, frameVisible: true)
        XCTAssertEqual(result.failure, .none)
        XCTAssertEqual(result.tier, .bootsToHome)
        XCTAssertTrue(result.suggestedFixes.isEmpty)
    }

    func testFrameWithoutBootCompletionIsNotHome() {
        let result = BootLogClassifier.classify(serial: "", bootCompleted: false, frameVisible: true)
        XCTAssertNotEqual(result.tier, .bootsToHome)
    }

    func testCompatProfileRoundTrips() throws {
        var store = CompatProfileStore()
        let attempt = BootAttempt(number: 1, profileID: "android-aarch64-virt", kernelFamily: "gki-5.15",
                                  assessment: BootLogClassifier.classify(serial: "Kernel panic"), logExcerpt: "panic")
        store.record(CompatProfile(fingerprint: "samsung|SM-G991B|arm64|34|14",
                                   profileID: "android-aarch64-virt", kernelFamily: "gki-5.15",
                                   tier: .doesNotBoot, attempts: [attempt]))
        let data = try JSONEncoder().encode(store)
        let back = try JSONDecoder().decode(CompatProfileStore.self, from: data)
        XCTAssertEqual(back.profile(for: "samsung|SM-G991B|arm64|34|14")?.tier, .doesNotBoot)
    }
}

final class SparseImageTests: XCTestCase {
    func testExpandsRawAndFillChunks() throws {
        let blockSize: UInt32 = 4
        var bytes = Data()
        func le16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) } }
        func le32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) } }
        le32(0xED26_FF3A); le16(1); le16(0); le16(28); le16(12)
        le32(blockSize); le32(3); le32(2); le32(0)
        // raw chunk: 1 block, header 12 + 4 payload
        le16(0xCAC1); le16(0); le32(1); le32(16)
        bytes.append(contentsOf: [1, 2, 3, 4])
        // fill chunk: 2 blocks, header 12 + 4 payload
        le16(0xCAC2); le16(0); le32(2); le32(16)
        le32(0xAABB_CCDD)
        let output = try SparseImage.expand(bytes)
        XCTAssertEqual(Array(output), [1, 2, 3, 4, 0xDD, 0xCC, 0xBB, 0xAA, 0xDD, 0xCC, 0xBB, 0xAA])
    }

    func testRejectsNonSparseData() {
        XCTAssertThrowsError(try SparseImage.expand(Data(repeating: 0, count: 64)))
    }
}
