import XCTest
@testable import AEmulatorCore

final class DisplaySessionTrackerTests: XCTestCase {
    private func report(_ verdict: DisplayFrameVerdict, width: Int = 640, height: Int = 480) -> DisplayFrameReport {
        DisplayFrameReport(verdict: verdict, width: width, height: height,
                           reason: verdict == .valid ? "guest pixels" : "no scanout")
    }

    func testHundredRejectionsEmitOneWaitingAndOneFirstValidEntry() {
        let start = Date(timeIntervalSince1970: 1_000)
        let tracker = DisplaySessionTracker(startedAt: start)
        var entries: [DisplaySessionLogEntry] = []
        if let entry = tracker.begin(at: start) { entries.append(entry) }

        for index in 0..<100 {
            let entry = tracker.record(report(.placeholder), source: "QMP",
                                       at: start.addingTimeInterval(Double(index) * 0.25))
            if let entry { entries.append(entry) }
        }
        XCTAssertEqual(tracker.snapshot.rejectionCount, 100)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.level, .info)
        XCTAssertTrue(entries.first?.message.contains("WAITING_FOR_GUEST_GRAPHICS") == true)

        let firstValid = tracker.record(report(.valid), source: "QMP",
                                        at: start.addingTimeInterval(30))
        XCTAssertNotNil(firstValid)
        entries.append(firstValid!)
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries.last?.level, .info)
        XCTAssertTrue(entries.last?.message.contains("FIRST_VALID_FRAME") == true)
        XCTAssertTrue(entries.last?.message.contains("100 rejected polls") == true)
        XCTAssertEqual(tracker.snapshot.phase, .firstValidFrame)
        XCTAssertEqual(tracker.snapshot.firstValidFrameAt, start.addingTimeInterval(30))
        XCTAssertFalse(entries.contains { $0.level == .error })

        XCTAssertNil(tracker.record(report(.valid), source: "QMP", at: start.addingTimeInterval(31)))
        XCTAssertEqual(tracker.snapshot.phase, .running)
        XCTAssertEqual(tracker.snapshot.validFrameCount, 2)
    }

    func testKernelConsoleGetsItsOwnPhaseAndIsNotFirstValidFrame() {
        let start = Date(timeIntervalSince1970: 1_500)
        let tracker = DisplaySessionTracker(startedAt: start)
        _ = tracker.begin(at: start)
        let entry = tracker.record(report(.kernelConsole), source: "VNC",
                                   at: start.addingTimeInterval(12))
        XCTAssertEqual(entry?.message.contains("KERNEL_CONSOLE_VISIBLE"), true)
        XCTAssertEqual(tracker.snapshot.phase, .kernelConsoleVisible)
        XCTAssertNil(tracker.snapshot.firstValidFrameAt)
        XCTAssertEqual(tracker.snapshot.validFrameCount, 0)
        XCTAssertEqual(tracker.snapshot.kernelConsoleSeenAt, start.addingTimeInterval(12))

        _ = tracker.record(report(.placeholder), source: "VNC", at: start.addingTimeInterval(13))
        XCTAssertEqual(tracker.snapshot.phase, .kernelConsoleVisible)

        let valid = tracker.record(report(.valid), source: "VNC", at: start.addingTimeInterval(40))
        XCTAssertEqual(valid?.message.contains("FIRST_VALID_FRAME"), true)
        XCTAssertEqual(tracker.snapshot.phase, .firstValidFrame)
        XCTAssertEqual(tracker.snapshot.validFrameCount, 1)
    }

    func testPlaceholderAfterFirstValidDoesNotRegressToWaiting() {
        let start = Date(timeIntervalSince1970: 2_000)
        let tracker = DisplaySessionTracker(startedAt: start)
        _ = tracker.begin(at: start)
        _ = tracker.record(report(.valid), source: "QMP", at: start.addingTimeInterval(5))
        XCTAssertNil(tracker.record(report(.placeholder), source: "QMP", at: start.addingTimeInterval(6)))
        XCTAssertEqual(tracker.snapshot.phase, .running)
        XCTAssertEqual(tracker.snapshot.rejectionCount, 1)
        XCTAssertEqual(tracker.snapshot.validFrameCount, 1)
    }

    func testFailureIsEmittedOnce() {
        let start = Date(timeIntervalSince1970: 3_000)
        let tracker = DisplaySessionTracker(startedAt: start)
        _ = tracker.begin(at: start)
        let first = tracker.fail(reason: "no scanout", at: start.addingTimeInterval(60))
        let second = tracker.fail(reason: "again", at: start.addingTimeInterval(61))
        XCTAssertEqual(first?.level, .error)
        XCTAssertTrue(first?.message.contains("GRAPHICS_FAILED") == true)
        XCTAssertNil(second)
        XCTAssertEqual(tracker.snapshot.phase, .graphicsFailed)
        XCTAssertEqual(tracker.snapshot.failureReason, "no scanout")
    }

    func testFailureClassifierUsesSerialAndDevices() {
        let noDevice = DisplayFailureClassifier.classify(serial: "", graphicDeviceCount: 0,
                                                         hadValidFrame: false, isX86: true)
        XCTAssertEqual(noDevice.reason, .displayDeviceMissing)

        let kernelNoScanout = DisplayFailureClassifier.classify(
            serial: "[0.0] Linux version 6.6", graphicDeviceCount: 1,
            hadValidFrame: false, isX86: false)
        XCTAssertEqual(kernelNoScanout.reason, .guestNoScanout)
        XCTAssertTrue(kernelNoScanout.fallback.contains("virtio-gpu"))

        let lost = DisplayFailureClassifier.classify(
            serial: "[0.0] Linux version 6.6", graphicDeviceCount: 1,
            hadValidFrame: true, isX86: true)
        XCTAssertEqual(lost.reason, .lostAfterDrawing)
    }
}
