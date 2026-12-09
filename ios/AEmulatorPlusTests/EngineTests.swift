import XCTest
@testable import AEmulatorPlus

final class EngineTests: XCTestCase {
    func testInterpreterSumsAndStores() {
        guard let machine = aemu_machine_create(4 << 20) else {
            return XCTFail("machine")
        }
        defer { aemu_machine_destroy(machine) }
        let program: [UInt32] = [
            0xE3A01000, // mov r1, #0
            0xE3A02001, // mov r2, #1
            0xE0811002, // add r1, r1, r2
            0xE2822001, // add r2, r2, #1
            0xE352000B, // cmp r2, #11
            0x1AFFFFFB, // bne loop
            0xE3A03000, // mov r3, #0
            0xE59F3010, // ldr r3, [pc, #16]
            0xE5831000, // str r1, [r3]
            0xEAFFFFFE, // b .
            0x00000000,
            0x40001000,
        ]
        program.withUnsafeBytes { raw in
            _ = aemu_machine_load(machine, raw.baseAddress, raw.count, 0x40008000)
        }
        _ = aemu_machine_set_pc(machine, 0x40008000)
        _ = aemu_machine_step(machine, 100)
        XCTAssertEqual(aemu_machine_faulted(machine), 0)
        XCTAssertEqual(aemu_machine_get_reg(machine, 1), 55)
        XCTAssertEqual(aemu_machine_phys_read32(machine, 0x40001000), 55)
    }

    func testThumbExecution() {
        guard let machine = aemu_machine_create(4 << 20) else { return XCTFail("machine") }
        defer { aemu_machine_destroy(machine) }
        let program: [UInt16] = [0x2005, 0x3003, 0xE7FE]
        program.withUnsafeBytes { raw in
            _ = aemu_machine_load(machine, raw.baseAddress, raw.count, 0x40008000)
        }
        _ = aemu_machine_set_pc(machine, 0x40008000)
        _ = aemu_machine_set_cpsr(machine, 0x13 | 0x20 | 0xC0)
        _ = aemu_machine_step(machine, 4)
        XCTAssertEqual(aemu_machine_faulted(machine), 0)
        XCTAssertEqual(aemu_machine_get_reg(machine, 0), 8)
    }

    func testUartWriteIsAccepted() {
        guard let machine = aemu_machine_create(4 << 20) else { return XCTFail("machine") }
        defer { aemu_machine_destroy(machine) }
        XCTAssertEqual(aemu_machine_write32(machine, 0x09000000, 0x41), 0)
        XCTAssertEqual(aemu_machine_write32(machine, 0x09000000, 0x42), 0)
        XCTAssertEqual(aemu_machine_faulted(machine), 0)
    }
}
