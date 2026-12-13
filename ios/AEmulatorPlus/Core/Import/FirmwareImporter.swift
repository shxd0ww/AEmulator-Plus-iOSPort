// The import pipeline: detects the firmware format, unpacks it, turns the system partition into a
// mountable ext4 image and writes a bootable machine directory (system/data/cache + kernel/ramdisk).
import Foundation
import CryptoKit

final class FirmwareImporter {
    struct Result {
        var image: GuestImage
        var warnings: [String]
        var report: FirmwareReport
    }

    struct Candidates {
        var systemImage: URL?
        var systemTree: URL?
        var bootImage: URL?
        var transferList: URL?
        var newDat: URL?
        /// Every file that could be the system partition, best first.
        var systemCandidates: [URL] = []
        var props: [String: String] = [:]
        var warnings: [String] = []
        var container = ""
        var partitions: [FirmwareReport.Partition] = []
    }

    private let fileManager = FileManager.default
    private let staging: URL

    init() throws {
        staging = fileManager.temporaryDirectory.appendingPathComponent("aemu-import-\(UUID().uuidString)")
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
    }

    deinit { try? fileManager.removeItem(at: staging) }

    func `import`(url: URL, vmDirectory: URL, settings: VmSettings,
                  progress: @escaping (String, Double?) -> Void) throws -> Result {
        progress(L("import_start"), nil)
        var candidates = Candidates()
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        progress(L("st_preparing"), 0.05)
        candidates = try collect(from: url, into: staging, depth: 0, warnings: &candidates.warnings)

        try fileManager.createDirectory(at: vmDirectory, withIntermediateDirectories: true)
        let systemURL = vmDirectory.appendingPathComponent("system.img")
        let bootURL = vmDirectory.appendingPathComponent("boot.img")

        var info = BuildProp.Info()
        if candidates.props.isEmpty, let image = candidates.systemImage,
           let reader = Ext4Reader(url: image) {
            for path in ["/system/build.prop", "/build.prop", "/system/system/build.prop"] {
                if let data = reader.readFile(path: path) {
                    candidates.props = BuildProp.parse(data)
                    break
                }
            }
        }
        if !candidates.props.isEmpty { info = BuildProp.info(from: candidates.props) }

        if let tree = candidates.systemTree {
            progress(L("import_running"), 0.35)
            if candidates.props.isEmpty {
                let prop = tree.appendingPathComponent("build.prop")
                if let data = try? Data(contentsOf: prop) {
                    candidates.props = BuildProp.parse(data)
                    info = BuildProp.info(from: candidates.props)
                }
            }
            if fileManager.fileExists(atPath: tree.appendingPathComponent("bin/linker64").path) {
                info.abi = "arm64-v8a"
            }
            let builder = Ext4Builder()
            try builder.build(source: tree, destination: systemURL, volumeName: "system")
        } else if let list = candidates.transferList, let dat = candidates.newDat {
            progress(L("import_running"), 0.25)
            let rebuilt = try OtaPayload.rebuild(newDat: dat, transferList: list, output: systemURL) { value in
                progress(L("import_running"), 0.25 + value * 0.5)
            }
            guard systemOpens(systemURL) else {
                let head = headOfFile(dat, count: 8192) ?? Data()
                var detail = ImageFormats.describe(name: dat.lastPathComponent, head: head)
                // A payload whose transfer list maps a fraction of it is not the pair the list
                // describes; the rebuilt image is then mostly holes and cannot mount.
                if rebuilt.sourceSize > 64 << 20, rebuilt.consumed * 2 < rebuilt.sourceSize {
                    detail += "; its transfer list accounts for \(rebuilt.consumed >> 20) MB of the "
                        + "\(rebuilt.sourceSize >> 20) MB payload, so the two do not belong together"
                }
                throw ImportError.unsupported("the OTA payload rebuilds into an image with no system "
                                              + "tree (\(detail))")
            }
        } else if !candidates.systemCandidates.isEmpty {
            progress(L("import_running"), 0.35)
            var problems: [String] = []
            var wrote = false
            for candidate in candidates.systemCandidates {
                do {
                    // A plain ext4 candidate can be judged in place: copying a multi-gigabyte file
                    // that holds no system tree only to reject it afterwards burns the whole budget.
                    if Ext4Reader(url: candidate) != nil, !usableSystem(candidate) {
                        problems.append("\(candidate.lastPathComponent): no system tree")
                        continue
                    }
                    try writeSystemImage(candidate, to: systemURL)
                    guard usableSystem(systemURL) else {
                        problems.append("\(candidate.lastPathComponent): no system tree after conversion")
                        continue
                    }
                    wrote = true
                    break
                } catch {
                    problems.append("\(candidate.lastPathComponent): \(error.localizedDescription)")
                }
            }
            guard wrote else {
                throw ImportError.unsupported("none of the \(candidates.systemCandidates.count) system images in "
                                              + "\(url.lastPathComponent) could be used — " + problems.joined(separator: "; "))
            }
        } else {
            let head = headOfFile(url, count: 8192) ?? Data()
            throw ImportError.unsupported("\(ImageFormats.describe(name: url.lastPathComponent, head: head)) with no "
                                          + "system partition inside: tried zip, tar, 7z, rar, gzip, xz, lz4, bzip2, "
                                          + "brotli, cpio, sparse, ext4, EROFS, F2FS, SquashFS, CramFS, YAFFS2, "
                                          + "super, payload.bin and a plain system/ tree")
        }

        if let boot = candidates.bootImage {
            try? fileManager.removeItem(at: bootURL)
            try fileManager.copyItem(at: boot, to: bootURL)
            if let data = try? Data(contentsOf: bootURL), let parsed = BootImage.parse(data) {
                try parsed.kernel.write(to: vmDirectory.appendingPathComponent("kernel"))
                try parsed.ramdisk.write(to: vmDirectory.appendingPathComponent("ramdisk"))
                if let dtb = parsed.dtb { try dtb.write(to: vmDirectory.appendingPathComponent("dtb")) }
                if !parsed.cmdline.isEmpty {
                    try parsed.cmdline.write(to: vmDirectory.appendingPathComponent("cmdline"),
                                             atomically: true, encoding: .utf8)
                }
            }
        } else {
            candidates.warnings.append("import_warn_no_boot")
        }

        progress(L("import_running"), 0.75)
        try makeUserdata(at: vmDirectory.appendingPathComponent("data.img"), extraDirs: [
            "app", "app-asec", "app-lib", "app-private", "dalvik-cache", "data", "misc",
            "property", "system", "user", "local",
        ])
        try makeUserdata(at: vmDirectory.appendingPathComponent("cache.img"), extraDirs: ["lost+found", "recovery"])

        progress(L("st_preparing"), 0.9)
        var report = FirmwareReport(source: url.lastPathComponent, container: candidates.container,
                                    partitions: candidates.partitions)
        if candidates.systemTree == nil {
            FirmwareInspector.inspectImage(systemURL, report: &report)
            for failure in report.failures { candidates.warnings.append(failure) }
        }
        var finalInfo = info
        if let reader = Ext4Reader(url: systemURL) {
            if candidates.props.isEmpty,
               let data = reader.readFile(path: "/system/build.prop") ?? reader.readFile(path: "/build.prop") {
                candidates.props = BuildProp.parse(data)
                finalInfo = BuildProp.info(from: candidates.props)
            }
            // a system image with a 64-bit linker is an arm64 firmware
            if reader.inodeForPath("/system/bin/linker64") != nil { finalInfo.abi = "arm64-v8a" }
        }
        let arch: GuestArch = finalInfo.abi.contains("arm64") ? .arm64 : .arm
        let name = firmwareName(from: url, info: finalInfo)
        var effective = settings
        if effective.width <= 0 || effective.height <= 0 { effective.width = 540; effective.height = 960 }
        let size = directorySize(vmDirectory)
        var image = GuestImage.make(name: name, release: finalInfo.release, api: finalInfo.api,
                                    brand: finalInfo.brand, model: finalInfo.model, skin: finalInfo.skin,
                                    buildId: finalInfo.buildId, arch: arch, settings: effective,
                                    sizeBytes: size, sourceName: url.lastPathComponent,
                                    dir: vmDirectory.path, warnings: candidates.warnings)
        image.engine = arch == .arm64 ? EngineKind.native.rawValue : EngineKind.qemu.rawValue
        image.abi = finalInfo.abi
        progress(L("import_ready"), 1)
        return Result(image: image, warnings: candidates.warnings, report: report)
    }

    /// Dry run: unpacks the firmware and reports what it contains without writing a machine.
    func inspect(url: URL, progress: @escaping (String, Double?) -> Void) throws -> FirmwareReport {
        progress(L("st_preparing"), 0.1)
        var warnings: [String] = []
        var candidates = try collect(from: url, into: staging, depth: 0, warnings: &warnings)
        candidates.warnings.append(contentsOf: warnings)
        var report = FirmwareReport(source: url.lastPathComponent, container: candidates.container,
                                    partitions: candidates.partitions)
        report.warnings = candidates.warnings
        if let tree = candidates.systemTree {
            report.filesystem = "directory tree"
            let prop = tree.appendingPathComponent("build.prop")
            if let data = try? Data(contentsOf: prop) {
                let info = BuildProp.info(from: BuildProp.parse(data))
                report.androidVersion = info.release
                report.apiLevel = info.api
                report.abi = info.abi
            }
        } else if let image = candidates.systemImage {
            progress(L("import_running"), 0.5)
            FirmwareInspector.inspectImage(image, report: &report)
        } else {
            report.failures.append("no system partition found")
        }
        progress(L("import_ready"), 1)
        return report
    }

    // MARK: - unpacking

    private func collect(from url: URL, into directory: URL, depth: Int,
                         warnings: inout [String]) throws -> Candidates {
        var result = Candidates()
        guard depth < 4 else { return result }
        // Formats that are decided up front return before the scan below; whatever they produced as
        // the system image still has to be offered as a candidate or the caller sees nothing.
        func finish(_ value: Candidates) -> Candidates {
            var out = value
            if let image = out.systemImage, !out.systemCandidates.contains(image) {
                out.systemCandidates.append(image)
            }
            return out
        }
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)

        var files: [URL] = [url]
        if isZip(url) {
            guard let zip = ZipArchive(url: url) else { throw ImportError.corrupt(url.lastPathComponent) }
            try zip.extractAll(to: directory)
            result.container = "zip"
            files = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        } else if isGzip(url) {
            let tar = directory.appendingPathComponent("payload.tar")
            try Gzip.decompress(url, to: tar)
            result.container = "gzip"
            if let archive = TarArchive(url: tar) { try archive.extractAll(to: directory) }
            try? fileManager.removeItem(at: tar)
            files = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        } else if isTar(url) {
            guard let archive = TarArchive(url: url) else { throw ImportError.corrupt(url.lastPathComponent) }
            try archive.extractAll(to: directory)
            result.container = "tar"
            files = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        } else if url.pathExtension.lowercased() == "win" || url.pathExtension.lowercased().hasPrefix("win") {
            if let archive = TarArchive(url: url), let entry = archive.entries.first(where: { $0.type == "0" || $0.type == "\0" }) {
                let out = directory.appendingPathComponent("twrp.img")
                try archive.extract(entry, to: out)
                result.systemImage = out
            }
            return finish(result)
        } else if isXz(url) {
            let tar = directory.appendingPathComponent("payload.tar")
            try decompress(url, to: tar) { data, sink in try Xz.decompress(data, sink: sink) }
            if let archive = TarArchive(url: tar) { try archive.extractAll(to: directory) }
            try? fileManager.removeItem(at: tar)
            result.container = "xz"
            files = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        } else if isLz4(url) {
            let tar = directory.appendingPathComponent("payload.tar")
            try decompress(url, to: tar) { data, sink in try Lz4.decompress(data, sink: sink) }
            if let archive = TarArchive(url: tar) { try archive.extractAll(to: directory) }
            try? fileManager.removeItem(at: tar)
            result.container = "lz4"
            files = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        } else if isBzip2(url) {
            let tar = directory.appendingPathComponent("payload.tar")
            try decompress(url, to: tar) { data, sink in try Bzip2.decompress(data, sink: sink) }
            if let archive = TarArchive(url: tar) { try archive.extractAll(to: directory) }
            try? fileManager.removeItem(at: tar)
            result.container = "bzip2"
            files = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        } else if isSevenZip(url) {
            let archive = try SevenZipArchive(url: url)
            try archive.extractAll(to: directory)
            result.container = "7z"
            files = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        } else if isNbh(url) {
            let out = directory.appendingPathComponent("system.img")
            if let system = try NbhImage.extractSystem(from: url, to: out) {
                result.systemImage = system
                result.container = "nbh"
            } else {
                let data = try Data(contentsOf: url, options: .mappedIfSafe)
                if let system = try CarvedImage.systemImage(in: data) {
                    try system.write(to: out)
                    result.systemImage = out
                    warnings.append("import_warn_carved")
                } else {
                    // Old signed HTC images keep YAFFS2 partitions behind the header instead of
                    // ext4, so the partitions are carved and offered as candidates.
                    for (index, partition) in CarvedImage.yaffsImages(in: data).enumerated() {
                        let target = directory.appendingPathComponent("yaffs-\(index).img")
                        try partition.write(to: target)
                        addCandidate(target)
                        warnings.append("import_warn_carved")
                    }
                }
            }
            if let data = try? Data(contentsOf: url, options: .mappedIfSafe),
               let boot = CarvedImage.bootImage(in: data) {
                let bootOut = directory.appendingPathComponent("boot.img")
                try boot.write(to: bootOut)
                result.bootImage = bootOut
            }
            if result.systemImage == nil { warnings.append("import_warn_carved") }
            return finish(result)
        } else if isIso(url) {
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            if let (name, payload) = IsoImage.extract(["system.img", "system.sfs", "install.img", "system_ext.img"], from: data) {
                if name.lowercased().hasSuffix(".sfs") {
                    // android-x86 ships a SquashFS system; Android needs a block image, so it is
                    // unpacked and rebuilt as ext4, the same conversion the PC tools do.
                    let sfs = directory.appendingPathComponent("system.sfs")
                    try payload.write(to: sfs)
                    if let reader = FileSystemFactory.open(sfs) {
                        let tree = directory.appendingPathComponent("sfs-tree")
                        try reader.extract(to: tree)
                        let out = directory.appendingPathComponent("system.img")
                        try Ext4Builder().build(source: tree, destination: out)
                        try? FileManager.default.removeItem(at: tree)
                        result.systemImage = out
                        result.container = "iso+sfs"
                        return finish(result)
                    }
                }
                let out = directory.appendingPathComponent(name)
                try payload.write(to: out)
                result.systemImage = out
                result.container = "iso"
            }
            return finish(result)
        } else if isPlainImage(url) {
            result.systemImage = url
            return finish(result)
        } else if isRar(url) {
            if let system = try? RarArchive.extractSystem(from: url, to: directory) {
                result.systemImage = system
                result.container = "rar"
                if let members = try? RarArchive.entries(at: url),
                   let boot = members.filter({ $0.name.lowercased().hasSuffix("boot.img") })
                    .max(by: { $0.size < $1.size }) {
                    let out = directory.appendingPathComponent("boot.img")
                    try? RarArchive.extract(boot.name, from: url, to: out)
                    result.bootImage = out
                }
                return finish(result)
            }
            let carved = try collectCarved(url, into: directory, warnings: &warnings)
            if carved.systemImage == nil {
                throw ImportError.unsupported("RAR archive: no system image member")
            }
            return carved
        } else if isSinImage(url) {
            let out = directory.appendingPathComponent("system.img")
            if try SinImage.extractSystem(from: url, to: out) {
                result.systemImage = out
                result.container = "sin"
                return finish(result)
            }
            return try collectCarved(url, into: directory, warnings: &warnings)
        } else if isProprietary(url) {
            if isUpdateApp(url) { result.container = "update.app" }
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            if let system = try CarvedImage.systemImage(from: url) ?? CarvedImage.systemImage(in: data) {
                let out = directory.appendingPathComponent("system.img")
                try system.write(to: out)
                result.systemImage = out
                warnings.append("import_warn_carved")
            }
            if let boot = CarvedImage.bootImage(in: data) {
                let out = directory.appendingPathComponent("boot.img")
                try boot.write(to: out)
                result.bootImage = out
            }
            return finish(result)
        }

        // Walk everything that was unpacked, by content. A system partition is whatever holds a
        // system tree (build.prop / framework / bin), whatever the file is called, and the deepest
        // nested archive is opened like the first one — the Android importer goes eight levels in.
        var pendingArchives: [URL] = []
        var compressed: [URL] = []

        // Radio, modem and bootloader images are flashed to their own partitions; scanning them for
        // a system tree costs minutes per gigabyte and never finds one.
        let peripheralTokens = ["radio", "modem", "bootloader", "aboot", "sbl", "rpm", "tz",
                                "hyp", "dsp", "mba", "efs", "persist", "param", "misc", "cache"]
        func isPeripheral(_ url: URL) -> Bool {
            let name = url.lastPathComponent.lowercased()
            return peripheralTokens.contains { name.contains($0) }
        }

        func score(_ url: URL) -> Int {
            let name = url.lastPathComponent.lowercased()
            var value = 0
            if name.contains("system") { value += 100 }
            if name.contains("super") { value += 40 }
            if name.contains("vendor") || name.contains("product") || name.contains("odm") { value -= 60 }
            if name.contains("boot") || name.contains("recovery") { value -= 80 }
            if name.hasSuffix("_b") || name.contains("_b.") { value -= 10 }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            value += min(30, size / (50 << 20))
            return value
        }

        func addCandidate(_ url: URL) {
            if !result.systemCandidates.contains(url) { result.systemCandidates.append(url) }
        }

        func isSystemTree(_ dir: URL) -> Bool {
            let fm = fileManager
            if fm.fileExists(atPath: dir.appendingPathComponent("build.prop").path) { return true }
            let markers = ["framework", "bin", "app", "priv-app", "javalib"]
            let present = markers.filter { fm.fileExists(atPath: dir.appendingPathComponent($0).path) }
            if present.contains("framework") && !present.isEmpty { return true }
            return present.count >= 2
        }

        func looksLikeImage(_ url: URL) -> Bool {
            guard let head = headOfFile(url, count: 8192) else { return false }
            let kind = ImageFormats.kind(of: head)
            if kind == .sparse || kind == .ext4 || kind == .erofs || kind == .f2fs || kind == .squashfs
                || kind == .cramfs || kind == .superLp { return true }
            return Yaffs2Reader.looksLikeYaffs(url)
        }

        func scan(_ dir: URL, level: Int) throws {
            let entries = try fileManager.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey])
            for entry in entries {
                let name = entry.lastPathComponent.lowercased()
                let isDirectory = (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if isDirectory {
                    if name == "system" || isSystemTree(entry) {
                        if result.systemTree == nil { result.systemTree = entry }
                    } else if level < 6 {
                        try scan(entry, level: level + 1)
                    }
                    continue
                }
                if name == "payload.bin" {
                    if result.systemImage == nil { try? extractPayload(entry, into: dir, result: &result) }
                    continue
                }
                if name == "super.img" || name == "super_empty.img" || (name.hasPrefix("super") && name.hasSuffix(".img")) {
                    if result.systemImage == nil { try? extractSuper(entry, into: dir, result: &result) }
                    continue
                }
                if name == "system.transfer.list" { result.transferList = entry; continue }
                if name.hasPrefix("system.new.dat") { result.newDat = entry; continue }
                if name == "boot.img" || name == "recovery.img" {
                    if result.bootImage == nil { result.bootImage = entry }
                    continue
                }
                if name == "build.prop" && result.props.isEmpty {
                    if let data = try? Data(contentsOf: entry) { result.props = BuildProp.parse(data) }
                    continue
                }
                if name.hasSuffix(".sin") && result.systemImage == nil {
                    let out = dir.appendingPathComponent("sin-system.img")
                    if (try? SinImage.extractSystem(from: entry, to: out)) == true { addCandidate(out) }
                    continue
                }
                if name.hasSuffix(".sfs"), result.systemTree == nil, let fs = FileSystemFactory.open(entry) {
                    let tree = dir.appendingPathComponent("sfs-tree")
                    try fs.extract(to: tree) { _, _ in }
                    result.systemTree = tree
                    result.partitions.append(.init(name: entry.lastPathComponent, bytes: fs.byteCount, filesystem: fs.kind))
                    continue
                }
                let size = (try? entry.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                guard size > 0 else { continue }
                let head = headOfFile(entry, count: 8192) ?? Data()
                let kind = ImageFormats.kind(of: head)
                // A compressed image is unpacked and probed again: system.img.lz4, .gz, .xz, .bz2,
                // .zst and .br are the same image as their plain form.
                if ImageFormats.compressed.contains(kind), size > (1 << 20) {
                    compressed.append(entry)
                    continue
                }
                if ["zip", "tar", "7z", "rar", "md5", "tgz", "gz", "xz", "lz4", "bz2", "ftf", "win", "nbh"].contains(entry.pathExtension.lowercased()),
                   level < 6 {
                    pendingArchives.append(entry)
                    continue
                }
                if looksLikeImage(entry) {
                    if !isPeripheral(entry) { addCandidate(entry) }
                    continue
                }
                // Sparse chunk sets: system.img.0, system.img.1 … are one image.
                if name.range(of: #"\.img\.\d+$"#, options: .regularExpression) != nil {
                    if let merged = try? mergeSparseChunks(entry, into: dir) { addCandidate(merged) }
                }
            }
        }

        try scan(directory, level: 0)

        for file in compressed {
            if let raw = try? decompressImage(file, into: directory) {
                if looksLikeImage(raw) { addCandidate(raw) }
                else if let archive = TarArchive(url: raw) { try? archive.extractAll(to: directory) }
            }
        }
        for archive in pendingArchives {
            let nested = directory.appendingPathComponent("nested-\(UUID().uuidString.prefix(6))")
            guard let inner = try? collect(from: archive, into: nested, depth: depth + 1, warnings: &result.warnings) else { continue }
            if result.systemImage == nil { result.systemImage = inner.systemImage }
            if result.systemTree == nil { result.systemTree = inner.systemTree }
            if result.bootImage == nil { result.bootImage = inner.bootImage }
            if result.transferList == nil { result.transferList = inner.transferList }
            if result.newDat == nil { result.newDat = inner.newDat }
            if result.props.isEmpty { result.props = inner.props }
            result.systemCandidates.append(contentsOf: inner.systemCandidates)
        }
        if let image = result.systemImage, !result.systemCandidates.contains(image) {
            result.systemCandidates.append(image)
        }
        result.systemCandidates.sort { score($0) > score($1) }
        if result.systemImage == nil, let best = result.systemCandidates.first { result.systemImage = best }
        return result
    }

    /// Unpacks a compressed image (system.img.lz4 / .gz / .xz / .bz2 / .br) next to it.
    private func decompressImage(_ url: URL, into directory: URL) throws -> URL {
        let head = headOfFile(url, count: 8192) ?? Data()
        let kind = ImageFormats.kind(of: head)
        var name = url.lastPathComponent
        for suffix in [".gz", ".xz", ".lz4", ".bz2", ".br"] where name.lowercased().hasSuffix(suffix) {
            name = String(name.dropLast(suffix.count))
        }
        let out = directory.appendingPathComponent((name.isEmpty ? "image" : name) + ".raw")
        try? fileManager.removeItem(at: out)
        switch kind {
        case .gzip:
            try Gzip.decompress(url, to: out)
        case .xz, .lzma:
            try decompress(url, to: out) { data, sink in try Xz.decompress(data, sink: sink) }
        case .lz4, .lz4Legacy:
            try decompress(url, to: out) { data, sink in try Lz4.decompress(data, sink: sink) }
        case .bzip2:
            try decompress(url, to: out) { data, sink in try Bzip2.decompress(data, sink: sink) }
        case .brotli:
            let result = out.path.withCString { output in
                url.path.withCString { input in aemu_brotli_decompress_file(input, output) }
            }
            guard result == 0 else { throw ImportError.corrupt("brotli image \(url.lastPathComponent)") }
        case .zstd:
            throw ImportError.unsupported("\(url.lastPathComponent) is zstd-compressed; no zstd decoder is linked in")
        default:
            throw ImportError.unsupported("\(url.lastPathComponent) is not compressed")
        }
        return out
    }

    /// `system.img.0`, `system.img.1` … are the chunks of one image, in numeric order.
    private func mergeSparseChunks(_ first: URL, into directory: URL) throws -> URL {
        let base = first.lastPathComponent
        guard let dot = base.lastIndex(of: ".") else { throw ImportError.corrupt("chunk set \(base)") }
        let prefix = String(base[base.startIndex..<dot])
        let siblings = (try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil))
            .filter { $0.lastPathComponent.hasPrefix(prefix + ".") }
            .sorted { a, b in
                let x = Int(a.pathExtension) ?? 0, y = Int(b.pathExtension) ?? 0
                return x < y
            }
        let out = directory.appendingPathComponent(prefix + ".merged.img")
        try? fileManager.removeItem(at: out)
        guard let writer = ImageWriter(url: out) else { throw ImportError.io("cannot create \(out.lastPathComponent)") }
        for chunk in siblings {
            let handle = try FileHandle(forReadingFrom: chunk)
            defer { try? handle.close() }
            while let data = try handle.read(upToCount: 4 << 20), !data.isEmpty { try writer.write(data) }
        }
        try writer.finish()
        return out
    }

    /// A written image is usable when the guest can mount it and it carries a system tree.
    /// True when the image mounts and holds a system tree, whatever filesystem it uses.
    private func systemOpens(_ url: URL) -> Bool {
        guard let fs = FileSystemFactory.open(url) else { return false }
        if usableSystem(url) { return true }
        guard let nodes = try? fs.list() else { return false }
        let paths = Set(nodes.map { $0.path })
        return paths.contains("build.prop") || paths.contains("system/build.prop")
            || paths.contains("system/bin") || paths.contains("bin")
    }

    private func usableSystem(_ url: URL) -> Bool {
        guard let reader = Ext4Reader(url: url) else { return false }
        if reader.readFile(path: "/system/build.prop") != nil || reader.readFile(path: "/build.prop") != nil { return true }
        return reader.inodeForPath("/system/framework") != nil || reader.inodeForPath("/system/bin") != nil
            || reader.inodeForPath("/framework") != nil || reader.inodeForPath("/bin") != nil
    }

    // MARK: - OTA payload and dynamic partitions

    /// payload.bin carries the images of a full OTA. The system partition is unpacked as-is; the
    /// boot partition, when present, becomes the kernel/ramdisk pair.
    private func extractPayload(_ url: URL, into directory: URL, result: inout Candidates) throws {
        let payload = try PayloadFile(url: url)
        for partition in payload.partitions {
            result.partitions.append(.init(name: partition.name, bytes: Int64(partition.size),
                                           filesystem: nil))
        }
        guard let system = payload.partitions.first(where: { $0.name == "system" }) else {
            throw ImportError.unsupported("payload.bin has no system partition")
        }
        let issues = payload.problems(of: system)
        if !issues.isEmpty { throw ImportError.unsupported(issues.joined(separator: "; ")) }
        let output = directory.appendingPathComponent("system.img")
        try payload.extract(system, to: output) { _ in }
        result.systemImage = output
        result.container = result.container.isEmpty ? "payload.bin" : result.container

        if let boot = payload.partitions.first(where: { $0.name == "boot" }),
           payload.problems(of: boot).isEmpty {
            let bootURL = directory.appendingPathComponent("boot.img")
            if (try? payload.extract(boot, to: bootURL)) != nil { result.bootImage = bootURL }
        }
    }

    /// super.img holds the logical partitions of Android 10+ firmware; system is extracted to a
    /// plain ext4 image, vendor/product are recorded in the report.
    private func extractSuper(_ url: URL, into directory: URL, result: inout Candidates) throws {
        let superImage = try SuperImage(url: url)
        for partition in superImage.partitions {
            result.partitions.append(.init(name: partition.name, bytes: partition.size,
                                           filesystem: nil))
        }
        guard let system = superImage.partitions.first(where: { $0.name == "system" }) else {
            throw ImportError.unsupported("super.img has no system partition")
        }
        let output = directory.appendingPathComponent("system.img")
        try superImage.extract(system, to: output) { _ in }
        result.systemImage = output
        result.container = result.container.isEmpty ? "super.img" : result.container
    }

    // MARK: - helpers

    private func decompress(_ url: URL, to output: URL,
                            using body: ([UInt8], @escaping (UnsafePointer<UInt8>, Int) -> Void) throws -> Void) throws {
        let data = [UInt8](try Data(contentsOf: url, options: .mappedIfSafe))
        fileManager.createFile(atPath: output.path, contents: nil)
        let handle = try FileHandle(forWritingTo: output)
        defer { try? handle.close() }
        try body(data) { pointer, count in
            try? handle.write(contentsOf: Data(bytes: pointer, count: count))
        }
    }

    private func writeSystemImage(_ source: URL, to destination: URL) throws {
        let head = headOfFile(source, count: 8192) ?? Data()
        let kind = ImageFormats.kind(of: head)
        if kind == .sparse || AndroidSparse.isSparse(head) {
            try? fileManager.removeItem(at: destination)
            try AndroidSparse.unsparse(source, to: destination)
            return
        }
        if kind == .ext4 || AndroidSparse.isRawExt4(head) {
            // A straight copy: the sparse writer scans every block for zeros, which costs minutes
            // on a two gigabyte image, and there is nothing to sparsify in a copy.
            try? fileManager.removeItem(at: destination)
            try fileManager.copyItem(at: source, to: destination)
            return
        }
        // EROFS, F2FS, SquashFS, CramFS and YAFFS2 hold the same system tree; the guest mounts
        // ext4 for /system, so the tree is read and rebuilt, the conversion the Android importer
        // does for a SquashFS system.
        if let reader = FileSystemFactory.open(source) {
            let tree = staging.appendingPathComponent("fs-\(UUID().uuidString.prefix(6))")
            try reader.extract(to: tree) { _, _ in }
            defer { try? fileManager.removeItem(at: tree) }
            try? fileManager.removeItem(at: destination)
            try Ext4Builder().build(source: tree, destination: destination, volumeName: "system")
            return
        }
        throw ImportError.unsupported("\(ImageFormats.describe(name: source.lastPathComponent, head: head)), "
                                       + "which is not a system filesystem (ext4, sparse, EROFS, F2FS, SquashFS, "
                                       + "CramFS, YAFFS2)")
    }

    private func makeUserdata(at url: URL, extraDirs: [String]) throws {
        let tree = staging.appendingPathComponent("userdata-\(UUID().uuidString.prefix(6))")
        try fileManager.createDirectory(at: tree, withIntermediateDirectories: true)
        for dir in extraDirs {
            try fileManager.createDirectory(at: tree.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
        let builder = Ext4Builder()
        try builder.build(source: tree, destination: url, volumeName: "userdata")
        try? fileManager.removeItem(at: tree)
    }

    private func firmwareName(from url: URL, info: BuildProp.Info) -> String {
        let base = url.deletingPathExtension().lastPathComponent
        let cleaned = base.replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
        let candidate = cleaned.trimmingCharacters(in: .whitespaces)
        if candidate.count >= 3 && candidate.count <= 48 { return candidate }
        return "\(info.brand) \(info.model)"
    }

    private func headOfFile(_ url: URL, count: Int) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        return try? handle.read(upToCount: count)
    }

    private func directorySize(_ url: URL) -> Int64 {
        guard let enumerator = fileManager.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in enumerator {
            let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            total += Int64(size)
        }
        return total
    }

    private func isXz(_ url: URL) -> Bool {
        guard let head = headOfFile(url, count: 6) else { return false }
        return Array(head.prefix(6)) == [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00]
    }

    private func isLz4(_ url: URL) -> Bool {
        guard let head = headOfFile(url, count: 4) else { return false }
        return Array(head.prefix(4)) == [0x04, 0x22, 0x4D, 0x18]
    }

    private func isBzip2(_ url: URL) -> Bool {
        guard let head = headOfFile(url, count: 3) else { return false }
        return Array(head.prefix(3)) == [0x42, 0x5A, 0x68]
    }

    private func isSevenZip(_ url: URL) -> Bool {
        guard let head = headOfFile(url, count: 6) else { return false }
        return Array(head.prefix(6)) == [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]
    }

    private func isZip(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url), let head = try? handle.read(upToCount: 260) else { return false }
        try? handle.close()
        func zipMagic(_ at: Int) -> Bool {
            head.count >= at + 4 && head[head.startIndex + at] == 0x50 && head[head.startIndex + at + 1] == 0x4B
                && head[head.startIndex + at + 2] == 0x03 && head[head.startIndex + at + 3] == 0x04
        }
        return (head.count >= 4 && head[head.startIndex] == 0x50 && head[head.startIndex + 1] == 0x4B) || zipMagic(256)
    }

    private func isGzip(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url), let head = try? handle.read(upToCount: 2) else { return false }
        try? handle.close()
        return head.count >= 2 && head[0] == 0x1F && head[1] == 0x8B
    }

    private func isTar(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url), let head = try? handle.read(upToCount: 512) else { return false }
        try? handle.close()
        return head.count >= 262 && Data(head).string(at: 257, length: 5) == "ustar"
    }

    private func isNbh(_ url: URL) -> Bool {
        // The old signed images (the G1 and Magic RUUs) carry no magic: the header is behind a
        // 256 byte RSA signature, so the extension is the only clue.
        if url.pathExtension.lowercased() == "nbh" { return true }
        guard let handle = try? FileHandle(forReadingFrom: url),
              let head = try? handle.read(upToCount: 12) else { return false }
        try? handle.close()
        return NbhImage.isNbh(Data(head))
    }

    private func isIso(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        try? handle.seek(toOffset: 0x8001)
        guard let head = try? handle.read(upToCount: 5) else { return false }
        return String(decoding: head, as: UTF8.self) == "CD001"
    }

    private func isPlainImage(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url), let head = try? handle.read(upToCount: 8192) else { return false }
        try? handle.close()
        let kind = ImageFormats.kind(of: head)
        return kind == .sparse || kind == .ext4 || kind == .erofs || kind == .f2fs
            || kind == .squashfs || kind == .cramfs || kind == .superLp || kind == .androidBoot
            || FileSystemFactory.open(url) != nil
    }

    private func collectCarved(_ url: URL, into directory: URL,
                               warnings: inout [String]) throws -> Candidates {
        var result = Candidates()
        let streamed = try CarvedImage.systemImage(from: url)
        if let system = streamed {
            let out = directory.appendingPathComponent("system.img")
            try system.write(to: out)
            result.systemImage = out
            warnings.append("import_warn_carved")
        }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        if result.systemImage == nil, let system = try CarvedImage.systemImage(in: data) {
            let out = directory.appendingPathComponent("system.img")
            try system.write(to: out)
            result.systemImage = out
            warnings.append("import_warn_carved")
        }
        if let boot = CarvedImage.bootImage(in: data) {
            let out = directory.appendingPathComponent("boot.img")
            try boot.write(to: out)
            result.bootImage = out
        }
        return result
    }

    private func isRar(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url),
              let head = try? handle.read(upToCount: 7) else { return false }
        try? handle.close()
        return Array(head.prefix(7)) == [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x00]
            || Array(head.prefix(7)) == [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01]
    }

    private func isSinImage(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url),
              let head = try? handle.read(upToCount: 8) else { return false }
        try? handle.close()
        return SinImage.isSin(Data(head))
    }

    private func isProprietary(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if ["sbf", "pac", "sin", "nb0", "ozip", "dz", "kdz"].contains(ext) { return true }
        if ext == "ftf" { return true }
        return isUpdateApp(url)
    }

    /// Huawei UPDATE.APP: `55 AA 5A A5` at 0x5C behind a zero-filled lead-in. The payload carries
    /// no name table, so the partitions are carved out of the stream like a proprietary container.
    private func isUpdateApp(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url),
              let head = try? handle.read(upToCount: 0x60) else { return false }
        try? handle.close()
        let bytes = [UInt8](head)
        return bytes.count >= 0x60 && Array(bytes[0x5C..<0x60]) == [0x55, 0xAA, 0x5A, 0xA5]
    }
}
