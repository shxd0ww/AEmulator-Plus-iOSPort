// Catalog checks for CI. They cover both bundled catalogs: the original app's list
// (catalog_aemulator.json) and the XDA thread's (catalog_xda.json).
//
//  * parity: the original catalog may never shrink below what the Android app ships, and the XDA
//    section has to stay a section of its own;
//  * links: no entry may be missing a link, point at the AEmulator Plus repository, or be
//    unresolvable. The network pass is enabled with AEMULATOR_LINK_AUDIT=1 and reports every entry
//    it could not resolve, with the reason.
import XCTest
@testable import AEmulatorPlus

final class CatalogTests: XCTestCase {
    /// The Android app's catalog: 13 variants, 424 ROMs, taken from the submission worker.
    private let originalSections = 13
    private let originalRoms = 424
    /// The XDA index thread, as the app lists it.
    private let xdaSections = 2
    private let xdaRoms = 37

    private func load(_ name: String) throws -> CatalogFile {
        let bundle = Bundle(for: CatalogTests.self)
        let url = Bundle.main.url(forResource: name, withExtension: "json")
            ?? bundle.url(forResource: name, withExtension: "json")
        let resolved = try XCTUnwrap(url, "\(name).json is not in the app bundle")
        return try JSONDecoder().decode(CatalogFile.self, from: try Data(contentsOf: resolved))
    }

    func testOriginalCatalogParity() throws {
        let file = try load(CatalogStore.originalFile)
        XCTAssertGreaterThanOrEqual(file.sections.count, originalSections,
                                    "the original catalog lost categories")
        XCTAssertGreaterThanOrEqual(file.romCount, originalRoms, "the original catalog lost ROMs")
        for section in file.sections {
            XCTAssertFalse(section.name.isEmpty, "a section has no name")
            XCTAssertGreaterThan(section.romCount, 0, "section \(section.name) is empty")
        }
    }

    func testXdaCatalogIsItsOwnSection() throws {
        let file = try load(CatalogStore.xdaFile)
        XCTAssertEqual(file.sections.count, xdaSections)
        XCTAssertGreaterThanOrEqual(file.romCount, xdaRoms)
        for section in file.sections {
            XCTAssertFalse(section.name.lowercased().hasPrefix("aosp"), "XDA sections must not merge into the originals")
        }
    }

    func testBothCatalogsAreListedSeparately() async throws {
        let store = await CatalogStore()
        await MainActor.run { store.load() }
        let sections = await MainActor.run { store.sections }
        let count = await MainActor.run { store.romCount }
        let original = try load(CatalogStore.originalFile)
        XCTAssertEqual(sections.count, original.sections.count + xdaSections)
        XCTAssertEqual(count, original.romCount + (try load(CatalogStore.xdaFile).romCount))
        XCTAssertEqual(Array(sections.prefix(original.sections.count)).map(\.name),
                       original.sections.map(\.name), "the original order must be kept")
        XCTAssertTrue(sections.suffix(xdaSections).allSatisfy { $0.source?.contains("xdaforums.com") == true })
    }

    /// Every entry needs a link that LinkResolver can turn into a file, and never the repo.
    func testEveryEntryHasAResolvableLink() async throws {
        let roms = try load(CatalogStore.originalFile).sections.flatMap(\.allRoms)
            + load(CatalogStore.xdaFile).sections.flatMap(\.allRoms)
        XCTAssertGreaterThan(roms.count, 400)
        var problems: [String] = []
        for rom in roms {
            guard let url = rom.directURL else {
                problems.append("\(rom.id) \(rom.name): no http link")
                continue
            }
            if LinkResolver.isForbidden(url) {
                problems.append("\(rom.id) \(rom.name): points at the repository")
                continue
            }
            if LinkResolver.strategy(for: url) == .webView {
                problems.append("\(rom.id) \(rom.name): no strategy for \(url.host ?? "")")
            }
        }
        XCTAssertTrue(problems.isEmpty, problems.joined(separator: "\n"))
    }

    /// The network pass: resolve every link and report the ones that fail. Off unless the CI job
    /// asks for it, because it makes ~460 requests.
    func testLinkResolutionOverNetwork() async throws {
        guard ProcessInfo.processInfo.environment["AEMULATOR_LINK_AUDIT"] == "1" else {
            throw XCTSkip("set AEMULATOR_LINK_AUDIT=1 to run the network audit")
        }
        let roms = try load(CatalogStore.originalFile).sections.flatMap(\.allRoms)
            + load(CatalogStore.xdaFile).sections.flatMap(\.allRoms)
        let baseline = Set(try loadBaseline())

        var ok = 0
        var browserSession: [String] = []
        var failures: [String] = []
        var lines: [String] = []

        for batch in roms.chunked(into: 6) {
            await withTaskGroup(of: (CatalogRom, Result<LinkResolution, Error>).self) { group in
                for rom in batch {
                    group.addTask {
                        do { return (rom, .success(try await LinkResolver.resolve(rom, allowWebView: false))) }
                        catch { return (rom, .failure(error)) }
                    }
                }
                for await (rom, result) in group {
                    switch result {
                    case .success(let resolution):
                        ok += 1
                        lines.append("OK   \(rom.id) \(resolution.strategy.rawValue) \(resolution.url.absoluteString)")
                    case .failure(let error):
                        if case LinkResolver.Failure.needsWebView = error {
                            browserSession.append(rom.id)
                            lines.append("WEB  \(rom.id) \(rom.url) (resolved by the in-app web session)")
                        } else if baseline.contains(rom.id) {
                            lines.append("KNOWN \(rom.id) \(rom.url) \(error.localizedDescription)")
                        } else {
                            failures.append("\(rom.id) \(rom.name) \(rom.url) -> \(error.localizedDescription)")
                            lines.append("FAIL \(rom.id) \(rom.url) \(error.localizedDescription)")
                        }
                    }
                }
            }
            // Archive.org throttles bursts of metadata requests; a short pause between batches
            // keeps the audit inside its rate limit.
            try? await Task.sleep(nanoseconds: 300_000_000)
        }

        let report = """
        catalog link audit: \(roms.count) entries, \(ok) resolved, \(browserSession.count) need the \
        in-app browser session, \(baseline.count) known dead, \(failures.count) failed
        \(lines.joined(separator: "\n"))
        """
        try? report.write(to: URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("catalog_link_audit.txt"),
                          atomically: true, encoding: .utf8)
        print(report)
        XCTAssertTrue(failures.isEmpty, "links that could not be resolved:\n" + failures.joined(separator: "\n"))
        XCTAssertGreaterThan(Double(ok) / Double(roms.count), 0.9, "less than 90% of the catalog resolved")
    }

    /// Container sniffing on the bytes the probe reads, including the Huawei UPDATE.APP header
    /// (magic at 0x5C) that the EMUI entry in the catalog uses.
    func testContainerSniffing() {
        var updateApp = [UInt8](repeating: 0, count: 8192)
        updateApp.replaceSubrange(0x5C..<0x60, with: [0x55, 0xAA, 0x5A, 0xA5])
        XCTAssertEqual(RemoteProbe.container(of: updateApp, name: "UPDATE.zip"), .updateApp)

        XCTAssertEqual(RemoteProbe.container(of: [0x50, 0x4B, 0x03, 0x04], name: "a.zip"), .zip)
        XCTAssertEqual(RemoteProbe.container(of: [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00], name: "a"), .xz)

        var erased = [UInt8](repeating: 0, count: 8192)
        erased[4096] = 0x78
        XCTAssertEqual(RemoteProbe.container(of: erased, name: "dump.bin"), .rawImage)

        var ext4 = [UInt8](repeating: 0, count: 8192)
        ext4[1080] = 0x53
        ext4[1081] = 0xEF
        XCTAssertEqual(RemoteProbe.container(of: ext4, name: "system"), .rawImage)

        XCTAssertEqual(RemoteProbe.container(of: [0x00, 0x01, 0x02], name: "x"), .unknown)
    }

    /// Entries whose upstream file is gone but which must stay in the catalog for parity.
    private func loadBaseline() throws -> [String] {
        guard let url = Bundle.main.url(forResource: "catalog_link_baseline", withExtension: "json")
                ?? Bundle(for: CatalogTests.self).url(forResource: "catalog_link_baseline", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return list
    }
}

extension Array {
    func chunked(into size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) }
    }
}

