import XCTest
@testable import AEmulatorCore

final class GuestELFTests: XCTestCase {
    func testParsesARM32LoadSegment() throws {
        let elf = makeELF(machine: 40, type: 2, segments: [
            (vaddr: 0x0001_0000, offset: 84, fileSize: 4, memorySize: 8, flags: 5)
        ])
        let parsed = try GuestELF.parse(Data(elf))
        XCTAssertEqual(parsed.entryPoint, 0x0001_0000)
        XCTAssertEqual(parsed.machine, 40)
        XCTAssertEqual(parsed.segments.count, 1)
        XCTAssertEqual(parsed.segments[0].virtualAddress, 0x0001_0000)
        XCTAssertEqual(parsed.segments[0].fileSize, 4)
        XCTAssertEqual(parsed.segments[0].memorySize, 8)
    }

    func testRejectsNonARMELF() {
        let elf = makeELF(machine: 183, type: 2, segments: [
            (vaddr: 0x1000, offset: 84, fileSize: 4, memorySize: 4, flags: 5)
        ])
        XCTAssertThrowsError(try GuestELF.parse(Data(elf))) { error in
            XCTAssertEqual(error as? GuestELFError, .unsupportedMachine(183))
        }
    }

    func testRejectsMissingLoadSegments() {
        let elf = makeELF(machine: 40, type: 2, segments: [])
        XCTAssertThrowsError(try GuestELF.parse(Data(elf))) { error in
            XCTAssertEqual(error as? GuestELFError, .badProgramHeader)
        }
    }

    private func makeELF(
        machine: UInt16,
        type: UInt16,
        segments: [(vaddr: UInt32, offset: UInt32, fileSize: UInt32, memorySize: UInt32, flags: UInt32)]
    ) -> [UInt8] {
        let headerSize = 52
        let programSize = 32
        var bytes = [UInt8](repeating: 0, count: headerSize + segments.count * programSize + 16)
        bytes[0] = 0x7F; bytes[1] = 0x45; bytes[2] = 0x4C; bytes[3] = 0x46
        bytes[4] = 1; bytes[5] = 1; bytes[6] = 1
        write16(&bytes, 16, type)
        write16(&bytes, 18, machine)
        write32(&bytes, 20, 1)
        write32(&bytes, 24, 0x0001_0000)
        write32(&bytes, 28, UInt32(headerSize))
        write16(&bytes, 40, UInt16(headerSize))
        write16(&bytes, 42, UInt16(programSize))
        write16(&bytes, 44, UInt16(segments.count))
        for (index, segment) in segments.enumerated() {
            let base = headerSize + index * programSize
            write32(&bytes, base, 1)
            write32(&bytes, base + 4, segment.offset)
            write32(&bytes, base + 8, segment.vaddr)
            write32(&bytes, base + 16, segment.fileSize)
            write32(&bytes, base + 20, segment.memorySize)
            write32(&bytes, base + 24, segment.flags)
        }
        return bytes
    }

    private func write16(_ bytes: inout [UInt8], _ offset: Int, _ value: UInt16) {
        bytes[offset] = UInt8(value & 0xFF)
        bytes[offset + 1] = UInt8((value >> 8) & 0xFF)
    }

    private func write32(_ bytes: inout [UInt8], _ offset: Int, _ value: UInt32) {
        bytes[offset] = UInt8(value & 0xFF)
        bytes[offset + 1] = UInt8((value >> 8) & 0xFF)
        bytes[offset + 2] = UInt8((value >> 16) & 0xFF)
        bytes[offset + 3] = UInt8((value >> 24) & 0xFF)
    }
}

final class GuestPathResolverTests: XCTestCase {
    func testMapsAbsolutePathUnderRoot() {
        let resolver = GuestPathResolver(root: "/tmp/image")
        XCTAssertEqual(resolver.hostPath(forGuestPath: "/system/bin/sh"), "/tmp/image/system/bin/sh")
        XCTAssertEqual(resolver.hostPath(forGuestPath: "/"), "/tmp/image")
    }

    func testNormalizesDotAndParentComponents() {
        let resolver = GuestPathResolver(root: "/tmp/image/")
        XCTAssertEqual(resolver.hostPath(forGuestPath: "/system/./bin/../lib/libc.so"), "/tmp/image/system/lib/libc.so")
    }

    func testRejectsEscapeAndRelativePaths() {
        let resolver = GuestPathResolver(root: "/tmp/image")
        XCTAssertNil(resolver.hostPath(forGuestPath: "/../../etc/passwd"))
        XCTAssertNil(resolver.hostPath(forGuestPath: "system/bin/sh"))
    }
}
