import XCTest
@testable import AEmulatorCore

final class GuestWaitStatusTests: XCTestCase {
    func testSegfaultAndCoreDumpDecode() {
        let plain = GuestWaitStatus(raw: 0x0000_000b)
        XCTAssertEqual(plain.signal, 11)
        XCTAssertEqual(plain.signalName, "SIGSEGV")
        XCTAssertFalse(plain.coreDumped)
        XCTAssertTrue(plain.isSegfault)

        let core = GuestWaitStatus(raw: 0x0000_008b)
        XCTAssertTrue(core.isSegfault)
        XCTAssertTrue(core.coreDumped)
    }

    func testExecFailureAndExitCode() {
        XCTAssertTrue(GuestWaitStatus(raw: 0x0000_7f00).execFailed)
        let status = GuestWaitStatus(raw: 0x0000_0100)
        XCTAssertEqual(status.exitCode, 1)
        XCTAssertNil(status.signal)
    }

    func testParsesInitStatusLine() {
        let status = GuestWaitStatus(line: "init: waitpid returned pid 1234, status = 0000000b")
        XCTAssertEqual(status?.raw, 0x0b)
        XCTAssertTrue(status?.isSegfault == true)
    }
}

final class NativeServiceCrashParserTests: XCTestCase {
    private let serial = """
    [   19.7] init: starting 'servicemanager'
    [   19.8] init: starting 'media'
    [   24.9] init: waitpid returned pid 101, status = 0000000b
    [   24.9] init: starting 'servicemanager'
    [   24.9] init: starting 'media'
    [   25.0] init: waitpid returned pid 102, status = 0000000b
    [   25.0] Fatal signal 11 (SIGSEGV), code 1, fault addr 0xffff0fc0 in tid 102 (servicemanager)
    [   25.0] pc 00000abc  /system/bin/linker
    [   25.0] #00 pc 00000abc  /system/bin/linker
    """

    func testAssociatesServicesAndKernelFault() {
        let loop = NativeServiceCrashParser.parse(serial: serial)
        XCTAssertEqual(loop.crashes.count, 2)
        XCTAssertEqual(loop.crashes.first?.service, "servicemanager")
        XCTAssertEqual(loop.crashes.first?.status.signal, 11)
        XCTAssertEqual(loop.crashes.last?.faultAddress, 0xffff0fc0)
        XCTAssertEqual(loop.crashes.last?.faultPC, 0x00000abc)
        XCTAssertEqual(loop.crashes.last?.faultClass, .linker)
        XCTAssertEqual(loop.crashes.last?.faultMapping, "/system/bin/linker")
    }

    func testCrashLoopRequiresRepeatedNativeFailures() {
        XCTAssertNotNil(BootCrashLoopClassifier.classify(serial: serial))
        let one = "init: starting 'media'\ninit: waitpid returned pid 1, status = 0000000b"
        XCTAssertNil(BootCrashLoopClassifier.classify(serial: one))
    }

    func testClassifiesKuserHelperAddress() {
        XCTAssertEqual(GuestFaultClass.classify(address: 0xffff0fc0, mapping: nil), .kuserHelpers)
        XCTAssertEqual(GuestFaultClass.classify(address: 0, mapping: nil), .nullPage)
    }

    func testBootFailureClassifierReportsSigsegv() {
        let diagnosis = BootFailureClassifier.classify(serial: serial)
        XCTAssertEqual(diagnosis?.title, "Native services crash with SIGSEGV")
        XCTAssertTrue(diagnosis?.detail.contains("SIGSEGV") == true)
    }

    func testDetectsRestartLoopWithoutWaitStatuses() {
        let serial = """
        init: starting 'servicemanager'
        init: starting 'vold'
        init: starting 'netd'
        init: starting 'servicemanager'
        init: starting 'vold'
        init: starting 'netd'
        reboot: Restarting system with command 'recovery'
        """
        let loop = BootCrashLoopClassifier.classify(serial: serial)
        XCTAssertEqual(loop?.isRestartLoop, true)
        XCTAssertEqual(loop?.restarts["servicemanager"], 2)
        XCTAssertEqual(BootFailureClassifier.classify(serial: serial)?.title, "Native services restart loop")
    }

    func testMirroredConsoleLinesAreCollapsed() {
        let mirrored = "init: starting 'media'\r\ninit: starting 'media'\n\ninit: starting 'media'\n"
        let deduplicated = BootLogDeduplicator.deduplicate(mirrored)
        XCTAssertEqual(deduplicated.components(separatedBy: "init: starting 'media'").count - 1, 1)
    }
}

final class BootFallbackLadderTests: XCTestCase {
    func testLadderOrderAndEnd() {
        let ladder = BootFallbackLadder()
        XCTAssertEqual(ladder.stages(after: .baseline),
                       [.noASLR, .armv6Compat, .cpuCortexA7, .cpuMax, .alternateKernel])
        XCTAssertNil(ladder.next(after: .alternateKernel))
    }

    func testSettingsDeriveFallbackFlags() {
        var settings = RomSettings()
        XCTAssertFalse(settings.aslrDisabled)
        XCTAssertFalse(settings.armv6CompatibilitySysctls)

        let noASLR = settings.applying(.noASLR)
        XCTAssertTrue(noASLR.aslrDisabled)
        XCTAssertFalse(noASLR.armv6CompatibilitySysctls)
        XCTAssertEqual(noASLR.resolvedCPUModel, nil)

        let armv6 = settings.applying(.armv6Compat)
        XCTAssertTrue(armv6.armv6CompatibilitySysctls)
        XCTAssertEqual(armv6.resolvedCPUModel, nil)

        let cortex = settings.applying(.cpuCortexA7)
        XCTAssertEqual(cortex.resolvedCPUModel, "cortex-a7")
    }

    func testFallbackSettingsRoundTrip() throws {
        var settings = RomSettings()
        settings.debugBoot = true
        settings.bootFallbackStage = .armv6Compat
        settings.autoFallback = false
        let data = try JSONEncoder().encode(settings)
        XCTAssertEqual(try JSONDecoder().decode(RomSettings.self, from: data), settings)
    }
}

final class ELFAnalyzerTests: XCTestCase {
    func testRejectsShortAndNonELF() {
        XCTAssertNil(ELFAnalyzer.analyze(Data()))
        XCTAssertNil(ELFAnalyzer.analyze(Data("not an elf".utf8)))
    }

    func testParsesARealARM32BinaryWhenPresent() throws {
        let path = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("build/arm32-probe/rootfs/bin/busybox")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: path.path),
                          "ARM32 probe binary is only present after a local probe build")
        let data = try Data(contentsOf: path)
        let elf = try XCTUnwrap(ELFAnalyzer.analyze(data))
        XCTAssertEqual(elf.bitness, 32)
        XCTAssertTrue(elf.isARM)
        XCTAssertEqual(elf.interpreter, "/lib/ld-musl-armhf.so.1")
    }

    func testIntegrityCatchesZeroLengthAndMissingDependency() {
        let report = NativeLibraryIntegrity.check(
            binaries: ["system/bin/servicemanager": Data()],
            libraries: [:],
            declaredSizes: ["system/bin/servicemanager": 4096]
        )
        XCTAssertFalse(report.isHealthy)
        XCTAssertTrue(report.zeroLengthFiles.contains("system/bin/servicemanager"))
        XCTAssertTrue(report.truncatedFiles.contains("system/bin/servicemanager"))
    }

    func testReportUsesRealABILabel() {
        var report = RomReport(sourceName: "x.zip", format: .recoveryZip, architecture: .arm)
        XCTAssertEqual(report.architectureLabel, "ARM32")
        report.cpuArchitecture = "ARMv6"
        XCTAssertEqual(report.architectureLabel, "ARMv6")
        XCTAssertTrue(report.summary.contains("ARMv6"))
    }
}
