import Foundation

public struct RecoveryZipBoot: Sendable {
    public let architecture: KernelArchitecture
    public let kernelURL: URL
    public let ramdiskURL: URL
    public let systemImageURL: URL
    public let vendorInit: Data
    public let commandLine: String
    public let systemFileCount: Int
}

public enum RecoveryZipError: Error, LocalizedError {
    case noBootImage
    case unknownKernelArchitecture
    case noVendorInit

    public var errorDescription: String? {
        switch self {
        case .noBootImage:
            return "This ZIP has no boot.img or recovery.img to start."
        case .unknownKernelArchitecture:
            return "The boot image's kernel architecture is not recognised."
        case .noVendorInit:
            return "The ROM's boot ramdisk has no Android init binary."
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

        guard let vendorInit = try GenericBootRamdisk.vendorInit(inRamdisk: boot.ramdisk) else {
            throw RecoveryZipError.noVendorInit
        }

        let systemEntries = archive.entries.filter { entry in
            let path = ZipArchive.normalize(entry.name)
            return !entry.isDirectory && path.hasPrefix("system/")
        }
        let entries = systemEntries.map { entry -> SystemImageEntry in
            let path = String(ZipArchive.normalize(entry.name).dropFirst("system/".count))
            let unix = (entry.externalAttributes >> 16) & 0xFFFF
            let isSymlink = (unix & 0xF000) == 0xA000
            return SystemImageEntry(
                path: path,
                mode: modeFor(entry, path: path),
                size: entry.uncompressedSize,
                isDirectory: false,
                isSymlink: isSymlink
            )
        }
        progress?("Converting system/ (\(systemEntries.count) files) to ext4…")
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let systemImageURL = outputDirectory.appendingPathComponent("system.img")
        try SystemImageBuilder.build(
            entries: entries,
            read: { entry in
                guard let zipEntry = archive.entry(named: "system/" + entry.path) else {
                    throw RecoveryZipError.noBootImage
                }
                return try archive.data(for: zipEntry)
            },
            to: systemImageURL
        )
        progress?("Writing the kernel and ramdisk…")
        let kernelURL = outputDirectory.appendingPathComponent("kernel")
        let ramdiskURL = outputDirectory.appendingPathComponent("ramdisk")
        try boot.kernel.write(to: kernelURL)
        try boot.ramdisk.write(to: ramdiskURL)

        return RecoveryZipBoot(
            architecture: architecture,
            kernelURL: kernelURL,
            ramdiskURL: ramdiskURL,
            systemImageURL: systemImageURL,
            vendorInit: vendorInit,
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

    private static func modeFor(_ entry: ZipEntry, path: String) -> UInt32 {
        let unix = (entry.externalAttributes >> 16) & 0xFFFF
        let type = unix & 0xF000
        let permissions = unix & 0x0FFF
        if type == 0xA000 {
            return type | (permissions == 0 ? 0o777 : permissions)
        }
        let components = path.split(separator: "/").map(String.init)
        let executable = components.first.map { ["bin", "xbin", "sbin"].contains($0) } ?? false
            || path.hasSuffix(".sh")
            || path.contains("etc/init.d/")
        if executable {
            return 0x8000 | 0o755
        }
        if type == 0x8000, permissions != 0 {
            return type | permissions
        }
        return 0x8000 | 0o644
    }
}
