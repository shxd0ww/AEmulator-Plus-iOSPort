import Foundation

/// A diagnostics bundle deliberately contains metadata and log excerpts only.
/// It never copies a ROM, a partition image or a vendor blob.
public struct CompatDiagnosticsBundle: Codable, Equatable, Sendable {
    public var manifest: BootManifest
    public var attempts: [BootAttempt]
    public var serialExcerpt: String
    public var logcatExcerpt: String
    public var exportedAt: Date

    public init(manifest: BootManifest, attempts: [BootAttempt] = [],
                serialExcerpt: String = "", logcatExcerpt: String = "", exportedAt: Date = Date()) {
        self.manifest = manifest
        self.attempts = attempts
        self.serialExcerpt = String(serialExcerpt.suffix(64 * 1024))
        self.logcatExcerpt = String(logcatExcerpt.suffix(64 * 1024))
        self.exportedAt = exportedAt
    }
}

public enum CompatDiagnostics {
    public static func export(_ bundle: CompatDiagnosticsBundle, to directory: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder.pretty
        try encoder.encode(bundle).write(to: directory.appendingPathComponent("diagnostics.json"))
        try bundle.serialExcerpt.write(to: directory.appendingPathComponent("serial.log"), atomically: true, encoding: .utf8)
        try bundle.logcatExcerpt.write(to: directory.appendingPathComponent("logcat.log"), atomically: true, encoding: .utf8)
    }
}
