import Foundation

public enum BootFailureClass: String, Codable, CaseIterable, Sendable {
    case none
    case kernelPanic
    case initCrashLoop
    case zygoteRestart
    case systemServerDeath
    case surfaceFlingerDeath
    case kernelUserspaceHang
    case initRunningServicesFailed
    case waitingForSurfaceFlinger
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
        case .kernelUserspaceHang: return "kernel/userspace hang"
        case .initRunningServicesFailed: return "init running, services failed"
        case .waitingForSurfaceFlinger: return "waiting for SurfaceFlinger"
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
        case .kernelUserspaceHang:
            return [
                AdapterFix(id: "serial", action: "Keep the UART console last and capture the last 50 serial lines.", reason: "No heartbeat and no kernel output means userspace never ran.", rank: 1),
                AdapterFix(id: "kernel-fallback", action: "Try the nearest bundled kernel family.", reason: "The kernel may have stopped before exec'ing init.", rank: 2),
                AdapterFix(id: "cpu-max", action: "Use cpu=max on virt.", reason: "A CPU feature mismatch can stop userspace at its first instruction.", rank: 3),
            ]
        case .initRunningServicesFailed:
            return [
                AdapterFix(id: "permissive", action: "Keep SELinux permissive and collect denials.", reason: "The virtual hardware is not in the ROM's policy.", rank: 1),
                AdapterFix(id: "jit-off", action: "Set dalvik.vm.execution-mode=int:fast.", reason: "A missing JIT capability can kill zygote before servicemanager.", rank: 2),
                AdapterFix(id: "prune-services", action: "Disable the service that keeps failing.", reason: "An OEM service waits for absent hardware.", rank: 3),
            ]
        case .waitingForSurfaceFlinger:
            return [
                AdapterFix(id: "software-render", action: "Force debug.sf.hw=0 and the software GL path.", reason: "The ROM's gralloc/HWC is Qualcomm-specific.", rank: 1),
                AdapterFix(id: "display-fallback", action: "Try the profile's fallback display device.", reason: "The guest did not initialize the selected scanout.", rank: 2),
                AdapterFix(id: "ramfb", action: "Switch to ramfb with UEFI firmware.", reason: "SurfaceFlinger cannot open the virtio-gpu gralloc path.", rank: 3),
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

/// A heartbeat line emitted by the generic init glue:
/// `AEMU: alive uptime=12 procs=9 zygote=up servicemanager=up surfaceflinger=down`.
public struct BootHeartbeat: Codable, Equatable, Sendable {
    public var uptimeSeconds: Int
    public var processCount: Int
    public var zygoteUp: Bool
    public var servicemanagerUp: Bool
    public var surfaceflingerUp: Bool

    public init(uptimeSeconds: Int = 0, processCount: Int = 0,
                zygoteUp: Bool = false, servicemanagerUp: Bool = false,
                surfaceflingerUp: Bool = false) {
        self.uptimeSeconds = uptimeSeconds
        self.processCount = processCount
        self.zygoteUp = zygoteUp
        self.servicemanagerUp = servicemanagerUp
        self.surfaceflingerUp = surfaceflingerUp
    }

    public var servicesUp: Bool { zygoteUp || servicemanagerUp || surfaceflingerUp }
}

public enum BootMarkerParser {
    public static func latestHeartbeat(in text: String) -> BootHeartbeat? {
        for line in text.split(separator: "\n").reversed() where line.contains("AEMU: alive") {
            var uptime = 0
            var procs = 0
            var zygote = false
            var serviceManager = false
            var surfaceFlinger = false
            for token in line.split(separator: " ") {
                let parts = token.split(separator: "=", maxSplits: 1).map(String.init)
                guard parts.count == 2 else { continue }
                switch parts[0] {
                case "uptime": uptime = Int(parts[1]) ?? uptime
                case "procs": procs = Int(parts[1]) ?? procs
                case "zygote": zygote = parts[1] == "up"
                case "servicemanager": serviceManager = parts[1] == "up"
                case "surfaceflinger": surfaceFlinger = parts[1] == "up"
                default: break
                }
            }
            return BootHeartbeat(uptimeSeconds: uptime, processCount: procs,
                                 zygoteUp: zygote, servicemanagerUp: serviceManager,
                                 surfaceflingerUp: surfaceFlinger)
        }
        return nil
    }

    public static func hasUserspaceReached(_ text: String) -> Bool {
        text.contains("AEMU: userspace reached")
    }

    public static func hasInitExec(_ text: String) -> Bool {
        text.contains("AEMU: init exec")
    }
}

public struct BootLiveness: Codable, Equatable, Sendable {
    public var firstSerialAt: Date?
    public var lastSerialAt: Date?
    public var userspaceReached: Bool
    public var initExec: Bool
    public var heartbeat: BootHeartbeat?
    public var lastHeartbeatAt: Date?

    public init(firstSerialAt: Date? = nil, lastSerialAt: Date? = nil,
                userspaceReached: Bool = false, initExec: Bool = false,
                heartbeat: BootHeartbeat? = nil, lastHeartbeatAt: Date? = nil) {
        self.firstSerialAt = firstSerialAt
        self.lastSerialAt = lastSerialAt
        self.userspaceReached = userspaceReached
        self.initExec = initExec
        self.heartbeat = heartbeat
        self.lastHeartbeatAt = lastHeartbeatAt
    }
}

public struct BootHangDiagnosis: Codable, Equatable, Sendable {
    public var failure: BootFailureClass
    public var explanation: String
    public var evidence: [String]
    public var hint: String?

    public init(failure: BootFailureClass, explanation: String, evidence: [String], hint: String? = nil) {
        self.failure = failure
        self.explanation = explanation
        self.evidence = evidence
        self.hint = hint
    }
}

public enum BootHangDetector {
    public static func classify(liveness: BootLiveness, now: Date = Date(),
                                timeouts: BootTimeouts = BootTimeouts(),
                                jitAvailable: Bool = true) -> BootHangDiagnosis? {
        guard let lastSerial = liveness.lastSerialAt else { return nil }
        let serialAge = max(0, now.timeIntervalSince(lastSerial))
        let heartbeatAge = liveness.lastHeartbeatAt.map { max(0, now.timeIntervalSince($0)) }
        let heartbeatAlive = heartbeatAge.map { $0 <= timeouts.heartbeatSeconds } ?? false
        let slowHint = jitAvailable ? nil : "Emulation without JIT is slow; a phone-ROM boot can take 10+ minutes."

        if !liveness.userspaceReached,
           let firstSerial = liveness.firstSerialAt,
           now.timeIntervalSince(firstSerial) >= timeouts.userspaceSeconds {
            return BootHangDiagnosis(
                failure: .kernelUserspaceHang,
                explanation: "Kernel serial output started but userspace never reached AEMU: userspace reached.",
                evidence: ["first serial byte at \(firstSerial)", "no userspace marker after \(Int(timeouts.userspaceSeconds))s"],
                hint: slowHint)
        }

        if !heartbeatAlive && serialAge >= timeouts.hangSeconds {
            return BootHangDiagnosis(
                failure: .kernelUserspaceHang,
                explanation: "Kernel stopped printing and no AEMU heartbeat arrived for \(Int(serialAge))s.",
                evidence: ["last serial output \(Int(serialAge))s ago", "heartbeat age: \(heartbeatAge.map { String(Int($0)) + "s" } ?? "never")"],
                hint: slowHint)
        }

        guard heartbeatAlive, let heartbeat = liveness.heartbeat else { return nil }
        if !heartbeat.servicesUp, serialAge >= timeouts.servicesSeconds {
            return BootHangDiagnosis(
                failure: .initRunningServicesFailed,
                explanation: "AEMU heartbeat is alive but zygote, servicemanager and SurfaceFlinger are all down.",
                evidence: ["heartbeat: procs=\(heartbeat.processCount) zygote=\(heartbeat.zygoteUp ? "up" : "down") servicemanager=\(heartbeat.servicemanagerUp ? "up" : "down") surfaceflinger=\(heartbeat.surfaceflingerUp ? "up" : "down")"],
                hint: slowHint)
        }
        if heartbeat.servicesUp && !heartbeat.surfaceflingerUp && serialAge >= timeouts.graphicsSeconds {
            return BootHangDiagnosis(
                failure: .waitingForSurfaceFlinger,
                explanation: "Services are alive but SurfaceFlinger is not up, so no Android frame can appear.",
                evidence: ["heartbeat: zygote=\(heartbeat.zygoteUp ? "up" : "down") servicemanager=\(heartbeat.servicemanagerUp ? "up" : "down") surfaceflinger=down"],
                hint: slowHint)
        }
        return nil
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
