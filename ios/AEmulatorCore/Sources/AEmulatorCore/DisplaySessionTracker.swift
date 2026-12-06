import Foundation

/// Lifecycle of the first guest scanout. A placeholder or blank frame is a
/// normal early-boot state, not an error; it only becomes a failure when the
/// profile timeout expires without any valid frame.
public enum DisplaySessionPhase: String, Codable, Equatable, Sendable {
    case waitingForGuestGraphics = "WAITING_FOR_GUEST_GRAPHICS"
    case kernelConsoleVisible = "KERNEL_CONSOLE_VISIBLE"
    case firstValidFrame = "FIRST_VALID_FRAME"
    case running = "RUNNING"
    case graphicsFailed = "GRAPHICS_FAILED"
}

public enum DisplaySessionLogLevel: String, Codable, Equatable, Sendable {
    case info
    case error
}

public struct DisplaySessionLogEntry: Codable, Equatable, Sendable {
    public var level: DisplaySessionLogLevel
    public var message: String

    public init(level: DisplaySessionLogLevel, message: String) {
        self.level = level
        self.message = message
    }
}

public struct DisplaySessionSnapshot: Codable, Equatable, Sendable {
    public var phase: DisplaySessionPhase
    public var startedAt: Date
    public var firstRejectionAt: Date?
    public var lastRejectionAt: Date?
    public var firstValidFrameAt: Date?
    public var kernelConsoleSeenAt: Date?
    public var rejectionCount: Int
    public var validFrameCount: Int
    public var lastVerdict: DisplayFrameVerdict?
    public var lastReason: String?
    public var lastWidth: Int
    public var lastHeight: Int
    public var failureReason: String?

    public var elapsedSeconds: TimeInterval { max(0, Date().timeIntervalSince(startedAt)) }

    public init(startedAt: Date = Date()) {
        self.phase = .waitingForGuestGraphics
        self.startedAt = startedAt
        self.rejectionCount = 0
        self.validFrameCount = 0
        self.lastWidth = 0
        self.lastHeight = 0
    }
}

/// Pure state machine shared by the QMP and VNC listeners. It emits at most
/// one waiting entry, one first-valid entry, and one failure entry per boot.
public final class DisplaySessionTracker {
    public private(set) var snapshot: DisplaySessionSnapshot
    private var waitingLogged = false
    private var kernelConsoleLogged = false
    private var firstValidLogged = false
    private var failureLogged = false

    public init(startedAt: Date = Date()) {
        snapshot = DisplaySessionSnapshot(startedAt: startedAt)
    }

    /// Call once when the display listener starts. Returns the single
    /// WAITING_FOR_GUEST_GRAPHICS line.
    @discardableResult
    public func begin(at date: Date = Date()) -> DisplaySessionLogEntry? {
        guard !waitingLogged else { return nil }
        waitingLogged = true
        snapshot.phase = .waitingForGuestGraphics
        _ = date
        return DisplaySessionLogEntry(
            level: .info,
            message: "WAITING_FOR_GUEST_GRAPHICS: waiting for the guest to start graphics..."
        )
    }

    /// Record one polled frame. Rejections are counted but not logged.
    @discardableResult
    public func record(_ report: DisplayFrameReport, source: String, at date: Date = Date()) -> DisplaySessionLogEntry? {
        snapshot.lastVerdict = report.verdict
        snapshot.lastReason = report.reason
        snapshot.lastWidth = report.width
        snapshot.lastHeight = report.height

        if report.verdict == .kernelConsole {
            if snapshot.kernelConsoleSeenAt == nil { snapshot.kernelConsoleSeenAt = date }
            if snapshot.firstValidFrameAt == nil {
                snapshot.phase = .kernelConsoleVisible
            }
            guard !kernelConsoleLogged else { return nil }
            kernelConsoleLogged = true
            let elapsed = max(0, date.timeIntervalSince(snapshot.startedAt))
            return DisplaySessionLogEntry(
                level: .info,
                message: String(
                    format: "KERNEL_CONSOLE_VISIBLE: T+%.1fs via %@; fbcon text is not an Android frame.",
                    elapsed, source
                )
            )
        }

        if report.isUsable {
            snapshot.validFrameCount += 1
            if snapshot.firstValidFrameAt == nil {
                snapshot.firstValidFrameAt = date
                snapshot.phase = .firstValidFrame
                guard !firstValidLogged else { return nil }
                firstValidLogged = true
                let elapsed = max(0, date.timeIntervalSince(snapshot.startedAt))
                return DisplaySessionLogEntry(
                    level: .info,
                    message: String(
                        format: "FIRST_VALID_FRAME: T+%.1fs via %@ after %d rejected polls (%dx%d).",
                        elapsed, source, snapshot.rejectionCount, report.width, report.height
                    )
                )
            }
            snapshot.phase = .running
            return nil
        }

        snapshot.rejectionCount += 1
        if snapshot.firstRejectionAt == nil { snapshot.firstRejectionAt = date }
        snapshot.lastRejectionAt = date
        if snapshot.phase != .graphicsFailed {
            if snapshot.firstValidFrameAt != nil {
                snapshot.phase = .running
            } else if snapshot.kernelConsoleSeenAt != nil {
                snapshot.phase = .kernelConsoleVisible
            } else {
                snapshot.phase = .waitingForGuestGraphics
            }
        }
        return nil
    }

    /// Stop polling and report the single diagnosed failure line.
    @discardableResult
    public func fail(reason: String, at date: Date = Date()) -> DisplaySessionLogEntry? {
        guard !failureLogged else { return nil }
        failureLogged = true
        snapshot.phase = .graphicsFailed
        snapshot.failureReason = reason
        _ = date
        return DisplaySessionLogEntry(level: .error, message: "GRAPHICS_FAILED: \(reason)")
    }
}

public enum DisplayFailureReason: String, Codable, Equatable, Sendable {
    case guestNoScanout
    case wrongHeadOrConsole
    case missedLateSurface
    case displayDeviceMissing
    case lostAfterDrawing
}

public struct DisplayFailureDiagnosis: Codable, Equatable, Sendable {
    public var reason: DisplayFailureReason
    public var explanation: String
    public var fallback: String

    public init(reason: DisplayFailureReason, explanation: String, fallback: String) {
        self.reason = reason
        self.explanation = explanation
        self.fallback = fallback
    }
}

public enum DisplayFailureClassifier {
    /// Classify the timeout using the same evidence the UI shows: whether a
    /// frame ever appeared, whether serial reached Linux, and whether QEMU
    /// actually has a graphic device.
    public static func classify(
        serial: String,
        graphicDeviceCount: Int,
        hadValidFrame: Bool,
        isX86: Bool
    ) -> DisplayFailureDiagnosis {
        if hadValidFrame {
            return DisplayFailureDiagnosis(
                reason: .lostAfterDrawing,
                explanation: "A valid frame was drawn and then stopped; this is the guest graphics stack losing its surface, not a missing scanout.",
                fallback: "serial-only view; capture logcat/SurfaceFlinger evidence"
            )
        }
        if graphicDeviceCount == 0 {
            return DisplayFailureDiagnosis(
                reason: .displayDeviceMissing,
                explanation: "QEMU has no graphic device attached.",
                fallback: "fix the generated QEMU profile so a graphic device exists"
            )
        }
        let lower = serial.lowercased()
        if lower.isEmpty {
            return DisplayFailureDiagnosis(
                reason: .guestNoScanout,
                explanation: "QEMU produced no serial output; the guest firmware/kernel did not reach a console.",
                fallback: "serial-only view; inspect qemu-stderr.log"
            )
        }
        if lower.contains("linux version") {
            return DisplayFailureDiagnosis(
                reason: .guestNoScanout,
                explanation: "The kernel booted but no guest scanout exists; check the guest display driver, fbcon, and console=tty0.",
                fallback: isX86
                    ? "std VGA -> virtio-vga -> serial-only view"
                    : "virtio-gpu-pci -> UEFI + ramfb -> serial-only view"
            )
        }
        return DisplayFailureDiagnosis(
            reason: .wrongHeadOrConsole,
            explanation: "Serial is active but no scanout was found on the polled device/head; enumerate every graphic head.",
            fallback: "retry all graphic heads, then serial-only view"
        )
    }
}
