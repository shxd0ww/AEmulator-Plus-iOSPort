import Foundation
import XCTest
@testable import AEmulatorCore

final class GenericBootPipelineTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("generic-pipeline-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testRecoveryZipPacksUserlandAndExecutableModes() throws {
        let zip = directory.appendingPathComponent("rom.zip")
        try makeZip(at: zip, entries: [
            ("system/bin/init", Data("#!/system/bin/sh\n".utf8), 0o100755),
            ("system/build.prop", Data("ro.product.cpu.abi=armeabi-v7a\nro.hardware=thunderg\n".utf8), 0o100644),
            ("default.prop", Data("ro.hardware=msm7x30\nro.board.platform=msm7x30\n".utf8), 0o100644),
        ])
        let prepared = try GenericBootPipeline.prepare(
            romURL: zip, outputDirectory: directory.appendingPathComponent("out"),
            kernelURL: directory.appendingPathComponent("kernel"), assets: assets
        )
        XCTAssertEqual(prepared.format, .recoveryZip)
        XCTAssertEqual(prepared.hardware, "thunderg")
        XCTAssertTrue(prepared.cmdline.contains("ignore_loglevel"))
        XCTAssertTrue(prepared.cmdline.contains("loglevel=8"))
        XCTAssertTrue(prepared.cmdline.contains("printk.devkmsg=on"))
        XCTAssertFalse(prepared.cmdline.contains("quiet"))
        XCTAssertEqual(prepared.cmdline.split(separator: " ").last, "console=ttyAMA0")
        let image = try XCTUnwrap(prepared.systemImageURL)
        let data = try Data(contentsOf: image)
        XCTAssertEqual(data[1080], 0x53)
        XCTAssertEqual(data[1081], 0xEF)
        let initrd = try Data(contentsOf: prepared.initrdURL)
        XCTAssertTrue(String(decoding: initrd, as: UTF8.self).contains("default.prop"))
        XCTAssertTrue(String(decoding: initrd, as: UTF8.self).contains("ro.hardware=goldfish"))
    }

    func testSparseImageIsExpandedBeforeBoot() throws {
        let raw = rawExtImage()
        let sparse = sparseImage(raw: raw)
        let url = directory.appendingPathComponent("system.img")
        try sparse.write(to: url)
        let prepared = try GenericBootPipeline.prepare(
            romURL: url, outputDirectory: directory.appendingPathComponent("out"),
            kernelURL: directory.appendingPathComponent("kernel"), assets: assets
        )
        let image = try Data(contentsOf: XCTUnwrap(prepared.systemImageURL))
        XCTAssertEqual(image.count, raw.count)
        XCTAssertEqual(image[1080], 0x53)
        XCTAssertEqual(image[1081], 0xEF)
    }

    func testCarverFindsEmbeddedExt4AndZip() throws {
        var payload = Data(repeating: 0x11, count: 512)
        payload.append(Data(repeating: 0, count: 1080))
        payload.append(contentsOf: [0x53, 0xEF])
        let carved = try XCTUnwrap(FirmwareCarver.carve(data: payload, baseName: "firmware.sbf"))
        XCTAssertEqual(carved.kind, .ext4)
        XCTAssertEqual(carved.data[1080], 0x53)

        let zipPayload = Data([0x50, 0x4B, 0x03, 0x04]) + Data(repeating: 0, count: 64)
        XCTAssertEqual(FirmwareCarver.carve(data: zipPayload, baseName: "ruu.exe")?.kind, .zip)
    }

    func testEveryContainerWithAnExt4PayloadUsesTheSameExtractor() throws {
        let raw = rawExtImage()
        for ext in ["sbf", "nbh", "exe", "pac", "bin", "img"] {
            let url = directory.appendingPathComponent("firmware.\(ext)")
            var payload = Data(repeating: 0xA5, count: 1024)
            payload.append(raw)
            try payload.write(to: url)
            let prepared = try GenericBootPipeline.prepare(
                romURL: url, outputDirectory: directory.appendingPathComponent("out-\(ext)"),
                kernelURL: directory.appendingPathComponent("kernel"), assets: assets
            )
            XCTAssertNotNil(prepared.systemImageURL, ext)
        }
    }

    private var assets: BootRamdiskAssets {
        BootRamdiskAssets(
            initBinary: Data("init".utf8),
            initRC: "on early-init\n    start ueventd\n",
            ueventdRC: "/dev/null 0666 0 0\n",
            defaultProp: "ro.hardware=goldfish\nro.board.platform=goldfish\n",
            goldfishRC: ""
        )
    }

    private func rawExtImage() -> Data {
        var raw = Data(repeating: 0, count: 8192)
        raw[1080] = 0x53
        raw[1081] = 0xEF
        return raw
    }

    private func sparseImage(raw: Data) -> Data {
        let block = 4096
        var out = Data()
        out.appendLE32(0xED26_FF3A); out.appendLE16(1); out.appendLE16(0)
        out.appendLE16(28); out.appendLE16(12)
        out.appendLE32(UInt32(block)); out.appendLE32(UInt32(raw.count / block))
        out.appendLE32(1); out.appendLE32(0)
        out.appendLE16(0xCAC1); out.appendLE16(0)
        out.appendLE32(UInt32(raw.count / block)); out.appendLE32(UInt32(12 + raw.count))
        out.append(raw)
        return out
    }

    private func makeZip(at url: URL, entries: [(String, Data, UInt32)]) throws {
        var local = Data()
        var central = Data()
        for (name, payload, mode) in entries {
            let nameBytes = Array(name.utf8)
            let offset = UInt32(local.count)
            local.appendLE32(0x0403_4B50)
            local.appendLE16(20); local.appendLE16(0); local.appendLE16(0)
            local.appendLE16(0); local.appendLE16(0)
            local.appendLE32(0)
            local.appendLE32(UInt32(payload.count)); local.appendLE32(UInt32(payload.count))
            local.appendLE16(UInt16(nameBytes.count)); local.appendLE16(0)
            local.append(contentsOf: nameBytes); local.append(payload)

            central.appendLE32(0x0201_4B50)
            central.appendLE16(20); central.appendLE16(20)
            central.appendLE16(0); central.appendLE16(0)
            central.appendLE16(0); central.appendLE16(0)
            central.appendLE32(0)
            central.appendLE32(UInt32(payload.count)); central.appendLE32(UInt32(payload.count))
            central.appendLE16(UInt16(nameBytes.count)); central.appendLE16(0)
            central.appendLE16(0); central.appendLE16(0); central.appendLE16(0)
            central.appendLE32(mode << 16)
            central.appendLE32(offset)
            central.append(contentsOf: nameBytes)
        }
        var out = local
        let directoryOffset = UInt32(out.count)
        out.append(central)
        out.appendLE32(0x0605_4B50)
        out.appendLE16(0); out.appendLE16(0)
        out.appendLE16(UInt16(entries.count)); out.appendLE16(UInt16(entries.count))
        out.appendLE32(UInt32(central.count)); out.appendLE32(directoryOffset)
        out.appendLE16(0)
        try out.write(to: url)
    }
}

private extension Data {
    mutating func appendLE16(_ value: UInt16) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }

    mutating func appendLE32(_ value: UInt32) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}
