import Foundation

/// A milestone in the user-mode engine. The registry is the single source for
/// UI copy and diagnostics: a milestone is only marked proven when the named
/// CI job or test exists in this repository.
public struct EngineMilestone: Codable, Equatable, Identifiable, Sendable {
    public enum State: String, Codable, Equatable, Sendable {
        case proven
        case inProgress = "in-progress"
        case blocked
    }

    public var id: String
    public var title: String
    public var state: State
    public var evidence: String
    public var blocker: String?
    public var nextStep: String?

    public init(id: String, title: String, state: State, evidence: String,
                blocker: String? = nil, nextStep: String? = nil) {
        self.id = id
        self.title = title
        self.state = state
        self.evidence = evidence
        self.blocker = blocker
        self.nextStep = nextStep
    }
}

public struct EngineStatusReport: Codable, Equatable, Sendable {
    public var engine: String
    public var summary: String
    public var milestones: [EngineMilestone]

    public init(engine: String, summary: String, milestones: [EngineMilestone]) {
        self.engine = engine
        self.summary = summary
        self.milestones = milestones
    }

    public var current: EngineMilestone? {
        milestones.first { $0.state != .proven }
    }

    public var provenCount: Int {
        milestones.filter { $0.state == .proven }.count
    }

    public var diagnosticsText: String {
        var lines = ["Engine: \(engine)", "Proven milestones: \(provenCount)/\(milestones.count)"]
        if let current {
            lines.append("Current: \(current.id) \(current.title) [\(current.state.rawValue)]")
            if let blocker = current.blocker { lines.append("Blocker: \(blocker)") }
            if let nextStep = current.nextStep { lines.append("Next: \(nextStep)") }
        }
        for milestone in milestones {
            lines.append("- \(milestone.id) \(milestone.title): \(milestone.state.rawValue)")
            lines.append("  Evidence: \(milestone.evidence)")
            if let blocker = milestone.blocker { lines.append("  Blocker: \(blocker)") }
        }
        return lines.joined(separator: "\n")
    }

    /// The UI must never claim a ROM booted through the user-mode path while a
    /// milestone is still blocked.
    public var userModeAvailability: EngineAvailability {
        guard let current else { return .available }
        let detail = [
            "User-mode engine milestone \(current.id) (\(current.title)) is \(current.state.rawValue).",
            current.blocker ?? "",
            current.nextStep.map { "Next: \($0)" } ?? "",
        ].filter { !$0.isEmpty }.joined(separator: " ")
        return .unavailable(reason: detail)
    }
}

public enum EngineStatusRegistry {
    public static let report = EngineStatusReport(
        engine: "AEmulator user-mode ARM engine",
        summary: "One guest ELF runs in-process. The Android userland, linker, binder and HALs are not connected yet.",
        milestones: [
            EngineMilestone(
                id: "M0",
                title: "ELF loader, sandboxed file I/O, binder transport",
                state: .proven,
                evidence: "AEmulatorCore tests and native/ios_linux_abi tests run in the Linux Core job."
            ),
            EngineMilestone(
                id: "M1",
                title: "Process model and complete syscall surface",
                state: .inProgress,
                evidence: "native/ios_linux_abi/aemu_process.c and process_test cover fork, copy-on-write pages, exec image replacement, exit and wait4 status. The Phase 0 job runs the test.",
                blocker: "The Unicorn runner still executes one process; aemu_syscall_dispatch does not yet route fork/exec/wait/clone through the process table.",
                nextStep: "Connect the process table to syscall dispatch and schedule runnable guests, then add threads and guest signals."
            ),
            EngineMilestone(
                id: "M2",
                title: "Dynamic ELF linker and relocations",
                state: .blocked,
                evidence: "Only PT_LOAD segments are mapped; there is no PT_DYNAMIC, DT_REL/DT_JMPREL or TLS.",
                blocker: "Android linker and libc are shared objects.",
                nextStep: "Implement PT_INTERP, symbol lookup, REL/RELA, ifunc-free TLS and init/fini arrays."
            ),
            EngineMilestone(
                id: "M3",
                title: "Bionic and Android native runtime",
                state: .blocked,
                evidence: "No bionic syscall ABI shim, pthread/TLS or property area is implemented.",
                blocker: "Zygote and app_process are bionic executables.",
                nextStep: "Run a static bionic smoke binary, then the real linker and libc."
            ),
            EngineMilestone(
                id: "M4",
                title: "Android init and property service",
                state: .blocked,
                evidence: "The full-system path uses a small C init; the in-process path does not run Android init.",
                blocker: "No init parser, service supervision or property area in the user-mode engine.",
                nextStep: "Port the init parser and service lifecycle after bionic starts."
            ),
            EngineMilestone(
                id: "M5",
                title: "Binder userspace and servicemanager",
                state: .blocked,
                evidence: "Binder transport is tested, but there is no binder driver or service manager.",
                blocker: "Zygote needs servicemanager, hwservicemanager and vndservicemanager.",
                nextStep: "Implement binderfs/ioctl semantics and the three service managers."
            ),
            EngineMilestone(
                id: "M6",
                title: "HAL bridges: graphics, audio, input, sensors, camera, radio, GPS, Wi-Fi",
                state: .blocked,
                evidence: "Only a framebuffer present callback exists.",
                blocker: "No gralloc, HWC, audio HAL, input HAL or radio HAL bridge.",
                nextStep: "Add the HAL module loader and the minimum Android 2.x-compatible HAL set."
            ),
            EngineMilestone(
                id: "M7",
                title: "Firmware-to-userland pipeline parity",
                state: .blocked,
                evidence: "The generic full-system importer handles the formats; the user-mode path has no importer.",
                blocker: "No system.img/ramdisk to sandbox-root mapping for user-mode.",
                nextStep: "Reuse the importer and mount policy, then run the real ROM through M0-M6."
            ),
        ]
    )

    public static var userModeAvailability: EngineAvailability {
        report.userModeAvailability
    }
}
