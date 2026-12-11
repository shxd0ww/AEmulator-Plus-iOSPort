import XCTest
@testable import AEmulatorCore

final class FastBootTests: XCTestCase {
    private func identity(rom: String = "/roms/cm7.zip", kernel: String = "/k/vmlinuz",
                          machine: String = "virt") -> SnapshotIdentity {
        SnapshotIdentity(romPath: rom, romSize: 1024, romModified: 1,
                         kernelPath: kernel, kernelSize: 512, kernelModified: 2,
                         profileID: "android-arm32-virt", machine: machine,
                         cpu: "cortex-a15", memoryMB: 1024, cpuCores: 1,
                         display: "320x480@160", cmdline: "console=ttyAMA0",
                         dataImageSize: 64 * 1024 * 1024, appBuild: "1")
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("aemu-fastboot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func testAccelerationDetectorReportsTCIWhenJITIsMissing() {
        let report = AccelerationDetector.detect(jitAvailable: false, environment: [:])
        XCTAssertEqual(report.kind, .tciInterpreter)
        XCTAssertTrue(report.jitAvailable == false)
        XCTAssertEqual(report.qemuAccelArguments, "tcg,thread=single")
        XCTAssertEqual(report.cpuCores, 1)
        XCTAssertNotNil(report.warning)
        XCTAssertTrue(report.warning!.contains("StikDebug"))
    }

    func testAccelerationDetectorReportsJITWhenAvailable() {
        let report = AccelerationDetector.detect(jitAvailable: true, environment: [:])
        XCTAssertEqual(report.kind, .tcgJIT)
        XCTAssertTrue(report.jitAvailable)
        XCTAssertTrue(report.qemuAccelArguments.contains("thread=multi"))
        XCTAssertNil(report.warning)
    }

    func testAccelerationEnvironmentOverride() {
        let report = AccelerationDetector.detect(jitAvailable: true, environment: ["AEMU_ACCEL": "tci"])
        XCTAssertEqual(report.kind, .tciInterpreter)
    }

    func testNoJITProfileShrinksDisplayAndUsesOneCore() {
        let profile = HardwareProfileStore.builtIn[2]
        let effective = profile.effective(acceleration: .tciInterpreter, settings: RomSettings())
        XCTAssertEqual(effective.profile.cpuCores, 1)
        XCTAssertGreaterThanOrEqual(effective.profile.memoryMB, 1024)
        XCTAssertEqual(effective.settings.width, 320)
        XCTAssertEqual(effective.settings.height, 480)
        XCTAssertEqual(effective.settings.density, 160)
        XCTAssertEqual(effective.profile.accel, "tcg,thread=single")
    }

    func testJITProfileKeepsAutomaticDisplayAndMultiCore() {
        let profile = HardwareProfileStore.builtIn[2]
        let effective = profile.effective(acceleration: .tcgJIT, settings: RomSettings())
        XCTAssertGreaterThanOrEqual(effective.profile.cpuCores, 2)
        XCTAssertEqual(effective.settings.width, 0)
        XCTAssertTrue(effective.profile.accel.contains("thread=multi"))
    }

    func testSnapshotIdentityChangesInvalidateMarker() throws {
        let root = try temporaryDirectory()
        let data = root.appendingPathComponent("data.img")
        try Data(count: 64 * 1024).write(to: data)
        let first = identity()
        var plan = try SnapshotPlanner.plan(identity: first, root: root, dataImage: data,
                                            settings: SnapshotSettings())
        XCTAssertFalse(plan.shouldResume)
        try SnapshotPlanner.markSaved(plan, phase: "launcher")
        plan = try SnapshotPlanner.plan(identity: first, root: root, dataImage: data,
                                        settings: SnapshotSettings())
        XCTAssertTrue(plan.shouldResume)

        let changed = identity(machine: "virt-other")
        plan = try SnapshotPlanner.plan(identity: changed, root: root, dataImage: data,
                                        settings: SnapshotSettings())
        XCTAssertFalse(plan.shouldResume)
        XCTAssertFalse(FileManager.default.fileExists(atPath: plan.markerURL.path))
    }

    func testColdBootRemovesSavedState() throws {
        let root = try temporaryDirectory()
        let data = root.appendingPathComponent("data.img")
        try Data(count: 64 * 1024).write(to: data)
        let first = identity()
        var plan = try SnapshotPlanner.plan(identity: first, root: root, dataImage: data,
                                            settings: SnapshotSettings())
        try SnapshotPlanner.markSaved(plan, phase: "launcher")
        var cold = SnapshotSettings()
        cold.coldBoot = true
        plan = try SnapshotPlanner.plan(identity: first, root: root, dataImage: data, settings: cold)
        XCTAssertFalse(plan.shouldResume)
        XCTAssertFalse(FileManager.default.fileExists(atPath: plan.markerURL.path))
    }

    func testQcow2HeaderIsOverlayWithBackingFile() throws {
        let root = try temporaryDirectory()
        let data = root.appendingPathComponent("data.img")
        try Data(count: 128 * 1024).write(to: data)
        let overlay = root.appendingPathComponent("data.qcow2")
        try Qcow2Image.createOverlay(at: overlay, backingFile: data, virtualSize: 128 * 1024)
        let bytes = try Data(contentsOf: overlay)
        XCTAssertEqual(bytes.count, 4 * Qcow2Image.clusterSize)
        XCTAssertEqual(Array(bytes[0..<4]), [0x51, 0x46, 0x49, 0xfb])
        let version = bytes[4..<8].reduce(0) { ($0 << 8) | Int($1) }
        XCTAssertEqual(version, 3)
        let size = bytes[24..<32].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        XCTAssertEqual(size, 128 * 1024)
        XCTAssertTrue(String(decoding: bytes[104..<140], as: UTF8.self).contains("data.img"))
    }

    func testPhaseTrackerWalksKernelToLauncherAndEstimatesPreload() {
        var tracker = BootPhaseTracker(expectedPreloadedClasses: 100)
        var snapshot = tracker.update(serial: "aemu-init: stage=userspace")
        XCTAssertEqual(snapshot.phase, .kernel)
        snapshot = tracker.update(serial: "aemu-init: stage=fb0-present")
        XCTAssertEqual(snapshot.phase, .kernelConsole)
        snapshot = tracker.update(serial: "aemu-init: stage=exec-userspace")
        XCTAssertEqual(snapshot.phase, .initialization)
        snapshot = tracker.update(serial: "init: starting service 'zygote'")
        XCTAssertEqual(snapshot.phase, .services)
        snapshot = tracker.update(serial: "Zygote: Preloading classes...")
        XCTAssertEqual(snapshot.phase, .zygotePreload)
        snapshot = tracker.update(serial: "Preloaded 50 classes in 1000ms")
        XCTAssertEqual(snapshot.preloadedClasses, 50)
        XCTAssertEqual(snapshot.progress ?? 0, 0.5, accuracy: 0.01)
        snapshot = tracker.update(serial: "init: starting service 'bootanim'")
        XCTAssertEqual(snapshot.phase, .bootAnimation)
        snapshot = tracker.update(serial: "sys.boot_completed=1")
        XCTAssertEqual(snapshot.phase, .launcher)
        XCTAssertEqual(snapshot.progress, 1)
    }

    func testPhaseTrackerDoesNotRegress() {
        var tracker = BootPhaseTracker()
        _ = tracker.update(serial: "sys.boot_completed=1")
        let snapshot = tracker.update(serial: "aemu-init: stage=userspace")
        XCTAssertEqual(snapshot.phase, .launcher)
    }

    func testPL011NoDMALineIsHarmless() {
        XCTAssertTrue(BootLogNoise.isHarmless("uart-pl011 9000000.pl011: no DMA platform data"))
        XCTAssertFalse(BootLogNoise.isHarmless("Kernel panic - not syncing"))
    }

    func testEmptyDataImageCanBeBuiltAtRequestedSize() throws {
        let root = try temporaryDirectory()
        let image = root.appendingPathComponent("data.img")
        try SystemImageBuilder.build(entries: [], read: { _ in Data() }, to: image,
                                     minimumBytes: 4 * 1024 * 1024)
        let data = try Data(contentsOf: image)
        XCTAssertGreaterThanOrEqual(data.count, 4 * 1024 * 1024)
        XCTAssertEqual(data[1080], 0x53)
        XCTAssertEqual(data[1081], 0xEF)
    }

    func testSnapshotSettingsSurviveOldRomSettingsJSON() throws {
        let legacy = Data(#"{"width":320,"height":480,"density":160,"refreshRate":60,"keepScreenOn":true,"gpu":true,"hwui":true,"jit":true,"fullDexopt":false,"ramMB":0,"cpuCores":2,"lowRam":false,"memoryMode":"medium","netProxy":true,"netDebug":false,"vpn":true,"keyboard":false,"mouse":false,"trackball":false,"showNavBar":true,"showFrame":false}"#.utf8)
        let settings = try JSONDecoder().decode(RomSettings.self, from: legacy)
        XCTAssertNil(settings.snapshot)
        XCTAssertTrue(settings.snapshotSettings.saveStateOnStop)
    }
}
