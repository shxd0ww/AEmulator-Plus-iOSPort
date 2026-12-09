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
        print("DBG sb blockSize=\(reader.sb.blockSize) blocks=\(reader.sb.blocksCount) inodes=\(reader.sb.inodesCount) ipg=\(reader.sb.inodesPerGroup) isz=\(reader.sb.inodeSize) first=\(reader.sb.firstDataBlock)")
        let root = reader.inode(2)
        print("DBG inode2 count=\(root.count) mode=\(root.u16(at: 0)) size=\(root.u32(at: 4)) block0=\(root.u32(at: 0x28))")
        print("DBG list2=\(reader.list(2).map { $0.name })")
        let raw = reader.readBlock(68)
        print("DBG block68 count=\(raw.count) hex=\(raw.prefix(48).map { String(format: "%02x", $0) }.joined(separator: " "))")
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
        XCTAssertEqual(written, 8192)
        XCTAssertEqual(try Data(contentsOf: out).count, 8192)
    }
}
