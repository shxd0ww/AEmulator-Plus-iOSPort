import XCTest
@testable import AEmulatorCore

final class SystemImageBuilderTests: XCTestCase {
    func testBuildsMountableExt2SuperblockAndFiles() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("system-image-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let big = Data(repeating: 0xAB, count: 6 * 1024 * 1024 + 17)
        let entries = [
            SystemImageEntry(path: "bin", mode: 0o040755, size: 0, isDirectory: true, isSymlink: false),
            SystemImageEntry(path: "bin/hello", mode: 0o100755, size: 5, isDirectory: false, isSymlink: false),
            SystemImageEntry(path: "etc/build.prop", mode: 0o100644, size: 7, isDirectory: false, isSymlink: false),
            SystemImageEntry(path: "big.bin", mode: 0o100644, size: big.count, isDirectory: false, isSymlink: false),
            SystemImageEntry(path: "link", mode: 0o120777, size: 10, isDirectory: false, isSymlink: true),
        ]
        let contents: [String: Data] = [
            "bin/hello": Data("hello".utf8),
            "etc/build.prop": Data("ro.x=1\n".utf8),
            "big.bin": big,
            "link": Data("/bin/hello".utf8),
        ]
        let imageURL = directory.appendingPathComponent("system.img")
        try SystemImageBuilder.build(entries: entries, read: { contents[$0.path] ?? Data() }, to: imageURL)

        let image = try Data(contentsOf: imageURL)
        XCTAssertGreaterThan(image.count, big.count)
        XCTAssertEqual(image[1024 + 56], 0x53)
        XCTAssertEqual(image[1024 + 57], 0xEF)
        let inodeCount = image.le32(1024)
        let blockCount = image.le32(1024 + 4)
        XCTAssertGreaterThan(inodeCount, 10)
        XCTAssertGreaterThan(blockCount, 10)
        XCTAssertEqual(image[1024 + 24], 2)
    }


    func testLargeDirectorySpillsAcrossBlocksWithoutCrashing() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("system-image-large-dir-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        var entries = [SystemImageEntry(path: "xbin", mode: 0o040755, size: 0, isDirectory: true, isSymlink: false)]
        for index in 0..<400 {
            entries.append(SystemImageEntry(
                path: String(format: "xbin/tool-%03d", index),
                mode: 0o100755, size: 0, isDirectory: false, isSymlink: false
            ))
        }
        let imageURL = directory.appendingPathComponent("system.img")
        try SystemImageBuilder.build(entries: entries, read: { _ in Data() }, to: imageURL)
        XCTAssertGreaterThan(try Data(contentsOf: imageURL).count, 0)
    }

    func testVendorInitIsExtractedFromBootRamdisk() throws {
        let ramdisk = CpioArchive.write([
            CpioEntry(name: "init", mode: 0o100755, data: Data("vendor-init".utf8)),
        ])
        XCTAssertEqual(try GenericBootRamdisk.vendorInit(inRamdisk: ramdisk), Data("vendor-init".utf8))
        XCTAssertNil(try GenericBootRamdisk.vendorInit(inRamdisk: CpioArchive.write([])))
    }

    func testGenericRamdiskContainsVendorInitAndUeventdSymlink() throws {
        let assets = BootRamdiskAssets(
            initBinary: Data("ours".utf8),
            initRC: "on boot\n",
            ueventdRC: "/dev/null 0666 root root\n",
            defaultProp: "ro.hardware=goldfish\n",
            goldfishRC: "on boot\n"
        )
        let data = GenericBootRamdisk.build(vendorInit: Data("vendor".utf8), assets: assets)
        let entries = try CpioArchive.parse(data)
        let byName = Dictionary(uniqueKeysWithValues: entries.map { ($0.name, $0) })
        XCTAssertEqual(byName["init"]?.data, Data("ours".utf8))
        XCTAssertEqual(byName["init-android"]?.data, Data("vendor".utf8))
        XCTAssertEqual(byName["sbin/ueventd"]?.mode, 0o120777)
        XCTAssertEqual(byName["sbin/ueventd"]?.data, Data("/init".utf8))
    }
}

private extension Data {
    func le32(_ offset: Int) -> UInt32 {
        guard offset + 4 <= count else { return 0 }
        return UInt32(self[offset])
            | (UInt32(self[offset + 1]) << 8)
            | (UInt32(self[offset + 2]) << 16)
            | (UInt32(self[offset + 3]) << 24)
    }
}
