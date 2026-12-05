import Foundation

/// Byte-level state for one catalog download. Filled from URLSession's
/// `didWriteData` callbacks; no timers or simulated values.
public struct DownloadProgress: Equatable, Sendable {
    public enum Phase: String, Equatable, Sendable {
        case downloading
        case completed
        case failed
    }

    public var phase: Phase
    public var receivedBytes: Int64
    public var totalBytes: Int64?
    public var message: String?

    public init(
        phase: Phase = .downloading,
        receivedBytes: Int64 = 0,
        totalBytes: Int64? = nil,
        message: String? = nil
    ) {
        self.phase = phase
        self.receivedBytes = receivedBytes
        self.totalBytes = totalBytes
        self.message = message
    }

    /// `nil` when the server did not send a usable Content-Length.
    public var fraction: Double? {
        guard let totalBytes, totalBytes > 0 else { return nil }
        return min(1, max(0, Double(receivedBytes) / Double(totalBytes)))
    }

    public var percent: Int? {
        fraction.map { Int(($0 * 100).rounded()) }
    }

    public var isActive: Bool { phase == .downloading }
}
