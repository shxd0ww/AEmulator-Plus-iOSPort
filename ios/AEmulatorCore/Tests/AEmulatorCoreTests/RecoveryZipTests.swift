import XCTest
@testable import AEmulatorCore

final class RecoveryZipTests: XCTestCase {
    func testBootImageV0ParsesKernelRamdiskAndCommandLine() throws {
        let kernel = makeELF(machine: 62)
        let ramdisk = makeCpio([("init", Data("init".utf8), 0o100755)])
        let image = makeBootImage(kernel: kernel, ramdisk: ramdisk, cmdline: "console=ttyS0 androidboot.foo=bar")

        let boot = try AndroidBootImageParser.parse(image)
        XCTAssertEqual(boot.kernel, kernel)
        XCTAssertEqual(boot.ramdisk, ramdisk)
        XCTAssertEqual(boot.commandLine, "console=ttyS0 androidboot.foo=bar")
        XCTAssertEqual(boot.pageSize, 2048)
    }

    func testBootImageV2CombinesExtraCommandLine() throws {
        let image = makeBootImage(
            kernel: makeELF(machine: 62),
            ramdisk: makeCpio([]),
            cmdline: "console=ttyS0",
            headerVersion: 2,
            extraCmdline: "androidboot.hardware=ranchu"
        )
        let boot = try AndroidBootImageParser.parse(image)
        XCTAssertEqual(boot.commandLine, "console=ttyS0 androidboot.hardware=ranchu")
    }

    func testBootImageV3Uses4096PageAndHeaderCommandLine() throws {
        let kernel = makeELF(machine: 183)
        let ramdisk = makeCpio([])
        let image = makeBootImageV3(kernel: kernel, ramdisk: ramdisk, cmdline: "console=ttyAMA0")
        let boot = try AndroidBootImageParser.parse(image)
        XCTAssertEqual(boot.kernel, kernel)
        XCTAssertEqual(boot.ramdisk, ramdisk)
        XCTAssertEqual(boot.commandLine, "console=ttyAMA0")
        XCTAssertEqual(boot.pageSize, 4096)
    }

    func testKernelArchitectureDetection() {
        XCTAssertEqual(KernelArchitectureDetector.detect(makeELF(machine: 3)), .x86)
        XCTAssertEqual(KernelArchitectureDetector.detect(makeELF(machine: 62)), .x86_64)
        XCTAssertEqual(KernelArchitectureDetector.detect(makeELF(machine: 40)), .arm)
        XCTAssertEqual(KernelArchitectureDetector.detect(makeELF(machine: 183)), .arm64)
        XCTAssertEqual(KernelArchitectureDetector.detect(makeBzImage()), .x86)
        XCTAssertEqual(KernelArchitectureDetector.detect(makeARM64Image()), .arm64)
        XCTAssertEqual(KernelArchitectureDetector.detect(makeARMzImage()), .arm)
        XCTAssertNil(KernelArchitectureDetector.detect(Data("not a kernel".utf8)))
    }

    func testGzippedKernelIsDetected() throws {
        let gzipped = try Zlib.gzip(makeELF(machine: 62))
        XCTAssertEqual(KernelArchitectureDetector.detect(gzipped), .x86_64)
    }

    func testZipStoredAndDeflatedEntries() throws {
        let payload = Data("hello recovery".utf8)
        for deflated in [false, true] {
            let archive = try ZipArchive(data: try makeZip([("system/build.prop", payload)], deflate: deflated))
            let entry = try XCTUnwrap(archive.entry(named: "./system/build.prop"))
            XCTAssertEqual(try archive.data(for: entry), payload)
        }
    }

    func testCpioRoundTrip() throws {
        let entries = [
            CpioEntry(name: "init", mode: 0o100755, data: Data("init".utf8)),
            CpioEntry(name: "system/build.prop", mode: 0o100644, data: Data("ro.x=1\n".utf8)),
        ]
        let parsed = try CpioArchive.parse(CpioArchive.write(entries))
        XCTAssertEqual(parsed, entries)
    }

    func testRecoveryZipWritesKernelRamdiskAndSystemImage() throws {
        let kernel = makeELF(machine: 62)
        let ramdisk = makeCpio([
            ("init", Data("init".utf8), 0o100755),
            ("init.rc", Data("on boot\n".utf8), 0o100644),
        ])
        let zip = try makeZip([
            ("boot.img", makeBootImage(kernel: kernel, ramdisk: ramdisk, cmdline: "console=ttyS0")),
            ("system/build.prop", Data("ro.build.version.sdk=19\n".utf8)),
            ("system/bin/app", Data("#!/system/bin/sh\n".utf8)),
        ])

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("recovery-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let zipURL = FileManager.default.temporaryDirectory.appendingPathComponent("recovery-\(UUID().uuidString).zip")
        try zip.write(to: zipURL)
        defer { try? FileManager.default.removeItem(at: zipURL) }

        let boot = try RecoveryZip.prepare(zipURL: zipURL, outputDirectory: directory)
        XCTAssertEqual(boot.architecture, .x86_64)
        XCTAssertEqual(boot.commandLine, "console=ttyS0")
        XCTAssertEqual(boot.systemFileCount, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: boot.kernelURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: boot.ramdiskURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: boot.systemImageURL.path))
        XCTAssertEqual(boot.vendorInit, Data("init".utf8))

        let image = try Data(contentsOf: boot.systemImageURL)
        XCTAssertGreaterThan(image.count, 1024)
        XCTAssertEqual(image[1024 + 56], 0x53)
        XCTAssertEqual(image[1024 + 57], 0xEF)
    }

    func testGzippedRamdiskStaysGzippedAndContainsSystem() throws {
        let kernel = makeELF(machine: 183)
        let cpio = makeCpio([("init", Data("init".utf8), 0o100755)])
        let zip = try makeZip([
            ("boot.img", makeBootImage(kernel: kernel, ramdisk: try Zlib.gzip(cpio))),
            ("system/build.prop", Data("ro.x=1\n".utf8)),
        ])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("recovery-gzip-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let zipURL = FileManager.default.temporaryDirectory.appendingPathComponent("recovery-\(UUID().uuidString).zip")
        try zip.write(to: zipURL)
        defer { try? FileManager.default.removeItem(at: zipURL) }

        let boot = try RecoveryZip.prepare(zipURL: zipURL, outputDirectory: directory)
        XCTAssertEqual(boot.architecture, .arm64)
        let raw = try Data(contentsOf: boot.ramdiskURL)
        XCTAssertEqual(raw[0], 0x1F)
        XCTAssertEqual(raw[1], 0x8B)
        let parsed = try CpioArchive.parse(try Zlib.gunzip(raw))
        XCTAssertFalse(parsed.contains { $0.name == "system/build.prop" })
        XCTAssertTrue(FileManager.default.fileExists(atPath: boot.systemImageURL.path))
    }

    func testRecoveryRamdiskSkipsSystemInjection() throws {
        let kernel = makeELF(machine: 62)
        let ramdisk = makeCpio([
            ("init", Data("init".utf8), 0o100755),
            ("sbin/recovery", Data("recovery".utf8), 0o100755),
        ])
        let zip = try makeZip([
            ("boot.img", makeBootImage(kernel: kernel, ramdisk: ramdisk)),
            ("system/build.prop", Data("ro.x=1\n".utf8)),
        ])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("recovery-skip-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let zipURL = FileManager.default.temporaryDirectory.appendingPathComponent("recovery-\(UUID().uuidString).zip")
        try zip.write(to: zipURL)
        defer { try? FileManager.default.removeItem(at: zipURL) }

        let boot = try RecoveryZip.prepare(zipURL: zipURL, outputDirectory: directory)
        XCTAssertEqual(boot.systemFileCount, 1)
        XCTAssertEqual(try Data(contentsOf: boot.ramdiskURL), ramdisk)
    }

    func testRecoveryZipReportsProgressPhases() throws {
        let kernel = makeELF(machine: 62)
        let zip = try makeZip([
            ("boot.img", makeBootImage(kernel: kernel, ramdisk: makeCpio([
                ("init", Data("init".utf8), 0o100755),
            ]))),
            ("system/build.prop", Data("ro.x=1\n".utf8)),
        ])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("recovery-progress-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let zipURL = FileManager.default.temporaryDirectory.appendingPathComponent("recovery-\(UUID().uuidString).zip")
        try zip.write(to: zipURL)
        defer { try? FileManager.default.removeItem(at: zipURL) }

        var phases: [String] = []
        _ = try RecoveryZip.prepare(zipURL: zipURL, outputDirectory: directory) { phases.append($0) }
        XCTAssertTrue(phases.contains("Reading ZIP…"))
        XCTAssertTrue(phases.contains("Finding the boot image…"))
        XCTAssertTrue(phases.contains(where: { $0.hasPrefix("Converting system/") }))
        XCTAssertTrue(phases.contains("Writing the kernel and ramdisk…"))
    }

    func testRecoveryZipWithoutBootImageFails() throws {
        let zip = try makeZip([("system/build.prop", Data("x".utf8))])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("recovery-none-\(UUID().uuidString)")
        let zipURL = FileManager.default.temporaryDirectory.appendingPathComponent("recovery-\(UUID().uuidString).zip")
        try zip.write(to: zipURL)
        defer { try? FileManager.default.removeItem(at: zipURL) }

        XCTAssertThrowsError(try RecoveryZip.prepare(zipURL: zipURL, outputDirectory: directory)) { error in
            XCTAssertEqual((error as? RecoveryZipError)?.errorDescription, RecoveryZipError.noBootImage.errorDescription)
        }
    }

    func testNonZipDataFails() {
        XCTAssertThrowsError(try ZipArchive(data: Data("not a zip".utf8)))
    }

    // MARK: - Fixtures

    private func makeELF(machine: UInt16) -> Data {
        var data = Data(count: 64)
        data[0] = 0x7F
        data[1] = 0x45
        data[2] = 0x4C
        data[3] = 0x46
        data[18] = UInt8(machine & 0xFF)
        data[19] = UInt8((machine >> 8) & 0xFF)
        return data
    }

    private func makeBzImage() -> Data {
        var data = Data(count: 0x300)
        data[0x1FE] = 0x55
        data[0x1FF] = 0xAA
        data.replaceSubrange(0x202..<0x206, with: Array("HdrS".utf8))
        return data
    }

    private func makeARM64Image() -> Data {
        var data = Data(count: 0x100)
        data.replaceSubrange(0x38..<0x3C, with: Array("ARMd".utf8))
        return data
    }

    private func makeARMzImage() -> Data {
        var data = Data(count: 0x100)
        writeLE32(&data, 0x24, 0x016F_2818)
        return data
    }

    private func makeCpio(_ entries: [(String, Data, UInt32)]) -> Data {
        CpioArchive.write(entries.map { CpioEntry(name: $0.0, mode: $0.2, data: $0.1) })
    }

    private func makeBootImage(
        kernel: Data,
        ramdisk: Data,
        cmdline: String = "",
        pageSize: Int = 2048,
        headerVersion: UInt32 = 0,
        extraCmdline: String = ""
    ) -> Data {
        var header = Data(count: pageSize)
        header.replaceSubrange(0..<8, with: Array("ANDROID!".utf8))
        writeLE32(&header, 8, UInt32(kernel.count))
        writeLE32(&header, 16, UInt32(ramdisk.count))
        writeLE32(&header, 36, UInt32(pageSize))
        writeLE32(&header, 40, headerVersion)
        writeString(&header, at: 64, length: 512, value: cmdline)
        if headerVersion >= 2 {
            writeString(&header, at: 608, length: 1024, value: extraCmdline)
        }
        var image = header
        image.append(kernel)
        pad(&image, to: pageSize)
        image.append(ramdisk)
        pad(&image, to: pageSize)
        return image
    }

    private func makeBootImageV3(kernel: Data, ramdisk: Data, cmdline: String) -> Data {
        let pageSize = 4096
        var header = Data(count: pageSize)
        header.replaceSubrange(0..<8, with: Array("ANDROID!".utf8))
        writeLE32(&header, 8, UInt32(kernel.count))
        writeLE32(&header, 12, UInt32(ramdisk.count))
        writeLE32(&header, 40, 3)
        writeString(&header, at: 44, length: 1536, value: cmdline)
        var image = header
        image.append(kernel)
        pad(&image, to: pageSize)
        image.append(ramdisk)
        pad(&image, to: pageSize)
        return image
    }

    private func makeZip(_ entries: [(String, Data)], deflate: Bool = false) throws -> Data {
        var local = Data()
        var central = Data()
        for (name, payload) in entries {
            let nameBytes = Array(name.utf8)
            let compressed = deflate ? try Zlib.deflateRaw(payload) : payload
            let method: UInt16 = deflate ? 8 : 0
            let offset = UInt32(local.count)

            local.appendLE32(0x0403_4B50)
            local.appendLE16(20)
            local.appendLE16(0)
            local.appendLE16(method)
            local.appendLE16(0)
            local.appendLE16(0)
            local.appendLE32(0)
            local.appendLE32(UInt32(compressed.count))
            local.appendLE32(UInt32(payload.count))
            local.appendLE16(UInt16(nameBytes.count))
            local.appendLE16(0)
            local.append(contentsOf: nameBytes)
            local.append(compressed)

            central.appendLE32(0x0201_4B50)
            central.appendLE16(20)
            central.appendLE16(20)
            central.appendLE16(0)
            central.appendLE16(method)
            central.appendLE16(0)
            central.appendLE16(0)
            central.appendLE32(0)
            central.appendLE32(UInt32(compressed.count))
            central.appendLE32(UInt32(payload.count))
            central.appendLE16(UInt16(nameBytes.count))
            central.appendLE16(0)
            central.appendLE16(0)
            central.appendLE16(0)
            central.appendLE16(0)
            central.appendLE32(0)
            central.appendLE32(offset)
            central.append(contentsOf: nameBytes)
        }

        var output = local
        let directoryOffset = UInt32(output.count)
        output.append(central)
        output.appendLE32(0x0605_4B50)
        output.appendLE16(0)
        output.appendLE16(0)
        output.appendLE16(UInt16(entries.count))
        output.appendLE16(UInt16(entries.count))
        output.appendLE32(UInt32(central.count))
        output.appendLE32(directoryOffset)
        output.appendLE16(0)
        return output
    }

    private func writeLE32(_ data: inout Data, _ offset: Int, _ value: UInt32) {
        data.replaceSubrange(offset..<offset + 4, with: [
            UInt8(value & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 24) & 0xFF),
        ])
    }

    private func writeString(_ data: inout Data, at offset: Int, length: Int, value: String) {
        let bytes = Array(value.utf8.prefix(length - 1))
        data.replaceSubrange(offset..<offset + bytes.count, with: bytes)
    }

    private func pad(_ data: inout Data, to page: Int) {
        while data.count % page != 0 { data.append(0) }
    }
}

private extension Data {
    mutating func appendLE16(_ value: UInt16) {
        append(contentsOf: [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF)])
    }

    mutating func appendLE32(_ value: UInt32) {
        append(contentsOf: [
            UInt8(value & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 24) & 0xFF),
        ])
    }
}
