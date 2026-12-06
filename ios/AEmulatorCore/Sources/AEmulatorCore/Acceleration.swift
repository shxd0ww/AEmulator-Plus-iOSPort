import Foundation

#if canImport(Darwin)
import Darwin
#endif

#if os(iOS)
@_silgen_name("csops")
private func aemu_csops(_ pid: Int32, _ ops: UInt32,
                        _ address: UnsafeMutableRawPointer?, _ size: Int) -> Int32
#endif

/// The accelerator QEMU actually uses on the host. QEMU always runs TCG on
/// iOS; the meaningful distinction is whether TCG can emit host code (JIT) or
/// has to fall back to the TCI interpreter. TCI is commonly 10-50x slower.
public enum AccelerationKind: String, Codable, CaseIterable, Sendable {
    case tcgJIT = "TCG (JIT)"
    case tciInterpreter = "TCG interpreter (TCI)"
    case other = "Other accelerator"
    case unknown = "Unknown"

    public var isSlow: Bool { self == .tciInterpreter }
}

public struct AccelerationReport: Codable, Equatable, Sendable {
    public var kind: AccelerationKind
    public var jitAvailable: Bool
    public var detail: String
    public var qemuAccelArguments: String
    public var tbSizeMB: Int
    public var cpuCores: Int

    public init(kind: AccelerationKind, jitAvailable: Bool, detail: String,
                qemuAccelArguments: String, tbSizeMB: Int, cpuCores: Int) {
        self.kind = kind
        self.jitAvailable = jitAvailable
        self.detail = detail
        self.qemuAccelArguments = qemuAccelArguments
        self.tbSizeMB = tbSizeMB
        self.cpuCores = cpuCores
    }

    public var warning: String? {
        guard kind == .tciInterpreter else { return nil }
        return "No JIT: Android boot may take over 30 minutes. Enable JIT (e.g. StikDebug) and relaunch."
    }

    public var shortDescription: String {
        "\(kind.rawValue) · \(cpuCores) CPU\(cpuCores == 1 ? "" : "s") · \(qemuAccelArguments)"
    }
}

public enum JITAvailability {
    /// iOS only permits writable/executable pages when the process is being
    /// debugged (or has the JIT entitlement). `CS_DEBUGGED` is the reliable
    /// signal used by StikDebug and similar helpers.
    public static func isAvailable(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        if let forced = environment["AEMU_FORCE_JIT"]?.lowercased() {
            if ["1", "true", "yes", "on"].contains(forced) { return true }
            if ["0", "false", "no", "off"].contains(forced) { return false }
        }
        #if os(Linux)
        // Linux TCG has a working JIT. CI uses this path.
        return true
        #elseif canImport(Darwin)
        var flags: UInt32 = 0
        #if os(iOS)
        let csOpsStatus: UInt32 = 0
        if aemu_csops(getpid(), csOpsStatus, &flags, MemoryLayout<UInt32>.size) == 0 {
            let csDebugged: UInt32 = 0x1000_0000
            return (flags & csDebugged) != 0
        }
        #endif
        var size = MemoryLayout<UInt32>.size
        if sysctlbyname("kern.csflags", &flags, &size, nil, 0) == 0 {
            let csDebugged: UInt32 = 0x1000_0000
            return (flags & csDebugged) != 0
        }
        return false
        #else
        return false
        #endif
    }
}

public enum AccelerationDetector {
    public static func detect(
        jitAvailable: Bool? = nil,
        profile: HardwareProfile? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> AccelerationReport {
        let tuning = profile?.resolvedBootTuning ?? BootTuning()
        if let override = environment["AEMU_ACCEL"]?.lowercased() {
            if override == "tci" || override == "interpreter" {
                return report(kind: .tciInterpreter, jit: false, detail: "AEMU_ACCEL=tci", tuning: tuning)
            }
            if override == "other" {
                return report(kind: .other, jit: false, detail: "AEMU_ACCEL=other", tuning: tuning)
            }
            if override == "jit" {
                return report(kind: .tcgJIT, jit: true, detail: "AEMU_ACCEL=jit", tuning: tuning)
            }
        }
        let jit = jitAvailable ?? JITAvailability.isAvailable(environment: environment)
        let kind: AccelerationKind = jit ? .tcgJIT : .tciInterpreter
        let detail = jit
            ? "TCG can emit host code (JIT available)."
            : "TCG is running without JIT; QEMU falls back to the TCI interpreter."
        return report(kind: kind, jit: jit, detail: detail, tuning: tuning)
    }

    private static func report(kind: AccelerationKind, jit: Bool, detail: String,
                               tuning: BootTuning) -> AccelerationReport {
        switch kind {
        case .tcgJIT:
            return AccelerationReport(
                kind: kind, jitAvailable: true, detail: detail,
                qemuAccelArguments: "tcg,thread=multi,tb-size=\(tuning.jitTBSizeMB)",
                tbSizeMB: tuning.jitTBSizeMB,
                cpuCores: max(1, tuning.jitCPUCores)
            )
        case .tciInterpreter:
            return AccelerationReport(
                kind: kind, jitAvailable: false, detail: detail,
                qemuAccelArguments: "tcg,thread=single",
                tbSizeMB: tuning.noJITTBSizeMB,
                cpuCores: max(1, tuning.noJITCPUCores)
            )
        case .other:
            return AccelerationReport(
                kind: kind, jitAvailable: jit, detail: detail,
                qemuAccelArguments: "tcg", tbSizeMB: tuning.noJITTBSizeMB,
                cpuCores: max(1, tuning.noJITCPUCores)
            )
        case .unknown:
            return AccelerationReport(
                kind: kind, jitAvailable: jit, detail: detail,
                qemuAccelArguments: "tcg,thread=single", tbSizeMB: tuning.noJITTBSizeMB,
                cpuCores: 1
            )
        }
    }
}
