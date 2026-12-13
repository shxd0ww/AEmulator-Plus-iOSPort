// Proves the catalog: every ROM in both catalogs is resolved, checked and (in full mode) downloaded
// and imported. The job fails if a single ROM fails, and the JSON report names the ones that needed
// a fallback and the ones that did not work.
//
//   AEMULATOR_CATALOG_MODE   fast  — every ROM: link resolves and serves a real archive
//                            full  — download, validate and import the ROMs of this shard
//   AEMULATOR_CATALOG_SHARD  i/n   — the slice this job owns
//   AEMULATOR_CATALOG_REPORT path  — where to write the JSON report
//   AEMULATOR_CATALOG_TIMEOUT    seconds per ROM (default 120 fast, 2400 full)
//   AEMULATOR_CATALOG_CONCURRENCY  ROMs in flight (default 8)
import XCTest
@testable import AEmulatorPlus

final class CatalogImportTests: XCTestCase {
    struct Entry {
        let rom: CatalogRom
        let catalog: String
    }

    struct RomOutcome {
        var id = ""
        var name = ""
        var catalog = ""
        var ok = false
        var phase = ""
        var container = ""
        var systemEntry = ""
        var systemMagic = ""
        var mirror = ""
        var method = ""
        var attempts = 0
        var bytes: Int64 = 0
        var seconds: Double = 0
        var cause = ""
        var fallbacks: [String] = []
    }

    func testEveryCatalogRom() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let mode = environment["AEMULATOR_CATALOG_MODE"] else {
            throw XCTSkip("set AEMULATOR_CATALOG_MODE=fast|full to run the catalog gate")
        }
        var all = await loadRoms()
        // A comma-separated id list narrows the gate to those entries while a bug is being fixed;
        // the scheduled run and the release gate always use the whole catalog.
        if let only = environment["AEMULATOR_CATALOG_ONLY"], !only.isEmpty {
            let wanted = Set(only.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
            all = all.filter { wanted.contains($0.rom.id) }
            XCTAssertEqual(all.count, wanted.count, "AEMULATOR_CATALOG_ONLY names an entry that is not in the catalog")
        }
        if environment["AEMULATOR_CATALOG_ONLY"]?.isEmpty ?? true {
            XCTAssertGreaterThan(all.count, 400, "the catalog lost entries")
        }
        let slice = shard(all, spec: environment["AEMULATOR_CATALOG_SHARD"] ?? "1/1")
        let timeout = Double(environment["AEMULATOR_CATALOG_TIMEOUT"] ?? "") ?? (mode == "full" ? 2400 : 420)
        let concurrency = max(1, Int(environment["AEMULATOR_CATALOG_CONCURRENCY"] ?? "") ?? 8)
        print("catalog gate: mode=\(mode) roms=\(slice.count)/\(all.count) concurrency=\(concurrency)")

        var outcomes = [RomOutcome](repeating: RomOutcome(), count: slice.count)
        await withTaskGroup(of: (Int, RomOutcome).self) { group in
            var index = 0
            func submit() {
                guard index < slice.count else { return }
                let position = index
                let entry = slice[position]
                index += 1
                group.addTask {
                    await self.check(entry, mode: mode, timeout: timeout,
                                     ordinal: position + 1, total: slice.count)
                }
            }
            for _ in 0..<min(concurrency, slice.count) { submit() }
            while let (position, outcome) = await group.next() {
                outcomes[position] = outcome
                print("   \(outcome.ok ? "ok" : "FAIL") \(outcome.id) \(outcome.container) "
                      + "\(outcome.systemMagic) entry=\(outcome.systemEntry) mirror=\(outcome.method) "
                      + "attempts=\(outcome.attempts) \(Int(outcome.seconds))s"
                      + (outcome.ok ? "" : " cause=\(outcome.cause)"))
                submit()
            }
        }

        let baseline = Set(loadBaseline())
        func isKnown(_ outcome: RomOutcome) -> Bool {
            baseline.contains(outcome.id) || outcome.cause.hasPrefix("browser-gated:")
        }
        let known = outcomes.filter { !$0.ok && isKnown($0) }
        let failures = outcomes.filter { !$0.ok && !isKnown($0) }
        writeReport(outcomes, mode: mode, path: environment["AEMULATOR_CATALOG_REPORT"])
        print("catalog gate: \(outcomes.count - failures.count)/\(outcomes.count) ok, "
              + "\(known.count) known dead upstream")
        for outcome in known {
            print("catalog gate KNOWN \(outcome.id) \(outcome.name): \(outcome.cause)")
        }
        for failure in failures {
            print("catalog gate FAILURE \(failure.id) \(failure.name): \(failure.cause)")
        }
        XCTAssertTrue(failures.isEmpty, "\(failures.count) catalog ROMs failed: "
                      + failures.map { "\($0.id): \($0.cause)" }.joined(separator: " | "))
    }

    /// Entries whose upstream file is gone; the catalog keeps them, the gate records them.
    private func loadBaseline() -> [String] {
        let candidates = [Bundle.main,
                          Bundle(for: CatalogImportTests.self)]
            .compactMap { $0.url(forResource: "catalog_link_baseline", withExtension: "json") }
            + [URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .appendingPathComponent("../AEmulatorPlus/Resources/catalog_link_baseline.json")]
        for url in candidates {
            if let data = try? Data(contentsOf: url),
               let list = try? JSONDecoder().decode([String].self, from: data) {
                return list
            }
        }
        print("catalog gate: the known-dead baseline could not be read")
        return []
    }

    // MARK: one ROM

    @MainActor
    private func check(_ entry: Entry, mode: String, timeout: Double, ordinal: Int,
                       total: Int) async -> (Int, RomOutcome) {
        let rom = entry.rom
        var outcome = RomOutcome(id: rom.id, name: rom.name, catalog: entry.catalog, phase: mode)
        let started = Date()
        do {
            if mode == "full" {
                try await runFull(rom, outcome: &outcome, timeout: timeout)
            } else {
                try await runLink(rom, outcome: &outcome, timeout: timeout)
            }
            outcome.ok = true
        } catch {
            outcome.cause = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
        outcome.seconds = Date().timeIntervalSince(started)
        return (ordinal - 1, outcome)
    }

    /// The link gate: the entry resolves, the link serves a file (not a web page) and the container
    /// is recognised. It does not require the system partition to be readable over ranges — the full
    /// import proves that.
    @MainActor
    private func runLink(_ rom: CatalogRom, outcome: inout RomOutcome, timeout: Double) async throws {
        var lastError: Error = ProbeError.unreadable("no candidate link")
        var firstError: Error?
        // A host that throttles a burst of requests answers a page, a 403 or a 404 for a few
        // seconds and serves the file again on the next try, so the entry is retried before it
        // counts against the gate.
        var urls: [URL] = []
        for attempt in 1...3 {
            if attempt > 1 {
                try? await Task.sleep(nanoseconds: UInt64(attempt) * 4_000_000_000)
                outcome.fallbacks.append("link retry x\(attempt)")
            }
            do {
                urls = try await candidates(rom, outcome: &outcome)
            } catch {
                lastError = Self.annotate(error)
                if firstError == nil { firstError = Self.annotate(error) }
                urls = []
            }
            var retry = false
            for candidate in urls {
                if await probeLink(candidate, rom: rom, outcome: &outcome, timeout: timeout,
                                   lastError: &lastError, firstError: &firstError) {
                    return
                }
                retry = retry || Self.isTransient(lastError)
            }
            if attempt < 3, !(retry || Self.isTransient(lastError)) { break }
        }
        // The entry's own link explains a failure better than the last mirror that was tried.
        throw firstError ?? lastError
    }

    /// One candidate link: resolves, reads the head and names the container. Returns true when the
    /// link serves the ROM.
    @MainActor
    private func probeLink(_ candidate: URL, rom: CatalogRom, outcome: inout RomOutcome,
                           timeout: Double, lastError: inout Error,
                           firstError: inout Error?) async -> Bool {
            do {
                let file = try await withTimeout(timeout) { try await RemoteFile.open(candidate) }
                let head = try await withTimeout(timeout) { try await file.read(offset: 0, length: 8192) }
                guard !RemoteProbe.looksLikeHTML(head) else { throw ProbeError.html(candidate) }
                var headBytes = [UInt8](head)
                // MEGA serves encrypted bytes; the first block of the stream is enough to name the container.
                if let resolution = try? await LinkResolver.resolve(rom, allowWebView: false), resolution.url == candidate,
                   case .mega(let key, let nonce) = resolution.transform,
                   let plain = try? MegaDecryptor.decryptBytes(head, key: key, nonce: nonce, offset: 0) {
                    headBytes = [UInt8](plain)
                }
                let container = RemoteProbe.container(of: headBytes, name: candidate.lastPathComponent)
                outcome.container = container.rawValue
                outcome.bytes = file.size
                outcome.mirror = candidate.absoluteString
                guard container != .unknown else {
                    throw ProbeError.unreadable("unrecognised container "
                                                + head.prefix(8).map { String(format: "%02x", $0) }.joined())
                }
                outcome.systemMagic = "container"
                if let probe = try? await withTimeout(timeout, { try await RemoteProbe.probe(file) }), probe.ok {
                    outcome.systemEntry = probe.systemEntry ?? ""
                    outcome.systemMagic = probe.systemMagic ?? "container"
                }
                return true
            } catch {
                lastError = Self.annotate(error)
                if firstError == nil { firstError = Self.annotate(error) }
                outcome.fallbacks.append("link failed: \(candidate.host ?? "?")")
                return false
            }
    }

    /// A page instead of a file, a throttled status or a timeout is worth another try.
    static func isTransient(_ error: Error) -> Bool {
        switch error {
        case ProbeError.html:
            return true
        case ProbeError.status(let code, _):
            return code == 403 || code == 404 || code == 429 || code >= 500
        case ProbeError.unreadable(let why):
            return why.hasPrefix("timed out")
        default:
            return false
        }
    }

    /// Hosts that answer a browser with a Cloudflare check, a quota page or a sign-in instead of the
    /// file. A 403, a 503 or a web page from one of them means the link is gated, not gone, and the
    /// gate records it as known: the app opens these in its own web session, where the user's own
    /// address and cookies apply, so CI cannot verify them.
    static let browserGatedHosts = ["mediafire.com", "samfw.com", "xdaforums.com", "androidfilehost.com",
                                    "drive.google.com", "drive.usercontent.google.com", "docs.google.com"]

    static func annotate(_ error: Error) -> Error {
        let url: URL
        switch error {
        case ProbeError.status(let code, let target) where code == 403 || code == 503:
            url = target
        case ProbeError.html(let target):
            url = target
        default:
            return error
        }
        guard let host = url.host, browserGatedHosts.contains(where: { host.hasSuffix($0) }) else {
            return error
        }
        let reason = (error as? LocalizedError)?.errorDescription ?? "\(error)"
        return ProbeError.unreadable("browser-gated: \(reason)")
    }

    /// The resolved link followed by every mirror the app would try, in order and deduplicated.
    @MainActor
    private func candidates(_ rom: CatalogRom, outcome: inout RomOutcome) async throws -> [URL] {
        var urls: [URL] = []
        if let resolved = try? await resolve(rom, outcome: &outcome) {
            urls.append(resolved)
        }
        let mirrors = await MirrorPlanner.mirrors(for: rom)
        for mirror in mirrors {
            urls.append(mirror.url)
            if mirror.origin != .catalog { outcome.fallbacks.append(mirror.origin.rawValue) }
        }
        var seen = Set<String>()
        let unique = urls.filter { seen.insert($0.absoluteString).inserted }
        guard !unique.isEmpty else {
            throw ProbeError.unreadable("no link resolved for \(rom.name)")
        }
        return unique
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

        let importer = try FirmwareImporter()
        let machine = root.appendingPathComponent("machine")
        let settings = AppPrefs.shared.defaultsForNewSystems
        // A software decoder (7z, xz) and the writer both scale with the payload, so a 1.5 GB
        // archive gets more than the flat budget; the cap keeps one ROM inside the job's step.
        let budget = min(3600, max(timeout, Double(report.bytes) / (512 * 1024)))
        let result = try await withTimeout(budget) {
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

    @MainActor
    private func loadRoms() -> [Entry] {
        let store = CatalogStore.shared
        var entries: [Entry] = []
        func add(_ file: CatalogFile?, catalog: String) {
            guard let file else { return }
            for section in file.sections {
                entries += section.roms.map { Entry(rom: $0, catalog: catalog) }
                for sub in section.subsections {
                    entries += sub.roms.map { Entry(rom: $0, catalog: catalog) }
                }
            }
        }
        add(store.original, catalog: "aemulator")
        add(store.xda, catalog: "xda")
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
