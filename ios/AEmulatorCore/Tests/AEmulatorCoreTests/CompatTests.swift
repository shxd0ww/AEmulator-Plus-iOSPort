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

    func testImportedArmRomBundleNeverReferencesX86Substitutes() throws {
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("aemu-guard-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: output) }
        let report = try RomInspector.inspect(url: fixture)
        let manifest = try BootGlueBuilder.build(romURL: fixture, report: report, outputDirectory: output)
        XCTAssertEqual(manifest.report.architecture, .arm64)
        XCTAssertEqual(manifest.profile.architecture, .arm64)
        let json = try String(contentsOf: output.appendingPathComponent("boot.json"), encoding: .utf8).lowercased()
        for forbidden in ["android-x86", "blissos", "phoenix", "x86_64.iso", "android-x86.iso"] {
            XCTAssertFalse(json.contains(forbidden), "bundle references \(forbidden)")
        }
        let args = manifest.qemuArguments.joined(separator: " ").lowercased()
        XCTAssertFalse(args.contains("android-x86"))
        XCTAssertFalse(args.contains("blissos"))
        XCTAssertTrue(manifest.provenance?.contains { $0.name == "boot" } == true)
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
        XCTAssertTrue(manifest.cmdline.contains("ignore_loglevel"))
        XCTAssertTrue(manifest.cmdline.contains("printk.devkmsg=on"))
        XCTAssertFalse(manifest.cmdline.contains("quiet"))
        XCTAssertEqual(manifest.cmdline.split(separator: " ").last, "console=ttyAMA0")
        XCTAssertTrue(manifest.qemuArguments.contains("-kernel"))
        XCTAssertTrue(manifest.qemuArguments.contains("-virtfs"))
        XCTAssertEqual(manifest.profile.id, "android-aarch64-virt")
        XCTAssertEqual(manifest.kernel.family, "gki-5.15")
        XCTAssertTrue(manifest.warnings.contains { $0.contains("permissive") })
        XCTAssertEqual(manifest.provenance?.count, 4)
        XCTAssertTrue(manifest.provenance?.allSatisfy { $0.sha256.count == 64 } == true)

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

    func testHeartbeatParserReadsServiceState() {
        let text = "AEMU: alive uptime=42 procs=17 zygote=up servicemanager=up surfaceflinger=down"
        let heartbeat = BootMarkerParser.latestHeartbeat(in: text)
        XCTAssertEqual(heartbeat?.uptimeSeconds, 42)
        XCTAssertEqual(heartbeat?.processCount, 17)
        XCTAssertTrue(heartbeat?.zygoteUp == true)
        XCTAssertTrue(heartbeat?.servicemanagerUp == true)
        XCTAssertFalse(heartbeat?.surfaceflingerUp == true)
    }

    func testNoSerialAndNoHeartbeatIsKernelUserspaceHang() {
        let start = Date(timeIntervalSince1970: 10_000)
        let liveness = BootLiveness(firstSerialAt: start, lastSerialAt: start,
                                    userspaceReached: false, initExec: false)
        let result = BootHangDetector.classify(liveness: liveness,
                                               now: start.addingTimeInterval(61),
                                               timeouts: BootTimeouts(hangSeconds: 60))
        XCTAssertEqual(result?.failure, .kernelUserspaceHang)
        XCTAssertTrue(result?.explanation.contains("Kernel stopped printing") == true)
    }

    func testHeartbeatButNoServicesIsInitRunningServicesFailed() {
        let start = Date(timeIntervalSince1970: 20_000)
        let heartbeat = BootHeartbeat(uptimeSeconds: 200, processCount: 4,
                                      zygoteUp: false, servicemanagerUp: false,
                                      surfaceflingerUp: false)
        let liveness = BootLiveness(firstSerialAt: start, lastSerialAt: start,
                                    userspaceReached: true, initExec: true,
                                    heartbeat: heartbeat, lastHeartbeatAt: start.addingTimeInterval(296))
        let result = BootHangDetector.classify(liveness: liveness,
                                               now: start.addingTimeInterval(301),
                                               timeouts: BootTimeouts(servicesSeconds: 300))
        XCTAssertEqual(result?.failure, .initRunningServicesFailed)
    }

    func testHeartbeatWithServicesButNoSurfaceFlingerIsWaitingForSurfaceFlinger() {
        let start = Date(timeIntervalSince1970: 30_000)
        let heartbeat = BootHeartbeat(uptimeSeconds: 600, processCount: 12,
                                      zygoteUp: true, servicemanagerUp: true,
                                      surfaceflingerUp: false)
        let liveness = BootLiveness(firstSerialAt: start, lastSerialAt: start,
                                    userspaceReached: true, initExec: true,
                                    heartbeat: heartbeat, lastHeartbeatAt: start.addingTimeInterval(596))
        let result = BootHangDetector.classify(liveness: liveness,
                                               now: start.addingTimeInterval(601),
                                               timeouts: BootTimeouts(graphicsSeconds: 600))
        XCTAssertEqual(result?.failure, .waitingForSurfaceFlinger)
    }

    func testSlowEmulationHintIsAddedWithoutJIT() {
        let start = Date(timeIntervalSince1970: 40_000)
        let liveness = BootLiveness(firstSerialAt: start, lastSerialAt: start)
        let result = BootHangDetector.classify(liveness: liveness,
                                               now: start.addingTimeInterval(61),
                                               jitAvailable: false)
        XCTAssertEqual(result?.failure, .kernelUserspaceHang)
        XCTAssertTrue(result?.hint?.contains("without JIT") == true)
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

final class ImagePipelineTests: XCTestCase {
    func testSystemNewDatConvertsToRawBlocks() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aemu-dat-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let dat = directory.appendingPathComponent("system.new.dat")
        let transfer = directory.appendingPathComponent("system.transfer.list")
        let output = directory.appendingPathComponent("system.img")
        var data = Data()
        data.append(contentsOf: [UInt8](repeating: 0xAA, count: ImagePipeline.blockSize))
        data.append(contentsOf: [UInt8](repeating: 0xBB, count: ImagePipeline.blockSize))
        try data.write(to: dat)
        try "4\n4\n0\nnew 2 0,2\nzero 1\n".write(to: transfer, atomically: true, encoding: .utf8)
        try ImagePipeline.convertSystemNewDat(datURL: dat, transferURL: transfer, to: output)
        let raw = try Data(contentsOf: output)
        XCTAssertEqual(raw.count, 4 * ImagePipeline.blockSize)
        XCTAssertEqual(raw[0], 0xAA)
        XCTAssertEqual(raw[2 * ImagePipeline.blockSize], 0xBB)
        XCTAssertEqual(raw[3 * ImagePipeline.blockSize], 0)
    }

    func testSparseFileExpandsThroughPipeline() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aemu-sparse-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("system.img")
        let output = directory.appendingPathComponent("system.raw")
        var bytes = Data()
        func le16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { bytes.append(contentsOf: $0) } }
        func le32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { bytes.append(contentsOf: $0) } }
        le32(0xED26_FF3A); le16(1); le16(0); le16(28); le16(12)
        le32(4); le32(1); le32(1); le32(0)
        le16(0xCAC1); le16(0); le32(1); le32(16)
        bytes.append(contentsOf: [1, 2, 3, 4])
        try bytes.write(to: source)
        try ImagePipeline.expandSparse(fileAt: source, to: output)
        XCTAssertEqual(try Data(contentsOf: output), Data([1, 2, 3, 4]))
    }
}

final class SuperImageTests: XCTestCase {
    func testSplitsLogicalPartitionFromLpMetadata() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aemu-super-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("super.img")
        var bytes = Data(repeating: 0, count: 100 * 512 + 1024)
        func put32(_ value: UInt32, _ offset: Int) { withUnsafeBytes(of: value.littleEndian) { bytes.replaceSubrange(offset..<offset+4, with: $0) } }
        func put64(_ value: UInt64, _ offset: Int) { withUnsafeBytes(of: value.littleEndian) { bytes.replaceSubrange(offset..<offset+8, with: $0) } }
        put32(0x616C_4467, 0)
        put32(4096, 40)
        put32(1, 44)
        put32(4096, 48)
        put32(0x414C_5030, 8192)
        put32(128, 8192 + 8)
        let table = 8192 + 128
        put32(0, 8192 + 80); put32(1, 8192 + 84); put32(52, 8192 + 88)
        put32(52, 8192 + 92); put32(1, 8192 + 96); put32(24, 8192 + 100)
        put32(76, 8192 + 104); put32(0, 8192 + 108); put32(40, 8192 + 112)
        put32(76, 8192 + 116); put32(1, 8192 + 120); put32(64, 8192 + 124)
        let name = Array("system".utf8)
        bytes.replaceSubrange(table..<table+name.count, with: name)
        put32(0, table + 36)
        put32(0, table + 40)
        put32(1, table + 44)
        put32(0, table + 48)
        put64(2, table + 52)
        put32(0, table + 60)
        put64(100, table + 64)
        put32(0, table + 72)
        let payloadOffset = 100 * 512
        bytes.replaceSubrange(payloadOffset..<payloadOffset+1024, with: Data(repeating: 0x5A, count: 1024))
        try bytes.write(to: source)
        let parts = try SuperImage.partitions(at: source)
        XCTAssertEqual(parts.map(\.name), ["system"])
        let outputs = try SuperImage.split(fileAt: source, to: directory.appendingPathComponent("out"))
        XCTAssertEqual(try Data(contentsOf: outputs[0]).count, 1024)
        XCTAssertEqual(try Data(contentsOf: outputs[0]).first, 0x5A)
    }
}

final class BootRunnerTests: XCTestCase {
    private final class FakeLauncher: BootLaunching, @unchecked Sendable {
        var observations: [BootObservation]
        init(_ observations: [BootObservation]) { self.observations = observations }
        func launch(manifest: BootManifest, attempt: Int) async throws -> BootObservation {
            observations.removeFirst()
        }
    }

    func testRunnerRetriesAfterSurfaceFlingerDeathAndPersistsWinner() async throws {
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/oem-trap.zip")
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("aemu-run-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: output) }
        let report = try RomInspector.inspect(url: fixture)
        let manifest = try BootGlueBuilder.build(romURL: fixture, report: report, outputDirectory: output)
        let launcher = FakeLauncher([
            BootObservation(serial: "SurfaceFlinger died", bootCompleted: false, frameVisible: false),
            BootObservation(serial: "sys.boot_completed=1", logcat: "Launcher: com.sec.android.app.launcher",
                            bootCompleted: true, frameVisible: true,
                            launcherPackage: "com.sec.android.app.launcher",
                            fingerprint: manifest.fingerprint),
        ])
        let store = CompatProfileStore()
        let runner = BootSupervisorRunner(maxAttempts: 3, store: store)
        let result = await runner.run(manifest: manifest, launcher: launcher)
        XCTAssertTrue(result.success)
        XCTAssertEqual(result.attempts.count, 2)
        XCTAssertEqual(result.attempts.last?.assessment?.failure, BootFailureClass.none)
        XCTAssertTrue(result.profile?.winningFixes.contains("attempt 1: ramfb display") == true)
        XCTAssertNotNil(result.profile)
    }

    func testRunnerRejectsWrongSystemIdentity() async throws {
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/oem-trap.zip")
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("aemu-run-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: output) }
        let report = try RomInspector.inspect(url: fixture)
        let manifest = try BootGlueBuilder.build(romURL: fixture, report: report, outputDirectory: output)
        let launcher = FakeLauncher([
            BootObservation(serial: "sys.boot_completed=1", bootCompleted: true, frameVisible: true,
                            launcherPackage: "com.sec.android.app.launcher",
                            fingerprint: "wrong/wrong/wrong:14/XX:user/release-keys"),
        ])
        let result = await BootSupervisorRunner(maxAttempts: 2).run(manifest: manifest, launcher: launcher)
        XCTAssertFalse(result.success)
        XCTAssertTrue(result.finalAssessment.evidence.contains { $0.contains("wrong system booted") })
    }
}

final class SHA256Tests: XCTestCase {
    func testKnownVectors() {
        XCTAssertEqual(SHA256Hasher.hash(Data()), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(SHA256Hasher.hash(Data("abc".utf8)), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }
}
