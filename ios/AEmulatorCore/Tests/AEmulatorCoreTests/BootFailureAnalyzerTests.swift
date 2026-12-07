import XCTest
@testable import AEmulatorCore

final class BootFailureAnalyzerTests: XCTestCase {
    func testEmptySerialIsKernelNeverStarted() {
        let diagnosis = BootFailureAnalyzer.analyze(serial: "", stage: "FIRST_SERIAL_BYTE", elapsed: 60)
        XCTAssertEqual(diagnosis.cause, .kernelNeverStarted)
        XCTAssertTrue(diagnosis.detail.contains("no serial"))
    }

    func testKernelPanicIsNamed() {
        let diagnosis = BootFailureAnalyzer.analyze(
            serial: "[ 1.0] Kernel panic - not syncing: VFS: Unable to mount root fs",
            stage: "KERNEL", elapsed: 20
        )
        XCTAssertEqual(diagnosis.cause, .kernelPanic)
        XCTAssertTrue(diagnosis.detail.contains("Kernel panic"))
    }

    func testZygoteNullPageFaultIsNotAGenericGraphicsMessage() {
        let serial = """
        [ 16.7] zygote: unhandled page fault (11) at 0x00000008, code 0x817
        [ 16.7] CPU: 1 PID: 104 Comm: zygote Not tainted 4.19.325-dirty #19
        [ 16.7] PC is at 0xa82163ff
        """
        let diagnosis = BootFailureAnalyzer.analyze(serial: serial, stage: "SURFACEFLINGER", elapsed: 90)
        XCTAssertEqual(diagnosis.cause, .zygoteDied)
        XCTAssertEqual(diagnosis.faultPC, 0xa82163ff)
        XCTAssertFalse(diagnosis.title.lowercased().contains("graphics not started"))
    }

    func testGrallocFailureIsSpecific() {
        let diagnosis = BootFailureAnalyzer.analyze(
            serial: "E/gralloc: gralloc module open failed\nE/EGL: eglInitialize failed",
            stage: "SURFACEFLINGER", elapsed: 90
        )
        XCTAssertEqual(diagnosis.cause, .graphicsInitFailure)
    }

    func testLadderIsOrderedAndFinite() {
        let ladder = GraphicsBringupLadder()
        XCTAssertEqual(ladder.next(after: .baseline), .softwareGralloc)
        XCTAssertEqual(ladder.next(after: .dalvikJITOff), .armv6GraphicsCompat)
        XCTAssertNil(ladder.next(after: .alternateKernelCPU))
        XCTAssertEqual(ladder.stages(after: .baseline).count, 10)
    }
}
