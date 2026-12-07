import Foundation

public struct QemuDrive: Codable, Equatable, Sendable {
    public var id: String
    public var path: String
    public var readOnly: Bool

    public init(id: String, path: String, readOnly: Bool = true) {
        self.id = id
        self.path = path
        self.readOnly = readOnly
    }
}

/// Per-profile boot deadlines. Phone ROMs are much slower than AOSP under
/// TCG, so these are data rather than one global timeout.
public struct BootTimeouts: Codable, Equatable, Sendable {
    public var firstSerialSeconds: TimeInterval
    public var userspaceSeconds: TimeInterval
    public var servicesSeconds: TimeInterval
    public var graphicsSeconds: TimeInterval
    public var hangSeconds: TimeInterval
    public var heartbeatSeconds: TimeInterval

    public init(firstSerialSeconds: TimeInterval = 90,
                userspaceSeconds: TimeInterval = 120,
                servicesSeconds: TimeInterval = 180,
                graphicsSeconds: TimeInterval = 300,
                hangSeconds: TimeInterval = 60,
                heartbeatSeconds: TimeInterval = 15) {
        self.firstSerialSeconds = firstSerialSeconds
        self.userspaceSeconds = userspaceSeconds
        self.servicesSeconds = servicesSeconds
        self.graphicsSeconds = graphicsSeconds
        self.hangSeconds = hangSeconds
        self.heartbeatSeconds = heartbeatSeconds
    }

    private enum CodingKeys: String, CodingKey {
        case firstSerialSeconds, userspaceSeconds, servicesSeconds
        case graphicsSeconds, hangSeconds, heartbeatSeconds
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = BootTimeouts()
        firstSerialSeconds = try values.decodeIfPresent(TimeInterval.self, forKey: .firstSerialSeconds) ?? defaults.firstSerialSeconds
        userspaceSeconds = try values.decodeIfPresent(TimeInterval.self, forKey: .userspaceSeconds) ?? defaults.userspaceSeconds
        servicesSeconds = try values.decodeIfPresent(TimeInterval.self, forKey: .servicesSeconds) ?? defaults.servicesSeconds
        graphicsSeconds = try values.decodeIfPresent(TimeInterval.self, forKey: .graphicsSeconds) ?? defaults.graphicsSeconds
        hangSeconds = try values.decodeIfPresent(TimeInterval.self, forKey: .hangSeconds) ?? defaults.hangSeconds
        heartbeatSeconds = try values.decodeIfPresent(TimeInterval.self, forKey: .heartbeatSeconds) ?? defaults.heartbeatSeconds
    }
}

public enum FirmwareMode: String, Codable, CaseIterable, Sendable {
    /// Direct kernel boot: QEMU supplies no firmware, so ramfb cannot be set up.
    case none
    /// UEFI/edk2 firmware is used; ramfb is valid.
    case uefi
}

public enum HardwareProfileError: Error, LocalizedError, Equatable {
    case invalidDisplay(String)
    case invalidConsole(String)

    public var errorDescription: String? {
        switch self {
        case .invalidDisplay(let reason): return "Invalid display profile: \(reason)"
        case .invalidConsole(let reason): return "Invalid console profile: \(reason)"
        }
    }
}

/// Data-driven QEMU hardware profile. The app never hardcodes a machine/device
/// list per ROM; the selector chooses one of these records.
public struct HardwareProfile: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var title: String
    public var architecture: KernelArchitecture
    public var machine: String
    /// Optional for backward compatibility: missing means direct kernel boot.
    public var firmware: FirmwareMode?
    public var cpu: String
    public var gicVersion: Int
    public var memoryMB: Int
    public var cpuCores: Int
    public var displayDevice: String
    /// Phone-era default when the ROM's build.prop has no usable geometry.
    public var defaultDisplayWidth: Int?
    public var defaultDisplayHeight: Int?
    public var defaultDisplayDensity: Int?
    public var fallbackDisplayDevice: String?
    public var devices: [String]
    public var accel: String
    public var kernelFamily: String
    public var notes: String
    public var bootTimeouts: BootTimeouts? = nil
    public var bootTuning: BootTuning? = nil

    public var resolvedBootTimeouts: BootTimeouts { bootTimeouts ?? BootTimeouts() }

    public var qemuBinary: String {
        switch architecture {
        case .x86, .x86_64: return "qemu-system-x86_64"
        case .arm, .arm64: return "qemu-system-aarch64"
        }
    }

    public var framework: String {
        switch architecture {
        case .x86, .x86_64: return "qemu-x86_64-softmmu"
        case .arm, .arm64: return "qemu-aarch64-softmmu"
        }
    }

    public var isDirectKernel: Bool { firmware == nil || firmware == .none }

    public var consoleDevice: String {
        switch architecture {
        case .arm, .arm64: return "ttyAMA0"
        case .x86, .x86_64: return "ttyS0"
        }
    }

    /// Returns every reason this profile would produce a dead display. An
    /// empty list means the display device/firmware/console combination is
    /// allowed.
    public func displayValidationIssues(append: String = "") -> [String] {
        var issues: [String] = []
        let display = displayDevice.lowercased()
        let graphicDevices = devices.filter { device in
            let lower = device.lowercased()
            return lower.contains("virtio-gpu") || lower.contains("ramfb")
                || lower.contains("vga") || lower.contains("bochs") || lower.contains("cirrus")
        }
        if displayDevice.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append("no display device is selected")
        }
        if !graphicDevices.isEmpty {
            issues.append("a second graphic device is also in devices: \(graphicDevices.joined(separator: ", "))")
        }
        if display.contains("ramfb") {
            if isDirectKernel {
                issues.append("ramfb requires UEFI firmware; direct kernel boot has no firmware to initialise it (use virtio-gpu-pci)")
            }
            if display.contains("virtio-gpu") {
                issues.append("ramfb and virtio-gpu are both selected in one machine")
            }
        }
        switch architecture {
        case .arm, .arm64:
            if display.contains("vga") {
                issues.append("aarch64 virt must not use x86 VGA")
            }
            if !display.contains("virtio-gpu") && !(firmware == .uefi && display.contains("ramfb")) {
                issues.append("aarch64 requires virtio-gpu-pci for direct boot, or UEFI + ramfb")
            }
        case .x86, .x86_64:
            if display.contains("ramfb") {
                issues.append("x86 profiles use std VGA or virtio-vga, not ramfb")
            }
            if !display.contains("vga") {
                issues.append("x86 requires std VGA or virtio-vga")
            }
        }
        let console = append.lowercased()
        if !console.contains("console=tty0") {
            issues.append("kernel command line must include console=tty0")
        }
        if !console.contains("console=\(consoleDevice.lowercased())") {
            issues.append("kernel command line must include console=\(consoleDevice)")
        }
        return issues
    }

    /// Adds the framebuffer console without removing the caller's serial
    /// console. Both must be present so kernel text is visible on screen and
    /// captured on the serial log.
    public func normalisedAppend(_ append: String) -> String {
        var result = append.trimmingCharacters(in: .whitespacesAndNewlines)
        if !result.lowercased().contains("console=tty0") {
            result += (result.isEmpty ? "" : " ") + "console=tty0"
        }
        if !result.lowercased().contains("console=\(consoleDevice.lowercased())") {
            result += (result.isEmpty ? "" : " ") + "console=\(consoleDevice)"
        }
        return result
    }

    public func validatedQemuArguments(
        kernel: URL?,
        initrd: URL?,
        drives: [QemuDrive],
        serial: URL,
        vncPort: UInt16,
        qmpPort: UInt16 = 0,
        append: String,
        availableDriveIDs: Set<String>? = nil
    ) throws -> [String] {
        let normalised = normalisedAppend(append)
        let issues = displayValidationIssues(append: normalised)
        if !issues.isEmpty {
            throw HardwareProfileError.invalidDisplay(issues.joined(separator: "; "))
        }
        return qemuArguments(kernel: kernel, initrd: initrd, drives: drives, serial: serial,
                             vncPort: vncPort, qmpPort: qmpPort,
                             append: normalised,
                             availableDriveIDs: availableDriveIDs)
    }

    public func qemuArguments(
        kernel: URL?,
        initrd: URL?,
        drives: [QemuDrive],
        serial: URL,
        vncPort: UInt16,
        qmpPort: UInt16 = 0,
        append: String,
        availableDriveIDs: Set<String>? = nil
    ) -> [String] {
        let append = normalisedAppend(append)
        let machineSpec = gicVersion > 0 ? "\(machine),gic-version=\(gicVersion)" : machine
        var args = [
            qemuBinary,
            "-machine", machineSpec,
            "-accel", accel,
            "-smp", "\(max(1, cpuCores))",
            "-m", "\(max(256, memoryMB))",
            "-nodefaults",
            "-display", "none",
            "-vnc", "127.0.0.1:\(max(1, Int(vncPort) - 5900))",
            "-serial", "file:\(serial.path)",
            "-monitor", "none",
            "-no-reboot",
        ]
        if qmpPort > 0 {
            args += ["-qmp", "tcp:127.0.0.1:\(qmpPort),server=on,wait=off"]
        }
        if !cpu.isEmpty { args += ["-cpu", cpu] }
        for drive in drives {
            args += ["-drive", "file=\(drive.path),if=none,id=\(drive.id),format=raw\(drive.readOnly ? ",readonly=on" : "")"]
        }
        args += ["-device", displayDevice]
        let driveIDs = availableDriveIDs ?? Set(drives.map(\.id))
        for device in devices {
            if let range = device.range(of: "drive=") {
                let rest = device[range.upperBound...]
                let id = rest.prefix { $0 != "," }
                if !driveIDs.contains(String(id)) { continue }
            }
            args += ["-device", device]
        }
        args += ["-netdev", "user,id=net0"]
        if let kernel { args += ["-kernel", kernel.path] }
        if let initrd { args += ["-initrd", initrd.path] }
        if !append.isEmpty { args += ["-append", append] }
        return args
    }
}

public struct HardwareProfileCatalog: Codable, Sendable {
    public var schema: Int
    public var profiles: [HardwareProfile]
}

public enum HardwareProfileStore {
    public static func load() -> [HardwareProfile] {
        guard let url = Bundle.module.url(forResource: "profiles", withExtension: "json", subdirectory: "Profiles")
                ?? Bundle.module.url(forResource: "profiles", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let catalog = try? JSONDecoder().decode(HardwareProfileCatalog.self, from: data)
        else { return builtIn }
        return catalog.profiles
    }

    public static func select(for report: RomReport) -> HardwareProfile {
        let profiles = load()
        let architecture = report.architecture ?? .arm64
        let wanted: String
        switch architecture {
        case .arm64: wanted = "arm64"
        case .arm: wanted = "arm"
        case .x86, .x86_64: wanted = "x86_64"
        }
        return profiles.first { $0.architecture.rawValue == wanted } ?? builtIn[0]
    }

    public static let builtIn: [HardwareProfile] = [
        HardwareProfile(
            id: "android-aarch64-virt", title: "AArch64 Android / virt", architecture: .arm64,
            machine: "virt", cpu: "max", gicVersion: 3, memoryMB: 2048, cpuCores: 2,
            displayDevice: "virtio-gpu-pci,id=video0", defaultDisplayWidth: 1080, defaultDisplayHeight: 1920,
            defaultDisplayDensity: 320, fallbackDisplayDevice: "ramfb",
            devices: ["qemu-xhci", "usb-tablet", "virtio-blk-pci,drive=system,id=system",
                      "virtio-blk-pci,drive=data,id=data", "virtio-net-pci,netdev=net0",
                      "virtio-rng-pci", "virtio-keyboard-pci", "virtio-tablet-pci", "virtio-serial-pci"],
            accel: "tcg,thread=multi,tb-size=256", kernelFamily: "gki-5.15",
            notes: "Default for arm64 Android 12+."
        ),
        HardwareProfile(
            id: "android-aarch64-uefi-ramfb", title: "AArch64 Android / UEFI + ramfb", architecture: .arm64,
            machine: "virt", firmware: .uefi, cpu: "max", gicVersion: 3, memoryMB: 2048, cpuCores: 2,
            displayDevice: "ramfb", defaultDisplayWidth: 1080, defaultDisplayHeight: 1920,
            defaultDisplayDensity: 320, fallbackDisplayDevice: "virtio-gpu-pci,id=video0",
            devices: ["qemu-xhci", "usb-tablet", "virtio-blk-pci,drive=system,id=system",
                      "virtio-blk-pci,drive=data,id=data", "virtio-net-pci,netdev=net0",
                      "virtio-rng-pci", "virtio-keyboard-pci", "virtio-tablet-pci", "virtio-serial-pci"],
            accel: "tcg,thread=multi,tb-size=256", kernelFamily: "gki-5.15",
            notes: "Only for UEFI firmware; ramfb is never configured by direct kernel boot."
        ),
        HardwareProfile(
            id: "android-arm32-virt", title: "ARMv7 Android / virt", architecture: .arm,
            machine: "virt", cpu: "cortex-a15", gicVersion: 2, memoryMB: 1024, cpuCores: 2,
            displayDevice: "virtio-gpu-pci,id=video0", defaultDisplayWidth: 480, defaultDisplayHeight: 800,
            defaultDisplayDensity: 240, fallbackDisplayDevice: "ramfb",
            devices: ["qemu-xhci", "usb-tablet", "virtio-blk-pci,drive=system,id=system",
                      "virtio-blk-pci,drive=data,id=data", "virtio-net-pci,netdev=net0",
                      "virtio-rng-pci", "virtio-keyboard-pci", "virtio-tablet-pci", "virtio-serial-pci"],
            accel: "tcg,thread=multi,tb-size=128", kernelFamily: "android-4.19-arm32",
            notes: "Legacy 32-bit ROMs."
        ),
        HardwareProfile(
            id: "android-x86_64-pc", title: "x86_64 Android / pc", architecture: .x86_64,
            machine: "pc", cpu: "max", gicVersion: 0, memoryMB: 2048, cpuCores: 2,
            displayDevice: "VGA,id=video0", defaultDisplayWidth: 1024, defaultDisplayHeight: 768,
            defaultDisplayDensity: 160, fallbackDisplayDevice: "virtio-vga",
            devices: ["qemu-xhci", "usb-tablet", "virtio-blk-pci,drive=system,id=system",
                      "virtio-net-pci,netdev=net0", "virtio-rng-pci"],
            accel: "tcg,thread=multi,tb-size=128", kernelFamily: "android-x86-4.19",
            notes: "Android-x86, BlissOS, Phoenix."
        ),
    ]
}
