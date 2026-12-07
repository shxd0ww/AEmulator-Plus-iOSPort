import Foundation

/// A guest screen size. `0 × 0` means "follow whatever the guest reports".
public struct DisplayResolution: Identifiable, Hashable, Sendable {
    public let width: Int
    public let height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    public var id: String { "\(width)x\(height)" }
    public var isAutomatic: Bool { width <= 0 || height <= 0 }
    public var label: String { isAutomatic ? "Automatic (guest)" : "\(width)×\(height)" }
    public var aspectRatio: Double? {
        guard width > 0, height > 0 else { return nil }
        return Double(width) / Double(height)
    }

    public static let automatic = DisplayResolution(width: 0, height: 0)

    /// The portrait sizes AEmulator Plus offers, in its order.
    public static let portrait: [DisplayResolution] = [
        (280, 280), (320, 320), (360, 360), (320, 480), (480, 800),
        (540, 960), (720, 1280), (720, 1560), (768, 1280), (1080, 1920),
        (1536, 2048), (1080, 2160), (1080, 2340), (1080, 2400), (1200, 2560),
        (1440, 2560), (1800, 2560), (1440, 2960), (1440, 3200),
    ].map { DisplayResolution(width: $0.0, height: $0.1) }

    public static let landscape: [DisplayResolution] = portrait
        .filter { $0.width != $0.height }
        .map { DisplayResolution(width: $0.height, height: $0.width) }

    public static let all: [DisplayResolution] = [automatic] + portrait + landscape
}

public enum RomMemoryMode: String, Codable, CaseIterable, Hashable, Identifiable, Sendable {
    case light
    case medium
    case aggressive

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .light: return "Light"
        case .medium: return "Medium"
        case .aggressive: return "Aggressive"
        }
    }
}

/// Per-ROM settings. The display, RAM and CPU values are applied to the QEMU
/// guest; guest-side switches are stored so an imported AEmulator Plus setup
/// keeps its intent, even where the system engine cannot enforce them.
public struct RomSettings: Codable, Equatable, Sendable {
    public var width: Int
    public var height: Int
    public var density: Int
    public var refreshRate: Int
    public var keepScreenOn: Bool

    public var gpu: Bool
    public var hwui: Bool
    public var jit: Bool
    public var fullDexopt: Bool

    public var ramMB: Int
    public var cpuCores: Int
    public var lowRam: Bool
    public var memoryMode: RomMemoryMode

    public var netProxy: Bool
    public var netDebug: Bool
    public var vpn: Bool

    /// Diagnostic profile: keep a crashing core service alive so init and
    /// logcat can report the real cause instead of rebooting into recovery.
    /// Optional so settings saved before this field decode unchanged.
    public var nonFatalCriticalServices: Bool?

    /// Optional so older persisted settings decode unchanged.
    public var snapshot: SnapshotSettings?

    /// Scripted serial diagnostics. The guest init glue runs the evidence
    /// commands before Android init and prints them to the captured UART.
    public var debugBoot: Bool?
    /// Last automatic compatibility fallback used for this ROM.
    public var bootFallbackStage: BootFallbackStage?
    /// Explicit CPU override for the fallback ladder.
    public var cpuModelOverride: String?
    /// Explicit kernel family override; ignored when that family is not bundled.
    public var kernelFamilyOverride: String?
    /// Walk the compatibility ladder once per failed native-service boot.
    public var autoFallback: Bool?
    /// Last graphics bring-up step. Kept optional for older saved settings.
    public var graphicsBringupStage: GraphicsBringupStage?
    /// Last zygote recovery step. Kept optional for older saved settings.
    public var zygoteRecoveryStage: ZygoteRecoveryStage?

    public var keyboard: Bool
    public var mouse: Bool
    public var trackball: Bool
    public var showNavBar: Bool
    public var showFrame: Bool

    public init() {
        width = 0
        height = 0
        density = 0
        refreshRate = 60
        keepScreenOn = true
        gpu = true
        hwui = true
        jit = true
        fullDexopt = false
        ramMB = 0
        cpuCores = 2
        lowRam = false
        memoryMode = .medium
        netProxy = true
        netDebug = false
        vpn = true
        nonFatalCriticalServices = true
        debugBoot = false
        bootFallbackStage = nil
        cpuModelOverride = nil
        kernelFamilyOverride = nil
        autoFallback = true
        graphicsBringupStage = nil
        zygoteRecoveryStage = nil
        keyboard = false
        mouse = false
        trackball = false
        showNavBar = true
        showFrame = false
    }

    /// Fill a zero (automatic) geometry from the ROM's own build.prop, then
    /// from the hardware profile's phone-era default. Explicit user values
    /// always win. The same numbers feed QEMU's xres/yres and the kernel
    /// `video=` argument so SurfaceFlinger, gralloc and the app agree.
    public func resolvingAutomaticDisplay(profile: HardwareProfile, buildProp: String?) -> RomSettings {
        var value = self
        var props: [String: String] = [:]
        for line in (buildProp ?? "").split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("#"), let equals = trimmed.firstIndex(of: "=") else { continue }
            let key = String(trimmed[..<equals]).trimmingCharacters(in: .whitespaces)
            let raw = String(trimmed[trimmed.index(after: equals)...]).trimmingCharacters(in: .whitespaces)
            props[key] = raw
        }
        func integer(_ keys: [String]) -> Int? {
            for key in keys {
                if let value = props[key].flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }), value > 0 {
                    return value
                }
            }
            return nil
        }
        if value.density <= 0 {
            value.density = integer(["ro.sf.lcd_density", "qemu.sf.lcd_density", "ro.sf.lcd_density"])
                ?? profile.defaultDisplayDensity ?? 240
        }
        if value.width <= 0 || value.height <= 0 {
            let width = integer(["ro.sf.lcd_width", "persist.sys.resolution.width"])
            let height = integer(["ro.sf.lcd_height", "persist.sys.resolution.height"])
            if let width, let height {
                value.width = value.width > 0 ? value.width : width
                value.height = value.height > 0 ? value.height : height
            } else {
                // Density is the most reliable signal in pre-4.0 ROMs. A
                // 160-dpi device is a lean 320x480 phone; 240-dpi is 480x800.
                let inferred: (Int, Int)
                switch value.density {
                case ...160: inferred = (320, 480)
                case ...240: inferred = (480, 800)
                case ...320: inferred = (720, 1280)
                default: inferred = (1080, 1920)
                }
                let hasRomGeometry = props.keys.contains("ro.sf.lcd_density")
                    || props.keys.contains("qemu.sf.lcd_density")
                let fallback = hasRomGeometry
                    ? inferred
                    : (profile.defaultDisplayWidth ?? inferred.0, profile.defaultDisplayHeight ?? inferred.1)
                if value.width <= 0 { value.width = fallback.0 }
                if value.height <= 0 { value.height = fallback.1 }
            }
        }
        return value
    }

    public var resolution: DisplayResolution {
        DisplayResolution(width: width, height: height)
    }

    public var resolutionLabel: String { resolution.label }

    public var aspectRatio: Double? { resolution.aspectRatio }

    public var snapshotSettings: SnapshotSettings {
        snapshot ?? SnapshotSettings()
    }

    public var activeFallbackStage: BootFallbackStage { bootFallbackStage ?? .baseline }

    public var aslrDisabled: Bool {
        switch activeFallbackStage {
        case .baseline: return false
        case .noASLR, .armv6Compat, .cpuCortexA7, .cpuMax, .alternateKernel: return true
        }
    }

    public var armv6CompatibilitySysctls: Bool {
        switch activeFallbackStage {
        case .baseline, .noASLR: return false
        case .armv6Compat, .cpuCortexA7, .cpuMax, .alternateKernel: return true
        }
    }

    public var resolvedCPUModel: String? {
        cpuModelOverride ?? {
            switch activeFallbackStage {
            case .baseline, .noASLR, .armv6Compat: return nil
            case .cpuCortexA7: return "cortex-a7"
            case .cpuMax: return "max"
            case .alternateKernel: return "cortex-a7"
            }
        }()
    }

    public var activeGraphicsStage: GraphicsBringupStage {
        graphicsBringupStage ?? .baseline
    }

    public var activeZygoteStage: ZygoteRecoveryStage {
        zygoteRecoveryStage ?? .baseline
    }

    public var zygoteRecoveryProperties: [String] {
        activeZygoteStage.properties
    }

    public var zygoteRecoveryCommandLineFlags: [String] {
        activeZygoteStage.commandLineFlags
    }

    /// Properties consumed by Android's surface flinger, gralloc and Dalvik.
    /// They are appended to the generated default.prop; the ROM's own values
    /// never override a selected ladder step.
    public var graphicsDefaultProperties: [String] {
        var values: [String] = []
        switch activeGraphicsStage {
        case .baseline:
            break
        case .softwareGralloc, .hwcDisabled, .fbRGB565, .fbRGBA8888, .fbBGRA,
             .lowerResolution, .moreGuestRAM, .dalvikJITOff, .armv6GraphicsCompat, .alternateKernelCPU:
            values += [
                "ro.hardware.gralloc=default",
                "debug.sf.hw=0",
                "debug.egl.hw=0",
                "ro.kernel.qemu.gles=0",
            ]
        }
        switch activeGraphicsStage {
        case .hwcDisabled, .fbRGB565, .fbRGBA8888, .fbBGRA, .lowerResolution,
             .moreGuestRAM, .dalvikJITOff, .armv6GraphicsCompat, .alternateKernelCPU:
            values += [
                "debug.sf.disable_hwc=1",
                "persist.sys.disable_hwc=1",
                "debug.sf.no_hw_vsync=1",
            ]
        default:
            break
        }
        switch activeGraphicsStage {
        case .fbRGB565:
            values += ["debug.sf.fb.format=RGB_565"]
        case .fbRGBA8888:
            values += ["debug.sf.fb.format=RGBA_8888"]
        case .fbBGRA:
            values += ["debug.sf.fb.format=BGRA_8888"]
        default:
            break
        }
        if activeGraphicsStage == .dalvikJITOff {
            values += [
                "dalvik.vm.usejit=false",
                "dalvik.vm.execution-mode=int:portable",
                "dalvik.vm.jit.codecachesize=0",
            ]
        }
        return values
    }

    public var videoBitsPerPixel: Int? {
        switch activeGraphicsStage {
        case .fbRGB565: return 16
        case .fbRGBA8888, .fbBGRA: return 32
        default: return nil
        }
    }

    public func applying(_ stage: GraphicsBringupStage) -> RomSettings {
        var value = self
        value.graphicsBringupStage = stage
        switch stage {
        case .lowerResolution:
            value.width = value.width > 0 ? min(value.width, 640) : 640
            value.height = value.height > 0 ? min(value.height, 480) : 480
            value.density = value.density > 0 ? min(value.density, 120) : 120
        case .moreGuestRAM:
            value.ramMB = max(2048, value.ramMB)
        case .dalvikJITOff:
            value.jit = false
        case .armv6GraphicsCompat:
            value.bootFallbackStage = .armv6Compat
        case .alternateKernelCPU:
            value.bootFallbackStage = .cpuCortexA7
        default:
            break
        }
        return value
    }

    public func applying(_ stage: ZygoteRecoveryStage) -> RomSettings {
        var value = self
        value.zygoteRecoveryStage = stage
        switch stage {
        case .jitOff:
            value.jit = false
        case .biggerHeap:
            value.ramMB = max(2048, value.ramMB)
        default:
            break
        }
        return value
    }

    public func applying(_ stage: BootFallbackStage) -> RomSettings {
        var value = self
        value.bootFallbackStage = stage
        return value
    }

    public func clamped() -> RomSettings {
        var value = self
        if value.width > 0 { value.width = min(max(value.width, 240), 3840) }
        if value.height > 0 { value.height = min(max(value.height, 240), 3840) }
        if value.width == 0 || value.height == 0 {
            value.width = 0
            value.height = 0
        }
        if value.density > 0 { value.density = min(max(value.density, 80), 640) }
        value.refreshRate = min(max(value.refreshRate, 10), 240)
        if value.ramMB > 0 { value.ramMB = min(max(value.ramMB, 256), 8192) }
        value.cpuCores = min(max(value.cpuCores, 1), 8)
        return value
    }
}
