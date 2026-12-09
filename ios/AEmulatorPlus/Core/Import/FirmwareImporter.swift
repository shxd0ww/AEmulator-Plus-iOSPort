// The import pipeline: detects the firmware format, unpacks it, turns the system partition into a
// mountable ext4 image and writes a bootable machine directory (system/data/cache + kernel/ramdisk).
import Foundation
import CryptoKit

final class FirmwareImporter {
    struct Result {
        var image: GuestImage
        var warnings: [String]
    }

    struct Candidates {
        var systemImage: URL?
        var systemTree: URL?
        var bootImage: URL?
        var transferList: URL?
        var newDat: URL?
        var props: [String: String] = [:]
        var warnings: [String] = []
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
            try OtaPayload.rebuild(newDat: dat, transferList: list, output: systemURL) { value in
                progress(L("import_running"), 0.25 + value * 0.5)
            }
        } else if let image = candidates.systemImage {
            progress(L("import_running"), 0.35)
            try writeSystemImage(image, to: systemURL)
        } else {
            throw ImportError.unsupported("no system partition found in the archive")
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
        return Result(image: image, warnings: candidates.warnings)
    }

    // MARK: - unpacking

    private func collect(from url: URL, into directory: URL, depth: Int,
                         warnings: inout [String]) throws -> Candidates {
        var result = Candidates()
        guard depth < 4 else { return result }
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)

        var files: [URL] = [url]
        if isZip(url) {
            guard let zip = ZipArchive(url: url) else { throw ImportError.corrupt(url.lastPathComponent) }
            try zip.extractAll(to: directory)
            files = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        } else if isGzip(url) {
            let tar = directory.appendingPathComponent("payload.tar")
            try Gzip.decompress(url, to: tar)
            if let archive = TarArchive(url: tar) { try archive.extractAll(to: directory) }
            try? fileManager.removeItem(at: tar)
            files = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        } else if isTar(url) {
            guard let archive = TarArchive(url: url) else { throw ImportError.corrupt(url.lastPathComponent) }
            try archive.extractAll(to: directory)
            files = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        } else if url.pathExtension.lowercased() == "win" || url.pathExtension.lowercased().hasPrefix("win") {
            if let archive = TarArchive(url: url), let entry = archive.entries.first(where: { $0.type == "0" || $0.type == "\0" }) {
                let out = directory.appendingPathComponent("twrp.img")
                try archive.extract(entry, to: out)
                result.systemImage = out
            }
            return result
        } else if isNbh(url) {
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            if let system = NbhImage.extractSystem(data) {
                let out = directory.appendingPathComponent("system.img")
                try system.write(to: out)
                result.systemImage = out
            }
            if let boot = CarvedImage.bootImage(in: data) {
                let out = directory.appendingPathComponent("boot.img")
                try boot.write(to: out)
                result.bootImage = out
            }
            if result.systemImage == nil { warnings.append("import_warn_carved") }
            return result
        } else if isIso(url) {
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            if let (name, payload) = IsoImage.extract(["system.img", "system.sfs", "install.img", "system_ext.img"], from: data) {
                let out = directory.appendingPathComponent(name)
                try payload.write(to: out)
                if name.hasSuffix(".sfs") {
                    throw ImportError.unsupported("squashfs (system.sfs) — extract it to system.img on a PC first")
                }
                result.systemImage = out
            }
            return result
        } else if isPlainImage(url) {
            result.systemImage = url
            return result
        } else if isProprietary(url) {
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            if let system = CarvedImage.systemImage(in: data) {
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

        // scan the unpacked directory (one level deep for archives inside archives)
        var pendingArchives: [URL] = []
        func scan(_ dir: URL, level: Int) throws {
            let entries = try fileManager.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey])
            for entry in entries {
                let name = entry.lastPathComponent.lowercased()
                let isDirectory = (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if isDirectory {
                    if name == "system", result.systemTree == nil,
                       fileManager.fileExists(atPath: entry.appendingPathComponent("build.prop").path)
                        || fileManager.fileExists(atPath: entry.appendingPathComponent("app").path)
                        || fileManager.fileExists(atPath: entry.appendingPathComponent("framework").path) {
                        result.systemTree = entry
                    } else if level < 2 {
                        try scan(entry, level: level + 1)
                    }
                    continue
                }
                if name == "system.img" || name == "system.img.ext4" || name == "system.ext4" {
                    if result.systemImage == nil { result.systemImage = entry }
                } else if name == "system.transfer.list" {
                    result.transferList = entry
                } else if name == "system.new.dat" || name == "system.new.dat.br" {
                    result.newDat = entry
                } else if name == "boot.img" {
                    if result.bootImage == nil { result.bootImage = entry }
                } else if name == "recovery.img", result.bootImage == nil {
                    result.bootImage = entry
                } else if name == "build.prop" && result.props.isEmpty {
                    if let data = try? Data(contentsOf: entry) { result.props = BuildProp.parse(data) }
                } else if ["zip", "tar", "md5", "tgz", "gz"].contains(entry.pathExtension.lowercased()) && level < 2 {
                    pendingArchives.append(entry)
                } else if name.hasSuffix(".img") && result.systemImage == nil {
                    if let head = headOfFile(entry, count: 4096) {
                        if AndroidSparse.isRawExt4(head) || AndroidSparse.isSparse(head) {
                            result.systemImage = entry
                        }
                    }
                }
            }
        }
        try scan(directory, level: 0)
        for archive in pendingArchives {
            let nested = directory.appendingPathComponent("nested-\(UUID().uuidString.prefix(6))")
            var inner = try collect(from: archive, into: nested, depth: depth + 1, warnings: &result.warnings)
            if result.systemImage == nil { result.systemImage = inner.systemImage }
            if result.systemTree == nil { result.systemTree = inner.systemTree }
            if result.bootImage == nil { result.bootImage = inner.bootImage }
            if result.transferList == nil { result.transferList = inner.transferList }
            if result.newDat == nil { result.newDat = inner.newDat }
            if result.props.isEmpty { result.props = inner.props }
            inner.warnings.removeAll()
        }
        return result
    }

    // MARK: - helpers

    private func writeSystemImage(_ source: URL, to destination: URL) throws {
        let head = headOfFile(source, count: 4096) ?? Data()
        if AndroidSparse.isSparse(head) {
            try? fileManager.removeItem(at: destination)
            try AndroidSparse.unsparse(source, to: destination)
            return
        }
        if AndroidSparse.isRawExt4(head) {
            try? fileManager.removeItem(at: destination)
            if let writer = ImageWriter(url: destination) {
                let handle = try FileHandle(forReadingFrom: source)
                defer { try? handle.close() }
                while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty {
                    try writer.write(chunk)
                }
                try writer.finish()
            }
            return
        }
        throw ImportError.unsupported("not an ext4 or sparse system image")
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

    private func isZip(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url), let head = try? handle.read(upToCount: 4) else { return false }
        try? handle.close()
        return head.count >= 4 && head[0] == 0x50 && head[1] == 0x4B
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
        guard let handle = try? FileHandle(forReadingFrom: url), let head = try? handle.read(upToCount: 4) else { return false }
        try? handle.close()
        return head.count == 4 && Data(head).u32(at: 0) == 0x0FF0_A55A
    }

    private func isIso(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        try? handle.seek(toOffset: 0x8001)
        guard let head = try? handle.read(upToCount: 5) else { return false }
        return String(decoding: head, as: UTF8.self) == "CD001"
    }

    private func isPlainImage(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url), let head = try? handle.read(upToCount: 4096) else { return false }
        try? handle.close()
        let data = Data(head)
        return AndroidSparse.isSparse(data) || AndroidSparse.isRawExt4(data)
    }

    private func isProprietary(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if ["sbf", "pac", "sin", "nb0", "ozip", "dz", "kdz"].contains(ext) { return true }
        if ext == "ftf" { return true }
        return false
    }
}
