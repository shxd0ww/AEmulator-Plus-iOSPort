import Foundation

public struct RecoveryZipBoot: Sendable {
    public let architecture: KernelArchitecture
    public let kernelURL: URL
    public let ramdiskURL: URL
    public let commandLine: String
    public let systemFileCount: Int
}

public enum RecoveryZipError: Error, LocalizedError {
    case noBootImage
    case unknownKernelArchitecture

    public var errorDescription: String? {
        switch self {
        case .noBootImage:
            return "This ZIP has no boot.img or recovery.img to start."
        case .unknownKernelArchitecture:
            return "The boot image's kernel architecture is not recognised."
        }
    }
}

public enum RecoveryZip {
    public static func prepare(
        zipURL: URL,
        outputDirectory: URL,
        progress: ((String) -> Void)? = nil
    ) throws -> RecoveryZipBoot {
        progress?("Reading ZIP…")
        let archive = try ZipArchive(url: zipURL)
        progress?("Finding the boot image…")
        let candidates = archive.entries.filter { entry in
            guard !entry.isDirectory else { return false }
            let name = entry.name.split(separator: "/").last.map(String.init)?.lowercased() ?? ""
            return ["boot.img", "recovery.img", "boot_signed.img"].contains(name)
        }
        guard let bootEntry = candidates.sorted(by: bootPriority).first else {
            throw RecoveryZipError.noBootImage
        }

        progress?("Parsing the boot image…")
        let boot = try AndroidBootImageParser.parse(try archive.data(for: bootEntry))
        guard let architecture = KernelArchitectureDetector.detect(boot.kernel) else {
            throw RecoveryZipError.unknownKernelArchitecture
        }

        let systemEntries = archive.entries.filter { entry in
            !entry.isDirectory && ZipArchive.normalize(entry.name).hasPrefix("system/")
        }
        progress?("Injecting system/ (\(systemEntries.count) files)…")
        let ramdisk = try injectSystem(into: boot.ramdisk, entries: systemEntries, archive: archive)

        progress?("Writing the kernel and ramdisk…")
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let kernelURL = outputDirectory.appendingPathComponent("kernel")
        let ramdiskURL = outputDirectory.appendingPathComponent("ramdisk")
        try boot.kernel.write(to: kernelURL)
        try ramdisk.write(to: ramdiskURL)

        return RecoveryZipBoot(
            architecture: architecture,
            kernelURL: kernelURL,
            ramdiskURL: ramdiskURL,
            commandLine: boot.commandLine,
            systemFileCount: systemEntries.count
        )
    }

    private static func bootPriority(_ lhs: ZipEntry, _ rhs: ZipEntry) -> Bool {
        let order = ["boot.img": 0, "recovery.img": 1, "boot_signed.img": 2]
        let left = lhs.name.split(separator: "/").last.map(String.init)?.lowercased() ?? ""
        let right = rhs.name.split(separator: "/").last.map(String.init)?.lowercased() ?? ""
        let leftOrder = order[left] ?? 9
        let rightOrder = order[right] ?? 9
        if leftOrder != rightOrder { return leftOrder < rightOrder }
        return lhs.name.count < rhs.name.count
    }

    private static func injectSystem(into ramdisk: Data, entries: [ZipEntry], archive: ZipArchive) throws -> Data {
        guard !entries.isEmpty else { return ramdisk }
        var raw = ramdisk
        var gzipped = false
        if raw.count >= 2, raw[0] == 0x1F, raw[1] == 0x8B {
            raw = try Zlib.gunzip(raw)
            gzipped = true
        }
        let magic = raw.ascii(0..<6) ?? ""
        guard magic == "070701" || magic == "070702" else { return ramdisk }

        let cpio = try CpioArchive.parse(raw)
        if cpio.contains(where: { $0.name == "sbin/recovery" }) {
            return ramdisk
        }
        var byName: [String: CpioEntry] = [:]
        for entry in cpio {
            byName[entry.name] = entry
        }

        for entry in entries {
            let path = ZipArchive.normalize(entry.name)
            guard path.hasPrefix("system/") else { continue }
            let data = try archive.data(for: entry)
            let mode = modeFor(entry, path: path)
            let parts = path.split(separator: "/")
            var parent = ""
            for part in parts.dropLast() {
                parent += (parent.isEmpty ? "" : "/") + part
                if byName[parent] == nil {
                    byName[parent] = CpioEntry(name: parent, mode: 0o040755, data: Data())
                }
            }
            byName[path] = CpioEntry(name: path, mode: mode, data: data)
        }

        let output = CpioArchive.write(byName.values.sorted { $0.name < $1.name })
        return gzipped ? try Zlib.gzip(output) : output
    }

    private static func modeFor(_ entry: ZipEntry, path: String) -> UInt32 {
        let unix = (entry.externalAttributes >> 16) & 0xFFFF
        let type = unix & 0xF000
        let permissions = unix & 0x0FFF
        if type == 0x8000 || type == 0xA000 {
            return type | (permissions == 0 ? 0o644 : permissions)
        }
        if path.contains("/bin/") || path.contains("/xbin/") || path.contains("/sbin/") || path.hasSuffix(".sh") {
            return 0x8000 | 0o755
        }
        return 0x8000 | 0o644
    }
}
