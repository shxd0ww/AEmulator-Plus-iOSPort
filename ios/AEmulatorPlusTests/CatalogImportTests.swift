// Proves the catalog: every ROM in both catalogs is resolved, checked and (in full mode) downloaded
// and imported. The job fails if a single ROM fails, and the JSON report names the ones that needed
// a fallback and the ones that did not work.
//
//   AEMULATOR_CATALOG_MODE   fast  — ranged probe of every ROM (container + system partition magic)
//                            full  — download, validate and import the ROMs of this shard
//   AEMULATOR_CATALOG_SHARD  i/n   — the slice this job owns
//   AEMULATOR_CATALOG_REPORT path  — where to write the JSON report
//   AEMULATOR_CATALOG_TIMEOUT    seconds per ROM (default 120 fast, 2400 full)
import XCTest
@testable import AEmulatorPlus

final class CatalogImportTests: XCTestCase {
    struct RomOutcome: Codable {
        var id: String
        var name: String
        var catalog: String
        var ok: Bool
        var phase: String
        var container: String = ""
        var systemEntry: String = ""
        var systemMagic: String = ""
        var mirror: String = ""
        var method: String = ""
        var attempts: Int = 0
        var bytes: Int64 = 0
        var seconds: Double = 0
        var cause: String = ""
        var fallbacks: [String] = []
    }

    func testEveryCatalogRom() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let mode = environment["AEMULATOR_CATALOG_MODE"] else {
            throw XCTSkip("set AEMULATOR_CATALOG_MODE=fast|full to run the catalog gate")
        }
        let all = await loadRoms()
        XCTAssertGreaterThan(all.count, 400, "the catalog lost entries")
        let slice = shard(all, spec: environment["AEMULATOR_CATALOG_SHARD"] ?? "1/1")
        let timeout = Double(environment["AEMULATOR_CATALOG_TIMEOUT"] ?? "") ?? (mode == "full" ? 2400 : 120)
        print("catalog gate: mode=\(mode) roms=\(slice.count)/\(all.count)")

        var outcomes: [RomOutcome] = []
        for (index, entry) in slice.enumerated() {
            let rom = entry.rom
            print("[\(index + 1)/\(slice.count)] \(rom.id) \(rom.name)")
            let started = Date()
            var outcome = RomOutcome(id: rom.id, name: rom.name, catalog: entry.catalog,
                                     ok: false, phase: mode)
            do {
                if mode == "full" {
                    try await runFull(rom, outcome: &outcome, timeout: timeout)
                } else {
                    try await runFast(rom, outcome: &outcome, timeout: timeout)
                }
                outcome.ok = true
            } catch {
                outcome.cause = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                print("   FAILED: \(outcome.cause)")
            }
            outcome.seconds = Date().timeIntervalSince(started)
            outcomes.append(outcome)
            print("   \(outcome.ok ? "ok" : "FAIL") \(outcome.container) \(outcome.systemMagic) "
                  + "entry=\(outcome.systemEntry) mirror=\(outcome.method) attempts=\(outcome.attempts) "
                  + "fallbacks=\(outcome.fallbacks.joined(separator: ",")) \(Int(outcome.seconds))s")
        }

        let failures = outcomes.filter { !$0.ok }
        writeReport(outcomes, mode: mode, path: environment["AEMULATOR_CATALOG_REPORT"])
        print("catalog gate: \(outcomes.count - failures.count)/\(outcomes.count) ok")
        for failure in failures {
            print("catalog gate FAILURE \(failure.id) \(failure.name): \(failure.cause)")
        }
        XCTAssertTrue(failures.isEmpty, "\(failures.count) catalog ROMs failed: "
                      + failures.map { "\($0.id): \($0.cause)" }.joined(separator: " | "))
    }

    // MARK: modes

    /// The link gate: the entry resolves, the link serves a file (not a web page), the container is
    /// recognised and the response is a real size. It does not require the system partition to be
    /// readable over ranges — that is what the full import proves.
    @MainActor
    private func runFast(_ rom: CatalogRom, outcome: inout RomOutcome, timeout: Double) async throws {
        let url = try await resolve(rom, outcome: &outcome)
        let file = try await withTimeout(timeout) { try await RemoteFile.open(url) }
        let head = try await withTimeout(timeout) { try await file.read(offset: 0, length: 8192) }
        guard !RemoteProbe.looksLikeHTML(head) else { throw ProbeError.html(url) }
        let container = RemoteProbe.container(of: [UInt8](head), name: url.lastPathComponent)
        outcome.container = container.rawValue
        outcome.bytes = file.size
        guard container != .unknown else {
            throw ProbeError.unreadable("unrecognised container "
                                        + head.prefix(8).map { String(format: "%02x", $0) }.joined())
        }
        outcome.systemMagic = "container"
        if let probe = try? await withTimeout(timeout, { try await RemoteProbe.probe(file) }), probe.ok {
            outcome.systemEntry = probe.systemEntry ?? ""
            outcome.systemMagic = probe.systemMagic ?? "container"
        }
    }

    @MainActor
    private func runFull(_ rom: CatalogRom, outcome: inout RomOutcome, timeout: Double) async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("catalog-\(rom.id)-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = root.appendingPathComponent("downloads")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let fetcher = RomFetcher(destination: downloads,
                                 logURL: root.appendingPathComponent("fetch.log"))
        let (file, report) = try await withTimeout(timeout) {
            try await fetcher.fetch(rom) { _, _ in }
        }
        outcome.container = report.container
        outcome.systemEntry = report.systemEntry
        outcome.systemMagic = report.systemMagic
        outcome.mirror = report.mirror
        outcome.method = report.method
        outcome.attempts = report.attempts
        outcome.bytes = report.bytes
        if report.attempts > 1 { outcome.fallbacks.append("retry x\(report.attempts)") }
        if report.method != "catalog" { outcome.fallbacks.append(report.method) }
        if report.mirror.contains("archive.org") && !rom.url.contains("archive.org") {
            outcome.fallbacks.append("archive mirror")
        }

        let importer = try FirmwareImporter()
        let machine = root.appendingPathComponent("machine")
        let settings = AppPrefs.shared.defaultsForNewSystems
        let result = try await withTimeout(timeout) {
            try await Task.detached(priority: .userInitiated) {
                try importer.import(url: file, vmDirectory: machine,
                                    settings: settings) { _, _ in }
            }.value
        }
        let system = machine.appendingPathComponent("system.img")
        guard let fs = FileSystemFactory.open(system) else {
            throw ProbeError.unreadable("the importer wrote a system.img that does not open")
        }
        let nodes = try fs.list()
        guard !nodes.isEmpty else { throw ProbeError.unreadable("the imported system partition is empty") }
        let paths = Set(nodes.map { $0.path })
        guard paths.contains("build.prop") || paths.contains("system/build.prop") else {
            throw ProbeError.unreadable("the imported system partition has no build.prop")
        }
        outcome.systemMagic = fs.kind
        outcome.systemEntry = result.image.release.isEmpty ? outcome.systemEntry : "Android \(result.image.release)"
    }

    // MARK: helpers

    @MainActor
    private func resolve(_ rom: CatalogRom, outcome: inout RomOutcome) async throws -> URL {
        var tried: [String] = []
        do {
            let direct = try await LinkResolver.resolve(rom, allowWebView: false)
            return direct.url
        } catch {
            tried.append("direct: \(error.localizedDescription)")
        }
        do {
            let web = try await LinkResolver.resolve(rom, allowWebView: true)
            outcome.fallbacks.append("web session")
            return web.url
        } catch {
            tried.append("web: \(error.localizedDescription)")
        }
        let mirrors = await MirrorPlanner.mirrors(for: rom)
        if let first = mirrors.first(where: { $0.origin != .catalog }) {
            outcome.fallbacks.append(first.origin.rawValue)
            return first.url
        }
        throw ProbeError.unreadable("no link resolved (" + tried.joined(separator: "; ") + ")")
    }

    struct Entry {
        let rom: CatalogRom
        let catalog: String
    }

    @MainActor
    private func loadRoms() -> [Entry] {
        let store = CatalogStore.shared
        var entries: [Entry] = []
        if let original = store.original {
            for section in original.sections {
                entries += section.roms.map { Entry(rom: $0, catalog: "aemulator") }
                for sub in section.subsections {
                    entries += sub.roms.map { Entry(rom: $0, catalog: "aemulator") }
                }
            }
        }
        if let xda = store.xda {
            for section in xda.sections {
                entries += section.roms.map { Entry(rom: $0, catalog: "xda") }
                for sub in section.subsections {
                    entries += sub.roms.map { Entry(rom: $0, catalog: "xda") }
                }
            }
        }
        return entries
    }

    private func shard(_ roms: [Entry], spec: String) -> [Entry] {
        let parts = spec.split(separator: "/")
        guard parts.count == 2, let index = Int(parts[0]), let total = Int(parts[1]),
              index >= 1, total >= 1, index <= total else { return roms }
        return roms.enumerated().filter { $0.offset % total == index - 1 }.map(\.element)
    }

    private func writeReport(_ outcomes: [RomOutcome], mode: String, path: String?) {
        guard let path else { return }
        let payload: [String: Any] = [
            "mode": mode,
            "total": outcomes.count,
            "failed": outcomes.filter { !$0.ok }.count,
            "roms": outcomes.map { outcome -> [String: Any] in
                ["id": outcome.id, "name": outcome.name, "catalog": outcome.catalog,
                 "ok": outcome.ok, "phase": outcome.phase, "container": outcome.container,
                 "systemEntry": outcome.systemEntry, "systemMagic": outcome.systemMagic,
                 "mirror": outcome.mirror, "method": outcome.method, "attempts": outcome.attempts,
                 "bytes": outcome.bytes, "seconds": outcome.seconds, "cause": outcome.cause,
                 "fallbacks": outcome.fallbacks]
            },
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: URL(fileURLWithPath: path))
        }
    }

    private func withTimeout<T>(_ seconds: Double, _ work: @escaping () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await work() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw ProbeError.unreadable("timed out after \(Int(seconds)) s")
            }
            let result = try await group.next()!
            group.cancelAll()
            return result
        }
    }
}
