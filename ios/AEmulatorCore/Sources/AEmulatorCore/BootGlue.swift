import Foundation

public struct DisabledService: Codable, Equatable, Sendable {
    public var name: String
    public var command: String
    public var reason: String

    public init(name: String, command: String, reason: String) {
        self.name = name
        self.command = command
        self.reason = reason
    }
}

public struct HalShim: Codable, Equatable, Sendable {
    public var name: String
    public var interface: String
    public var status: String

    public init(name: String, interface: String, status: String) {
        self.name = name
        self.interface = interface
        self.status = status
    }
}

public struct PartitionProvenance: Codable, Equatable, Sendable {
    public var name: String
    public var path: String
    public var sha256: String
    public var bytes: Int

    public init(name: String, path: String, sha256: String, bytes: Int) {
        self.name = name
        self.path = path
        self.sha256 = sha256
        self.bytes = bytes
    }
}

public struct BootManifest: Codable, Equatable, Sendable {
    public var schema: Int
    public var fingerprint: String
    public var report: RomReport
    public var profile: HardwareProfile
    public var kernel: KernelSelection
    public var rootfsPath: String?
    public var kernelPath: String?
    public var initrdPath: String?
    public var drives: [QemuDrive]
    public var qemuArguments: [String]
    public var cmdline: String
    public var disabledServices: [DisabledService]
    public var halShims: [HalShim]
    public var appliedPatches: [String]
    public var warnings: [String]
    public var provenance: [PartitionProvenance]?
    public var generatedAt: Date

    public init(
        schema: Int = 1,
        fingerprint: String,
        report: RomReport,
        profile: HardwareProfile,
        kernel: KernelSelection,
        rootfsPath: String? = nil,
        kernelPath: String? = nil,
        initrdPath: String? = nil,
        drives: [QemuDrive] = [],
        qemuArguments: [String] = [],
        cmdline: String = "",
        disabledServices: [DisabledService] = [],
        halShims: [HalShim] = [],
        appliedPatches: [String] = [],
        warnings: [String] = [],
        provenance: [PartitionProvenance]? = nil,
        generatedAt: Date = Date()
    ) {
        self.schema = schema
        self.fingerprint = fingerprint
        self.report = report
        self.profile = profile
        self.kernel = kernel
        self.rootfsPath = rootfsPath
        self.kernelPath = kernelPath
        self.initrdPath = initrdPath
        self.drives = drives
        self.qemuArguments = qemuArguments
        self.cmdline = cmdline
        self.disabledServices = disabledServices
        self.halShims = halShims
        self.appliedPatches = appliedPatches
        self.warnings = warnings
        self.provenance = provenance
        self.generatedAt = generatedAt
    }
}

public enum BootGlueError: Error, LocalizedError {
    case unsupported(String)
    case unsafeEntry(String)
    case missingBootImage
    case missingEntry(String)

    public var errorDescription: String? {
        switch self {
        case .unsupported(let format): return "The adapter cannot prepare \(format) yet."
        case .unsafeEntry(let name): return "The archive contains an unsafe path: \(name)"
        case .missingBootImage: return "The archive has no boot.img or recovery.img."
        case .missingEntry(let name): return "The archive is missing \(name)."
        }
    }
}

/// Builds a VM bundle in a sandbox directory. The original ROM is opened
/// read-only; every generated file goes to `outputDirectory`.
public enum BootGlueBuilder {
    private struct Archive {
        var names: [String]
        var read: (String) throws -> Data
        var attributes: (String) -> UInt32
        var size: (String) -> Int
        var isDirectory: (String) -> Bool
    }

    public static func build(
        romURL: URL,
        report: RomReport,
        outputDirectory: URL,
        kernelURL: URL? = nil,
        initrdURL: URL? = nil,
        extractRootfs: Bool = true,
        nonFatalCriticalServices: Bool = false
    ) throws -> BootManifest {
        let archive: Archive
        switch report.format {
        case .recoveryZip:
            let zip = try ZipArchive(url: romURL)
            archive = Archive(
                names: zip.entries.map(\.name),
                read: { name in
                    guard let entry = zip.entry(named: name) else { throw BootGlueError.missingEntry(name) }
                    return entry.isDirectory ? Data() : try zip.data(for: entry)
                },
                attributes: { name in zip.entry(named: name)?.externalAttributes ?? 0 },
                size: { name in zip.entry(named: name)?.uncompressedSize ?? 0 },
                isDirectory: { name in zip.entry(named: name)?.isDirectory ?? false }
            )
        case .odinTar, .googleFactoryTgz:
            let entries = try TarArchive.parse(try Data(contentsOf: romURL, options: .mappedIfSafe))
            var byName: [String: TarEntry] = [:]
            for entry in entries { byName[entry.name] = entry }
            archive = Archive(names: byName.keys.sorted(), read: { name in
                guard let entry = byName[name] else { throw BootGlueError.missingEntry(name) }
                return entry.data
            }, attributes: { name in UInt32(byName[name]?.mode ?? 0) << 16 },
               size: { name in byName[name]?.size ?? 0 },
               isDirectory: { name in byName[name]?.isDirectory ?? false })
        default:
            throw BootGlueError.unsupported(report.format.displayName)
        }

        let fm = FileManager.default
        try fm.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

        let bootName = archive.names
            .filter { ["boot.img", "recovery.img"].contains(($0 as NSString).lastPathComponent.lowercased()) }
            .sorted { $0.count < $1.count }
            .first
        guard let bootName else { throw BootGlueError.missingBootImage }
        let bootData = try archive.read(bootName)
        try bootData.write(to: outputDirectory.appendingPathComponent("boot.img.original"))
        let boot = try AndroidBootImageParser.parse(bootData)

        let kernelPath = outputDirectory.appendingPathComponent("kernel")
        let initrdPath = outputDirectory.appendingPathComponent("initrd")
        try boot.kernel.write(to: kernelPath)
        try boot.ramdisk.write(to: initrdPath)

        var rootfsPath: URL?
        if extractRootfs {
            let rootfs = outputDirectory.appendingPathComponent("rootfs", isDirectory: true)
            try extractRootfsEntries(from: archive, to: rootfs)
            rootfsPath = rootfs
        }

        let fstab = readFirst(archive: archive, names: report.fstabFiles)
        let initRC = readFirst(archive: archive, names: report.initScripts)
        let (cleanFstab, fstabChanges) = sanitizeFstab(fstab)
        let (cleanInit, disabled) = pruneServices(initRC,
                                                   nonFatalCriticalServices: nonFatalCriticalServices)
        let props = propertyOverrides(report: report)
        let profile = HardwareProfileStore.select(for: report)
        let kernel = KernelMatrix.select(for: report)

        try cleanFstab.write(to: outputDirectory.appendingPathComponent("fstab.aemu"), atomically: true, encoding: .utf8)
        try cleanInit.write(to: outputDirectory.appendingPathComponent("init.aemu.rc"), atomically: true, encoding: .utf8)
        try props.write(to: outputDirectory.appendingPathComponent("props.aemu"), atomically: true, encoding: .utf8)
        let disabledData = try JSONEncoder.pretty.encode(disabled)
        try disabledData.write(to: outputDirectory.appendingPathComponent("disabled-services.json"))

        let serialConsole = profile.consoleDevice
        var tokens = boot.commandLine.split(separator: " ").map(String.init)
        tokens = tokens.filter { token in
            token != "quiet" && !token.hasPrefix("console=") && !token.hasPrefix("androidboot.console=")
        }
        var cmdline = tokens.joined(separator: " ")
        cmdline += (cmdline.isEmpty ? "" : " ")
            + "ignore_loglevel loglevel=8 printk.devkmsg=on"
            + " androidboot.selinux=permissive androidboot.console=\(serialConsole)"
            + " androidboot.logcat=*:V androidboot.init_log_level=debug"
        if !cmdline.contains("console=tty0") {
            cmdline += " console=tty0"
        }
        // Last console wins for /dev/console; keep the UART last.
        cmdline += " console=\(serialConsole)"
        let serial = outputDirectory.appendingPathComponent("serial.log")
        var drives: [QemuDrive] = []
        let data = outputDirectory.appendingPathComponent("data.img")
        if !fm.fileExists(atPath: data.path) {
            _ = fm.createFile(atPath: data.path, contents: Data())
            let handle = try FileHandle(forWritingTo: data)
            try handle.truncate(atOffset: 64 * 1024 * 1024)
            try handle.close()
        }
        drives.append(QemuDrive(id: "data", path: data.path, readOnly: false))

        var args = try profile.validatedQemuArguments(kernel: kernelPath, initrd: initrdPath, drives: drives,
                                                      serial: serial, vncPort: 5901, append: cmdline,
                                                      availableDriveIDs: Set(drives.map(\.id)))
        if let rootfsPath {
            args += ["-virtfs", "local,path=\(rootfsPath.path),mount_tag=aemu_system,security_model=none,readonly=on"]
        }

        let shims = [
            HalShim(name: "gralloc/hwcomposer", interface: "gralloc1 + HWC2 over virtio-gpu", status: "manifest-only"),
            HalShim(name: "input", interface: "evdev + virtio-input", status: "manifest-only"),
            HalShim(name: "audio", interface: "software mixer / virtio-snd", status: "manifest-only"),
            HalShim(name: "sensors", interface: "fake accelerometer/gyro", status: "manifest-only"),
            HalShim(name: "battery/power", interface: "virtio battery + power supply", status: "manifest-only"),
            HalShim(name: "wifi/network", interface: "virtio-net presented as ethernet", status: "manifest-only"),
            HalShim(name: "telephony/camera/GPS", interface: "stubs; no SIM/camera fix", status: "manifest-only"),
        ]
        var warnings = [
            "SELinux is permissive for the first boot; collect denials before tightening.",
            "The HAL shims are a manifest, not yet loadable libraries.",
            "Vendor blobs are never executed on the iOS host; they only run inside the VM.",
        ]
        if kernel.status != "bundled" {
            warnings.append("Kernel \(kernel.family) is \(kernel.status); build/fetch it before this bundle can boot.")
        }
        if report.dynamicPartitions {
            warnings.append("super.img splitting is not implemented in this bundle.")
        }
        if report.forceEncryption {
            warnings.append("Forced encryption was removed from the fstab; /data is a fresh empty image.")
        }
        if rootfsPath != nil {
            warnings.append("The extracted system tree is exposed through virtfs/9p; the guest kernel must support 9p. A raw ext4 image is not generated yet.")
        }

        var provenance: [PartitionProvenance] = []
        func addProvenance(_ name: String, _ url: URL) {
            guard let hash = try? SHA256Hasher.hash(fileAt: url),
                  let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int else { return }
            provenance.append(PartitionProvenance(name: name, path: url.path, sha256: hash, bytes: size))
        }
        addProvenance("boot", outputDirectory.appendingPathComponent("boot.img.original"))
        if let rootfsPath {
            let hash = directoryHash(rootfsPath)
            provenance.append(PartitionProvenance(name: "rootfs", path: rootfsPath.path, sha256: hash, bytes: 0))
        }
        addProvenance("kernel", kernelPath)
        addProvenance("initrd", initrdPath)
        let manifest = BootManifest(
            fingerprint: report.fingerprint,
            report: report,
            profile: profile,
            kernel: kernel,
            rootfsPath: rootfsPath?.path,
            kernelPath: kernelPath.path,
            initrdPath: initrdPath.path,
            drives: drives,
            qemuArguments: args,
            cmdline: cmdline,
            disabledServices: disabled,
            halShims: shims,
            appliedPatches: fstabChanges + ["generated init.aemu.rc", "generated props.aemu", "androidboot.selinux=permissive"],
            warnings: warnings,
            provenance: provenance
        )
        let dataJSON = try JSONEncoder.pretty.encode(manifest)
        try dataJSON.write(to: outputDirectory.appendingPathComponent("boot.json"))
        try args.joined(separator: "\n").write(to: outputDirectory.appendingPathComponent("qemu.args"), atomically: true, encoding: .utf8)
        return manifest
    }

    private static func extractRootfsEntries(from archive: Archive, to root: URL) throws {
        let resolver = GuestPathResolver(root: root.path)
        let fm = FileManager.default
        let script = ["META-INF/com/google/android/updater-script",
                      "meta-inf/com/google/android/updater-script"]
            .lazy.compactMap { try? archive.read($0) }
            .first
            .map { String(decoding: $0, as: UTF8.self) }
        let entries = try GenericBootPipeline.systemEntries(
            names: archive.names,
            attributes: archive.attributes,
            size: archive.size,
            isDirectory: archive.isDirectory,
            script: script,
            readArchive: { name in try? archive.read(name) }
        )
        for entry in entries {
            let isSeparatePartition = ["vendor/", "product/", "system_ext/", "odm/"]
                .contains { entry.path.hasPrefix($0) }
            let guestPath = isSeparatePartition ? "/" + entry.path : "/system/" + entry.path
            guard let target = resolver.hostPath(forGuestPath: guestPath) else {
                throw BootGlueError.unsafeEntry(entry.path)
            }
            let url = URL(fileURLWithPath: target)
            if entry.isDirectory {
                try fm.createDirectory(at: url, withIntermediateDirectories: true)
            } else if entry.isSymlink {
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? fm.removeItem(at: url)
                try fm.createSymbolicLink(atPath: url.path,
                                          withDestinationPath: entry.symlinkTarget ?? "/")
            } else {
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                let data = entry.inlineData
                    ?? (try? archive.read(systemArchiveName(for: entry.path, names: archive.names)))
                    ?? Data()
                try data.write(to: url)
            }
            try? fm.setAttributes([.posixPermissions: NSNumber(value: entry.mode & 0o7777)],
                                  ofItemAtPath: url.path)
        }
    }

    private static func systemArchiveName(for path: String, names: [String]) -> String {
        for name in names {
            let normalized = ZipArchive.normalize(name)
            if normalized == path { return name }
            if normalized.hasPrefix("system/"),
               String(normalized.dropFirst("system/".count)) == path {
                return name
            }
        }
        return "system/" + path
    }

    private static func directoryHash(_ root: URL) -> String {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) else {
            return SHA256Hasher.hash(Data())
        }
        var hasher = SHA256Hasher()
        for case let url as URL in enumerator {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            let relative = url.path.replacingOccurrences(of: root.path, with: "")
            hasher.update(Data(relative.utf8))
            if let hash = try? SHA256Hasher.hash(fileAt: url) { hasher.update(Data(hash.utf8)) }
        }
        return hasher.finalize()
    }

    private static func readFirst(archive: Archive, names: [String]) -> String {
        for name in names {
            if let data = try? archive.read(name), data.count <= 2 * 1024 * 1024 {
                return String(decoding: data, as: UTF8.self)
            }
        }
        return ""
    }

    static func sanitizeFstab(_ text: String) -> (String, [String]) {
        var changes: [String] = []
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            let lower = line.lowercased()
            let bad = ["forceencrypt", "fileencryption", "dm-verity", "avb", "verify", "slotselect", "slot_suffix"]
            if bad.contains(where: lower.contains) {
                changes.append("removed fstab line with a disallowed encryption/verity flag")
                return "# aemu removed a disallowed fstab line"
            }
            return sanitizeMountFlags(String(line), changes: &changes)
        }
        return (lines.joined(separator: "\n"), changes)
    }

    /// Old ROM fstabs and init scripts sometimes mark data partitions noexec.
    /// Android needs exec on /system, /data and /cache for app_process, dexopt
    /// and the shell. Keep the rest of the line intact.
    static func sanitizeMountFlags(_ line: String, changes: inout [String]) -> String {
        let lower = line.lowercased()
        guard lower.contains("noexec") else { return line }
        let flags = ["noexec"]
        var result = line
        for flag in flags {
            let pattern = "(?i)(^|[,\\s])" + flag + "(?=[,\\s]|$)"
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(result.startIndex..<result.endIndex, in: result)
                let replaced = regex.stringByReplacingMatches(in: result, range: range, withTemplate: "$1")
                if replaced != result {
                    changes.append("removed \(flag) mount flag")
                    result = replaced
                }
            }
        }
        return result.replacingOccurrences(of: " ,", with: ",")
            .replacingOccurrences(of: ",,", with: ",")
    }

    static func sanitizeInitRC(_ text: String, nonFatalCriticalServices: Bool) -> String {
        var changes: [String] = []
        var lines: [String] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let textLine = sanitizeMountFlags(String(line), changes: &changes)
            let trimmed = textLine.trimmingCharacters(in: .whitespaces)
            if nonFatalCriticalServices, trimmed == "critical" {
                changes.append("removed critical service flag")
                continue
            }
            lines.append(textLine)
        }
        return lines.joined(separator: "\n")
    }

    static func pruneServices(_ text: String, nonFatalCriticalServices: Bool = false) -> (String, [DisabledService]) {
        let blocked = ["ril", "radio", "modem", "fingerprint", "camera", "drm", "widevine", "qseecom",
                       "trustzone", "thermal", "charger", "sensors", "vibrator", "lights", "wifi",
                       "hostapd", "p2p_supplicant", "bluetooth", "bt", "nfc"]
        var disabled: [DisabledService] = []
        var output: [String] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let parts = trimmed.split(separator: " ", omittingEmptySubsequences: true)
            if parts.count >= 3, parts[0] == "service" {
                let name = String(parts[1])
                let command = String(parts[2])
                let haystack = (name + " " + command).lowercased()
                if blocked.contains(where: haystack.contains) {
                    disabled.append(DisabledService(name: name, command: command,
                                                    reason: "Depends on hardware that the virtual profile does not provide."))
                    output.append("# aemu disabled: \(trimmed)")
                    continue
                }
            }
            output.append(String(line))
        }
        return (sanitizeInitRC(output.joined(separator: "\n"),
                               nonFatalCriticalServices: nonFatalCriticalServices), disabled)
    }

    static func propertyOverrides(report: RomReport) -> String {
        var lines = [
            "ro.hardware=aemu",
            "ro.boot.hardware=aemu",
            "ro.kernel.qemu=1",
            "ro.kernel.qemu.gles=0",
            "ro.hardware.egl=android",
            "debug.sf.hw=0",
            "debug.hwui.renderer=skiagl",
            "persist.sys.ui.hw=false",
            "dalvik.vm.execution-mode=int:fast",
            "dalvik.vm.heapsize=32m",
            "dalvik.vm.heapstartsize=5m",
            "dalvik.vm.heapgrowthlimit=24m",
            "persist.sys.usb.config=mtp",
        ]
        if report.ramMBForLowMemory { lines.append("ro.config.low_ram=true") }
        if !report.brand.isEmpty { lines.append("ro.product.brand=\(report.brand)") }
        if !report.model.isEmpty { lines.append("ro.product.model=\(report.model)") }
        if !report.buildFingerprint.isEmpty { lines.append("ro.build.fingerprint=\(report.buildFingerprint)") }
        return lines.joined(separator: "\n") + "\n"
    }
}

private extension RomReport {
    var ramMBForLowMemory: Bool { (sdk ?? 0) < 26 }
}

extension JSONEncoder {
    static var pretty: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}
