import Foundation

/// Detects a guest that completed boot but stopped delivering scanout. The
/// common failure is SurfaceFlinger blocking in eglSwapBuffers: the UI process
/// is resumed and the activity manager reports a launcher, yet the framebuffer
/// never changes. One clear line is enough to distinguish that from a slow boot.
public struct FrameWatchdog: Equatable, Sendable {
    public private(set) var bootCompletedAt: Date?
    public private(set) var lastFrameAt: Date?
    public private(set) var didReportStall = false

    public init() {}

    public mutating func markBootCompleted(at date: Date) {
        if bootCompletedAt == nil { bootCompletedAt = date }
    }

    public mutating func markFrame(at date: Date) {
        lastFrameAt = date
    }

    /// Returns a diagnostic exactly once per session when frames stop after
    /// boot completion. `nil` means there is nothing to report yet.
    public mutating func stalledDiagnostic(now: Date, threshold: TimeInterval = 15) -> String? {
        guard let bootCompletedAt, !didReportStall else { return nil }
        let reference = lastFrameAt ?? bootCompletedAt
        let idle = now.timeIntervalSince(reference)
        guard idle >= threshold else { return nil }
        didReportStall = true
        return "frame-watchdog: no guest frame for \(Int(idle))s after boot completion; "
            + "SurfaceFlinger or the GL bridge stopped delivering scanout"
    }
}
