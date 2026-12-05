import Foundation

public enum BootFailureClass: String, Codable, CaseIterable, Sendable {
    case none
    case kernelPanic
    case initCrashLoop
    case zygoteRestart
    case systemServerDeath
    case surfaceFlingerDeath
    case bootAnimationStuck
    case noFramebuffer
    case displayInactive
    case watchdogReboot
    case outOfMemory
    case selinuxDenial
    case unknown

    public var title: String {
        switch self {
        case .none: return "No failure detected"
        case .kernelPanic: return "Kernel panic"
        case .initCrashLoop: return "init crash loop"
        case .zygoteRestart: return "zygote restart"
        case .systemServerDeath: return "system_server death"
        case .surfaceFlingerDeath: return "SurfaceFlinger death"
        case .bootAnimationStuck: return "boot animation stuck"
        case .noFramebuffer: return "no framebuffer"
        case .displayInactive: return "display inactive"
        case .watchdogReboot: return "watchdog reboot"
        case .outOfMemory: return "out of memory"
        case .selinuxDenial: return "SELinux denial"
        case .unknown: return "unknown failure"
        }
    }
}

public struct BootAssessment: Codable, Equatable, Sendable {
    public var failure: BootFailureClass
    public var bootCompleted: Bool
    public var frameVisible: Bool
    public var evidence: [String]
    public var suggestedFixes: [AdapterFix]
    public var tier: CompatTier

    public init(failure: BootFailureClass, bootCompleted: Bool, frameVisible: Bool,
                evidence: [String], suggestedFixes: [AdapterFix], tier: CompatTier) {
        self.failure = failure
        self.bootCompleted = bootCompleted
        self.frameVisible = frameVisible
        self.evidence = evidence
        self.suggestedFixes = suggestedFixes
        self.tier = tier
    }
}

public struct AdapterFix: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var action: String
    public var reason: String
    public var rank: Int

    public init(id: String, action: String, reason: String, rank: Int) {
        self.id = id
        self.action = action
        self.reason = reason
        self.rank = rank
    }
}

public enum BootLogClassifier {
    public static func classify(serial: String, logcat: String = "", bootCompleted: Bool = false, frameVisible: Bool = false) -> BootAssessment {
        let text = (serial + "\n" + logcat).lowercased()
        var evidence: [String] = []
        let lines = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }

        func first(_ needle: String, requiring required: [String] = []) -> String? {
            lines.first { line in
                line.contains(needle) && required.allSatisfy(line.contains)
            }
        }

        if let line = first("kernel panic") ?? first("panic - not syncing") {
            evidence.append(line)
            return assessment(.kernelPanic, bootCompleted, frameVisible, evidence)
        }
        if let line = first("watchdog") ?? first("reboot: restarting") {
            evidence.append(line)
            return assessment(.watchdogReboot, bootCompleted, frameVisible, evidence)
        }
        if let line = first("lowmemorykiller") ?? first("out of memory") ?? first("oom-kill") {
            evidence.append(line)
            return assessment(.outOfMemory, bootCompleted, frameVisible, evidence)
        }
        if let line = first("display output is not active") ?? first("guest has not initialized the display") {
            evidence.append(line)
            return assessment(.displayInactive, bootCompleted, frameVisible, evidence)
        }
        if let line = first("surfaceflinger", requiring: ["died"])
            ?? first("surfaceflinger", requiring: ["fatal"])
            ?? first("surfaceflinger", requiring: ["crash"]) {
            evidence.append(line)
            return assessment(.surfaceFlingerDeath, bootCompleted, frameVisible, evidence)
        }
        if let line = first("system_server", requiring: ["died"])
            ?? first("system server", requiring: ["died"])
            ?? first("system_server", requiring: ["crash"])
            ?? first("system_server", requiring: ["watchdog"]) {
            evidence.append(line)
            return assessment(.systemServerDeath, bootCompleted, frameVisible, evidence)
        }
        if let line = first("zygote", requiring: ["restart"])
            ?? first("zygote", requiring: ["died"])
            ?? first("app_process", requiring: ["died"])
            ?? first("zygote", requiring: ["crash"]) {
            evidence.append(line)
            return assessment(.zygoteRestart, bootCompleted, frameVisible, evidence)
        }
        if let line = first("init: service", requiring: ["exited"])
            ?? first("init: service", requiring: ["crash"])
            ?? first("init: cannot exec") {
            evidence.append(line)
            return assessment(.initCrashLoop, bootCompleted, frameVisible, evidence)
        }
        if let line = first("avc: denied") {
            evidence.append(line)
            return assessment(.selinuxDenial, bootCompleted, frameVisible, evidence)
        }
        if let line = first("bootanimation", requiring: ["stuck"])
            ?? first("boot animation", requiring: ["stuck"])
            ?? first("bootanimation", requiring: ["timeout"]) {
            evidence.append(line)
            return assessment(.bootAnimationStuck, bootCompleted, frameVisible, evidence)
        }
        if bootCompleted && frameVisible {
            evidence.append("sys.boot_completed=1 and a non-black frame was captured")
            return BootAssessment(failure: .none, bootCompleted: true, frameVisible: true,
                                  evidence: evidence, suggestedFixes: [], tier: .bootsToHome)
        }
        if !frameVisible {
            evidence.append("No non-black frame was captured.")
            return assessment(.noFramebuffer, bootCompleted, frameVisible, evidence)
        }
        evidence.append("A frame exists but boot completion was not observed.")
        return BootAssessment(failure: .unknown, bootCompleted: bootCompleted, frameVisible: frameVisible,
                              evidence: evidence, suggestedFixes: BootPlaybook.fixes(for: .unknown), tier: .bootsWithIssues)
    }

    private static func assessment(_ failure: BootFailureClass, _ bootCompleted: Bool, _ frameVisible: Bool, _ evidence: [String]) -> BootAssessment {
        BootAssessment(failure: failure, bootCompleted: bootCompleted, frameVisible: frameVisible,
                       evidence: evidence, suggestedFixes: BootPlaybook.fixes(for: failure),
                       tier: failure == .none ? .bootsToHome : (frameVisible ? .bootsWithIssues : .doesNotBoot))
    }
}

public enum BootPlaybook {
    public static func fixes(for failure: BootFailureClass) -> [AdapterFix] {
        switch failure {
        case .none:
            return []
        case .kernelPanic:
            return [
                AdapterFix(id: "kernel-fallback", action: "Switch to the nearest kernel family for this SDK.", reason: "The current kernel panicked before userspace.", rank: 1),
                AdapterFix(id: "cpu-max", action: "Use cpu=max and GICv3 on virt.", reason: "Some vendor kernels assume a newer CPU feature set.", rank: 2),
                AdapterFix(id: "disable-kaslr", action: "Append nokaslr and earlycon.", reason: "Isolate the panic location.", rank: 3),
            ]
        case .initCrashLoop:
            return [
                AdapterFix(id: "prune-services", action: "Disable the crashing init service and retry.", reason: "The service depends on absent hardware.", rank: 1),
                AdapterFix(id: "permissive", action: "Boot with androidboot.selinux=permissive.", reason: "A denial can make init kill the service.", rank: 2),
                AdapterFix(id: "fstab", action: "Remove forceencrypt/verity flags from fstab.", reason: "The data partition cannot mount.", rank: 3),
            ]
        case .zygoteRestart, .systemServerDeath:
            return [
                AdapterFix(id: "software-render", action: "Set debug.hwui.renderer=skiagl and disable GPU.", reason: "A missing gralloc/HWC makes the framework abort.", rank: 1),
                AdapterFix(id: "lower-memory", action: "Lower guest RAM and enable low-RAM mode.", reason: "iOS jetsam or the guest OOM killer is terminating the framework.", rank: 2),
                AdapterFix(id: "prune-oem-services", action: "Stub the OEM service that the framework requires.", reason: "The OEM framework waits for a vendor-only service.", rank: 3),
            ]
        case .surfaceFlingerDeath:
            return [
                AdapterFix(id: "ramfb", action: "Switch the display device from virtio-gpu to ramfb.", reason: "SurfaceFlinger cannot open the virtio-gpu gralloc path.", rank: 1),
                AdapterFix(id: "swiftshader", action: "Use the software GL path.", reason: "No host GL bridge is attached in this boot.", rank: 2),
            ]
        case .bootAnimationStuck, .noFramebuffer, .displayInactive:
            return [
                AdapterFix(id: "display-fallback", action: "Try the profile's fallback display device.", reason: "The guest did not initialize the selected display.", rank: 1),
                AdapterFix(id: "console", action: "Add console=ttyAMA0 earlycon and inspect serial.", reason: "The kernel may not have reached the display driver.", rank: 2),
                AdapterFix(id: "software-render", action: "Disable hwui GPU and use software rendering.", reason: "The GPU path is not a boot prerequisite.", rank: 3),
            ]
        case .watchdogReboot:
            return [
                AdapterFix(id: "prune-services", action: "Disable the service that trips the watchdog.", reason: "The guest is rebooting before a frame.", rank: 1),
                AdapterFix(id: "lower-memory", action: "Lower RAM and CPU count.", reason: "A watchdog may be a symptom of resource starvation.", rank: 2),
            ]
        case .outOfMemory:
            return [
                AdapterFix(id: "lower-memory", action: "Lower guest RAM to the iOS jetsam-safe range.", reason: "The guest or host is under memory pressure.", rank: 1),
                AdapterFix(id: "low-ram", action: "Set ro.config.low_ram=true.", reason: "The OEM framework reserves too much memory.", rank: 2),
            ]
        case .selinuxDenial:
            return [
                AdapterFix(id: "permissive", action: "Keep permissive for this boot and collect avc denials.", reason: "The policy does not know the virtual hardware.", rank: 1),
                AdapterFix(id: "label-shim", action: "Generate a targeted label for the missing device.", reason: "Tighten policy only after the denial list is stable.", rank: 2),
            ]
        case .unknown:
            return [
                AdapterFix(id: "serial", action: "Capture a longer serial and logcat window.", reason: "The failure class is not identifiable yet.", rank: 1),
                AdapterFix(id: "display-fallback", action: "Try ramfb.", reason: "Display is the first visible gate.", rank: 2),
            ]
        }
    }
}

public struct BootAttempt: Codable, Equatable, Sendable {
    public var number: Int
    public var profileID: String
    public var kernelFamily: String
    public var fixes: [String]
    public var startedAt: Date
    public var finishedAt: Date?
    public var assessment: BootAssessment?
    public var logExcerpt: String

    public init(number: Int, profileID: String, kernelFamily: String, fixes: [String] = [],
                startedAt: Date = Date(), finishedAt: Date? = nil, assessment: BootAssessment? = nil,
                logExcerpt: String = "") {
        self.number = number
        self.profileID = profileID
        self.kernelFamily = kernelFamily
        self.fixes = fixes
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.assessment = assessment
        self.logExcerpt = logExcerpt
    }
}

public struct CompatProfile: Codable, Equatable, Sendable {
    public var fingerprint: String
    public var profileID: String
    public var kernelFamily: String
    public var tier: CompatTier
    public var winningFixes: [String]
    public var attempts: [BootAttempt]
    public var updatedAt: Date

    public init(fingerprint: String, profileID: String, kernelFamily: String, tier: CompatTier,
                winningFixes: [String] = [], attempts: [BootAttempt] = [], updatedAt: Date = Date()) {
        self.fingerprint = fingerprint
        self.profileID = profileID
        self.kernelFamily = kernelFamily
        self.tier = tier
        self.winningFixes = winningFixes
        self.attempts = attempts
        self.updatedAt = updatedAt
    }
}

public struct CompatProfileStore: Codable, Sendable {
    public var schema: Int
    public var profiles: [String: CompatProfile]

    public init(schema: Int = 1, profiles: [String: CompatProfile] = [:]) {
        self.schema = schema
        self.profiles = profiles
    }

    public mutating func record(_ profile: CompatProfile) { profiles[profile.fingerprint] = profile }
    public func profile(for fingerprint: String) -> CompatProfile? { profiles[fingerprint] }

    public static func load(from url: URL) -> CompatProfileStore {
        guard let data = try? Data(contentsOf: url),
              let store = try? JSONDecoder().decode(CompatProfileStore.self, from: data)
        else { return CompatProfileStore() }
        return store
    }

    public func save(to url: URL) throws {
        try JSONEncoder.pretty.encode(self).write(to: url)
    }
}
