import XCTest
@testable import AEmulatorCore

final class ZygoteEvidenceTests: XCTestCase {
    func testWaitStatusDecodesSegvAndPhase() {
        let serial = """
        init: starting 'zygote'
        Preloading classes...
        Preloaded 1200 classes
        init: waitpid returned pid 104, status = 0000000b
        init: process 'zygote', pid 104 exited
        Fatal signal 11 (SIGSEGV) at 0x00000008 (code=1), thread 104 (zygote)
        fault addr 0x00000008
        PC is at 0x40001234
        LR is at 0x40005678
        #00 pc 00001234 /system/lib/libc.so
        """
        let evidence = ZygoteEvidenceParser.parse(serial: serial)
        XCTAssertEqual(evidence?.pid, 104)
        XCTAssertEqual(evidence?.signal, 11)
        XCTAssertEqual(evidence?.signalName, "SIGSEGV")
        XCTAssertEqual(evidence?.phase, .afterPreload)
        XCTAssertEqual(evidence?.faultAddress, 8)
        XCTAssertEqual(evidence?.faultPC, 0x40001234)
        XCTAssertEqual(evidence?.faultLR, 0x40005678)
        XCTAssertEqual(evidence?.faultMapping, "/system/lib/libc.so")
        XCTAssertEqual(ZygoteFailureClassifier.classify(evidence!, serial: serial), .zygoteSegv)
    }

    func testExecFailureIsExit127NotAGenericDeath() {
        let serial = """
        init: starting 'zygote'
        init: cannot execve('/system/bin/app_process'): Permission denied
        init: waitpid returned pid 101, status = 00007f00
        """
        let evidence = ZygoteEvidenceParser.parse(serial: serial)
        XCTAssertEqual(evidence?.exitCode, 127)
        XCTAssertTrue(evidence?.execFailure == true)
        XCTAssertEqual(ZygoteFailureClassifier.classify(evidence!, serial: serial), .zygoteExecFailure)
    }

    func testAbortAndOomAreDistinct() {
        let abort = """
        init: starting 'zygote'
        init: waitpid returned pid 105, status = 00000006
        Fatal signal 6 (SIGABRT) at 0x00000000, thread 105 (zygote)
        """
        XCTAssertEqual(ZygoteFailureClassifier.classify(
            ZygoteEvidenceParser.parse(serial: abort)!, serial: abort), .zygoteAbort)

        let oom = """
        init: starting 'zygote'
        init: waitpid returned pid 106, status = 00000009
        lowmemorykiller: Killing 'zygote' (106), adj 0, to free 8192kB
        """
        XCTAssertEqual(ZygoteFailureClassifier.classify(
            ZygoteEvidenceParser.parse(serial: oom)!, serial: oom), .zygoteOom)
    }

    func testDalvikHeapAndDexoptAreDistinct() {
        let heap = """
        init: starting 'zygote'
        init: waitpid returned pid 107, status = 0000000b
        E/dalvikvm-heap: Out of memory on a 123456-byte allocation.
        D/LinearAlloc: --- LinearAlloc ---
        """
        XCTAssertEqual(ZygoteFailureClassifier.classify(
            ZygoteEvidenceParser.parse(serial: heap)!, serial: heap), .zygoteDalvikHeap)

        let dexopt = """
        init: starting 'zygote'
        init: waitpid returned pid 108, status = 0000000b
        E/dalvikvm: DexOpt: failed on /data/dalvik-cache/system@framework@boot.odex
        """
        XCTAssertEqual(ZygoteFailureClassifier.classify(
            ZygoteEvidenceParser.parse(serial: dexopt)!, serial: dexopt), .zygoteDexoptFailure)
    }

    func testAnalyzerCarriesEvidenceInsteadOfCallingItGenericZygoteDeath() {
        let serial = """
        init: starting 'zygote'
        init: waitpid returned pid 109, status = 0000000b
        Fatal signal 11 (SIGSEGV) at 0x00000004, thread 109 (zygote)
        """
        let diagnosis = BootFailureAnalyzer.analyze(serial: serial, stage: "ZYGOTE", elapsed: 90)
        XCTAssertEqual(diagnosis.cause, .zygoteSegv)
        XCTAssertEqual(diagnosis.zygoteEvidence?.signal, 11)
        XCTAssertTrue(diagnosis.detail.contains("zygote-segv"))
    }

    func testRecoveryLadderIsOrderedAndFinite() {
        let ladder = ZygoteRecoveryLadder()
        XCTAssertEqual(ladder.next(after: .baseline), .jitOff)
        XCTAssertEqual(ladder.stages(after: .baseline).count, 5)
        XCTAssertNil(ladder.next(after: .permissiveDefaults))
    }

    func testRecoveryStageChangesSettingsAndProperties() {
        var settings = RomSettings()
        settings = settings.applying(.jitOff)
        XCTAssertFalse(settings.jit)
        XCTAssertTrue(settings.zygoteRecoveryProperties.contains("dalvik.vm.usejit=false"))

        settings = settings.applying(.biggerHeap)
        XCTAssertGreaterThanOrEqual(settings.ramMB, 2048)
        XCTAssertTrue(settings.zygoteRecoveryProperties.contains("dalvik.vm.heapsize=64m"))

        settings = settings.applying(.regenerateDalvikCache)
        XCTAssertEqual(settings.zygoteRecoveryCommandLineFlags, ["aemu.dalvik.regen=1"])

        settings = settings.applying(.permissiveDefaults)
        XCTAssertEqual(settings.zygoteRecoveryCommandLineFlags, ["androidboot.selinux=permissive"])
        XCTAssertTrue(settings.zygoteRecoveryProperties.contains("ro.debuggable=1"))
    }
}
