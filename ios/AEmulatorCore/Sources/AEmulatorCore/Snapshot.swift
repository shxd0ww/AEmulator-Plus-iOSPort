import Foundation

public struct SnapshotSettings: Codable, Equatable, Sendable {
    public var saveStateOnStop: Bool
    public var resumeFromSavedState: Bool
    public var coldBoot: Bool

    public init(saveStateOnStop: Bool = true,
                resumeFromSavedState: Bool = true,
                coldBoot: Bool = false) {
        self.saveStateOnStop = saveStateOnStop
        self.resumeFromSavedState = resumeFromSavedState
        self.coldBoot = coldBoot
    }
}

public struct SnapshotIdentity: Codable, Equatable, Sendable {
    public var romPath: String
    public var romSize: Int
    public var romModified: TimeInterval
    public var kernelPath: String
    public var kernelSize: Int
    public var kernelModified: TimeInterval
    public var profileID: String
    public var machine: String
    public var cpu: String
    public var memoryMB: Int
    public var cpuCores: Int
    public var display: String
    public var cmdline: String
    public var dataImageSize: Int
    public var appBuild: String

    public init(romPath: String, romSize: Int, romModified: TimeInterval,
                kernelPath: String, kernelSize: Int, kernelModified: TimeInterval,
                profileID: String, machine: String, cpu: String, memoryMB: Int,
                cpuCores: Int, display: String, cmdline: String,
                dataImageSize: Int, appBuild: String) {
        self.romPath = romPath
        self.romSize = romSize
        self.romModified = romModified
        self.kernelPath = kernelPath
        self.kernelSize = kernelSize
        self.kernelModified = kernelModified
        self.profileID = profileID
        self.machine = machine
        self.cpu = cpu
        self.memoryMB = memoryMB
        self.cpuCores = cpuCores
        self.display = display
        self.cmdline = cmdline
        self.dataImageSize = dataImageSize
        self.appBuild = appBuild
    }

    /// Stable for a ROM across kernel/machine changes, so an old overlay can
    /// be found and deleted when the identity changes.
    public var romKey: String {
        SHA256Hasher.hash(Data("\(romPath)|\(romSize)".utf8))
    }

    public var fingerprint: String {
        let fields = [
            romPath, String(romSize), String(romModified),
            kernelPath, String(kernelSize), String(kernelModified),
            profileID, machine, cpu, String(memoryMB), String(cpuCores),
            display, cmdline, String(dataImageSize), appBuild,
        ]
        return SHA256Hasher.hash(Data(fields.joined(separator: "|").utf8))
    }
}

public struct SnapshotMarker: Codable, Equatable, Sendable {
    public var fingerprint: String
    public var name: String
    public var savedAt: Date
    public var phase: String

    public init(fingerprint: String, name: String, savedAt: Date, phase: String) {
        self.fingerprint = fingerprint
        self.name = name
        self.savedAt = savedAt
        self.phase = phase
    }
}

public struct SnapshotPlan: Equatable, Sendable {
    public var directory: URL
    public var overlayURL: URL
    public var markerURL: URL
    public var identity: SnapshotIdentity
    public var name: String
    public var shouldResume: Bool
    public var reason: String

    public init(directory: URL, overlayURL: URL, markerURL: URL,
                identity: SnapshotIdentity, name: String,
                shouldResume: Bool, reason: String) {
        self.directory = directory
        self.overlayURL = overlayURL
        self.markerURL = markerURL
        self.identity = identity
        self.name = name
        self.shouldResume = shouldResume
        self.reason = reason
    }
}

public enum SnapshotError: Error, LocalizedError {
    case invalidDataImage(String)
    case qcow2Write(String)

    public var errorDescription: String? {
        switch self {
        case .invalidDataImage(let reason): return "Snapshot data image is invalid: \(reason)"
        case .qcow2Write(let reason): return "Could not create qcow2 overlay: \(reason)"
        }
    }
}

public enum SnapshotPlanner {
    public static let snapshotName = "aemu-booted"

    public static func plan(identity: SnapshotIdentity, root: URL,
                            dataImage: URL, settings: SnapshotSettings) throws -> SnapshotPlan {
        let fm = FileManager.default
        let directory = root.appendingPathComponent(identity.romKey, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let overlay = directory.appendingPathComponent("data.qcow2")
        let markerURL = directory.appendingPathComponent("snapshot.json")

        if settings.coldBoot {
            try? fm.removeItem(at: overlay)
            try? fm.removeItem(at: markerURL)
        }

        var resume = false
        var reason = "First boot: no saved state."
        if !settings.coldBoot, settings.resumeFromSavedState,
           fm.fileExists(atPath: markerURL.path),
           fm.fileExists(atPath: overlay.path),
           let data = try? Data(contentsOf: markerURL),
           let marker = try? markerDecoder().decode(SnapshotMarker.self, from: data) {
            if marker.fingerprint == identity.fingerprint {
                resume = true
                reason = "Resuming saved state from \(ISO8601DateFormatter().string(from: marker.savedAt))."
            } else {
                try? fm.removeItem(at: overlay)
                try? fm.removeItem(at: markerURL)
                reason = "Saved state invalidated: ROM, kernel or machine configuration changed."
            }
        } else if settings.coldBoot {
            reason = "Cold boot requested."
        } else if !settings.resumeFromSavedState {
            reason = "Resume disabled."
        }

        if !fm.fileExists(atPath: overlay.path) {
            let size = try dataImageSize(dataImage)
            try Qcow2Image.createOverlay(at: overlay, backingFile: dataImage, virtualSize: size)
        }
        return SnapshotPlan(directory: directory, overlayURL: overlay, markerURL: markerURL,
                            identity: identity, name: snapshotName,
                            shouldResume: resume, reason: reason)
    }

    public static func markSaved(_ plan: SnapshotPlan, phase: String, at date: Date = Date()) throws {
        let marker = SnapshotMarker(fingerprint: plan.identity.fingerprint,
                                    name: plan.name, savedAt: date, phase: phase)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(marker)
        try data.write(to: plan.markerURL, options: .atomic)
    }

    public static func invalidate(_ plan: SnapshotPlan) {
        try? FileManager.default.removeItem(at: plan.overlayURL)
        try? FileManager.default.removeItem(at: plan.markerURL)
    }

    private static func markerDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private static func dataImageSize(_ url: URL) throws -> Int {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber, size.intValue > 0 else {
            throw SnapshotError.invalidDataImage(url.lastPathComponent)
        }
        return size.intValue
    }
}

/// Minimal qcow2 v3 overlay writer. QEMU internal snapshots (`savevm`) require
/// every writable block device to be qcow2; the backing file stays raw/ext2.
public enum Qcow2Image {
    public static let clusterBits = 16
    public static let clusterSize = 1 << clusterBits

    public static func createOverlay(at url: URL, backingFile: URL, virtualSize: Int) throws {
        guard virtualSize > 0 else { throw SnapshotError.invalidDataImage("zero length") }
        let backing = backingName(for: url, backingFile: backingFile)
        guard backing.utf8.count < clusterSize - 104 else {
            throw SnapshotError.qcow2Write("backing path is too long")
        }
        let l1Size = max(1, (virtualSize + clusterSize * 8192 - 1) / (clusterSize * 8192))
        var header = Data(count: 104)
        func put32(_ offset: Int, _ value: UInt32) {
            var big = value.bigEndian
            withUnsafeBytes(of: &big) { header.replaceSubrange(offset..<offset + 4, with: Data($0)) }
        }
        func put64(_ offset: Int, _ value: UInt64) {
            var big = value.bigEndian
            withUnsafeBytes(of: &big) { header.replaceSubrange(offset..<offset + 8, with: Data($0)) }
        }
        header.replaceSubrange(0..<4, with: Data([0x51, 0x46, 0x49, 0xfb])) // magic (big-endian)
        put32(4, 3)                                 // version
        put64(8, 104)                               // backing_file_offset
        put32(16, UInt32(backing.utf8.count))       // backing_file_size
        put32(20, UInt32(clusterBits))
        put64(24, UInt64(virtualSize))
        put32(32, 0)                                // crypt_method
        put32(36, UInt32(l1Size))
        put64(40, 3 * UInt64(clusterSize))          // l1_table_offset
        put64(48, 1 * UInt64(clusterSize))          // refcount_table_offset
        put32(56, 1)                                // refcount_table_clusters
        put32(60, 0)                                // nb_snapshots
        put64(64, 0)                                // snapshots_offset
        put64(72, 0)                                // incompatible_features
        put64(80, 0)                                // compatible_features
        put64(88, 0)                                // autoclear_features
        put32(96, 4)                                // refcount_order
        put32(100, 104)                             // header_length
        header.append(contentsOf: backing.utf8)
        let padding = (8 - (header.count % 8)) % 8
        header.append(contentsOf: [UInt8](repeating: 0, count: padding))

        var file = Data(count: 4 * clusterSize)
        file.replaceSubrange(0..<header.count, with: header)

        // Refcount table: one entry pointing at the refcount block cluster.
        var refcountTable = Data(count: clusterSize)
        var refcountBlockOffset = UInt64(2 * clusterSize).bigEndian
        withUnsafeBytes(of: &refcountBlockOffset) { refcountTable.replaceSubrange(0..<8, with: Data($0)) }
        file.replaceSubrange(clusterSize..<2 * clusterSize, with: refcountTable)

        // Refcount block: header, refcount table, refcount block and L1 table
        // each have one reference.
        var refcountBlock = Data(count: clusterSize)
        for index in 0..<4 {
            var one = UInt16(1).bigEndian
            withUnsafeBytes(of: &one) {
                refcountBlock.replaceSubrange(index * 2..<index * 2 + 2, with: Data($0))
            }
        }
        file.replaceSubrange(2 * clusterSize..<3 * clusterSize, with: refcountBlock)
        // Cluster 3 is the empty L1 table.
        try file.write(to: url, options: .atomic)
    }

    private static func backingName(for overlay: URL, backingFile: URL) -> String {
        let overlayDir = overlay.deletingLastPathComponent()
        let relative = backingFile.path.hasPrefix(overlayDir.path + "/")
            ? String(backingFile.path.dropFirst(overlayDir.path.count + 1))
            : backingFile.path
        return relative
    }
}
