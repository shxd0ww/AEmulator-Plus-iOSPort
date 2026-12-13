import XCTest
@testable import AEmulatorPlus

/// The two failures the catalog hit on iOS: a transfer reported as "cancelled" and an import that
/// found no system partition. These pin the causes.
final class DetectionTests: XCTestCase {
    private var temp: URL!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("aemu-detect-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temp)
    }

    // MARK: content probe

    func testImageFormatsRecogniseHeaders() {
        var ext4 = Data(count: 4096)
        ext4[1080] = 0x53; ext4[1081] = 0xEF
        XCTAssertEqual(ImageFormats.kind(of: ext4), .ext4)

        var erofs = Data(count: 4096)
        erofs[1024] = 0xE2; erofs[1025] = 0xE1; erofs[1026] = 0xF5; erofs[1027] = 0xE0
        XCTAssertEqual(ImageFormats.kind(of: erofs), .erofs)

        var f2fs = Data(count: 4096)
        f2fs[1024] = 0x10; f2fs[1025] = 0x20; f2fs[1026] = 0xF5; f2fs[1027] = 0xF2
        XCTAssertEqual(ImageFormats.kind(of: f2fs), .f2fs)

        XCTAssertEqual(ImageFormats.kind(of: Data("hsqs".utf8)), .squashfs)
        XCTAssertEqual(ImageFormats.kind(of: Data([0x1F, 0x8B, 0x08])), .gzip)
        XCTAssertEqual(ImageFormats.kind(of: Data([0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00])), .xz)
        XCTAssertEqual(ImageFormats.kind(of: Data([0x04, 0x22, 0x4D, 0x18])), .lz4)
        XCTAssertEqual(ImageFormats.kind(of: Data([0x50, 0x4B, 0x03, 0x04])), .zip)
        // The sparse magic is 0xED26FF3A, stored little-endian.
        XCTAssertEqual(ImageFormats.kind(of: Data([0x3A, 0xFF, 0x26, 0xED])), .sparse)
    }

    // MARK: import

    private func makeSystemTree(_ root: URL) throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("app"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("framework"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("bin"), withIntermediateDirectories: true)
        try "ro.build.version.release=4.4.2\nro.build.version.sdk=19\nro.product.model=GT-I9505\n"
            .write(to: root.appendingPathComponent("build.prop"), atomically: true, encoding: .utf8)
        try "sh".write(to: root.appendingPathComponent("bin/sh"), atomically: true, encoding: .utf8)
        try "jar".write(to: root.appendingPathComponent("framework/framework.jar"), atomically: true, encoding: .utf8)
    }

    private func systemImage() throws -> URL {
        let tree = temp.appendingPathComponent("tree-\(UUID().uuidString.prefix(4))")
        try makeSystemTree(tree)
        let image = temp.appendingPathComponent("system-\(UUID().uuidString.prefix(4)).img")
        _ = try Ext4Builder().build(source: tree, destination: image, volumeName: "system")
        return image
    }

    /// A Huawei UPDATE.APP: a signed header at 0x5C, no name table, and the system partition as a
    /// plain ext4 image in the stream. The importer carves it the way it carves a proprietary dump.
    func testHuaweiUpdateAppImports() throws {
        let image = try Data(contentsOf: try systemImage())
        var app = Data(repeating: 0, count: 0x360)
        app.replaceSubrange(0x5C..<0x60, with: Data([0x55, 0xAA, 0x5A, 0xA5]))
        app.append(Data("HW8916\0\0".utf8))
        // 120 bytes of payload markers, so the partition starts at an offset that is not a
        // multiple of 512: sections inside an UPDATE.APP are packed, not sector aligned.
        app.append(Data(repeating: 0x78, count: 120))
        app.append(image)
        let romURL = temp.appendingPathComponent("UPDATE.zip")
        try app.write(to: romURL)

        let importer = try FirmwareImporter()
        let machine = temp.appendingPathComponent("machine")
        let result = try importer.import(url: romURL, vmDirectory: machine,
                                         settings: AppPrefs.shared.defaultsForNewSystems) { _, _ in }
        XCTAssertEqual(result.image.release, "4.4.2")
        let reader = try XCTUnwrap(Ext4Reader(url: machine.appendingPathComponent("system.img")))
        XCTAssertNotNil(reader.readFile(path: "/build.prop"))
    }

    /// A ROM zip whose system tree sits two archives deep — the shape the old scan stopped at.
    func testNestedZipWithSystemTreeImports() throws {
        let tree = temp.appendingPathComponent("tree")
        try makeSystemTree(tree)
        var inner = ZipBuilder()
        inner.add("system/build.prop", try Data(contentsOf: tree.appendingPathComponent("build.prop")))
        inner.add("system/bin/sh", Data("sh".utf8))
        inner.add("system/framework/framework.jar", Data("jar".utf8))
        let innerURL = temp.appendingPathComponent("inner.zip")
        try inner.finish().write(to: innerURL)

        var outer = ZipBuilder()
        outer.add("firmware/readme.txt", Data("x".utf8))
        outer.add("firmware/rom.zip", try Data(contentsOf: innerURL))
        let romURL = temp.appendingPathComponent("nested.zip")
        try outer.finish().write(to: romURL)

        let importer = try FirmwareImporter()
        let machine = temp.appendingPathComponent("machine")
        let result = try importer.import(url: romURL, vmDirectory: machine,
                                         settings: AppPrefs.shared.defaultsForNewSystems) { _, _ in }
        XCTAssertEqual(result.image.release, "4.4.2")
        let reader = try XCTUnwrap(Ext4Reader(url: machine.appendingPathComponent("system.img")))
        XCTAssertNotNil(reader.readFile(path: "/system/build.prop") ?? reader.readFile(path: "/build.prop"))
    }

    /// system.img split into `.0`/`.1` chunks, as the Odin and fastboot packages ship it.
    func testSparseChunkSetImports() throws {
        let image = try systemImage()
        let data = try Data(contentsOf: image)
        let half = data.count / 2
        var zip = ZipBuilder()
        zip.add("system.img.0", data.prefix(half))
        zip.add("system.img.1", data.suffix(from: half))
        let romURL = temp.appendingPathComponent("chunks.zip")
        try zip.finish().write(to: romURL)

        let importer = try FirmwareImporter()
        let machine = temp.appendingPathComponent("machine")
        _ = try importer.import(url: romURL, vmDirectory: machine,
                                settings: AppPrefs.shared.defaultsForNewSystems) { _, _ in }
        let reader = try XCTUnwrap(Ext4Reader(url: machine.appendingPathComponent("system.img")))
        XCTAssertNotNil(reader.readFile(path: "/build.prop"))
    }

    /// A `system.new.dat` plus its transfer list, the OTA update.zip shape.
    func testOtaDatAndTransferListImports() throws {
        let image = try systemImage()
        let data = try Data(contentsOf: image)
        let blocks = (data.count + 4095) / 4096
        var zip = ZipBuilder()
        zip.add("system.new.dat", data)
        zip.add("system.transfer.list", Data("2\n\(blocks)\nnew \(blocks)\n".utf8))
        let romURL = temp.appendingPathComponent("ota.zip")
        try zip.finish().write(to: romURL)

        let importer = try FirmwareImporter()
        let machine = temp.appendingPathComponent("machine")
        _ = try importer.import(url: romURL, vmDirectory: machine,
                                settings: AppPrefs.shared.defaultsForNewSystems) { _, _ in }
        let reader = try XCTUnwrap(Ext4Reader(url: machine.appendingPathComponent("system.img")))
        XCTAssertNotNil(reader.readFile(path: "/build.prop"))
    }

    /// The error for a file nothing recognises names what the file is, not a generic sentence.
    func testUnknownFileErrorNamesTheFormat() throws {
        let url = temp.appendingPathComponent("mystery.bin")
        try Data([0xDE, 0xAD, 0xBE, 0xEF] + Array(repeating: 0, count: 8192)).write(to: url)
        let importer = try FirmwareImporter()
        XCTAssertThrowsError(try importer.import(url: url,
                                                  vmDirectory: temp.appendingPathComponent("m"),
                                                  settings: AppPrefs.shared.defaultsForNewSystems) { _, _ in }) { error in
            let text = (error as? LocalizedError)?.errorDescription ?? "\(error)"
            XCTAssertTrue(text.contains("de ad be ef") || text.contains(".bin"), text)
            XCTAssertFalse(text.contains("no system partition found in the archive"), text)
        }
    }

    // MARK: transfer errors

    func testTransferErrorsNameTheCause() {
        let url = URL(string: "https://example.com/rom.zip")!
        XCTAssertTrue(TransferError.http(403, url).localizedDescription.contains("403"))
        XCTAssertTrue(TransferError.page(url, "text/html").localizedDescription.contains("web page"))
        XCTAssertFalse(TransferError.cancelled(url).localizedDescription.contains("cancelled"))
        XCTAssertTrue(TransferError.cancelled(url).isRecoverable)
        XCTAssertFalse(TransferError.page(url, "text/html").isRecoverable)
        XCTAssertTrue(TransferError.http(503, url).isRecoverable)
    }
}

/// A store-only ZIP writer, enough to build a firmware fixture.
private struct ZipBuilder {
    private var body = Data()
    private var central = Data()
    private var count: UInt16 = 0

    mutating func add(_ name: String, _ data: Data) {
        let offset = UInt32(body.count)
        let crc = ZipBuilder.crc32(data)
        body.append(contentsOf: [0x50, 0x4B, 0x03, 0x04])
        body.append(ZipBuilder.le16(20)); body.append(ZipBuilder.le16(0)); body.append(ZipBuilder.le16(0))
        body.append(ZipBuilder.le16(0)); body.append(ZipBuilder.le16(0))
        body.append(ZipBuilder.le32(crc))
        body.append(ZipBuilder.le32(UInt32(data.count)))
        body.append(ZipBuilder.le32(UInt32(data.count)))
        body.append(ZipBuilder.le16(UInt16(name.utf8.count)))
        body.append(ZipBuilder.le16(0))
        body.append(Data(name.utf8))
        body.append(data)

        central.append(contentsOf: [0x50, 0x4B, 0x01, 0x02])
        central.append(ZipBuilder.le16(20)); central.append(ZipBuilder.le16(20))
        central.append(ZipBuilder.le16(0)); central.append(ZipBuilder.le16(0))
        central.append(ZipBuilder.le16(0)); central.append(ZipBuilder.le16(0))
        central.append(ZipBuilder.le32(crc))
        central.append(ZipBuilder.le32(UInt32(data.count)))
        central.append(ZipBuilder.le32(UInt32(data.count)))
        central.append(ZipBuilder.le16(UInt16(name.utf8.count)))
        central.append(ZipBuilder.le16(0)); central.append(ZipBuilder.le16(0))
        central.append(ZipBuilder.le16(0)); central.append(ZipBuilder.le16(0))
        central.append(ZipBuilder.le32(0))
        central.append(ZipBuilder.le32(offset))
        central.append(Data(name.utf8))
        count += 1
    }

    func finish() -> Data {
        var out = body
        let centralOffset = UInt32(out.count)
        out.append(central)
        out.append(contentsOf: [0x50, 0x4B, 0x05, 0x06])
        out.append(ZipBuilder.le16(0)); out.append(ZipBuilder.le16(0))
        out.append(ZipBuilder.le16(count)); out.append(ZipBuilder.le16(count))
        out.append(ZipBuilder.le32(UInt32(central.count)))
        out.append(ZipBuilder.le32(centralOffset))
        out.append(ZipBuilder.le16(0))
        return out
    }

    static func le16(_ value: UInt16) -> Data {
        Data([UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF)])
    }

    static func le32(_ value: UInt32) -> Data {
        Data([UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF),
              UInt8((value >> 16) & 0xFF), UInt8((value >> 24) & 0xFF)])
    }

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc & 1) == 1 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1
            }
        }
        return crc ^ 0xFFFF_FFFF
    }
}
