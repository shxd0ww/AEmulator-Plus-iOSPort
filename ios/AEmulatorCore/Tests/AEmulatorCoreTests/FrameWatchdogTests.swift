import XCTest
@testable import AEmulatorCore

final class FrameWatchdogTests: XCTestCase {
    func testNoDiagnosticBeforeBootCompletes() {
        var watchdog = FrameWatchdog()
        XCTAssertNil(watchdog.stalledDiagnostic(now: Date(timeIntervalSince1970: 100)))
    }

    func testDiagnosticAppearsOnceAfterFramesStop() {
        var watchdog = FrameWatchdog()
        let boot = Date(timeIntervalSince1970: 100)
        watchdog.markBootCompleted(at: boot)
        XCTAssertNil(watchdog.stalledDiagnostic(now: boot.addingTimeInterval(10)))
        let line = watchdog.stalledDiagnostic(now: boot.addingTimeInterval(30))
        XCTAssertEqual(line?.contains("no guest frame for 30s"), true)
        XCTAssertNil(watchdog.stalledDiagnostic(now: boot.addingTimeInterval(60)))
    }

    func testFrameResetsIdleWindow() {
        var watchdog = FrameWatchdog()
        let boot = Date(timeIntervalSince1970: 100)
        watchdog.markBootCompleted(at: boot)
        watchdog.markFrame(at: boot.addingTimeInterval(25))
        XCTAssertNil(watchdog.stalledDiagnostic(now: boot.addingTimeInterval(30)))
        XCTAssertNotNil(watchdog.stalledDiagnostic(now: boot.addingTimeInterval(45)))
    }
}
