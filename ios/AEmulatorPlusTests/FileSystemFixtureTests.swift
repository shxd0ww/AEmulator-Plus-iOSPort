// Real images, generated with mkfs.erofs and mksquashfs from a known tree, so the readers are
// checked against bytes they did not write themselves.
import XCTest
@testable import AEmulatorPlus

final class FileSystemFixtureTests: XCTestCase {
    private static let pattern = Data((0..<8).flatMap { _ in (0..<256).map { UInt8($0) } })

    private func fixture(_ name: String) throws -> URL {
        let bundle = Bundle(for: FileSystemFixtureTests.self)
        if let url = bundle.url(forResource: name, withExtension: nil) { return url }
        // SwiftPM and some Xcode configurations keep the file next to the test source.
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent(name)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path), "missing fixture \(name)")
        return source
    }

    private func check(_ name: String, kind: String) throws {
        let url = try fixture(name)
        let fs = try XCTUnwrap(FileSystemFactory.open(url), "\(name) was not recognised")
        XCTAssertEqual(fs.kind, kind)

        let nodes = try fs.list()
        let paths = Set(nodes.map { $0.path })
        XCTAssertEqual(nodes.count, 11, "\(name): \(paths.sorted())")
        for expected in ["hello.txt", "build.prop", "empty.txt", "link.txt", "dir/sub/pattern.bin",
                         "system/bin/init", "system/build.prop"] {
            XCTAssertTrue(paths.contains(expected), "\(name) missing \(expected)")
        }
        XCTAssertTrue(nodes.first { $0.path == "dir" }?.isDirectory ?? false)

        XCTAssertEqual(fs.read("hello.txt").map { String(decoding: $0, as: UTF8.self) }, "hello erofs\n")
        XCTAssertEqual(fs.read("build.prop").map { String(decoding: $0, as: UTF8.self) }, "name=value\n")
        XCTAssertEqual(fs.read("dir/sub/pattern.bin"), Self.pattern)
        XCTAssertEqual(fs.read("empty.txt")?.count, 0)
        XCTAssertEqual(fs.linkTarget(of: "link.txt"), "hello.txt")
    }

    func testErofs() throws { try check("plain.erofs", kind: "erofs") }
    func testSquashfsGzip() throws { try check("sq-gzip.sqfs", kind: "squashfs") }
    func testSquashfsXz() throws { try check("sq-xz.sqfs", kind: "squashfs") }
    func testSquashfsLz4() throws { try check("sq-lz4.sqfs", kind: "squashfs") }
    func testSquashfsLzo() throws { try check("sq-lzo.sqfs", kind: "squashfs") }

    /// extract() turns the symlink back into a link and writes real file contents.
    func testExtractRecreatesTheTree() throws {
        let url = try fixture("sq-gzip.sqfs")
        let fs = try XCTUnwrap(FileSystemFactory.open(url))
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("extract-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: out) }
        try fs.extract(to: out, progress: nil)

        let manager = FileManager.default
        XCTAssertEqual(try String(contentsOf: out.appendingPathComponent("hello.txt"), encoding: .utf8),
                       "hello erofs\n")
        XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent("dir/sub/pattern.bin")), Self.pattern)
        let link = out.appendingPathComponent("link.txt")
        XCTAssertEqual(try manager.destinationOfSymbolicLink(atPath: link.path), "hello.txt")
    }
}
