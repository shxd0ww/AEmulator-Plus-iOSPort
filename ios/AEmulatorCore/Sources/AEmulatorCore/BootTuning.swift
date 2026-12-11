import Foundation

/// Data-driven boot tuning. Values live in profiles.json; the built-in
/// defaults keep older profile files usable.
public struct BootTuning: Codable, Equatable, Sendable {
    public var jitTBSizeMB: Int
    public var noJITTBSizeMB: Int
    public var jitCPUCores: Int
    public var noJITCPUCores: Int
    public var jitMemoryMB: Int
    public var noJITMemoryMB: Int
    public var noJITWidth: Int
    public var noJITHeight: Int
    public var noJITDensity: Int
    public var preloadedClasses: [String]
    public var dexoptFlags: String
    public var verifyBytecode: Bool
    public var executionMode: String
    public var heapSizeMB: Int
    public var heapStartSizeMB: Int
    public var heapGrowthLimitMB: Int
    public var snapshotEnabled: Bool
    public var heartbeatSeconds: Int

    public init(
        jitTBSizeMB: Int = 256,
        noJITTBSizeMB: Int = 32,
        jitCPUCores: Int = 2,
        noJITCPUCores: Int = 1,
        jitMemoryMB: Int = 1024,
        noJITMemoryMB: Int = 1024,
        noJITWidth: Int = 320,
        noJITHeight: Int = 480,
        noJITDensity: Int = 160,
        preloadedClasses: [String] = BootTuning.minimalPreloadedClasses,
        dexoptFlags: String = "v=n,o=n",
        verifyBytecode: Bool = false,
        executionMode: String = "int:fast",
        heapSizeMB: Int = 128,
        heapStartSizeMB: Int = 16,
        heapGrowthLimitMB: Int = 96,
        snapshotEnabled: Bool = true,
        heartbeatSeconds: Int = 5
    ) {
        self.jitTBSizeMB = jitTBSizeMB
        self.noJITTBSizeMB = noJITTBSizeMB
        self.jitCPUCores = jitCPUCores
        self.noJITCPUCores = noJITCPUCores
        self.jitMemoryMB = jitMemoryMB
        self.noJITMemoryMB = noJITMemoryMB
        self.noJITWidth = noJITWidth
        self.noJITHeight = noJITHeight
        self.noJITDensity = noJITDensity
        self.preloadedClasses = preloadedClasses
        self.dexoptFlags = dexoptFlags
        self.verifyBytecode = verifyBytecode
        self.executionMode = executionMode
        self.heapSizeMB = heapSizeMB
        self.heapStartSizeMB = heapStartSizeMB
        self.heapGrowthLimitMB = heapGrowthLimitMB
        self.snapshotEnabled = snapshotEnabled
        self.heartbeatSeconds = heartbeatSeconds
    }

    /// A deliberately short list. Dalvik resolves the rest lazily; preloading
    /// thousands of framework classes is the dominant TCI boot cost.
    public static let minimalPreloadedClasses = [
        "java.lang.Object",
        "java.lang.String",
        "java.lang.Class",
        "java.lang.System",
        "java.lang.Throwable",
        "java.lang.Exception",
        "java.lang.RuntimeException",
        "java.lang.StringBuilder",
        "java.util.ArrayList",
        "java.util.HashMap",
        "java.lang.Thread",
        "android.app.Activity",
        "android.content.Context",
        "android.view.View",
        "android.view.ViewGroup",
        "android.widget.TextView",
    ]

    /// Used only by the zygote lean-preload recovery step.
    public static let leanPreloadedClasses = [
        "java.lang.Object",
        "java.lang.String",
        "java.lang.Class",
        "java.lang.System",
        "java.lang.Throwable",
        "java.lang.Thread",
        "android.app.Activity",
        "android.content.Context",
    ]

    public var defaultPropOverrides: [String] {
        [
            "dalvik.vm.dexopt-flags=\(dexoptFlags)",
            "dalvik.vm.verify-bytecode=\(verifyBytecode ? "true" : "false")",
            "dalvik.vm.execution-mode=\(executionMode)",
            "dalvik.vm.heapsize=\(heapSizeMB)m",
            "dalvik.vm.heapstartsize=\(heapStartSizeMB)m",
            "dalvik.vm.heapgrowthlimit=\(heapGrowthLimitMB)m",
        ]
    }
}

public struct EffectiveBoot: Sendable {
    public var profile: HardwareProfile
    public var settings: RomSettings
    public var tuning: BootTuning
    public var acceleration: AccelerationKind

    public init(profile: HardwareProfile, settings: RomSettings,
                tuning: BootTuning, acceleration: AccelerationKind) {
        self.profile = profile
        self.settings = settings
        self.tuning = tuning
        self.acceleration = acceleration
    }
}

public extension HardwareProfile {
    var resolvedBootTuning: BootTuning { bootTuning ?? BootTuning() }

    /// Applies the light profile when QEMU has no JIT. This is the only place
    /// that decides to shrink the display or add RAM for TCI.
    func effective(acceleration: AccelerationKind, settings input: RomSettings) -> EffectiveBoot {
        let tuning = resolvedBootTuning
        var profile = self
        var settings = input
        let isSlow = acceleration == .tciInterpreter

        if isSlow {
            profile.memoryMB = max(profile.memoryMB, tuning.noJITMemoryMB)
            profile.cpuCores = max(1, min(profile.cpuCores, tuning.noJITCPUCores))
            profile.accel = "tcg,thread=single"
            if settings.width <= 0 || settings.height <= 0 {
                settings.width = tuning.noJITWidth
                settings.height = tuning.noJITHeight
                settings.density = tuning.noJITDensity
            }
        } else {
            profile.memoryMB = max(profile.memoryMB, tuning.jitMemoryMB)
            profile.cpuCores = max(profile.cpuCores, tuning.jitCPUCores)
            profile.accel = "tcg,thread=multi,tb-size=\(tuning.jitTBSizeMB)"
        }
        if settings.ramMB > 0 {
            profile.memoryMB = max(profile.memoryMB, settings.ramMB)
        }
        return EffectiveBoot(profile: profile, settings: settings.clamped(),
                             tuning: tuning, acceleration: acceleration)
    }
}
