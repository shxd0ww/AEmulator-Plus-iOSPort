import Foundation

public enum RomInspectorError: Error, LocalizedError {
    case unreadable(String)
    case unsupportedContainer(String)

    public var errorDescription: String? {
        switch self {
        case .unreadable(let message): return message
        case .unsupportedContainer(let format): return "The inspector cannot read \(format) containers yet."
        }
    }
}

/// Read-only firmware inspection. The report is metadata only: no ROM content
/// is copied, modified or retained by this type.
public enum RomInspector {
    private struct Container {
        var names: [String]
        var data: (String) throws -> Data
        var byteCount: (String) -> Int64?
    }

    public static func inspect(url: URL, format: FirmwareFormat? = nil) throws -> RomReport {
        let data: Data
        do { data = try Data(contentsOf: url, options: .mappedIfSafe) }
        catch { throw RomInspectorError.unreadable(error.localizedDescription) }

        let magic = Array(data.prefix(2048))
        let detected = format ?? FirmwareFormat.detect(fileName: url.lastPathComponent, magic: magic)
        let name = url.lastPathComponent
        var report = RomReport(sourceName: name, format: detected)

        switch detected {
        case .recoveryZip:
            let archive = try ZipArchive(data: data)
            let container = Container(
                names: archive.entries.filter { !$0.isDirectory }.map(\.name),
                data: { name in
                    guard let entry = archive.entry(named: name) else { throw RomInspectorError.unreadable("missing \(name)") }
                    return try archive.data(for: entry)
                },
                byteCount: { name in archive.entry(named: name).map { Int64($0.uncompressedSize) } }
            )
            report = inspect(container: container, report: report)
        case .odinTar, .googleFactoryTgz:
            let entries = try TarArchive.parse(data)
            var byName: [String: TarEntry] = [:]
            for entry in entries where !entry.isDirectory { byName[entry.name] = entry }
            let container = Container(
                names: byName.keys.sorted(),
                data: { name in byName[name]?.data ?? Data() },
                byteCount: { name in byName[name].map { Int64($0.size) } }
            )
            report = inspect(container: container, report: report)
        default:
            report.architecture = architectureFromMagic(magic)
            report.findings.append("This container is identified but its partition table is not parsed by the inspector yet.")
            report.compatibility = report.architecture == nil ? .unsupported : .untested
        }
        report.inspectedAt = Date()
        return report
    }

    private static func inspect(container: Container, report initial: RomReport) -> RomReport {
        var report = initial
        let names = container.names
        var normalized: [String: String] = [:]
        for name in names { normalized[ZipArchive.normalize(name).lowercased()] = name }
        let props = readProperties(container: container, normalized: normalized)
        report.properties = props
        report.abi = props["ro.product.cpu.abi"] ?? props["ro.product.cpu.abilist"]?.split(separator: ",").first.map(String.init) ?? ""
        report.brand = props["ro.product.brand"] ?? props["ro.product.manufacturer"] ?? ""
        report.model = props["ro.product.model"] ?? props["ro.product.device"] ?? ""
        report.buildFingerprint = props["ro.build.fingerprint"] ?? props["ro.system.build.fingerprint"] ?? ""
        report.release = props["ro.build.version.release"] ?? props["ro.system.build.version.release"]
        report.sdk = Int(props["ro.build.version.sdk"] ?? props["ro.system.build.version.sdk"] ?? "")
        report.oem = detectOem(props: props, names: names)
        report.architecture = architecture(abi: report.abi, props: props, names: normalized, magic: nil)
        report.treble = props["ro.treble.enabled"] == "true" || props["ro.product.vndk.version"] != nil
            || names.contains { $0.lowercased().hasPrefix("vendor/") || $0.lowercased().hasSuffix("/vendor.img") }
        report.vendorImage = names.contains { $0.lowercased().hasSuffix("vendor.img") }
        report.dynamicPartitions = names.contains {
            let n = $0.lowercased()
            return n.hasSuffix("super.img") || n.contains("system.new.dat")
        }
        report.abSlots = props["ro.boot.slot_suffix"] != nil
            || names.contains { $0.lowercased().contains("boot_a.img") || $0.lowercased().contains("system_a.img") }
        report.systemAsRoot = isSystemAsRoot(normalized: normalized, props: props)

        report.initScripts = names.filter {
            let n = $0.lowercased()
            return n.hasSuffix("init.rc") || (n.contains("init.") && n.hasSuffix(".rc"))
        }.sorted()
        report.fstabFiles = names.filter {
            let n = $0.lowercased()
            return n.contains("fstab") || n.hasSuffix("recovery.fstab")
        }.sorted()

        let fstabText = report.fstabFiles.prefix(12).compactMap { name in
            try? container.data(name).prefix(256 * 1024).toString()
        }.joined(separator: "\n").lowercased()
        report.forceEncryption = fstabText.contains("forceencrypt") || fstabText.contains("fileencryption")
            || props["ro.crypto.state"] == "encrypted"
        report.dmVerity = fstabText.contains("dm-verity") || fstabText.contains("avb")
            || fstabText.contains("verify") || props["ro.boot.veritymode"] != nil

        for image in names where isPartitionImage(image) {
            let lower = image.lowercased()
            let partitionName = (lower as NSString).lastPathComponent
                .replacingOccurrences(of: ".img", with: "")
                .replacingOccurrences(of: ".bin", with: "")
            let prefix = (try? container.data(image).prefix(4)) ?? Data()
            report.partitions.append(PartitionInfo(
                name: partitionName,
                path: image,
                byteCount: container.byteCount(image),
                container: "archive",
                isSparse: FirmwareFormat.isSparse(Array(prefix))
            ))
        }
        report.partitions.sort { $0.name < $1.name }

        if let bootName = names.first(where: { $0.lowercased().hasSuffix("boot.img") }),
           let bootData = try? container.data(bootName),
           let boot = try? AndroidBootImageParser.parse(bootData) {
            report.hasBootImage = true
            report.kernelArchitecture = KernelArchitectureDetector.detect(boot.kernel)
            if report.architecture == nil { report.architecture = report.kernelArchitecture }
            if boot.commandLine.lowercased().contains("verity") { report.dmVerity = true }
        }

        inspectNativeBinaries(container: container, normalized: normalized, report: &report)

        report.compatibility = preBootTier(report)
        if report.architecture == nil {
            report.findings.append("The ABI could not be determined from build.prop, libc paths or boot.img.")
        }
        if report.forceEncryption {
            report.findings.append("The ROM requests forced encryption; the adapter will remove it for the fresh /data overlay.")
        }
        if report.dmVerity {
            report.findings.append("dm-verity/AVB is present; the adapter will boot permissive and disable verification inside the VM.")
        }
        if report.dynamicPartitions {
            report.findings.append("Dynamic partitions are present; super.img must be split before the VM is assembled.")
        }
        if report.treble {
            report.findings.append("Treble vendor interfaces are present; generic HIDL/AIDL shims will be preferred over vendor blobs.")
        }
        return report
    }

    private static func inspectNativeBinaries(container: Container, normalized: [String: String],
                                              report: inout RomReport) {
        let candidates = NativeLibraryIntegrity.defaultBinaries
        var binaries: [String: Data] = [:]
        var declaredSizes: [String: Int] = [:]
        for path in candidates {
            guard let actual = normalized[path.lowercased()],
                  let data = try? container.data(actual) else { continue }
            binaries[path] = data
            if let size = container.byteCount(actual) { declaredSizes[path] = Int(size) }
        }
        guard !binaries.isEmpty else { return }

        let probe = binaries["system/bin/servicemanager"]
            ?? binaries["system/bin/linker"]
            ?? binaries["system/bin/app_process"]
            ?? binaries.values.first
        if let probe, let elf = ELFAnalyzer.analyze(probe) {
            report.elfABI = elf
            if let name = elf.cpuArchitectureName {
                report.cpuArchitecture = name
                if elf.isARM { report.architecture = elf.bitness == 64 ? .arm64 : .arm }
            } else if elf.isARM {
                report.cpuArchitecture = elf.bitness == 64 ? "ARM64" : "ARM32"
            }
            if let interpreter = elf.interpreter, !interpreter.isEmpty {
                report.findings.append("ELF interpreter: \(interpreter).")
            }
            if elf.isOldARM {
                report.findings.append("ELF attributes report \(elf.displayName); the ARMv6 compatibility sysctls will be enabled.")
            }
        }

        // Resolve DT_NEEDED against the ROM's own library names. Read only the
        // libraries that a checked binary actually needs.
        let libraryNames = normalized.keys.filter {
            $0.hasPrefix("system/lib/") || $0.hasPrefix("vendor/lib/") || $0.hasPrefix("system/lib64/")
        }
        var libraries: [String: Data] = [:]
        var neededNames = Set<String>()
        for data in binaries.values {
            if let elf = ELFAnalyzer.analyze(data) { neededNames.formUnion(elf.needed) }
        }
        for needed in neededNames {
            let suffix = "/" + (needed as NSString).lastPathComponent
            if let path = libraryNames.first(where: { $0.hasSuffix(suffix) }),
               let actual = normalized[path], let data = try? container.data(actual) {
                libraries[path] = data
                if let size = container.byteCount(actual) { declaredSizes[path] = Int(size) }
            }
        }
        let integrity = NativeLibraryIntegrity.check(binaries: binaries, libraries: libraries,
                                                     declaredSizes: declaredSizes)
        report.nativeIntegrity = integrity
        if !integrity.isHealthy {
            report.findings.append("Native library integrity: \(integrity.summary)")
        }
    }

    private static func readProperties(container: Container, normalized: [String: String]) -> [String: String] {
        let candidates = [
            "system/build.prop", "vendor/build.prop", "product/build.prop", "odm/build.prop",
            "system_ext/build.prop", "build.prop", "default.prop",
        ]
        var properties: [String: String] = [:]
        for candidate in candidates {
            guard let actual = normalized[candidate], let raw = try? container.data(actual),
                  raw.count <= 2 * 1024 * 1024 else { continue }
            for line in raw.toString().split(separator: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty, !trimmed.hasPrefix("#"), let equals = trimmed.firstIndex(of: "=") else { continue }
                let key = String(trimmed[..<equals]).trimmingCharacters(in: .whitespaces)
                let value = String(trimmed[trimmed.index(after: equals)...]).trimmingCharacters(in: .whitespaces)
                if properties[key] == nil { properties[key] = value }
            }
        }
        return properties
    }

    private static func architecture(abi: String, props: [String: String], names: [String: String], magic: [UInt8]?) -> KernelArchitecture? {
        let value = abi.lowercased()
        if value.hasPrefix("arm64") || value == "aarch64" { return .arm64 }
        if value.hasPrefix("armeabi") || value == "arm" { return .arm }
        if value.hasPrefix("x86_64") { return .x86_64 }
        if value == "x86" || value.hasPrefix("x86-") { return .x86 }
        if names["system/lib64/libc.so"] != nil || names["system/bin/app_process64"] != nil { return .arm64 }
        if names["system/lib/libc.so"] != nil || names["system/bin/app_process"] != nil { return .arm }
        if let magic { return architectureFromMagic(magic) }
        return nil
    }

    private static func architectureFromMagic(_ magic: [UInt8]) -> KernelArchitecture? {
        guard magic.count >= 20, magic[0] == 0x7F, magic[1] == 0x45, magic[2] == 0x4C, magic[3] == 0x46 else { return nil }
        switch UInt16(magic[18]) | UInt16(magic[19]) << 8 {
        case 3: return .x86
        case 62: return .x86_64
        case 40: return .arm
        case 183: return .arm64
        default: return nil
        }
    }

    private static func isSystemAsRoot(normalized: [String: String], props: [String: String]) -> Bool {
        if props["ro.build.system_root_image"] == "true" { return true }
        return normalized["system/build.prop"] == nil && normalized["build.prop"] != nil
            && normalized["init.rc"] != nil
    }

    private static func isPartitionImage(_ name: String) -> Bool {
        let lower = name.lowercased()
        let base = (lower as NSString).lastPathComponent
        return ["system.img", "vendor.img", "product.img", "system_ext.img", "odm.img", "super.img",
                "boot.img", "recovery.img", "userdata.img", "cache.img"].contains(base)
    }

    private static func detectOem(props: [String: String], names: [String]) -> OemFamily {
        let text = ([
            props["ro.product.brand"], props["ro.product.manufacturer"], props["ro.build.flavor"],
            props["ro.build.fingerprint"], props["ro.product.device"],
        ].compactMap { $0 }.joined(separator: " ") + " " + names.prefix(4000).joined(separator: " ")).lowercased()
        let table: [(OemFamily, [String])] = [
            (.samsung, ["samsung", "sec_", "touchwiz", "one ui"]),
            (.xiaomi, ["xiaomi", "redmi", "miui", "hyperos"]),
            (.huawei, ["huawei", "honor", "emui", "harmony"]),
            (.oppo, ["oppo", "realme", "coloros"]),
            (.vivo, ["vivo", "iqoo", "funtouch"]),
            (.oneplus, ["oneplus", "oxygenos"]),
            (.motorola, ["motorola", "moto ", "xt"]),
            (.htc, ["htc", "sense"]),
            (.sony, ["sony", "xperia"]),
            (.lg, ["lge", "lg-", "lg_"]),
            (.nokia, ["nokia", "hmd"]),
            (.google, ["google", "aosp", "pixel", "lineage", "bliss"]),
        ]
        for (family, needles) in table where needles.contains(where: text.contains) { return family }
        return .unknown
    }

    private static func preBootTier(_ report: RomReport) -> CompatTier {
        guard let architecture = report.architecture else { return .unsupported }
        switch architecture {
        case .arm64, .arm, .x86, .x86_64:
            return report.hasBootImage || !report.initScripts.isEmpty ? .untested : .untested
        }
    }
}

private extension Data {
    func toString() -> String { String(decoding: self, as: UTF8.self) }
}
