import XCTest
@testable import AEmulatorCore

final class EngineStatusTests: XCTestCase {
    func testRegistryOnlyClaimsProvenMilestones() {
        let report = EngineStatusRegistry.report
        XCTAssertEqual(report.milestones.first?.state, .proven)
        XCTAssertEqual(report.current?.id, "M1")
        XCTAssertEqual(report.current?.state, .inProgress)
        XCTAssertTrue(report.diagnosticsText.contains("Blocker:"))
        XCTAssertFalse(report.userModeAvailability.isAvailable)
    }

    func testReportNeverPromotesAnUnprovenMilestone() {
        let milestone = EngineMilestone(id: "M9", title: "test", state: .inProgress, evidence: "none")
        let report = EngineStatusReport(engine: "test", summary: "", milestones: [milestone])
        XCTAssertEqual(report.provenCount, 0)
        XCTAssertFalse(report.userModeAvailability.isAvailable)
    }
}
