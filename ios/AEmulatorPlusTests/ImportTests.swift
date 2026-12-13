import XCTest
@testable import AEmulatorPlus

final class ImportTests: XCTestCase {
    private var temp: URL!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("aemu-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temp)
    }

    func testExt4BuilderWritesAReadableImage() throws {
        let tree = temp.appendingPathComponent("tree")
        try FileManager.default.createDirectory(at: tree.appendingPathComponent("app"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tree.appendingPathComponent("framework"), withIntermediateDirectories: true)
        try "ro.build.version.release=4.4.2\n".write(to: tree.appendingPathComponent("build.prop"), atomically: true, encoding: .utf8)
        let big = Data((0..<9000).map { UInt8($0 & 0xFF) })
        try big.write(to: tree.appendingPathComponent("app/big.bin"))
        try "x".write(to: tree.appendingPathComponent("framework/framework.jar"), atomically: true, encoding: .utf8)

        let image = temp.appendingPathComponent("system.img")
        let size = try Ext4Builder().build(source: tree, destination: image, volumeName: "system")
        XCTAssertGreaterThan(size, 16 * 1024 * 1024)

        let reader = try XCTUnwrap(Ext4Reader(url: image))
        XCTAssertEqual(reader.sb.blockSize, 4096)
        XCTAssertEqual(reader.readFile(path: "/build.prop").map { String(decoding: $0, as: UTF8.self) },
                       "ro.build.version.release=4.4.2\n")
        XCTAssertEqual(reader.readFile(path: "/app/big.bin"), big)
        XCTAssertNotNil(reader.inodeForPath("/framework/framework.jar"))
        XCTAssertTrue(reader.list(2).contains { $0.name == "lost+found" })
    }

    func testExt4IndirectBlocks() throws {
        let tree = temp.appendingPathComponent("indirect")
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        let data = Data((0..<(4096 * 20)).map { UInt8($0 & 0xFF) })
        try data.write(to: tree.appendingPathComponent("payload.bin"))
        let image = temp.appendingPathComponent("system.img")
        _ = try Ext4Builder().build(source: tree, destination: image)
        let reader = try XCTUnwrap(Ext4Reader(url: image))
        XCTAssertEqual(reader.readFile(path: "/payload.bin"), data)
    }

    /// An ext4 carved out of an upload that was cut short claims more blocks than the file holds;
    /// the importer reports that instead of failing on a mount it cannot do.
    func testTruncatedCarveIsDetected() throws {
        let tree = temp.appendingPathComponent("trunc-tree")
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        try "ro.build.version.release=4.4.2\n".write(to: tree.appendingPathComponent("build.prop"),
                                                     atomically: true, encoding: .utf8)
        let image = temp.appendingPathComponent("full.img")
        _ = try Ext4Builder().build(source: tree, destination: image, volumeName: "system")
        XCTAssertFalse(CarvedImage.isTruncated(image))

        let full = try Data(contentsOf: image)
        let cut = temp.appendingPathComponent("cut.img")
        try full.prefix(full.count / 3).write(to: cut)
        XCTAssertTrue(CarvedImage.isTruncated(cut))
    }

    /// A container that stops in the middle of its system partition is refused, not half imported.
    func testTruncatedContainerIsRefused() throws {
        let tree = temp.appendingPathComponent("cut-tree")
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        try "ro.build.version.release=4.4.2\n".write(to: tree.appendingPathComponent("build.prop"),
                                                     atomically: true, encoding: .utf8)
        let image = temp.appendingPathComponent("cut-system.img")
        _ = try Ext4Builder().build(source: tree, destination: image, volumeName: "system")

        var container = Data(count: 4096)
        container.replaceSubrange(0x5C..<0x60, with: [0x55, 0xAA, 0x5A, 0xA5])
        container.append(try Data(contentsOf: image))
        container = container.prefix(4096 + 10 << 20)

        let file = temp.appendingPathComponent("cut.app")
        try container.write(to: file)
        XCTAssertThrowsError(try CarvedImage.systemImage(from: file)) { error in
            guard case ImportError.corrupt(let reason) = error else {
                return XCTFail("unexpected error \(error)")
            }
            XCTAssertTrue(reason.contains("cut short"), reason)
        }
    }

    func testZipExtraction() throws {
        let base64 = "UEsDBBQAAAAIAE4+iV33VE+8bwAAAJwAAAARAAAAc3lzdGVtL2J1aWxkLnByb3BdjDsOwkAMBfvcJRagjdAWrgFR0OQC3thCK/YT2dmcn1AlohrpzdNohdBiYlhFLdYCKknIBB04uHT6r40/ePa/fdbKbVogKBVGo2ytvI8iV5aEt7F/+OE07KnI+HyNzt+P52luQCEiaZaN/Xql7gtQSwMEFAAAAAgATj6JXTRv/ysTAAAAEQAAAA0AAABzeXN0ZW0vYmluL3NoU1bUL64sLknN1U/KzNMvzuACAFBLAQIUAxQAAAAIAE4+iV33VE+8bwAAAJwAAAARAAAAAAAAAAAAAACAAQAAAABzeXN0ZW0vYnVpbGQucHJvcFBLAQIUAxQAAAAIAE4+iV00b/8rEwAAABEAAAANAAAAAAAAAAAAAACAAZ4AAABzeXN0ZW0vYmluL3NoUEsFBgAAAAACAAIAegAAANwAAAAAAA=="
        let zipURL = temp.appendingPathComponent("firmware.zip")
        try XCTUnwrap(Data(base64Encoded: base64)).write(to: zipURL)
        let archive = try XCTUnwrap(ZipArchive(url: zipURL))
        XCTAssertTrue(archive.entries.contains { $0.name == "system/build.prop" })
        let out = temp.appendingPathComponent("out")
        try archive.extractAll(to: out)
        let prop = try String(contentsOf: out.appendingPathComponent("system/build.prop"), encoding: .utf8)
        XCTAssertTrue(prop.contains("4.4.2"))
        let props = BuildProp.parse(try Data(contentsOf: out.appendingPathComponent("system/build.prop")))
        let info = BuildProp.info(from: props)
        XCTAssertEqual(info.release, "4.4.2")
        XCTAssertEqual(info.api, 19)
        XCTAssertEqual(info.model, "GT-I9505")
        XCTAssertEqual(info.skin, "TouchWiz")
    }

    func testTarParsing() throws {
        var tar = Data()
        func header(_ name: String, _ size: Int) -> Data {
            var block = Data(count: 512)
            block.replaceSubrange(0..<min(100, name.utf8.count), with: Array(name.utf8))
            let octal = String(format: "%011o", size)
            block.replaceSubrange(124..<135, with: Array(octal.utf8))
            block[156] = 0x30
            block.replaceSubrange(257..<262, with: Array("ustar".utf8))
            return block
        }
        let payload = Data("system".utf8)
        tar.append(header("system.img", payload.count))
        tar.append(payload)
        tar.append(Data(count: (512 - payload.count % 512) % 512))
        tar.append(Data(count: 1024))
        let url = temp.appendingPathComponent("firmware.tar")
        try tar.write(to: url)
        let archive = try XCTUnwrap(TarArchive(url: url))
        XCTAssertEqual(archive.entries.count, 1)
        XCTAssertEqual(archive.read(try XCTUnwrap(archive.entries.first)), payload)
    }

    func testSparseImageConversion() throws {
        var sparse = Data()
        func append32(_ value: UInt32) { sparse.append(le32(value)) }
        func append16(_ value: UInt16) { sparse.append(le16(value)) }
        append32(0xED26FF3A)
        append16(1); append16(0)
        append16(28); append16(12)
        append32(4096)
        append32(1)
        append32(1)
        append32(0)
        append16(0xCAC1); append16(0); append32(1); append32(12 + 4096)
        sparse.append(Data(repeating: 0xAB, count: 4096))
        let input = temp.appendingPathComponent("system.img.sparse")
        try sparse.write(to: input)
        let output = temp.appendingPathComponent("system.img")
        let written = try AndroidSparse.unsparse(input, to: output)
        XCTAssertEqual(written, 4096)
        let raw = try Data(contentsOf: output)
        XCTAssertEqual(raw.count, 4096)
        XCTAssertEqual(raw.first, 0xAB)
        XCTAssertTrue(AndroidSparse.isSparse(sparse))
    }

    func testBootImageParsing() throws {
        let pageSize = 2048
        let kernel = Data("KERNEL!!".utf8)
        let ramdisk = Data(repeating: 0x7A, count: 3000)
        var image = Data(count: pageSize)
        image.replaceSubrange(0..<8, with: Array("ANDROID!".utf8))
        image.replaceSubrange(8..<12, with: le32(UInt32(kernel.count)))
        image.replaceSubrange(16..<20, with: le32(UInt32(ramdisk.count)))
        image.replaceSubrange(36..<40, with: le32(UInt32(pageSize)))
        let cmdline = Array("console=x".utf8)
        image.replaceSubrange(64..<(64 + cmdline.count), with: cmdline)
        image.append(kernel)
        image.append(Data(count: pageSize - kernel.count))
        image.append(ramdisk)
        image.append(Data(count: pageSize - ramdisk.count % pageSize))
        let parsed = try XCTUnwrap(BootImage.parse(image))
        XCTAssertEqual(parsed.kernel, kernel)
        XCTAssertEqual(parsed.ramdisk.count, ramdisk.count)
        XCTAssertEqual(parsed.cmdline, "console=x")
    }

    func testTransferListRebuild() throws {
        let dat = temp.appendingPathComponent("system.new.dat")
        try Data(repeating: 0x5A, count: 8192).write(to: dat)
        let list = temp.appendingPathComponent("system.transfer.list")
        try "2\nnew 2\n".write(to: list, atomically: true, encoding: .utf8)
        let out = temp.appendingPathComponent("system.img")
        let written = try OtaPayload.rebuild(newDat: dat, transferList: list, output: out) { _ in }
        XCTAssertEqual(written.bytes, 8192)
        XCTAssertEqual(written.consumed, 8192)
        XCTAssertEqual(try Data(contentsOf: out).count, 8192)
    }
}

// MARK: - OTA payload and dynamic partitions

final class PayloadTests: XCTestCase {
    private var temp: URL!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("aemu-payload-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temp)
    }

    // Minimal protobuf writer: enough of the wire format to build an update_metadata manifest.
    private struct Proto {
        var bytes: [UInt8] = []
        mutating func varint(_ field: Int, _ value: UInt64) {
            bytes.append(UInt8(field << 3))
            var v = value
            while v >= 0x80 { bytes.append(UInt8(v & 0x7F) | 0x80); v >>= 7 }
            bytes.append(UInt8(v))
        }
        mutating func message(_ field: Int, _ body: [UInt8]) {
            bytes.append(UInt8((field << 3) | 2))
            var v = UInt64(body.count)
            while v >= 0x80 { bytes.append(UInt8(v & 0x7F) | 0x80); v >>= 7 }
            bytes.append(UInt8(v))
            bytes += body
        }
    }

    func testFullPayloadExtractsTheSystemPartition() throws {
        let blockSize = 4096
        var padded = Data("system-partition-contents".utf8)
        padded.append(contentsOf: [UInt8](repeating: 0, count: blockSize - padded.count))
        let payload = padded
        var extent = Proto()
        extent.varint(1, 0)                       // start block
        extent.varint(2, 1)                       // one block
        var operation = Proto()
        operation.varint(1, 0)                    // REPLACE
        operation.varint(2, 0)                    // data offset
        operation.varint(3, UInt64(payload.count))   // REPLACE stores the extent bytes
        operation.message(6, extent.bytes)
        var info = Proto()
        info.varint(1, UInt64(blockSize))
        var partition = Proto()
        partition.message(1, Array("system".utf8))
        partition.message(7, info.bytes)
        partition.message(8, operation.bytes)
        var manifest = Proto()
        manifest.varint(3, UInt64(blockSize))
        manifest.message(13, partition.bytes)

        var file = Data([0x43, 0x72, 0x41, 0x55])
        file.append(contentsOf: withUnsafeBytes(of: UInt64(2).bigEndian) { Array($0) })
        file.append(contentsOf: withUnsafeBytes(of: UInt64(manifest.bytes.count).bigEndian) { Array($0) })
        file.append(contentsOf: manifest.bytes)
        file.append(contentsOf: [0, 0, 0, 0])     // empty signature
        file.append(payload)

        let url = temp.appendingPathComponent("payload.bin")
        try file.write(to: url)

        let parsed = try PayloadFile(url: url)
        XCTAssertEqual(parsed.blockSize, blockSize)
        XCTAssertEqual(parsed.partitions.count, 1)
        let system = try XCTUnwrap(parsed.partitions.first)
        XCTAssertEqual(system.name, "system")
        XCTAssertTrue(parsed.problems(of: system).isEmpty)

        let output = temp.appendingPathComponent("system.img")
        try parsed.extract(system, to: output)
        let written = try Data(contentsOf: output)
        XCTAssertEqual(written.count, blockSize)
        XCTAssertEqual(Array(written.prefix(payload.count)), Array(payload))
    }

    func testIncrementalPayloadIsReported() throws {
        var operation = Proto()
        operation.varint(1, 4)                    // SOURCE_COPY
        var info = Proto()
        info.varint(1, 4096)
        var partition = Proto()
        partition.message(1, Array("system".utf8))
        partition.message(7, info.bytes)
        partition.message(8, operation.bytes)
        var manifest = Proto()
        manifest.varint(3, 4096)
        manifest.message(13, partition.bytes)

        var file = Data([0x43, 0x72, 0x41, 0x55])
        file.append(contentsOf: withUnsafeBytes(of: UInt64(2).bigEndian) { Array($0) })
        file.append(contentsOf: withUnsafeBytes(of: UInt64(manifest.bytes.count).bigEndian) { Array($0) })
        file.append(contentsOf: manifest.bytes)
        file.append(contentsOf: [0, 0, 0, 0])
        let url = temp.appendingPathComponent("incremental.bin")
        try file.write(to: url)

        let parsed = try PayloadFile(url: url)
        let system = try XCTUnwrap(parsed.partitions.first)
        XCTAssertTrue(parsed.problems(of: system).contains { $0.contains("incremental") })
        XCTAssertThrowsError(try parsed.extract(system, to: temp.appendingPathComponent("x.img")))
    }
}

final class SuperImageTests: XCTestCase {
    func testLogicalPartitionExtentsAreRead() throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("aemu-super-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }

        let blockSize = 4096
        var image = [UInt8](repeating: 0, count: blockSize * 40)
        func put(_ value: UInt32, _ offset: Int) {
            image[offset] = UInt8(value & 0xFF)
            image[offset + 1] = UInt8((value >> 8) & 0xFF)
            image[offset + 2] = UInt8((value >> 16) & 0xFF)
            image[offset + 3] = UInt8((value >> 24) & 0xFF)
        }
        // geometry at 4096: magic, struct size, checksum, max size, slot count, block size
        put(0x616C_4472, 4096)
        put(52, 4100)
        put(4096, 4136)
        put(2, 4140)
        put(UInt32(blockSize), 4144)

        // metadata header at 12288
        let header = 12288
        put(0x414C_5030, header)
        image[header + 4] = 10           // major
        put(256, header + 8)             // header size
        let tables = 4096
        put(UInt32(tables), header + 44)
        // descriptors: partitions at 256, extents after one partition entry
        put(256, header + 80)            // partitions offset (relative to header)
        put(1, header + 84)              // one partition
        put(52, header + 88)             // entry size
        put(256 + 52, header + 92)       // extents offset
        put(1, header + 96)
        put(24, header + 100)

        // partition entry at header + 256: name "system"
        let name = Array("system".utf8)
        for (index, byte) in name.enumerated() { image[header + 256 + index] = byte }
        put(0, header + 256 + 40)        // first extent index
        put(1, header + 256 + 44)        // extent count

        // extent entry: 8 sectors, linear at sector 100
        let extent = header + 256 + 52
        let sectors = UInt64(8)
        for index in 0..<8 { image[extent + index] = UInt8((sectors >> (8 * UInt64(index))) & 0xFF) }
        put(0, extent + 8)               // LINEAR
        let target = UInt64(100)
        for index in 0..<8 { image[extent + 12 + index] = UInt8((target >> (8 * UInt64(index))) & 0xFF) }

        // payload for the extent
        let data = [UInt8](repeating: 0xAB, count: 8 * 512)
        for (index, byte) in data.enumerated() { image[100 * 512 + index] = byte }

        let url = temp.appendingPathComponent("super.img")
        try Data(image).write(to: url)

        let parsed = try SuperImage(url: url)
        XCTAssertEqual(parsed.partitions.count, 1)
        let system = try XCTUnwrap(parsed.partitions.first)
        XCTAssertEqual(system.name, "system")
        XCTAssertEqual(system.size, 4096)
        let out = temp.appendingPathComponent("system.img")
        try parsed.extract(system, to: out)
        XCTAssertEqual(try Data(contentsOf: out).count, 4096)
    }
}

final class FirmwareReportTests: XCTestCase {
    func testSummaryAndBootability() {
        var report = FirmwareReport()
        report.container = "zip"
        report.filesystem = "ext4"
        report.androidVersion = "4.4.2"
        report.abi = "armeabi-v7a"
        report.entryCount = 120
        XCTAssertTrue(report.isBootable)
        XCTAssertEqual(report.summary, "zip · ext4 · Android 4.4.2 · armeabi-v7a · 120 files")
        report.failures.append("no init binary")
        XCTAssertFalse(report.isBootable)
    }

    func testFactoryRejectsGarbage() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("garbage-" + UUID().uuidString)
        try Data(repeating: 0x5A, count: 8192).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertNil(FileSystemFactory.open(url))
    }
}
