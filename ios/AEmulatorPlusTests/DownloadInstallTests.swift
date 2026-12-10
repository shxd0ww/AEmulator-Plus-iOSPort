// End-to-end check of the catalog download and install path, run in CI with
// AEMULATOR_E2E_DOWNLOAD=1: it fetches a real ROM from the catalog over the network, verifies the
// bytes, runs the same FirmwareImporter the app runs, and asserts the machine directory really has
// a system image and a boot image on disk. Nothing here is simulated.
import XCTest
@testable import AEmulatorPlus

final class DownloadInstallTests: XCTestCase {
    /// Nexus S 2.3.6 factory image from the XDA catalog: a direct 105 MB download from dl.google.com,
    /// a nested factory zip and a sparse ext4 system image — small enough for CI, real enough to
    /// exercise every step of the pipeline.
    private let romId = "xda-10"

    func testDownloadExtractAndInstall() async throws {
        guard ProcessInfo.processInfo.environment["AEMULATOR_E2E_DOWNLOAD"] == "1" else {
            throw XCTSkip("set AEMULATOR_E2E_DOWNLOAD=1 to run the download test")
        }
        let catalog = await CatalogStore()
        await MainActor.run { catalog.load() }
        let found = await MainActor.run { catalog.rom(withId: romId) }
        let rom = try XCTUnwrap(found, "\(romId) is missing from the catalog")
        let resolution = try await LinkResolver.resolve(rom, allowWebView: false)
        XCTAssertFalse(LinkResolver.isForbidden(resolution.url))

        let work = FileManager.default.temporaryDirectory.appendingPathComponent("aemu-e2e-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let file = work.appendingPathComponent(rom.downloadName)

        // Real download: URLSession writes the bytes to disk, no progress is invented.
        let (temporary, response) = try await URLSession.shared.download(from: resolution.url)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, 200, "download failed with HTTP \(http.statusCode)")
        try FileManager.default.moveItem(at: temporary, to: file)
        let size = (try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0
        let expected = http.expectedContentLength
        if expected > 0 {
            XCTAssertEqual(size, expected, "the file on disk is not the size the server announced")
        }
        XCTAssertGreaterThan(size, 50 * 1024 * 1024, "the download is too small to be the ROM")
        let digest = try Hashing.sha256(of: file)
        print("downloaded \(file.lastPathComponent): \(size) bytes, sha256 \(digest)")

        // The same importer the app calls: unpack, find the partitions, build the machine directory.
        let importer = try FirmwareImporter()
        let machine = work.appendingPathComponent("machine")
        let result = try importer.import(url: file, vmDirectory: machine, settings: VmSettings()) { step, value in
            print("import: \(step) \(value.map { String(format: "%.0f%%", $0 * 100) } ?? "")")
        }

        let system = machine.appendingPathComponent("system.img")
        XCTAssertTrue(FileManager.default.fileExists(atPath: system.path), "no system.img was written")
        let systemSize = (try FileManager.default.attributesOfItem(atPath: system.path)[.size] as? NSNumber)?.int64Value ?? 0
        XCTAssertGreaterThan(systemSize, 10 * 1024 * 1024, "system.img is empty")

        let entries = try FileManager.default.contentsOfDirectory(atPath: machine.path).sorted()
        print("machine directory: \(entries.joined(separator: ", "))")
        XCTAssertTrue(entries.contains { $0.hasPrefix("boot") || $0.hasPrefix("kernel") },
                      "the boot image was not extracted")
        XCTAssertFalse(result.report.filesystem.isEmpty, "the report did not identify the filesystem")
        let checks = result.report.checks.map { "\($0.path)=\($0.present ? "yes" : "no")" }.joined(separator: " ")
        print("report: \(result.report.summary) failures=\(result.report.failures) warnings=\(result.warnings)")
        print("checks: \(checks)")
        XCTAssertEqual(result.report.filesystem, "ext4", "the system image was not recognised")
        XCTAssertFalse(result.report.androidVersion.isEmpty, "the Android version was not read from build.prop")
        XCTAssertTrue(result.report.isBootable, result.report.failures.joined(separator: "; "))
    }
}
