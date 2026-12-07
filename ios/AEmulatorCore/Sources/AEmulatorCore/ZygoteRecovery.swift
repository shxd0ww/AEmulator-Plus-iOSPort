import Foundation

/// Ordered recovery steps for a zygote that dies before the launcher. The same
/// ladder is consumed by the app and by the ROM matrix, so a failed attempt
/// names the exact property or data change that was tried.
public enum ZygoteRecoveryStage: String, Codable, CaseIterable, Hashable, Sendable {
    case baseline
    case jitOff = "zygote-jit-off"
    case biggerHeap = "zygote-bigger-heap"
    case regenerateDalvikCache = "zygote-regenerate-dalvik-cache"
    case leanPreload = "zygote-lean-preload"
    case permissiveDefaults = "zygote-permissive-defaults"

    public var title: String {
        switch self {
        case .baseline: return "Baseline zygote profile"
        case .jitOff: return "Dalvik JIT off and interpreter-only execution"
        case .biggerHeap: return "Larger Dalvik heap and guest RAM"
        case .regenerateDalvikCache: return "Regenerate /data/dalvik-cache"
        case .leanPreload: return "Lean preloaded-class list"
        case .permissiveDefaults: return "Permissive, debuggable property defaults"
        }
    }

    public var next: ZygoteRecoveryStage? {
        switch self {
        case .baseline: return .jitOff
        case .jitOff: return .biggerHeap
        case .biggerHeap: return .regenerateDalvikCache
        case .regenerateDalvikCache: return .leanPreload
        case .leanPreload: return .permissiveDefaults
        case .permissiveDefaults: return nil
        }
    }

    public var properties: [String] {
        switch self {
        case .baseline, .regenerateDalvikCache, .leanPreload:
            return []
        case .jitOff:
            return [
                "dalvik.vm.usejit=false",
                "dalvik.vm.execution-mode=int:portable",
                "dalvik.vm.jit.codecachesize=0",
            ]
        case .biggerHeap:
            return [
                "dalvik.vm.heapsize=64m",
                "dalvik.vm.heapgrowthlimit=48m",
                "dalvik.vm.heapstartsize=8m",
            ]
        case .permissiveDefaults:
            return [
                "ro.secure=0",
                "ro.adb.secure=0",
                "ro.debuggable=1",
                "persist.sys.usb.config=adb",
            ]
        }
    }

    public var commandLineFlags: [String] {
        switch self {
        case .regenerateDalvikCache: return ["aemu.dalvik.regen=1"]
        case .permissiveDefaults: return ["androidboot.selinux=permissive"]
        default: return []
        }
    }
}

public struct ZygoteRecoveryLadder: Sendable {
    public init() {}

    public func next(after stage: ZygoteRecoveryStage) -> ZygoteRecoveryStage? {
        stage.next
    }

    public func stages(after stage: ZygoteRecoveryStage) -> [ZygoteRecoveryStage] {
        var result: [ZygoteRecoveryStage] = []
        var current = stage.next
        while let value = current {
            result.append(value)
            current = value.next
        }
        return result
    }
}

public struct ZygoteRecoveryAttempt: Codable, Equatable, Sendable {
    public var stage: ZygoteRecoveryStage
    public var result: String
    public var cause: String?
    public var detail: String?

    public init(stage: ZygoteRecoveryStage, result: String,
                cause: String? = nil, detail: String? = nil) {
        self.stage = stage
        self.result = result
        self.cause = cause
        self.detail = detail
    }
}
