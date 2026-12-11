import Foundation

public enum BootPhase: String, Codable, CaseIterable, Sendable {
    case idle
    case kernel
    case kernelConsole
    case initialization = "init"
    case services
    case servicesCrashLooping
    case zygotePreload
    case bootAnimation
    case launcher
    case failed

    public var title: String {
        switch self {
        case .idle: return "Idle"
        case .kernel: return "Kernel"
        case .kernelConsole: return "Kernel console"
        case .initialization: return "Init"
        case .services: return "Services"
        case .servicesCrashLooping: return "Services crash loop"
        case .zygotePreload: return "Zygote preload"
        case .bootAnimation: return "Boot animation"
        case .launcher: return "Launcher"
        case .failed: return "Failed"
        }
    }

    public var rank: Int {
        switch self {
        case .idle: return 0
        case .kernel: return 1
        case .kernelConsole: return 2
        case .initialization: return 3
        case .services: return 4
        case .servicesCrashLooping: return 5
        case .zygotePreload: return 6
        case .bootAnimation: return 7
        case .launcher: return 8
        case .failed: return 9
        }
    }

    public var isStable: Bool { self == .launcher }
}

public struct BootPhaseSnapshot: Codable, Equatable, Sendable {
    public var phase: BootPhase
    public var detail: String
    public var preloadedClasses: Int
    public var expectedPreloadedClasses: Int
    public var progress: Double?
    public var lastMarker: String
    public var updatedAt: Date

    public init(phase: BootPhase = .idle, detail: String = "Not started.",
                preloadedClasses: Int = 0, expectedPreloadedClasses: Int = 0,
                progress: Double? = nil, lastMarker: String = "",
                updatedAt: Date = Date()) {
        self.phase = phase
        self.detail = detail
        self.preloadedClasses = preloadedClasses
        self.expectedPreloadedClasses = expectedPreloadedClasses
        self.progress = progress
        self.lastMarker = lastMarker
        self.updatedAt = updatedAt
    }
}

public struct BootPhaseTracker: Sendable {
    public private(set) var snapshot: BootPhaseSnapshot
    private let expectedPreloadedClasses: Int

    public init(expectedPreloadedClasses: Int = 0) {
        self.expectedPreloadedClasses = expectedPreloadedClasses
        self.snapshot = BootPhaseSnapshot(expectedPreloadedClasses: expectedPreloadedClasses)
    }

    public mutating func reset() {
        snapshot = BootPhaseSnapshot(expectedPreloadedClasses: expectedPreloadedClasses)
    }

    public mutating func markFailed(_ detail: String) {
        snapshot.phase = .failed
        snapshot.detail = detail
        snapshot.updatedAt = Date()
    }

    /// Feed the complete serial buffer. The tracker is monotonic except for
    /// failures: a later boot marker never moves the phase backwards.
    @discardableResult
    public mutating func update(serial: String, heartbeat: BootHeartbeat? = nil,
                                frameVerdict: DisplayFrameVerdict? = nil,
                                now: Date = Date()) -> BootPhaseSnapshot {
        var candidate: BootPhase?
        var detail = snapshot.detail
        var marker = snapshot.lastMarker
        var preloaded = snapshot.preloadedClasses

        if serial.contains("Kernel panic") || serial.contains("panic - not syncing") {
            snapshot.phase = .failed
            snapshot.detail = "Kernel panic"
            snapshot.updatedAt = now
            return snapshot
        }

        if let range = serial.range(of: #"Preloaded\s+(\d+)\s+classes"#, options: .regularExpression) {
            let match = String(serial[range])
            let digits = match.filter { $0.isNumber }
            preloaded = Int(digits) ?? preloaded
            candidate = .zygotePreload
            detail = "Preloaded \(preloaded) classes"
            marker = match
        } else if let line = serial.split(separator: "\n").last(where: { $0.contains("Preloading classes") }) {
            candidate = .zygotePreload
            detail = String(line)
            marker = String(line)
        } else if let line = serial.split(separator: "\n").last(where: { $0.contains("Preloading class") }) {
            preloaded += 1
            candidate = .zygotePreload
            detail = String(line)
            marker = String(line)
        }

        if serial.contains("sys.boot_completed=1") || serial.contains("Boot completed") {
            candidate = .launcher
            detail = "Android reported boot completed."
            marker = "sys.boot_completed=1"
        } else if let loop = BootCrashLoopClassifier.classify(serial: serial) {
            candidate = .servicesCrashLooping
            detail = "\(loop.summary)"
            marker = "native service SIGSEGV"
        } else if serial.contains("init: starting service 'bootanim'") || serial.contains("bootanim") {
            if candidate == nil || candidate!.rank < BootPhase.bootAnimation.rank {
                candidate = .bootAnimation
                detail = "Boot animation service started."
                marker = "bootanim"
            }
        } else if serial.contains("init: starting service") || serial.contains("init: starting '")
                    || serial.contains("init: init first stage started") {
            if candidate == nil || candidate!.rank < BootPhase.services.rank {
                candidate = .services
                detail = "Android init is starting services."
                marker = "init: starting service"
            }
        } else if serial.contains("aemu-init: stage=exec-userspace") || serial.contains("init: init first stage started") {
            if candidate == nil || candidate!.rank < BootPhase.initialization.rank {
                candidate = .initialization
                detail = "Android init is running."
                marker = "aemu-init: stage=exec-userspace"
            }
        } else if serial.contains("aemu-init: stage=fb0-present") || serial.contains("fb0:") {
            if candidate == nil || candidate!.rank < BootPhase.kernelConsole.rank {
                candidate = .kernelConsole
                detail = "Kernel console / framebuffer is active."
                marker = "fb0"
            }
        } else if serial.contains("aemu-init: stage=userspace") || serial.contains("Linux version") {
            if candidate == nil || candidate!.rank < BootPhase.kernel.rank {
                candidate = .kernel
                detail = "Kernel reached userspace."
                marker = "aemu-init: stage=userspace"
            }
        }

        if frameVerdict == .kernelConsole, candidate == nil || candidate!.rank < BootPhase.kernelConsole.rank {
            candidate = .kernelConsole
            detail = "Kernel text console is visible."
        }
        if let heartbeat, heartbeat.uptimeSeconds > 0, candidate == nil {
            candidate = .kernel
            detail = "Heartbeat alive at \(heartbeat.uptimeSeconds)s."
        }

        if let candidate, candidate.rank > snapshot.phase.rank {
            snapshot.phase = candidate
            snapshot.detail = detail
            snapshot.lastMarker = marker
            snapshot.updatedAt = now
        } else if candidate == snapshot.phase {
            snapshot.detail = detail
            snapshot.lastMarker = marker
            snapshot.updatedAt = now
        }
        snapshot.preloadedClasses = max(snapshot.preloadedClasses, preloaded)
        if snapshot.phase == .launcher {
            snapshot.progress = 1
        } else if expectedPreloadedClasses > 0 {
            snapshot.progress = min(1, Double(snapshot.preloadedClasses) / Double(expectedPreloadedClasses))
        }
        return snapshot
    }
}

public enum BootLogNoise {
    /// The PL011 "no DMA platform data" line is informational on QEMU virt.
    public static func isHarmless(_ line: String) -> Bool {
        let lower = line.lowercased()
        return lower.contains("no dma platform data")
            || lower.contains("uart-pl011")
            || lower.contains("pl011: no dma")
    }
}
