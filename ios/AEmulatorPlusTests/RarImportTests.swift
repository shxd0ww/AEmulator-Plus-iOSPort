import XCTest
@testable import AEmulatorPlus

/// Fixtures come from libarchive's own RAR test corpus (BSD-2-Clause), re-encoded as plain files.
final class RarImportTests: XCTestCase {
    private var work: URL!

    override func setUpWithError() throws {
        work = FileManager.default.temporaryDirectory.appendingPathComponent("aemu-rar-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: work)
    }

    private func fixture(_ name: String) throws -> URL {
        let bundle = Bundle(for: RarImportTests.self)
        guard let url = bundle.url(forResource: name, withExtension: nil) else {
            throw XCTSkip("fixture \(name) is missing")
        }
        return url
    }

    func testRar3ListsAndExtractsStoredMember() throws {
        let archive = try fixture("test_read_format_rar.rar")
        let entries = try RarArchive.entries(at: archive)
        XCTAssertEqual(entries.map(\.name), ["test.txt", "testdir/test.txt"])
        let out = work.appendingPathComponent("test.txt")
        try RarArchive.extract("test.txt", from: archive, to: out)
        XCTAssertEqual(try String(contentsOf: out, encoding: .utf8), "test text document\r\n")
    }

    func testRar5CompressedDecodes() throws {
        let archive = try fixture("test_read_format_rar5_compressed.rar")
        let entries = try RarArchive.entries(at: archive)
        XCTAssertFalse(entries.isEmpty)
        for entry in entries {
            let out = work.appendingPathComponent((entry.name as NSString).lastPathComponent)
            try RarArchive.extract(entry.name, from: archive, to: out)
            let written = try FileManager.default.attributesOfItem(atPath: out.path)[.size] as? NSNumber
            XCTAssertEqual(written?.int64Value, entry.size, "size mismatch for \(entry.name)")
        }
    }

    func testRar5StoredDecodes() throws {
        let archive = try fixture("test_read_format_rar5_stored.rar")
        let entries = try RarArchive.entries(at: archive)
        XCTAssertEqual(entries.count, 1)
        let entry = try XCTUnwrap(entries.first)
        let out = work.appendingPathComponent("stored")
        try RarArchive.extract(entry.name, from: archive, to: out)
        let data = try Data(contentsOf: out)
        XCTAssertEqual(Int64(data.count), entry.size)
        XCTAssertFalse(data.isEmpty)
    }

    func testRar5SolidAndMultiFileDecodes() throws {
        let archive = try fixture("test_read_format_rar5_multiple_files_solid.rar")
        let entries = try RarArchive.entries(at: archive)
        XCTAssertGreaterThan(entries.count, 1)
        for entry in entries {
            let out = work.appendingPathComponent((entry.name as NSString).lastPathComponent)
            try RarArchive.extract(entry.name, from: archive, to: out)
            let written = try FileManager.default.attributesOfItem(atPath: out.path)[.size] as? NSNumber
            XCTAssertEqual(written?.int64Value, entry.size, "solid member \(entry.name) came out short")
        }
    }

    func testRar3PpmdDecodes() throws {
        let archive = try fixture("test_read_format_rar_ppmd_lzss_conversion.rar")
        let entries = try RarArchive.entries(at: archive)
        let entry = try XCTUnwrap(entries.max(by: { $0.size < $1.size }))
        XCTAssertGreaterThan(entry.size, 100_000)
        let out = work.appendingPathComponent("ppmd")
        try RarArchive.extract(entry.name, from: archive, to: out)
        let written = try FileManager.default.attributesOfItem(atPath: out.path)[.size] as? NSNumber
        XCTAssertEqual(written?.int64Value, entry.size)
    }

    func testExtractSystemPicksSystemImage() throws {
        let archive = try fixture("test_read_format_rar5_multiple_files_solid.rar")
        XCTAssertThrowsError(try RarArchive.extractSystem(from: archive, to: work))
    }
}
