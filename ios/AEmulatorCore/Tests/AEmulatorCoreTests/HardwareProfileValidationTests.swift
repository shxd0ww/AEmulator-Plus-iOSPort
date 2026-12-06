import XCTest
@testable import AEmulatorCore

final class HardwareProfileValidationTests: XCTestCase {
    private func armProfile(display: String, firmware: FirmwareMode? = .none,
                            devices: [String] = []) -> HardwareProfile {
        HardwareProfile(
            id: "test", title: "test", architecture: .arm64, machine: "virt",
            firmware: firmware, cpu: "max", gicVersion: 3, memoryMB: 1024, cpuCores: 2,
            displayDevice: display, fallbackDisplayDevice: nil, devices: devices,
            accel: "tcg", kernelFamily: "test", notes: ""
        )
    }

    func testDirectKernelRejectsRamfb() {
        let issues = armProfile(display: "ramfb").displayValidationIssues(
            append: "console=tty0 console=ttyAMA0")
        XCTAssertTrue(issues.contains { $0.contains("ramfb requires UEFI") })
    }

    func testDirectKernelAcceptsVirtioGPU() {
        let issues = armProfile(display: "virtio-gpu-pci,id=video0").displayValidationIssues(
            append: "console=tty0 console=ttyAMA0")
        XCTAssertTrue(issues.isEmpty, "\(issues)")
    }

    func testUEFIAcceptsRamfb() {
        let issues = armProfile(display: "ramfb", firmware: .uefi).displayValidationIssues(
            append: "console=tty0 console=ttyAMA0")
        XCTAssertTrue(issues.isEmpty, "\(issues)")
    }

    func testSecondGraphicDeviceIsRejected() {
        let issues = armProfile(display: "virtio-gpu-pci,id=video0",
                                devices: ["ramfb"]).displayValidationIssues(
            append: "console=tty0 console=ttyAMA0")
        XCTAssertTrue(issues.contains { $0.contains("second graphic device") })
    }

    func testMissingFramebufferConsoleIsRejected() {
        let issues = armProfile(display: "virtio-gpu-pci,id=video0").displayValidationIssues(
            append: "console=ttyAMA0")
        XCTAssertTrue(issues.contains { $0.contains("console=tty0") })
    }

    func testX86RequiresVGA() {
        let profile = HardwareProfile(
            id: "x86", title: "x86", architecture: .x86_64, machine: "pc",
            firmware: .none, cpu: "max", gicVersion: 0, memoryMB: 1024, cpuCores: 2,
            displayDevice: "ramfb", fallbackDisplayDevice: nil, devices: [],
            accel: "tcg", kernelFamily: "test", notes: ""
        )
        let issues = profile.displayValidationIssues(append: "console=tty0 console=ttyS0")
        XCTAssertTrue(issues.contains { $0.contains("std VGA") })
    }

    func testValidatedArgumentsAddBothConsoles() throws {
        let profile = armProfile(display: "virtio-gpu-pci,id=video0")
        let args = try profile.validatedQemuArguments(
            kernel: nil, initrd: nil, drives: [],
            serial: URL(fileURLWithPath: "/tmp/serial.log"),
            vncPort: 5901, qmpPort: 4444, append: "console=ttyAMA0"
        )
        let joined = args.joined(separator: " ")
        XCTAssertTrue(joined.contains("console=tty0"))
        XCTAssertTrue(joined.contains("console=ttyAMA0"))
        XCTAssertTrue(args.contains("-qmp"))
    }

    func testProfilesCarryPerRomBootTimeouts() throws {
        let arm32 = try XCTUnwrap(HardwareProfileStore.load().first { $0.id == "android-arm32-virt" })
        XCTAssertEqual(arm32.resolvedBootTimeouts.firstSerialSeconds, 120)
        XCTAssertEqual(arm32.resolvedBootTimeouts.graphicsSeconds, 600)
        let arm64 = try XCTUnwrap(HardwareProfileStore.load().first { $0.id == "android-aarch64-virt" })
        XCTAssertEqual(arm64.resolvedBootTimeouts.firstSerialSeconds, 90)
    }

    func testInvalidProfileThrowsBeforeBooting() {
        let profile = armProfile(display: "ramfb")
        XCTAssertThrowsError(try profile.validatedQemuArguments(
            kernel: nil, initrd: nil, drives: [],
            serial: URL(fileURLWithPath: "/tmp/serial.log"),
            vncPort: 5901, append: "console=tty0 console=ttyAMA0"
        )) { error in
            guard case .invalidDisplay(let reason)? = error as? HardwareProfileError else {
                return XCTFail("unexpected error \(error)")
            }
            XCTAssertTrue(reason.contains("ramfb requires UEFI firmware"))
        }
    }
}
