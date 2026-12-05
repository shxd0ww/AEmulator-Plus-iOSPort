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

/// Data-driven QEMU hardware profile. The app never hardcodes a machine/device
/// list per ROM; the selector chooses one of these records.
public struct HardwareProfile: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var title: String
    public var architecture: KernelArchitecture
    public var machine: String
    public var cpu: String
    public var gicVersion: Int
    public var memoryMB: Int
    public var cpuCores: Int
    public var displayDevice: String
    public var fallbackDisplayDevice: String?
    public var devices: [String]
    public var accel: String
    public var kernelFamily: String
    public var notes: String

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

    public func qemuArguments(
        kernel: URL?,
        initrd: URL?,
        drives: [QemuDrive],
        serial: URL,
        vncPort: UInt16,
        append: String,
        availableDriveIDs: Set<String>? = nil
    ) -> [String] {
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
            displayDevice: "virtio-gpu-pci,id=video0", fallbackDisplayDevice: "ramfb",
            devices: ["qemu-xhci", "usb-tablet", "virtio-blk-pci,drive=system,id=system",
                      "virtio-blk-pci,drive=data,id=data", "virtio-net-pci,netdev=net0",
                      "virtio-rng-pci", "virtio-keyboard-pci", "virtio-tablet-pci", "virtio-serial-pci"],
            accel: "tcg,thread=multi,tb-size=256", kernelFamily: "gki-5.15",
            notes: "Default for arm64 Android 12+."
        ),
        HardwareProfile(
            id: "android-arm32-virt", title: "ARMv7 Android / virt", architecture: .arm,
            machine: "virt", cpu: "cortex-a15", gicVersion: 2, memoryMB: 1024, cpuCores: 2,
            displayDevice: "virtio-gpu-pci,id=video0", fallbackDisplayDevice: "ramfb",
            devices: ["qemu-xhci", "usb-tablet", "virtio-blk-pci,drive=system,id=system",
                      "virtio-blk-pci,drive=data,id=data", "virtio-net-pci,netdev=net0",
                      "virtio-rng-pci", "virtio-keyboard-pci", "virtio-tablet-pci", "virtio-serial-pci"],
            accel: "tcg,thread=multi,tb-size=128", kernelFamily: "android-4.19-arm32",
            notes: "Legacy 32-bit ROMs."
        ),
        HardwareProfile(
            id: "android-x86_64-pc", title: "x86_64 Android / pc", architecture: .x86_64,
            machine: "pc", cpu: "max", gicVersion: 0, memoryMB: 2048, cpuCores: 2,
            displayDevice: "VGA,id=video0", fallbackDisplayDevice: "virtio-vga",
            devices: ["qemu-xhci", "usb-tablet", "virtio-blk-pci,drive=system,id=system",
                      "virtio-net-pci,netdev=net0", "virtio-rng-pci"],
            accel: "tcg,thread=multi,tb-size=128", kernelFamily: "android-x86-4.19",
            notes: "Android-x86, BlissOS, Phoenix."
        ),
    ]
}
