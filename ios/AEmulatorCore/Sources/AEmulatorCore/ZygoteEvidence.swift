import Foundation

/// Evidence from an init wait status plus the fatal-signal and environment
/// lines that follow it. The parser is deliberately format-driven: Android 2.x
/// through 14 print different init lines, and no ROM name is special-cased.
public struct ZygoteEvidence: Codable, Equatable, Sendable {
    public enum Phase: String, Codable, Equatable, Sendable {
        case beforePreload = "before-preload"
        case duringPreload = "during-preload"
        case afterPreload = "after-preload"
        case unknown
    }

    public var processName: String?
    public var pid: Int?
    public var rawStatus: String?
    public var signal: Int?
    public var exitCode: Int?
    public var coreDumped: Bool
    public var execFailure: Bool
    public var phase: Phase
    public var faultSignal: String?
    public var faultAddress: UInt32?
    public var faultPC: UInt32?
    public var faultLR: UInt32?
    public var faultMapping: String?
    public var lastLogcat: [String]
    public var environment: [String: String]

    public init(processName: String? = nil, pid: Int? = nil, rawStatus: String? = nil,
                signal: Int? = nil, exitCode: Int? = nil, coreDumped: Bool = false,
                execFailure: Bool = false, phase: Phase = .unknown,
                faultSignal: String? = nil, faultAddress: UInt32? = nil,
                faultPC: UInt32? = nil, faultLR: UInt32? = nil,
                faultMapping: String? = nil, lastLogcat: [String] = [],
                environment: [String: String] = [:]) {
        self.processName = processName
        self.pid = pid
        self.rawStatus = rawStatus
        self.signal = signal
        self.exitCode = exitCode
        self.coreDumped = coreDumped
        self.execFailure = execFailure
        self.phase = phase
        self.faultSignal = faultSignal
        self.faultAddress = faultAddress
        self.faultPC = faultPC
        self.faultLR = faultLR
        self.faultMapping = faultMapping
        self.lastLogcat = lastLogcat
        self.environment = environment
    }

    public var failed: Bool {
        execFailure || signal != nil || (exitCode.map { $0 != 0 } ?? false)
    }

    public var signalName: String? {
        guard let signal else { return nil }
        switch signal {
        case 4: return "SIGILL"
        case 5: return "SIGTRAP"
        case 6: return "SIGABRT"
        case 7: return "SIGBUS"
        case 8: return "SIGFPE"
        case 9: return "SIGKILL"
        case 11: return "SIGSEGV"
        case 13: return "SIGPIPE"
        case 15: return "SIGTERM"
        default: return "signal \(signal)"
        }
    }

    public var summary: String {
        var pieces: [String] = []
        if let processName { pieces.append(processName) }
        if let pid { pieces.append("pid \(pid)") }
        if let signalName { pieces.append(signalName) }
        if let exitCode { pieces.append("exit \(exitCode)") }
        if coreDumped { pieces.append("core") }
        if execFailure { pieces.append("exec failure") }
        pieces.append(phase.rawValue)
        return pieces.joined(separator: ", ")
    }
}

public enum ZygoteEvidenceParser {
    private static let statusPattern = try! NSRegularExpression(
        pattern: #"(?i)(?:waitpid returned pid\s*(\d+),?\s*)?status\s*=\s*([0-9a-f]{4,8})"#)
    private static let processPattern = try! NSRegularExpression(
        pattern: #"(?i)(?:process|service)\s+['"]?(zygote|app_process[0-9]*)['"]?"#)
    private static let startPattern = try! NSRegularExpression(
        pattern: #"(?i)starting\s+['"]?(zygote|app_process[0-9]*)['"]?"#)
    private static let fatalPattern = try! NSRegularExpression(
        pattern: #"(?i)Fatal signal\s+(\d+)\s*\(([^)]+)\)"#)
    private static let addressPattern = try! NSRegularExpression(
        pattern: #"(?i)(?:fault addr|fault address)\s*[:=]?\s*(0x[0-9a-f]+|[0-9a-f]{8})"#)
    private static let pcPattern = try! NSRegularExpression(
        pattern: #"(?i)(?:PC is at|pc\s*[:=])\s*(0x[0-9a-f]+|[0-9a-f]{8})"#)
    private static let lrPattern = try! NSRegularExpression(
        pattern: #"(?i)(?:LR is at|lr\s*[:=])\s*(0x[0-9a-f]+|[0-9a-f]{8})"#)
    private static let mappingPattern = try! NSRegularExpression(
        pattern: #"/system/(?:bin|lib)/[^\s()]+|/[^\s()]+\.so"#)

    public static func parse(serial: String) -> ZygoteEvidence? {
        let lines = serial.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard !lines.isEmpty else { return nil }

        let preloadStart = lines.lastIndex { $0.contains("Preloading classes") || $0.contains("preloading classes") }
        let preloadEnd = lines.lastIndex { $0.contains("Preloaded") || $0.contains("preloaded") }

        var statusLine: String?
        var statusIndex: Int?
        var pid: Int?
        var rawStatus: String?

        for (index, line) in lines.enumerated() {
            let range = NSRange(line.startIndex..<line.endIndex, in: line)
            guard let match = statusPattern.firstMatch(in: line, range: range) else { continue }
            let window = lines[max(0, index - 8)...min(lines.count - 1, index + 3)].joined(separator: "\n")
            let isZygote = window.range(of: #"(?i)zygote|app_process"#, options: .regularExpression) != nil
            let namesZygote = processPattern.firstMatch(in: line, range: range) != nil
            guard isZygote || namesZygote else { continue }
            statusLine = line
            statusIndex = index
            if let pidRange = Range(match.range(at: 1), in: line) {
                pid = Int(line[pidRange])
            }
            if let statusRange = Range(match.range(at: 2), in: line) {
                rawStatus = String(line[statusRange])
            }
            break
        }

        let execFailure = lines.contains { line in
            let lower = line.lowercased()
            return (lower.contains("cannot execve") || lower.contains("exec failed"))
                && lower.contains("app_process")
        }
        guard statusLine != nil || execFailure else { return nil }

        var evidence = ZygoteEvidence(
            processName: "zygote",
            pid: pid,
            rawStatus: rawStatus,
            execFailure: execFailure
        )
        if let rawStatus, let value = UInt32(rawStatus, radix: 16) {
            if value & 0x7f == 0 {
                evidence.exitCode = Int((value >> 8) & 0xff)
            } else {
                evidence.signal = Int(value & 0x7f)
                evidence.coreDumped = (value & 0x80) != 0
            }
            if evidence.exitCode == 127 { evidence.execFailure = true }
        }
        if let statusIndex {
            if let preloadEnd, preloadEnd < statusIndex {
                evidence.phase = .afterPreload
            } else if let preloadStart, preloadStart < statusIndex {
                evidence.phase = .duringPreload
            } else {
                evidence.phase = .beforePreload
            }
        }

        let fatal = firstMatch(fatalPattern, in: lines)
        evidence.faultSignal = fatal?.1
        evidence.faultAddress = firstHex(addressPattern, in: lines)
        evidence.faultPC = firstHex(pcPattern, in: lines)
        evidence.faultLR = firstHex(lrPattern, in: lines)
        evidence.faultMapping = firstString(mappingPattern, in: lines)

        let start = lines.lastIndex { line in
            startPattern.firstMatch(in: line, range: NSRange(line.startIndex..<line.endIndex, in: line)) != nil
        }
        if let start {
            evidence.lastLogcat = Array(lines[start...].filter { line in
                let lower = line.lowercased()
                return lower.contains("fatal signal") || lower.contains("zygote")
                    || lower.contains("dalvik") || lower.contains("androidruntime")
                    || lower.contains("binder") || lower.contains("debug")
                    || lower.contains("backtrace") || lower.contains("tombstone")
            }.suffix(80))
        }

        for line in lines {
            let lower = line.lowercased()
            if lower.contains("/dev/socket") { evidence.environment["sockets"] = line }
            if lower.contains("/data/dalvik-cache") { evidence.environment["dalvik-cache"] = line }
            if lower.contains("memtotal") || lower.contains("memavailable") { evidence.environment["meminfo"] = line }
            if lower.contains("dalvik.vm.") || lower.contains("ro.build.version.sdk") {
                evidence.environment["property"] = line
            }
        }
        return evidence
    }

    private static func firstMatch(_ expression: NSRegularExpression, in lines: [String]) -> (String, String)? {
        for line in lines {
            let range = NSRange(line.startIndex..<line.endIndex, in: line)
            guard let match = expression.firstMatch(in: line, range: range),
                  let whole = Range(match.range, in: line),
                  let name = Range(match.range(at: 2), in: line) else { continue }
            return (String(line[whole]), String(line[name]))
        }
        return nil
    }

    private static func firstHex(_ expression: NSRegularExpression, in lines: [String]) -> UInt32? {
        for line in lines {
            let range = NSRange(line.startIndex..<line.endIndex, in: line)
            guard let match = expression.firstMatch(in: line, range: range),
                  let valueRange = Range(match.range(at: 1), in: line) else { continue }
            let value = String(line[valueRange]).replacingOccurrences(of: "0x", with: "")
            return UInt32(value, radix: 16)
        }
        return nil
    }

    private static func firstString(_ expression: NSRegularExpression, in lines: [String]) -> String? {
        for line in lines {
            let range = NSRange(line.startIndex..<line.endIndex, in: line)
            guard let match = expression.firstMatch(in: line, range: range),
                  let valueRange = Range(match.range, in: line) else { continue }
            return String(line[valueRange])
        }
        return nil
    }
}

public enum ZygoteFailureClassifier {
    public static func classify(_ evidence: ZygoteEvidence, serial: String) -> BootFailureCause {
        let lower = serial.lowercased()
        if evidence.execFailure || evidence.exitCode == 127 {
            return .zygoteExecFailure
        }
        if evidence.signal == 9 && (lower.contains("lowmemorykiller") || lower.contains("oom-kill")
            || lower.contains("killed process") || lower.contains("out of memory")) {
            return .zygoteOom
        }
        if lower.contains("linearalloc") || lower.contains("dalvikvm-heap")
            || (lower.contains("ashmem") && lower.contains("mmap"))
            || (lower.contains("dalvik") && lower.contains("out of memory")) {
            return .zygoteDalvikHeap
        }
        if lower.contains("dalvik-cache") && (lower.contains("dexopt") || lower.contains("dex2oat")
            || lower.contains("failed") || lower.contains("corrupt")) {
            return .zygoteDexoptFailure
        }
        if lower.contains("/dev/socket/zygote") || lower.contains("binder_transaction")
            || (lower.contains("binder") && lower.contains("failed")) {
            return .zygoteBinderFailure
        }
        if evidence.signal == 6 { return .zygoteAbort }
        if evidence.signal == 11 || evidence.signal == 7 { return .zygoteSegv }
        if evidence.exitCode != nil { return .zygoteExit }
        return .zygoteDied
    }
}
