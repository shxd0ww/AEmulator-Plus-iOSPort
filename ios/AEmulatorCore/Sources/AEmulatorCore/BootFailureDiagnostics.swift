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
