import Foundation

/// Decodes the raw wait status printed by Android init.
///
/// Linux wait(2) packs the reason into the low byte:
///   0x0b -> killed by signal 11 (SIGSEGV)
///   0x7f -> stopped / exec failure in init's logging path
///   0x8b -> SIGSEGV with a core dump
///   0x7f00 -> exit code 127 (init reports this as "cannot exec")
public struct GuestWaitStatus: Equatable, Sendable {
    public let raw: UInt32

    public init(raw: UInt32) { self.raw = raw }

    public init?(line: String) {
        guard let marker = line.range(of: "status = ", options: .caseInsensitive) else { return nil }
        let token = line[marker.upperBound...].prefix { !$0.isWhitespace && $0 != "," }
        guard let value = UInt32(token, radix: 16) ?? UInt32(token) else { return nil }
        raw = value
    }

    public var exitCode: Int? {
        guard raw & 0x7f == 0 else { return nil }
        return Int((raw >> 8) & 0xff)
    }

    public var signal: Int? {
        let value = Int(raw & 0x7f)
        return value == 0 || value == 0x7f ? nil : value
    }

    public var coreDumped: Bool { raw & 0x80 != 0 }
    public var execFailed: Bool { raw & 0x7f == 0x7f || exitCode == 127 }
    public var isSegfault: Bool { signal == 11 }
    public var isIllegalInstruction: Bool { signal == 4 }
    public var isBusError: Bool { signal == 7 }

    public var signalName: String? {
        guard let signal else { return nil }
        switch signal {
        case 4: return "SIGILL"
        case 6: return "SIGABRT"
        case 7: return "SIGBUS"
        case 8: return "SIGFPE"
        case 11: return "SIGSEGV"
        case 13: return "SIGPIPE"
        case 15: return "SIGTERM"
        default: return "signal \(signal)"
        }
    }

    public var description: String {
        if execFailed { return "exec failed (exit 127)" }
        if let signal { return "\(signalName ?? "signal \(signal)")\(coreDumped ? " + core" : "")" }
        if let exitCode { return "exit \(exitCode)" }
        return String(format: "status 0x%04x", raw)
    }
}

public enum GuestFaultClass: String, Codable, Equatable, Sendable {
    case linker
    case libc
    case kuserHelpers
    case nullPage
    case unmapped
    case library
    case unknown

    public var title: String {
        switch self {
        case .linker: return "inside /system/bin/linker"
        case .libc: return "inside libc.so"
        case .kuserHelpers: return "inside the kuser helper page (0xffff0fxx)"
        case .nullPage: return "NULL page"
        case .unmapped: return "unmapped address"
        case .library: return "inside a shared library"
        case .unknown: return "unclassified address"
        }
    }

    public static func classify(address: UInt32?, mapping: String?) -> GuestFaultClass {
        if let mapping = mapping?.lowercased() {
            if mapping.contains("linker") { return .linker }
            if mapping.contains("libc.so") || mapping.contains("/libc") { return .libc }
            if mapping.contains("kuser") { return .kuserHelpers }
            if mapping.hasSuffix(".so") || mapping.contains("/lib/") { return .library }
        }
        guard let address else { return .unknown }
        if address == 0 { return .nullPage }
        if address >= 0xffff_0f00 && address <= 0xffff_0fff { return .kuserHelpers }
        if address < 0x0001_0000 { return .nullPage }
        return .unmapped
    }
}

public struct NativeServiceCrash: Equatable, Sendable {
    public let service: String
    public let pid: Int?
    public let status: GuestWaitStatus
    public let faultAddress: UInt32?
    public let faultPC: UInt32?
    public let faultLR: UInt32?
    public let faultMapping: String?
    public let faultClass: GuestFaultClass
    public let evidence: [String]

    public init(service: String, pid: Int?, status: GuestWaitStatus,
                faultAddress: UInt32? = nil, faultPC: UInt32? = nil,
                faultLR: UInt32? = nil, faultMapping: String? = nil,
                faultClass: GuestFaultClass = .unknown, evidence: [String] = []) {
        self.service = service
        self.pid = pid
        self.status = status
        self.faultAddress = faultAddress
        self.faultPC = faultPC
        self.faultLR = faultLR
        self.faultMapping = faultMapping
        self.faultClass = faultClass
        self.evidence = evidence
    }

    public var summary: String {
        var value = "\(service) \(status.description)"
        if let faultPC { value += String(format: " pc=0x%08x", faultPC) }
        if let faultAddress { value += String(format: " fault=0x%08x", faultAddress) }
        value += " (\(faultClass.title))"
        return value
    }
}

public struct NativeServiceCrashLoop: Equatable, Sendable {
    public let crashes: [NativeServiceCrash]
    public let firstFault: NativeServiceCrash?
    /// Init re-start counts when the kernel did not print wait statuses.
    public let restarts: [String: Int]

    public init(crashes: [NativeServiceCrash], restarts: [String: Int] = [:]) {
        self.crashes = crashes
        self.firstFault = crashes.first
        self.restarts = restarts
    }

    public var segfaultCount: Int { crashes.filter { $0.status.isSegfault }.count }
    public var serviceNames: [String] { Array(Set(crashes.map(\.service))).sorted() }
    public var isRestartLoop: Bool { crashes.isEmpty && !restarts.isEmpty }
    public var allNativeServicesSegfault: Bool {
        !crashes.isEmpty && crashes.allSatisfy { $0.status.isSegfault }
    }

    public var summary: String {
        if crashes.isEmpty {
            let names = restarts.sorted { $0.value > $1.value }.prefix(6)
                .map { "\($0.key) x\($0.value)" }.joined(separator: ", ")
            return "init restarted native services without boot completion: \(names)"
        }
        let names = serviceNames.prefix(6).joined(separator: ", ")
        let first = firstFault?.summary ?? "unknown fault"
        return "\(segfaultCount) SIGSEGV exit(s): \(names); first: \(first)"
    }
}

/// Extracts wait statuses and fatal-signal context from init/kernel serial
/// output. It deliberately accepts several init/kernel dialects because OEM
/// ROMs use different log formats.
public enum NativeServiceCrashParser {
    public static func parse(serial: String) -> NativeServiceCrashLoop {
        let lines = serial.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var pending: [String] = []
        var crashes: [NativeServiceCrash] = []
        var faultAddress: UInt32?
        var faultPC: UInt32?
        var faultLR: UInt32?
        var faultMapping: String?
        var evidence: [String] = []
        var lastCrashIndex: Int?

        for line in lines {
            if let service = startService(line) {
                pending.append(service)
            }
            if let address = firstAddress(after: "fault addr", in: line) { faultAddress = address }
            if let address = registerAddress("pc", in: line) { faultPC = address }
            if let address = registerAddress("lr", in: line) { faultLR = address }
            if let mapping = mappingPath(in: line) {
                if line.lowercased().contains("pc") || line.contains("#00") { faultMapping = mapping }
            }
            if line.contains("Fatal signal") || line.contains("SIGSEGV") || line.contains("SIGILL") || line.contains("SIGBUS") {
                evidence.append(line)
            }

            // Some init builds print the fatal signal after waitpid. Attach
            // late fault context to the most recent crash instead of losing it.
            if let index = lastCrashIndex, faultAddress != nil || faultPC != nil || faultMapping != nil {
                let old = crashes[index]
                crashes[index] = NativeServiceCrash(
                    service: old.service, pid: old.pid, status: old.status,
                    faultAddress: faultAddress ?? old.faultAddress,
                    faultPC: faultPC ?? old.faultPC,
                    faultLR: faultLR ?? old.faultLR,
                    faultMapping: faultMapping ?? old.faultMapping,
                    faultClass: GuestFaultClass.classify(address: faultAddress ?? faultPC ?? old.faultAddress,
                                                         mapping: faultMapping ?? old.faultMapping),
                    evidence: old.evidence + Array(evidence.suffix(8))
                )
            }

            guard let status = GuestWaitStatus(line: line),
                  let pid = pid(in: line) else { continue }
            let service = serviceForCrash(line: line, pending: pending) ?? "native-service"
            let crash = NativeServiceCrash(
                service: service,
                pid: pid,
                status: status,
                faultAddress: faultAddress,
                faultPC: faultPC,
                faultLR: faultLR,
                faultMapping: faultMapping,
                faultClass: GuestFaultClass.classify(address: faultAddress ?? faultPC, mapping: faultMapping),
                evidence: Array(evidence.suffix(8))
            )
            crashes.append(crash)
            lastCrashIndex = crashes.count - 1
            if let index = pending.firstIndex(of: service) { pending.remove(at: index) }
            faultAddress = nil
            faultPC = nil
            faultLR = nil
            faultMapping = nil
            evidence.removeAll()
        }
        return NativeServiceCrashLoop(crashes: crashes)
    }

    private static func startService(_ line: String) -> String? {
        for marker in ["init: starting '", "init: starting service '"] {
            if let range = line.range(of: marker) {
                let rest = line[range.upperBound...]
                if let end = rest.firstIndex(of: "'") { return String(rest[..<end]) }
            }
        }
        return nil
    }

    private static func serviceForCrash(line: String, pending: [String]) -> String? {
        for marker in ["init: service '", "service '"] {
            if let range = line.range(of: marker) {
                let rest = line[range.upperBound...]
                if let end = rest.firstIndex(of: "'") { return String(rest[..<end]) }
            }
        }
        return pending.first
    }

    private static func pid(in line: String) -> Int? {
        guard let range = line.range(of: "waitpid returned pid ") else { return nil }
        let token = line[range.upperBound...].prefix { $0.isNumber }
        return Int(token)
    }

    private static func firstAddress(after marker: String, in line: String) -> UInt32? {
        guard let range = line.range(of: marker, options: .caseInsensitive) else { return nil }
        return firstHex(in: String(line[range.upperBound...]))
    }

    private static func registerAddress(_ register: String, in line: String) -> UInt32? {
        let lower = line.lowercased()
        if let range = lower.range(of: "\(register) :") ?? lower.range(of: "\(register)=") {
            return firstHex(in: String(line[range.upperBound...]))
        }
        let pattern = "\\b\(register)\\s+([0-9a-fA-F]{8})"
        guard let range = line.range(of: pattern, options: .regularExpression) else { return nil }
        return firstHex(in: String(line[range]))
    }

    private static func firstHex(in text: String) -> UInt32? {
        guard let match = text.range(of: #"0x[0-9a-fA-F]+|[0-9a-fA-F]{8}"#, options: .regularExpression) else { return nil }
        let token = String(text[match]).replacingOccurrences(of: "0x", with: "")
        return UInt32(token, radix: 16)
    }

    private static func mappingPath(in line: String) -> String? {
        guard let match = line.range(of: #"/system/(bin|lib)/[^\s()]+|/[^\s()]+\.so"#,
                                     options: .regularExpression) else { return nil }
        return String(line[match])
    }
}

public enum BootCrashLoopClassifier {
    /// Returns a crash loop only when init is repeatedly reaping native
    /// services, not when a single OEM daemon exits normally.
    public static func classify(serial: String) -> NativeServiceCrashLoop? {
        let loop = NativeServiceCrashParser.parse(serial: serial)
        let repeated = Dictionary(grouping: loop.crashes, by: \.service).values.contains { $0.count >= 2 }
        if loop.segfaultCount >= 2 || (repeated && !loop.crashes.isEmpty) {
            return loop
        }
        guard !serial.contains("sys.boot_completed=1") else { return nil }
        let restarts = startCounts(in: serial).filter { $0.value >= 2 && $0.key != "bootanim" }
        if !restarts.isEmpty {
            return NativeServiceCrashLoop(crashes: [], restarts: restarts)
        }
        return nil
    }

    private static func startCounts(in serial: String) -> [String: Int] {
        var counts: [String: Int] = [:]
        for line in serial.split(separator: "\n", omittingEmptySubsequences: false) {
            let text = String(line)
            for marker in ["init: starting service '", "init: starting '"] {
                guard let range = text.range(of: marker) else { continue }
                let rest = text[range.upperBound...]
                guard let end = rest.firstIndex(of: "'") else { continue }
                counts[String(rest[..<end]), default: 0] += 1
                break
            }
        }
        return counts
    }
}

public enum BootFallbackStage: String, Codable, CaseIterable, Hashable, Sendable {
    case baseline
    case noASLR
    case armv6Compat
    case cpuCortexA7
    case cpuMax
    case alternateKernel

    public var title: String {
        switch self {
        case .baseline: return "Baseline profile"
        case .noASLR: return "ASLR off + low mmap_min_addr"
        case .armv6Compat: return "ARMv6 emulation sysctls"
        case .cpuCortexA7: return "CPU cortex-a7 (no idiv/VFPv4 hwcaps)"
        case .cpuMax: return "CPU max"
        case .alternateKernel: return "Alternate kernel family"
        }
    }

    public var next: BootFallbackStage? {
        switch self {
        case .baseline: return .noASLR
        case .noASLR: return .armv6Compat
        case .armv6Compat: return .cpuCortexA7
        case .cpuCortexA7: return .cpuMax
        case .cpuMax: return .alternateKernel
        case .alternateKernel: return nil
        }
    }
}

public struct BootFallbackLadder: Sendable {
    public init() {}

    public func stages(after stage: BootFallbackStage) -> [BootFallbackStage] {
        var result: [BootFallbackStage] = []
        var current = stage.next
        while let value = current {
            result.append(value)
            current = value.next
        }
        return result
    }

    public func next(after stage: BootFallbackStage) -> BootFallbackStage? { stage.next }
}
