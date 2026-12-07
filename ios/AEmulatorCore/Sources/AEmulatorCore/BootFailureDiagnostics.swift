import Foundation

public struct PermissionFailureDiagnosis: Equatable, Sendable {
    public let path: String
    public let explanation: String
    public let fix: String

    public init(path: String, explanation: String, fix: String) {
        self.path = path
        self.explanation = explanation
        self.fix = fix
    }
}

public enum GuestPowerRequest: String, Equatable, Sendable {
    case reboot
    case poweroff
    case recovery
    case watchdog
}

public struct GuestPowerDiagnosis: Equatable, Sendable {
    public let request: GuestPowerRequest
    public let reason: String
    public let lastInitLines: [String]
    public let explanation: String

    public init(request: GuestPowerRequest, reason: String, lastInitLines: [String], explanation: String) {
        self.request = request
        self.reason = reason
        self.lastInitLines = lastInitLines
        self.explanation = explanation
    }
}

public struct BootDiagnosis: Equatable, Sendable {
    public let title: String
    public let detail: String
    public let permissionFailure: PermissionFailureDiagnosis?
    public let power: GuestPowerDiagnosis?

    public init(title: String, detail: String,
                permissionFailure: PermissionFailureDiagnosis? = nil,
                power: GuestPowerDiagnosis? = nil) {
        self.title = title
        self.detail = detail
        self.permissionFailure = permissionFailure
        self.power = power
    }
}

/// Turns raw serial output into a user-facing diagnosis. It deliberately does
/// not depend on a particular ROM, vendor, or Android version.
public enum BootFailureClassifier {
    public static func classify(serial: String) -> BootDiagnosis? {
        let lines = serial.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let lastInit = lines.filter { $0.contains("init:") || $0.contains("servicemanager") }.suffix(12)

        if let loop = BootCrashLoopClassifier.classify(serial: serial) {
            let power: GuestPowerDiagnosis? = lines.contains { $0.contains("Restarting system with command 'recovery'") }
                ? GuestPowerDiagnosis(
                    request: .recovery,
                    reason: "guest requested recovery after native service SIGSEGV",
                    lastInitLines: Array(lastInit),
                    explanation: "Android init rebooted to recovery after native services died with SIGSEGV. Recovery is not booted as a fallback."
                )
                : nil
            return BootDiagnosis(
                title: loop.crashes.isEmpty ? "Native services restart loop" : "Native services crash with SIGSEGV",
                detail: "\(loop.summary). Check /dev/__properties__, the ELF ABI (ARMv6 vs ARMv7) and the kernel kuser helper page. The compatibility ladder will retry with ASLR off and ARMv6 sysctls.",
                power: power
            )
        }

        if lines.contains(where: { $0.contains("/dev/__properties__") && ($0.contains("EISDIR") || $0.contains("Is a directory")) }) {
            return BootDiagnosis(
                title: "Property area is a directory",
                detail: "Old Android init expects /dev/__properties__ to be a regular file. The generic init glue must not pre-create it as a directory; re-import with the current build."
            )
        }

        if let permission = permissionFailure(in: lines) {
            let power: GuestPowerDiagnosis? = lines.contains { $0.contains("Restarting system with command 'recovery'") }
                ? GuestPowerDiagnosis(
                    request: .recovery,
                    reason: "guest requested recovery",
                    lastInitLines: Array(lastInit),
                    explanation: "Android init asked for recovery after a critical service failed. Recovery is not booted as a fallback."
                )
                : nil
            return BootDiagnosis(
                title: "ROM binaries are not executable",
                detail: "\(permission.explanation) \(permission.fix)",
                permissionFailure: permission,
                power: power
            )
        }

        if lines.contains(where: { $0.contains("Restarting system with command 'recovery'") }) {
            let power = GuestPowerDiagnosis(
                request: .recovery,
                reason: "guest requested recovery",
                lastInitLines: Array(lastInit),
                explanation: "Android init asked for recovery after a critical service failed. Recovery is not booted as a fallback."
            )
            return BootDiagnosis(title: "Guest rebooted into recovery",
                                 detail: power.explanation, power: power)
        }

        if let line = lines.last(where: { $0.contains("Restarting system") || $0.contains("reboot: Restarting") }) {
            let power = GuestPowerDiagnosis(
                request: .reboot,
                reason: line,
                lastInitLines: Array(lastInit),
                explanation: "The guest requested a reboot. The run was stopped instead of looping."
            )
            return BootDiagnosis(title: "Guest reboot requested", detail: power.explanation, power: power)
        }

        if let line = lines.last(where: { $0.contains("reboot: Power down") || $0.contains("Power down") }) {
            let power = GuestPowerDiagnosis(
                request: .poweroff,
                reason: line,
                lastInitLines: Array(lastInit),
                explanation: "The guest powered off."
            )
            return BootDiagnosis(title: "Guest powered off", detail: power.explanation, power: power)
        }

        if let line = lines.last(where: { $0.contains("critical process") && $0.contains("exited") }) {
            let service = between(line, "critical process '", "'") ?? "a critical service"
            let count = between(line, "exited ", " times") ?? "several"
            return BootDiagnosis(
                title: "Critical service restart loop",
                detail: "\(service) exited \(count) times. The diagnostic profile removes the critical flag so the next boot can keep logging the real failure."
            )
        }

        if let line = lines.last(where: { $0.contains("waitpid returned pid") && $0.contains("status = 00007f00") }) {
            return BootDiagnosis(
                title: "Service exited with code 127",
                detail: "init could not execute a service binary (exit 127). \(line)"
            )
        }
        return nil
    }

    private static func permissionFailure(in lines: [String]) -> PermissionFailureDiagnosis? {
        for line in lines.reversed() {
            guard line.contains("cannot execve") && line.lowercased().contains("permission denied") else { continue }
            let path = between(line, "cannot execve('", "'")
                ?? between(line, "cannot execve(\"", "\"")
                ?? between(line, "cannot execve(", ")")
                ?? "a /system binary"
            return PermissionFailureDiagnosis(
                path: path,
                explanation: "ROM binaries not executable (permissions lost during import): \(path).",
                fix: "Re-import with the edify updater-script replay, or check that the generated system image keeps 0755 on /system/bin."
            )
        }
        return nil
    }

    private static func between(_ text: String, _ start: String, _ end: String) -> String? {
        guard let startRange = text.range(of: start) else { return nil }
        let rest = text[startRange.upperBound...]
        guard let endRange = rest.range(of: end) else { return nil }
        return String(rest[..<endRange.lowerBound])
    }
}

public enum BootFailureCause: String, Codable, Equatable, Sendable {
    case kernelNeverStarted = "kernel-never-started"
    case kernelPanic = "kernel-panic"
    case initCrashLoop = "init-crash-loop"
    case nativeServicesSegfault = "native-services-segfault"
    case zygoteDied = "zygote-died"
    case zygoteSegv = "zygote-segv"
    case zygoteAbort = "zygote-abort"
    case zygoteExit = "zygote-exit"
    case zygoteExecFailure = "zygote-exec-failure"
    case zygoteDalvikHeap = "zygote-dalvik-heap"
    case zygoteDexoptFailure = "zygote-dexopt-failure"
    case zygoteBinderFailure = "zygote-binder-failure"
    case zygoteOom = "zygote-oom"
    case surfaceFlingerDied = "surfaceflinger-died"
    case graphicsInitFailure = "gralloc-hwc-egl-init-failure"
    case framebufferIoctlFailure = "fb-ioctl-failure"
    case outOfMemory = "out-of-memory"
    case guestReboot = "guest-requested-reboot"
    case kernelConsoleOnly = "kernel-console-only"
    case bootTimeout = "boot-timeout"
    case unsupported = "unsupported"
}

public struct BootFailureDiagnosis: Codable, Equatable, Sendable {
    public var cause: BootFailureCause
    public var title: String
    public var detail: String
    public var stage: String
    public var evidence: [String]
    public var faultPC: UInt32?
    public var faultMapping: String?
    public var unsupportedReason: String?
    public var ladderStage: String?
    public var zygoteEvidence: ZygoteEvidence?

    public init(cause: BootFailureCause, title: String, detail: String, stage: String,
                evidence: [String] = [], faultPC: UInt32? = nil,
                faultMapping: String? = nil, unsupportedReason: String? = nil,
                ladderStage: String? = nil, zygoteEvidence: ZygoteEvidence? = nil) {
        self.cause = cause
        self.title = title
        self.detail = detail
        self.stage = stage
        self.evidence = evidence
        self.faultPC = faultPC
        self.faultMapping = faultMapping
        self.unsupportedReason = unsupportedReason
        self.ladderStage = ladderStage
        self.zygoteEvidence = zygoteEvidence
    }
}

/// Classifies a stalled or dead boot from serial/logcat/QEMU evidence. Every
/// branch names a concrete cause; there is no generic "graphics not started".
public enum BootFailureAnalyzer {
    private static func firstHex(in text: String) -> UInt32? {
        guard let match = text.range(of: #"0x[0-9a-fA-F]+|[0-9a-fA-F]{8}"#, options: .regularExpression) else { return nil }
        let token = String(text[match]).replacingOccurrences(of: "0x", with: "")
        return UInt32(token, radix: 16)
    }

    private static func firstPC(in text: String) -> UInt32? {
        guard let match = text.range(of: #"(?i)PC is at (0x[0-9a-f]+|[0-9a-f]{8})"#, options: .regularExpression) else { return nil }
        return firstHex(in: String(text[match]))
    }

    private static func mappingPath(in text: String) -> String? {
        guard let match = text.range(of: #"/system/(bin|lib)/[^\s()]+|/[^\s()]+\.so"#, options: .regularExpression) else { return nil }
        return String(text[match])
    }

    private static func zygoteTitle(_ cause: BootFailureCause) -> String {
        switch cause {
        case .zygoteSegv: return "Zygote SIGSEGV"
        case .zygoteAbort: return "Zygote aborted"
        case .zygoteExit: return "Zygote exited"
        case .zygoteExecFailure: return "Zygote exec failed"
        case .zygoteDalvikHeap: return "Zygote ran out of Dalvik heap"
        case .zygoteDexoptFailure: return "Zygote dexopt failed"
        case .zygoteBinderFailure: return "Zygote binder setup failed"
        case .zygoteOom: return "Zygote killed by the guest OOM killer"
        default: return "Zygote died"
        }
    }

    public static func analyze(serial: String, stderr: String = "", stage: String,
                               elapsed: TimeInterval, frameVerdict: DisplayFrameVerdict? = nil,
                               ladderStage: String? = nil,
                               previousAttempts: [GraphicsBringupAttempt] = []) -> BootFailureDiagnosis {
        let lines = serial.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let lower = serial.lowercased()
        let evidence = Array(lines.suffix(15))

        if serial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return BootFailureDiagnosis(
                cause: .kernelNeverStarted,
                title: "Kernel never started",
                detail: "QEMU produced no serial byte in \(Int(elapsed))s. Check the bundled kernel, architecture and machine profile.",
                stage: stage, evidence: evidence, ladderStage: ladderStage
            )
        }
        if lower.contains("kernel panic") || lower.contains("panic - not syncing") {
            return BootFailureDiagnosis(
                cause: .kernelPanic,
                title: "Kernel panic",
                detail: "The replacement kernel panicked before Android init: \(evidence.last ?? "no panic line")",
                stage: stage, evidence: evidence, ladderStage: ladderStage
            )
        }
        if let zygote = ZygoteEvidenceParser.parse(serial: serial), zygote.failed {
            let cause = ZygoteFailureClassifier.classify(zygote, serial: serial)
            let environment = zygote.environment.keys.sorted().compactMap { key in
                zygote.environment[key].map { "\(key): \($0)" }
            }
            let detail = "\(cause.rawValue): \(zygote.summary). "
                + "Last logcat: \(zygote.lastLogcat.suffix(6).joined(separator: " | ")). "
                + (environment.isEmpty ? "" : environment.joined(separator: " | "))
            return BootFailureDiagnosis(
                cause: cause,
                title: zygoteTitle(cause),
                detail: detail,
                stage: stage,
                evidence: Array((zygote.lastLogcat + environment).suffix(15)),
                faultPC: zygote.faultPC ?? firstPC(in: serial),
                faultMapping: zygote.faultMapping ?? mappingPath(in: serial),
                ladderStage: ladderStage,
                zygoteEvidence: zygote
            )
        }
        if lower.contains("zygote") && (lower.contains("unhandled page fault") || lower.contains("fatal signal") || lower.contains("sigsegv")) {
            return BootFailureDiagnosis(
                cause: .zygoteSegv,
                title: "Zygote SIGSEGV",
                detail: "Zygote/app_process faulted before the launcher: \(evidence.last ?? "no fault line"). Last logcat: \(evidence.suffix(6).joined(separator: " | "))",
                stage: stage, evidence: evidence,
                faultPC: firstPC(in: serial), faultMapping: mappingPath(in: serial),
                ladderStage: ladderStage
            )
        }
        if lower.contains("surfaceflinger") && (lower.contains("unhandled page fault") || lower.contains("fatal signal") || lower.contains("sigsegv")) {
            return BootFailureDiagnosis(
                cause: .surfaceFlingerDied,
                title: "SurfaceFlinger died",
                detail: "SurfaceFlinger faulted before drawing a frame: \(evidence.last ?? "no fault line"). Last logcat: \(evidence.suffix(6).joined(separator: " | "))",
                stage: stage, evidence: evidence,
                faultPC: firstPC(in: serial), faultMapping: mappingPath(in: serial),
                ladderStage: ladderStage
            )
        }
        if let loop = BootCrashLoopClassifier.classify(serial: serial), loop.crashes.isEmpty {
            return BootFailureDiagnosis(
                cause: .initCrashLoop,
                title: "Init service crash loop",
                detail: "\(loop.summary). The kernel reached userspace but init kept restarting services. Last logcat: \(evidence.suffix(6).joined(separator: " | "))",
                stage: stage, evidence: evidence, ladderStage: ladderStage
            )
        }
        if let loop = BootCrashLoopClassifier.classify(serial: serial), !loop.crashes.isEmpty {
            let first = loop.firstFault
            let mapping = first?.faultMapping ?? "unknown mapping"
            let pc = first.map { String(format: "0x%08x", $0.faultPC ?? 0) } ?? "unknown"
            return BootFailureDiagnosis(
                cause: .nativeServicesSegfault,
                title: "Native service SIGSEGV",
                detail: "\(loop.summary). Fault PC \(pc), mapping \(mapping). Last init lines: \(evidence.suffix(4).joined(separator: " | "))",
                stage: stage, evidence: evidence,
                faultPC: first?.faultPC, faultMapping: first?.faultMapping,
                ladderStage: ladderStage
            )
        }
        if lower.contains("zygote") && (lower.contains("fatal signal") || lower.contains("exited") || lower.contains("died") || lower.contains("waitpid returned pid")) {
            return BootFailureDiagnosis(
                cause: .zygoteDied,
                title: "Zygote died",
                detail: "Zygote/app_process exited before the launcher. Last logcat: \(evidence.suffix(6).joined(separator: " | "))",
                stage: stage, evidence: evidence, ladderStage: ladderStage
            )
        }
        if lower.contains("surfaceflinger") && (lower.contains("fatal signal") || lower.contains("exited") || lower.contains("died") || lower.contains("waitpid returned pid")) {
            return BootFailureDiagnosis(
                cause: .surfaceFlingerDied,
                title: "SurfaceFlinger died",
                detail: "SurfaceFlinger exited before drawing a frame. Last logcat: \(evidence.suffix(6).joined(separator: " | "))",
                stage: stage, evidence: evidence, ladderStage: ladderStage
            )
        }
        if lower.contains("gralloc") || lower.contains("hwc") || lower.contains("egl") || lower.contains("pmem") || lower.contains("ion_alloc") {
            return BootFailureDiagnosis(
                cause: .graphicsInitFailure,
                title: "Graphics init failed (gralloc/HWC/EGL)",
                detail: "Android's graphics stack reported an initialisation failure: \(evidence.last ?? "no line")",
                stage: stage, evidence: evidence, ladderStage: ladderStage
            )
        }
        if lower.contains("fbio") || lower.contains("fb0") && (lower.contains("ioctl") || lower.contains("invalid argument") || lower.contains("cannot")) {
            return BootFailureDiagnosis(
                cause: .framebufferIoctlFailure,
                title: "Framebuffer ioctl failed",
                detail: "The kernel framebuffer rejected Android's ioctl: \(evidence.last ?? "no line")",
                stage: stage, evidence: evidence, ladderStage: ladderStage
            )
        }
        if lower.contains("out of memory") || lower.contains("lowmemorykiller") || lower.contains("oom-kill") || lower.contains("killed process") {
            return BootFailureDiagnosis(
                cause: .outOfMemory,
                title: "Guest ran out of memory",
                detail: "The guest OOM killer acted before the launcher: \(evidence.last ?? "no line")",
                stage: stage, evidence: evidence, ladderStage: ladderStage
            )
        }
        if lower.contains("restarting system") || lower.contains("reboot: restarting") || lower.contains("sys.powerctl") {
            return BootFailureDiagnosis(
                cause: .guestReboot,
                title: "Guest requested reboot",
                detail: "The guest requested a reboot before the launcher: \(evidence.last ?? "no line")",
                stage: stage, evidence: evidence, ladderStage: ladderStage
            )
        }
        if frameVerdict == .kernelConsole {
            return BootFailureDiagnosis(
                cause: .kernelConsoleOnly,
                title: "Kernel console only",
                detail: "The framebuffer contains only kernel text; SurfaceFlinger never drew an Android frame. Last stage \(stage).",
                stage: stage, evidence: evidence, ladderStage: ladderStage
            )
        }
        let attempted = previousAttempts.map(\.stage.rawValue).joined(separator: ", ")
        return BootFailureDiagnosis(
            cause: .bootTimeout,
            title: "Boot timeout in \(stage)",
            detail: "No launcher frame after \(Int(elapsed))s. Phase stalled at \(stage). Ladder tried: \(attempted.isEmpty ? (ladderStage ?? "baseline") : attempted). Last logcat: \(evidence.suffix(6).joined(separator: " | "))",
            stage: stage, evidence: evidence, ladderStage: ladderStage
        )
    }
}

/// Both `console=tty0` and `console=ttyAMA0` mirror the same init output.
/// Collapse consecutive identical lines; the primary console keeps the line.
public enum BootLogDeduplicator {
    public static func deduplicate(_ text: String) -> String {
        var output: [String] = []
        var previous: String?
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        for line in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            let value = String(line)
            if !value.isEmpty {
                if let previous, value == previous { continue }
                previous = value
            }
            output.append(value)
        }
        return output.joined(separator: "\n")
    }
}
