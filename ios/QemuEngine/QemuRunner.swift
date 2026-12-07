import AEmulatorCore
import Darwin
import Foundation
import UIKit

enum DisplayPhase: String {
    case starting
    case waitingForGraphics
    case kernelConsole
    case androidBooting
    case androidUI
    case failed
}

/// Ordered boot milestones. A failure names the first milestone that did not
/// happen, which is much more useful than a generic "no frame" error.
enum BootStage: String, CaseIterable {
    case idle
    case qemuStarted = "QEMU_STARTED"
    case firstSerialByte = "FIRST_SERIAL_BYTE"
    case kernelUserspace = "KERNEL_REACHED_USERSPACE"
    case framebuffer = "FB0_OR_DRM_SCANOUT"
    case userspaceReached = "AEMU_USERSPACE_REACHED"
    case initExec = "AEMU_INIT_EXEC"
    case heartbeat = "AEMU_HEARTBEAT"
    case kernelConsole = "KERNEL_CONSOLE_VISIBLE"
    case firstFrame = "FIRST_VALID_FRAME"
    case initStarted = "ANDROID_INIT_STARTED"
    case bootCompleted = "ANDROID_BOOT_COMPLETED"
    case failed = "FAILED"

    var rank: Int {
        switch self {
        case .idle: return 0
        case .qemuStarted: return 1
        case .firstSerialByte: return 2
        case .kernelUserspace: return 3
        case .framebuffer: return 4
        case .userspaceReached: return 5
        case .initExec: return 6
        case .heartbeat: return 7
        case .kernelConsole: return 8
        case .firstFrame: return 9
        case .initStarted: return 10
        case .bootCompleted: return 11
        case .failed: return 12
        }
    }
}

/// Loads the JIT-less QEMU system framework and runs one guest with VNC as
/// the display. This is the same entry-point contract UTM uses on iOS:
/// dlopen, qemu_init, qemu_main_loop, qemu_cleanup.
final class QemuRunner: ObservableObject {
    @Published private(set) var log = "Idle."
    @Published private(set) var running = false
    @Published private(set) var frame: UIImage?
    @Published private(set) var guestSize = CGSize(width: 640, height: 480)
    @Published private(set) var vncStatus = ""
    @Published private(set) var diagnostic = ""
    @Published private(set) var commandLine = ""
    @Published private(set) var displayPhase: DisplayPhase = .starting
    @Published private(set) var displayDetail = "Starting QEMU…"
    @Published private(set) var displayDiagnostics: [String] = []
    @Published private(set) var lastValidFrameAt: Date?
    private var frameWatchdog = FrameWatchdog()
    @Published private(set) var displayState: DisplaySessionPhase = .waitingForGuestGraphics
    @Published private(set) var displayFailure: DisplayFailureDiagnosis?
    @Published private(set) var bootStage: BootStage = .idle
    @Published private(set) var serialTail = ""
    @Published private(set) var stderrTail = ""
    @Published private(set) var firstSerialAt: Date?
    @Published private(set) var lastSerialOutputAt: Date?
    @Published private(set) var userspaceReachedAt: Date?
    @Published private(set) var heartbeat: BootHeartbeat?
    @Published private(set) var hangDiagnosis: BootHangDiagnosis?
    @Published private(set) var firstSerialTimeoutSeconds: TimeInterval = 90
    @Published private(set) var bootTimeouts = BootTimeouts()
    @Published private(set) var accelReport = AccelerationDetector.detect()
    @Published private(set) var bootPhase = BootPhaseSnapshot()
    @Published private(set) var snapshotStatus = ""
    @Published private(set) var snapshotResumed = false
    @Published private(set) var snapshotAvailable = false
    @Published private(set) var bootDiagnosis: BootDiagnosis?
    @Published private(set) var powerDiagnosis: GuestPowerDiagnosis?
    @Published private(set) var bootAttempt = 0
    @Published private(set) var bootLogHistory = ""
    @Published private(set) var crashLoop: NativeServiceCrashLoop?
    @Published private(set) var graphicsDiagnosis: BootFailureDiagnosis?
    @Published private(set) var graphicsLadderStage: GraphicsBringupStage?
    @Published private(set) var graphicsLadderAttempts: [GraphicsBringupAttempt] = []
    @Published private(set) var framebufferEvidenceURL: URL?

    var displaySessionSnapshot: DisplaySessionSnapshot { displaySession.snapshot }

    private var thread: Thread?
    private var timer: Timer?
    private var serialURL: URL?
    private var errorURL: URL?
    private let vnc = VNCClient()
    private var qmp: QMPDisplay?
    private var qmpPort: UInt16 = 0
    private var vncPort: UInt16 = 0
    private var qmpActive = false
    private var qmpFallback: DispatchWorkItem?
    private var displayWatchdog: Timer?
    private var displayStartedAt = Date()
    private var displaySession = DisplaySessionTracker()
    private var displayTimeoutSeconds: TimeInterval = 300
    private var currentIsX86 = true
    private var serialFailureReported = false
    private var reportedHangFailure: BootFailureClass?
    private var lastHeartbeatAt: Date?
    private var lastSerialText = ""
    private var initExecSeen = false
    private var frameDirectory: URL?
    private var shutdown: (@convention(c) (Int32) -> Void)?
    private var phaseTracker = BootPhaseTracker()
    private var snapshotPlan: SnapshotPlan?
    private var snapshotSettings = SnapshotSettings()
    private var didAutoSaveSnapshot = false
    private var snapshotSaveInFlight = false
    private var lastPrepared: PreparedGuest?
    private var lastRomURL: URL?
    private var lastFormat: FirmwareFormat?
    private var lastSettings = RomSettings()
    private var powerStopWorkItem: DispatchWorkItem?
    private var runGeneration = 0
    private var coldRetryUsed = false
    private var expectedPreloadedClasses = 0
    private var serialHistory = ""
    private var bootPreamble = ""
    private var fallbackRetryScheduled = false
    private var graphicsRetryScheduled = false
    private var zygoteRetryScheduled = false
    private(set) var zygoteLadderAttempts: [ZygoteRecoveryAttempt] = []

    private struct QemuTarget {
        let binary: String
        let framework: String
        let machine: String
        let console: String
        let cpu: String?
        let usesVirtioGPU: Bool
    }

    private static let x86Target = QemuTarget(
        binary: "qemu-system-x86_64",
        framework: "qemu-x86_64-softmmu",
        machine: "pc",
        console: "ttyS0",
        cpu: "max",
        usesVirtioGPU: false
    )

    private static let arm64Target = QemuTarget(
        binary: "qemu-system-aarch64",
        framework: "qemu-aarch64-softmmu",
        machine: "virt,highmem=off",
        console: "ttyAMA0",
        cpu: "max",
        usesVirtioGPU: true
    )

    /// AArch64 QEMU also carries the 32-bit ARM CPUs; `virt` boots an
    /// ARMv7 zImage with `-cpu cortex-a15` (aarch64=off).
    private static let armTarget = QemuTarget(
        binary: "qemu-system-aarch64",
        framework: "qemu-aarch64-softmmu",
        machine: "virt,highmem=off",
        console: "ttyAMA0",
        cpu: "cortex-a15",
        usesVirtioGPU: true
    )

    private static func target(for architecture: KernelArchitecture) -> QemuTarget? {
        switch architecture {
        case .x86, .x86_64: return x86Target
        case .arm64: return arm64Target
        case .arm: return armTarget
        }
    }

    /// Probe entry point: boot the bundled Alpine kernel.
    func start() {
        startProbe()
    }

    func startProbe() {
        guard !running else { return }
        bootTimeouts = BootTimeouts()
        displayTimeoutSeconds = bootTimeouts.graphicsSeconds
        firstSerialTimeoutSeconds = bootTimeouts.firstSerialSeconds
        currentIsX86 = false
        coldRetryUsed = false
        accelReport = AccelerationDetector.detect()
        snapshotPlan = nil
        snapshotSettings = SnapshotSettings()
        guard let kernel = Bundle.main.url(forResource: "vmlinuz-arm32", withExtension: nil),
              let initrd = Bundle.main.url(forResource: "initramfs-alpine-arm32", withExtension: nil) else {
            log = "vmlinuz-arm32 or initramfs-alpine-arm32 is missing from the app bundle."
            return
        }
        guard let arguments = baseArguments(target: Self.armTarget, memory: "512", settings: RomSettings(),
                                            acceleration: accelReport) else { return }
        run(
            arguments: arguments + [
                "-kernel", kernel.path,
                "-initrd", initrd.path,
                "-append", "console=ttyAMA0 earlycon=pl011,0x9000000 print-fatal-signals=1 user_debug=31 norandmaps panic=-1",
            ],
            framework: Self.armTarget.framework,
            bootMessage: "Booting the bundled Alpine ARMv7 probe on QEMU virt…\n"
        )
    }

    /// Main app entry point: Android-x86 ISO or a CWM/TWRP ZIP with boot.img.
    func start(romURL: URL, format: FirmwareFormat, settings: RomSettings = RomSettings()) {
        guard !running else { return }
        lastRomURL = romURL
        lastFormat = format
        lastSettings = settings
        bootAttempt += 1
        fallbackRetryScheduled = false
        graphicsRetryScheduled = false
        graphicsLadderStage = settings.activeGraphicsStage
        if settings.activeGraphicsStage == .baseline {
            graphicsLadderAttempts = []
            graphicsDiagnosis = nil
        }
        bootDiagnosis = nil
        powerDiagnosis = nil
        crashLoop = nil
        switch format {
        case .androidX86ISO:
            bootTimeouts = BootTimeouts()
            displayTimeoutSeconds = bootTimeouts.graphicsSeconds
            firstSerialTimeoutSeconds = bootTimeouts.firstSerialSeconds
            currentIsX86 = true
            coldRetryUsed = false
            accelReport = AccelerationDetector.detect()
            snapshotPlan = nil
            snapshotSettings = settings.snapshotSettings
            guard let arguments = baseArguments(target: Self.x86Target, memory: "2048", settings: settings,
                                                acceleration: accelReport) else { return }
            run(
                arguments: arguments + ["-cdrom", romURL.path, "-boot", "d"],
                framework: Self.x86Target.framework,
                bootMessage: "Booting \(romURL.lastPathComponent)…\n"
            )
        default:
            prepareGeneric(romURL, format: format, settings: settings)
        }
    }

    /// Every non-ISO format goes through the same importer: the container is
    /// unwrapped, its system userland is packed as a raw disk, and a generic
    /// initramfs is built. The vendor kernel is never executed.
    private func prepareGeneric(_ romURL: URL, format: FirmwareFormat, settings: RomSettings) {
        coldRetryUsed = false
        accelReport = AccelerationDetector.detect()
        guard let assets = loadBootAssets() else {
            log = "The generic boot ramdisk assets are missing from the app bundle."
            vncStatus = "Generic kernel bundle incomplete"
            return
        }
        log = "Importing \(format.displayName): \(romURL.lastPathComponent)…\n"
        vncStatus = "Preparing \(format.displayName)"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            do {
                let directory = self.guestDirectory(for: romURL)
                let report = try RomInspector.inspect(url: romURL)
                let kernelURL = self.bundledKernel(for: report, settings: settings)
                let prepared = try GenericBootPipeline.prepare(
                    romURL: romURL,
                    outputDirectory: directory,
                    kernelURL: kernelURL,
                    assets: assets,
                    settings: settings,
                    acceleration: self.accelReport.kind
                )
                DispatchQueue.main.async {
                    self.startPrepared(prepared, romURL: romURL)
                }
            } catch {
                DispatchQueue.main.async {
                    self.log = "ROM unsupported: \(error.localizedDescription)\n"
                    self.vncStatus = "Cannot boot \(format.displayName)"
                    self.bootStage = .failed
                }
            }
        }
    }

    /// A stable per-ROM working directory. Snapshots, the data partition and
    /// dalvik-cache must survive app launches; a UUID temp directory does not.
    private func guestDirectory(for romURL: URL) -> URL {
        let attrs = try? FileManager.default.attributesOfItem(atPath: romURL.path)
        let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
        let key = SHA256Hasher.hash(Data("\(romURL.path)|\(size)".utf8))
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask)[0]
            .appendingPathComponent("AEmulator/Guests", isDirectory: true)
        let directory = base.appendingPathComponent(key, isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func bundledKernel(for report: RomReport, settings: RomSettings) -> URL? {
        switch report.kernelArchitecture ?? report.architecture ?? .arm {
        case .arm:
            if settings.activeFallbackStage == .alternateKernel,
               let alternate = Bundle.main.url(forResource: "vmlinuz-arm32-4.19", withExtension: nil) {
                return alternate
            }
            return Bundle.main.url(forResource: "vmlinuz-arm32", withExtension: nil)
        case .arm64:
            return Bundle.main.url(forResource: "vmlinuz-arm64", withExtension: nil)
        case .x86, .x86_64:
            return Bundle.main.url(forResource: "vmlinuz-x86", withExtension: nil)
        }
    }

    private func startPrepared(_ prepared: PreparedGuest, romURL: URL) {
        guard !running else { return }
        runGeneration += 1
        let architecture = prepared.report.kernelArchitecture ?? prepared.report.architecture ?? .arm
        guard let target = Self.target(for: architecture) else {
            log = "ROM unsupported: no QEMU target for \(architecture.displayName)."
            vncStatus = "Unsupported architecture"
            return
        }
        guard let kernel = prepared.kernelURL else {
            log = "ROM unsupported: no bundled replacement kernel for \(prepared.kernel.family)."
            vncStatus = "Kernel \(prepared.kernel.family) is not bundled"
            return
        }
        bootTimeouts = prepared.profile.resolvedBootTimeouts
        displayTimeoutSeconds = bootTimeouts.graphicsSeconds
        firstSerialTimeoutSeconds = bootTimeouts.firstSerialSeconds
        currentIsX86 = architecture == .x86 || architecture == .x86_64
        lastPrepared = prepared
        lastRomURL = romURL
        accelReport = AccelerationDetector.detect(jitAvailable: accelReport.jitAvailable,
                                                  profile: prepared.profile)
        expectedPreloadedClasses = prepared.profile.resolvedBootTuning.preloadedClasses.count
        if !coldRetryUsed { snapshotResumed = false }
        snapshotSettings = prepared.settings.snapshotSettings
        didAutoSaveSnapshot = false
        snapshotAvailable = false
        snapshotPlan = makeSnapshotPlan(prepared: prepared, romURL: romURL, target: target)
        capturePreviousBootLog()
        let memory = "\(prepared.profile.memoryMB)"
        guard let arguments = baseArguments(
            target: target,
            memory: memory,
            settings: prepared.settings,
            systemImage: prepared.systemImageURL,
            dataImage: prepared.dataImageURL,
            cpuCores: prepared.profile.cpuCores,
            acceleration: accelReport,
            snapshotPlan: snapshotPlan
        ) else { return }
        var notes = prepared.notes
        notes.append("Accelerator: \(accelReport.shortDescription).")
        if let plan = snapshotPlan {
            notes.append(plan.reason)
            snapshotAvailable = plan.shouldResume
        }
        if let warning = accelReport.warning { notes.append(warning) }
        let message = "Booting \(romURL.lastPathComponent) through the generic \(prepared.kernel.family) pipeline.\n\(notes.joined(separator: "\n"))\n"
        run(
            arguments: arguments + [
                "-kernel", kernel.path,
                "-initrd", prepared.initrdURL.path,
                "-append", prepared.cmdline,
            ],
            framework: target.framework,
            bootMessage: message
        )
    }

    private func makeSnapshotPlan(prepared: PreparedGuest, romURL: URL, target: QemuTarget) -> SnapshotPlan? {
        guard prepared.profile.resolvedBootTuning.snapshotEnabled else {
            snapshotStatus = "Snapshots disabled by profile."
            return nil
        }
        let romMeta = fileMetadata(romURL)
        let kernelMeta = prepared.kernelURL.map(fileMetadata) ?? (size: 0, modified: 0)
        let dataSize = fileMetadata(prepared.dataImageURL).size
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "dev"
        let identity = SnapshotIdentity(
            romPath: romURL.path, romSize: romMeta.size, romModified: romMeta.modified,
            kernelPath: prepared.kernelURL?.path ?? "", kernelSize: kernelMeta.size,
            kernelModified: kernelMeta.modified, profileID: prepared.profile.id,
            machine: target.machine, cpu: target.cpu ?? "", memoryMB: prepared.profile.memoryMB,
            cpuCores: prepared.profile.cpuCores,
            display: "\(prepared.settings.width)x\(prepared.settings.height)@\(prepared.settings.density)",
            cmdline: prepared.cmdline, dataImageSize: dataSize, appBuild: build
        )
        let root = prepared.dataImageURL.deletingLastPathComponent()
            .appendingPathComponent("snapshots", isDirectory: true)
        do {
            let plan = try SnapshotPlanner.plan(identity: identity, root: root,
                                                dataImage: prepared.dataImageURL,
                                                settings: snapshotSettings)
            snapshotResumed = plan.shouldResume
            snapshotStatus = plan.reason
            return plan
        } catch {
            snapshotStatus = "Snapshot unavailable: \(error.localizedDescription)"
            return nil
        }
    }

    private func fileMetadata(_ url: URL) -> (size: Int, modified: TimeInterval) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return (0, 0)
        }
        let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
        let modified = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return (size, modified)
    }

    private func loadBootAssets() -> BootRamdiskAssets? {
        let boot = Bundle.main.resourceURL?.appendingPathComponent("boot", isDirectory: true)
        guard let boot,
              let initURL = Bundle.main.url(forResource: "aemu-init", withExtension: nil),
              let initRC = try? String(contentsOf: boot.appendingPathComponent("init.rc"), encoding: .utf8),
              let ueventdRC = try? String(contentsOf: boot.appendingPathComponent("ueventd.rc"), encoding: .utf8),
              let defaultProp = try? String(contentsOf: boot.appendingPathComponent("default.prop"), encoding: .utf8),
              let goldfishRC = try? String(contentsOf: boot.appendingPathComponent("init.goldfish.rc"), encoding: .utf8),
              let initBinary = try? Data(contentsOf: initURL) else {
            return nil
        }
        return BootRamdiskAssets(
            initBinary: initBinary,
            initRC: initRC,
            ueventdRC: ueventdRC,
            defaultProp: defaultProp,
            goldfishRC: goldfishRC
        )
    }

    func stop() {
        guard !snapshotSaveInFlight else { return }
        if running, snapshotSettings.saveStateOnStop, let plan = snapshotPlan,
           bootPhase.phase.isStable, qmpActive, let qmp {
            snapshotSaveInFlight = true
            snapshotStatus = "Saving state before stop…"
            qmp.saveSnapshot(plan.name) { [weak self] result in
                DispatchQueue.main.async {
                    guard let self else { return }
                    switch result {
                    case .success:
                        try? SnapshotPlanner.markSaved(plan, phase: self.bootPhase.phase.rawValue)
                        self.snapshotStatus = "Saved. The next launch resumes at the home screen."
                        self.snapshotAvailable = true
                    case .failure(let error):
                        self.snapshotStatus = "State save failed: \(error.localizedDescription)"
                    }
                    self.snapshotSaveInFlight = false
                    self.finishStop()
                }
            }
            return
        }
        finishStop()
    }

    /// Restart the same imported ROM after a diagnostic stop.
    func rebootIntoAndroid() {
        guard let rom = lastRomURL, let format = lastFormat else { return }
        let settings = lastSettings
        finishStop()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.start(romURL: rom, format: format, settings: settings)
        }
    }

    /// Re-import with the permissive diagnostic profile: no `critical` flags,
    /// no `noexec` mount options, and the edify permission replay enabled.
    func retryWithPermissiveProfile() {
        guard let rom = lastRomURL, let format = lastFormat else { return }
        var settings = lastSettings
        settings.nonFatalCriticalServices = true
        finishStop()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            self.lastSettings = settings
            self.bootDiagnosis = nil
            self.powerDiagnosis = nil
            self.prepareGeneric(rom, format: format, settings: settings)
        }
    }

    /// Manual save button. `automatic` saves do not stop the guest.
    func saveSnapshotNow(automatic: Bool = false) {
        guard running, let plan = snapshotPlan, qmpActive, let qmp else {
            snapshotStatus = "Snapshot is not available until the guest is running."
            return
        }
        snapshotStatus = automatic ? "Saving state automatically…" : "Saving state…"
        qmp.saveSnapshot(plan.name) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                switch result {
                case .success:
                    try? SnapshotPlanner.markSaved(plan, phase: self.bootPhase.phase.rawValue)
                    self.snapshotStatus = "Saved. The next launch resumes at the home screen."
                    self.snapshotAvailable = true
                case .failure(let error):
                    self.snapshotStatus = "State save failed: \(error.localizedDescription)"
                }
            }
        }
    }

    private func handleGuestPower(request: GuestPowerRequest, reason: String) {
        guard powerDiagnosis == nil else { return }
        let diagnosis = BootFailureClassifier.classify(serial: serialTail)
        let power = diagnosis?.power ?? GuestPowerDiagnosis(
            request: request,
            reason: reason,
            lastInitLines: serialTail.split(separator: "\n").suffix(12).map(String.init),
            explanation: request == .recovery
                ? "Android init requested recovery. Recovery is not booted as a fallback."
                : "The guest requested \(request.rawValue). The run was stopped instead of looping."
        )
        powerDiagnosis = power
        if graphicsDiagnosis == nil {
            graphicsDiagnosis = BootFailureAnalyzer.analyze(
                serial: serialTail, stderr: stderrTail, stage: bootStage.rawValue,
                elapsed: Date().timeIntervalSince(displayStartedAt),
                frameVerdict: displaySession.snapshot.lastVerdict,
                ladderStage: lastSettings.activeGraphicsStage.rawValue,
                previousAttempts: graphicsLadderAttempts
            )
        }
        bootDiagnosis = diagnosis ?? BootDiagnosis(
            title: graphicsDiagnosis?.title ?? (request == .recovery ? "Guest rebooted into recovery" : "Guest requested \(request.rawValue)"),
            detail: power.explanation,
            power: power
        )
        bootStage = .failed
        displayPhase = .failed
        displayDetail = power.explanation
        let work = DispatchWorkItem { [weak self] in
            self?.finishStop()
        }
        powerStopWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }

    private func finishStop() {
        powerStopWorkItem?.cancel()
        powerStopWorkItem = nil
        running = false
        qmpFallback?.cancel()
        qmpFallback = nil
        displayWatchdog?.invalidate()
        displayWatchdog = nil
        qmp?.disconnect()
        qmp = nil
        qmpActive = false
        shutdown?(2)
        vnc.disconnect()
        displayPhase = bootDiagnosis != nil || crashLoop != nil ? .failed : .starting
        displayDetail = bootDiagnosis?.detail ?? crashLoop?.summary ?? "Stopped."
        lastValidFrameAt = nil
        bootStage = bootDiagnosis != nil || crashLoop != nil ? .failed : .idle
        firstSerialAt = nil
        lastSerialOutputAt = nil
        userspaceReachedAt = nil
        heartbeat = nil
        hangDiagnosis = nil
        // Keep the last serial tail and history visible; a reset to "Idle"
        // hides the evidence the user needs to diagnose a service crash.
        stderrTail = ""
        reportedHangFailure = nil
        lastHeartbeatAt = nil
        lastSerialText = ""
        initExecSeen = false
    }

    func sendPointer(x: Int, y: Int, buttons: UInt8) {
        if qmpActive {
            qmp?.sendPointer(x: x, y: y, buttons: buttons)
        } else {
            vnc.sendPointer(x: x, y: y, buttons: buttons)
        }
    }

    private func baseArguments(
        target: QemuTarget,
        memory: String,
        settings: RomSettings,
        systemImage: URL? = nil,
        dataImage: URL? = nil,
        cpuCores: Int? = nil,
        acceleration: AccelerationReport? = nil,
        snapshotPlan: SnapshotPlan? = nil
    ) -> [String]? {
        guard let resources = Bundle.main.resourceURL else {
            log = "The app bundle has no resources directory."
            return nil
        }
        let bios = resources.appendingPathComponent("qemu", isDirectory: true)
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let serial = documents.appendingPathComponent("serial-\(max(1, bootAttempt))-\(runGeneration).log")
        let errors = documents.appendingPathComponent("qemu-stderr-\(max(1, bootAttempt))-\(runGeneration).log")
        serialURL = serial
        errorURL = errors
        errors.path.withCString { path in
            _ = freopen(path, "w", stderr)
        }

        qmpPort = UInt16.random(in: UInt16(20_000)...UInt16(30_000))
        vncPort = UInt16.random(in: UInt16(5_901)...UInt16(5_999))
        let vncDisplay = vncPort - 5_900
        // The imported-ROM path is fixed at 512 MiB and has no vendor
        // `mem=` command line. x86 ISO users can still override their RAM.
        let ram = target.usesVirtioGPU ? memory : (settings.ramMB > 0 ? "\(settings.ramMB)" : memory)
        let accel = acceleration ?? accelReport
        let requestedCores = cpuCores ?? (accel.cpuCores > 0 ? accel.cpuCores : settings.cpuCores)
        let cores = max(1, min(4, requestedCores))
        var arguments = [
            target.binary,
            "-machine", target.machine,
            "-accel", accel.qemuAccelArguments,
            "-smp", "\(cores)",
            "-m", ram,
            "-rtc", "clock=host",
            "-nodefaults",
            "-vga", "none",
            "-display", "none",
            "-vnc", "127.0.0.1:\(vncDisplay)",
            "-qmp", "tcp:127.0.0.1:\(qmpPort),server=on,wait=off",
            "-chardev", "file,id=serial0,path=\(serial.path)",
            "-serial", "chardev:serial0",
            "-monitor", "none",
            "-no-reboot",
            "-L", bios.path,
        ]
        // An absolute pointer device is needed for VNC touch and for the
        // QMP input-send-event fallback.
        arguments += ["-device", "qemu-xhci", "-device", "usb-tablet"]
        if target.usesVirtioGPU {
            var device = "virtio-gpu-pci,id=video0"
            if settings.width > 0, settings.height > 0 {
                device += ",xres=\(settings.width),yres=\(settings.height)"
            }
            arguments += ["-device", device]
        } else {
            arguments += ["-device", "VGA,id=video0"]
        }
        if let systemImage {
            arguments += [
                "-drive", "file=\(systemImage.path),if=none,id=system,format=raw,readonly=on",
                "-device", "virtio-blk-pci,drive=system",
            ]
        }
        if let dataImage {
            if let snapshotPlan {
                arguments += [
                    "-drive", "file=\(snapshotPlan.overlayURL.path),if=none,id=data,format=qcow2",
                    "-device", "virtio-blk-pci,drive=data",
                ]
                if snapshotPlan.shouldResume {
                    arguments += ["-loadvm", snapshotPlan.name]
                }
            } else {
                arguments += [
                    "-drive", "file=\(dataImage.path),if=none,id=data,format=raw",
                    "-device", "virtio-blk-pci,drive=data",
                ]
            }
        }
        if settings.debugBoot == true {
            let evidence = documents.appendingPathComponent("fb-evidence.raw")
            if !FileManager.default.fileExists(atPath: evidence.path) {
                FileManager.default.createFile(atPath: evidence.path, contents: nil)
                if let handle = try? FileHandle(forWritingTo: evidence) {
                    try? handle.truncate(atOffset: 32 * 1024 * 1024)
                    try? handle.close()
                }
            }
            framebufferEvidenceURL = evidence
            arguments += [
                "-drive", "file=\(evidence.path),if=none,id=evidence,format=raw,cache=writethrough",
                "-device", "virtio-blk-pci,drive=evidence",
            ]
        } else {
            framebufferEvidenceURL = nil
        }
        if let cpu = settings.resolvedCPUModel ?? target.cpu {
            arguments += ["-cpu", cpu]
        }
        return arguments
    }

    private func run(arguments: [String], framework: String, bootMessage: String) {
        let generation = runGeneration
        guard let frameworks = Bundle.main.privateFrameworksURL else {
            log = "The app bundle has no Frameworks directory."
            return
        }
        let frameworkURL = frameworks.appendingPathComponent("\(framework).framework/\(framework)")
        guard FileManager.default.fileExists(atPath: frameworkURL.path) else {
            log = "QEMU is missing. Run scripts/fetch-utm-qemu.sh before building."
            return
        }
        guard let handle = dlopen(frameworkURL.path, RTLD_NOW | RTLD_LOCAL) else {
            log = "dlopen failed: \(String(cString: dlerror()))"
            return
        }
        guard let initSymbol = dlsym(handle, "qemu_init"),
              let loopSymbol = dlsym(handle, "qemu_main_loop"),
              let cleanupSymbol = dlsym(handle, "qemu_cleanup") else {
            log = "The QEMU framework does not export qemu_init/qemu_main_loop/qemu_cleanup."
            return
        }
        if let shutdownSymbol = dlsym(handle, "qemu_system_shutdown_request") {
            shutdown = unsafeBitCast(shutdownSymbol, to: (@convention(c) (Int32) -> Void).self)
        }

        typealias InitFunction = @convention(c) (Int32, UnsafePointer<UnsafePointer<CChar>?>?, UnsafePointer<UnsafePointer<CChar>?>?) -> Int32
        typealias VoidFunction = @convention(c) () -> Void
        let qemuInit = unsafeBitCast(initSymbol, to: InitFunction.self)
        let qemuMainLoop = unsafeBitCast(loopSymbol, to: VoidFunction.self)
        let qemuCleanup = unsafeBitCast(cleanupSymbol, to: VoidFunction.self)

        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let allocatedArguments: [UnsafeMutablePointer<CChar>] = arguments.compactMap { argument in
            argument.withCString { strdup($0) }
        }
        let environment = [
            "HOME=\(documents.path)",
            "TMPDIR=\(NSTemporaryDirectory())",
        ]
        let allocatedEnvironment: [UnsafeMutablePointer<CChar>] = environment.compactMap { entry in
            entry.withCString { strdup($0) }
        }

        var argv: [UnsafePointer<CChar>?] = allocatedArguments.map { UnsafePointer($0) }
        var envp: [UnsafePointer<CChar>?] = allocatedEnvironment.map { UnsafePointer($0) }
        argv.append(nil)
        envp.append(nil)

        vnc.onFrame = { [weak self] image in
            let uiImage = UIImage(cgImage: image)
            DispatchQueue.main.async {
                self?.acceptGuestFrame(uiImage, source: "VNC")
            }
        }
        vnc.onFrameReport = { [weak self] report in
            DispatchQueue.main.async {
                self?.recordFrameReport(report, source: "VNC")
            }
        }
        vnc.onSize = { [weak self] size in
            DispatchQueue.main.async { self?.guestSize = size }
        }
        vnc.onStatus = { [weak self] status in
            DispatchQueue.main.async { self?.vncStatus = status }
        }
        vnc.onDiagnostic = { [weak self] message in
            DispatchQueue.main.async { self?.diagnostic = message }
        }

        running = true
        frame = nil
        guestSize = CGSize(width: 640, height: 480)
        frameDirectory = documents
        commandLine = arguments.joined(separator: " ")
        bootPreamble = bootMessage
        bootLogHistory = serialHistory + "\n" + bootMessage
        log = bootLogHistory
        displayPhase = .waitingForGraphics
        displayDetail = "Waiting for the guest to start graphics..."
        displayDiagnostics = []
        displayStartedAt = Date()
        displaySession = DisplaySessionTracker(startedAt: displayStartedAt)
        displayState = .waitingForGuestGraphics
        displayFailure = nil
        lastValidFrameAt = nil
        bootStage = .qemuStarted
        phaseTracker = BootPhaseTracker(expectedPreloadedClasses: expectedPreloadedClasses)
        bootPhase = BootPhaseSnapshot(
            phase: .kernel,
            detail: "QEMU started (attempt \(max(1, bootAttempt))); waiting for the first serial byte."
        )
        if snapshotResumed {
            phaseTracker.update(serial: "sys.boot_completed=1", now: Date())
            bootPhase = phaseTracker.snapshot
            displayPhase = .androidUI
            displayDetail = "Resuming the saved home screen…"
            bootStage = .bootCompleted
        }
        firstSerialAt = snapshotResumed ? Date() : nil
        lastSerialOutputAt = nil
        userspaceReachedAt = nil
        heartbeat = nil
        hangDiagnosis = nil
        serialTail = ""
        stderrTail = ""
        serialFailureReported = false
        reportedHangFailure = nil
        lastHeartbeatAt = nil
        lastSerialText = ""
        initExecSeen = false
        if let entry = displaySession.begin() {
            appendDisplayDiagnostic(entry.message)
        }
        persistDisplaySession()
        vncStatus = "Waiting for QEMU VNC on 127.0.0.1:\(vncPort)…"

        let worker = Thread {
            let result = argv.withUnsafeBufferPointer { argvBuffer in
                envp.withUnsafeBufferPointer { envpBuffer in
                    qemuInit(Int32(arguments.count), argvBuffer.baseAddress, envpBuffer.baseAddress)
                }
            }
            if result == 0 {
                qemuMainLoop()
                qemuCleanup()
            }
            DispatchQueue.main.async {
                guard self.runGeneration == generation else { return }
                self.running = false
                self.timer?.invalidate()
                self.thread = nil
                self.qmpFallback?.cancel()
                self.qmpFallback = nil
                self.qmp?.disconnect()
                self.qmp = nil
                self.qmpActive = false
                self.vnc.disconnect()
                self.refreshLog()
                if result != 0 {
                    self.log += "\nqemu_init returned \(result).\n"
                    if let plan = self.snapshotPlan, plan.shouldResume, !self.coldRetryUsed {
                        self.coldRetryUsed = true
                        SnapshotPlanner.invalidate(plan)
                        self.snapshotPlan = nil
                        self.snapshotResumed = false
                        self.snapshotStatus = "Saved state could not be loaded; cold booting once."
                        if let prepared = self.lastPrepared, let rom = self.lastRomURL {
                            self.startPrepared(prepared, romURL: rom)
                        }
                    }
                }
            }
            allocatedArguments.forEach { free(UnsafeMutableRawPointer($0)) }
            allocatedEnvironment.forEach { free(UnsafeMutableRawPointer($0)) }
        }
        worker.name = framework
        worker.stackSize = 8 << 20
        thread = worker
        worker.start()

        vnc.connect(port: UInt32(vncPort))

        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.refreshLog()
        }

        qmpFallback?.cancel()
        let fallback = DispatchWorkItem { [weak self] in
            self?.startQMPDisplayIfNeeded()
        }
        qmpFallback = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: fallback)

        displayWatchdog?.invalidate()
        displayWatchdog = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.checkDisplayWatchdog()
        }
    }

    private func startQMPDisplayIfNeeded() {
        guard running, !qmpActive, let frameDirectory else { return }
        qmpActive = true
        let display = QMPDisplay(port: qmpPort, directory: frameDirectory)
        display.onFrame = { [weak self] image, size in
            let uiImage = UIImage(cgImage: image)
            DispatchQueue.main.async {
                self?.acceptGuestFrame(uiImage, source: "QMP")
                self?.guestSize = size
            }
        }
        display.onFrameReport = { [weak self] report in
            DispatchQueue.main.async {
                self?.recordFrameReport(report, source: "QMP")
            }
        }
        display.onDiagnostic = { [weak self] message in
            DispatchQueue.main.async {
                self?.diagnostic = message
                self?.appendDisplayDiagnostic(message)
            }
        }
        display.onEvent = { [weak self] event in
            guard let name = event["event"] as? String else { return }
            let request: GuestPowerRequest?
            switch name {
            case "RESET": request = .reboot
            case "SHUTDOWN": request = .poweroff
            case "WATCHDOG": request = .watchdog
            default: request = nil
            }
            if let request {
                DispatchQueue.main.async {
                    self?.handleGuestPower(request: request, reason: name)
                }
            }
        }
        qmp = display
        display.connect()
    }

    private func acceptGuestFrame(_ image: UIImage, source: String) {
        frame = image
        lastValidFrameAt = Date()
        frameWatchdog.markFrame(at: lastValidFrameAt ?? Date())
        graphicsDiagnosis = nil
        graphicsLadderStage = lastSettings.activeGraphicsStage
        advanceBootStage(.firstFrame)
        displayState = displaySession.snapshot.phase
        let elapsed = Int(Date().timeIntervalSince(displayStartedAt))
        let serial = (try? String(contentsOf: serialURL ?? URL(fileURLWithPath: "/dev/null"),
                                   encoding: .utf8)) ?? ""
        if serial.contains("sys.boot_completed=1") || serial.contains("Boot completed") {
            displayPhase = .androidUI
            displayDetail = "Android UI is drawing pixels (\(source), T+\(elapsed)s)."
        } else if serial.contains("init:") || serial.contains("Android") {
            displayPhase = .androidBooting
            displayDetail = "Android is booting and drawing pixels (\(source), T+\(elapsed)s)."
        } else {
            displayPhase = .kernelConsole
            displayDetail = "Guest framebuffer is active (\(source), T+\(elapsed)s)."
        }
    }

    private func recordFrameReport(_ report: DisplayFrameReport, source: String) {
        guard running else { return }
        if report.verdict == .kernelConsole {
            displayPhase = .kernelConsole
            displayDetail = "Kernel text console is visible; waiting for Android SurfaceFlinger."
            advanceBootStage(.kernelConsole)
        }
        if report.isUsable {
            graphicsDiagnosis = nil
            graphicsLadderStage = lastSettings.activeGraphicsStage
            displayDetail = "Real guest frame via \(source); graphics step \(lastSettings.activeGraphicsStage.rawValue) worked."
        }
        if let entry = displaySession.record(report, source: source) {
            appendDisplayDiagnostic(entry.message)
            displayState = displaySession.snapshot.phase
            persistDisplaySession()
        }
    }

    private func appendDisplayDiagnostic(_ message: String) {
        displayDiagnostics.append("\(Int(Date().timeIntervalSince(displayStartedAt)))s \(message)")
        if displayDiagnostics.count > 40 {
            displayDiagnostics.removeFirst(displayDiagnostics.count - 40)
        }
    }

    private func persistDisplaySession() {
        guard let frameDirectory else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(displaySession.snapshot) else { return }
        try? data.write(to: frameDirectory.appendingPathComponent("display-session.json"))
    }

    private func checkDisplayWatchdog() {
        guard running, !serialFailureReported else { return }
        if let stall = frameWatchdog.stalledDiagnostic(now: Date()) {
            appendDisplayDiagnostic(stall)
            log += "\n\(stall)"
        }
        guard frame == nil else { return }
        let elapsed = Date().timeIntervalSince(displayStartedAt)

        // A ROM whose replacement kernel never writes one serial byte is not
        // going to boot. Fail at 60s instead of waiting the full graphics
        // watchdog, and say exactly which stage was never reached.
        if firstSerialAt == nil {
            guard elapsed >= firstSerialTimeoutSeconds else { return }
            let diagnosis = BootFailureAnalyzer.analyze(
                serial: "", stderr: stderrTail, stage: "FIRST_SERIAL_BYTE",
                elapsed: elapsed, frameVerdict: displaySession.snapshot.lastVerdict,
                ladderStage: lastSettings.activeGraphicsStage.rawValue,
                previousAttempts: graphicsLadderAttempts
            )
            if scheduleGraphicsLadderRetry(diagnosis) { return }
            serialFailureReported = true
            bootStage = .failed
            displayFailure = DisplayFailureDiagnosis(
                reason: .guestNoScanout,
                explanation: diagnosis.detail,
                fallback: "Check that the bundled kernel and QEMU machine profile match the ROM architecture."
            )
            recordGraphicsFailure(stage: "FIRST_SERIAL_BYTE", serial: "", elapsed: elapsed)
            qmp?.disconnect()
            qmpActive = false
            shutdown?(2)
            return
        }

        let liveness = BootLiveness(
            firstSerialAt: firstSerialAt,
            lastSerialAt: lastSerialOutputAt,
            userspaceReached: userspaceReachedAt != nil,
            initExec: initExecSeen,
            heartbeat: heartbeat,
            lastHeartbeatAt: lastHeartbeatAt
        )
        if let hang = BootHangDetector.classify(liveness: liveness, timeouts: bootTimeouts,
                                                jitAvailable: accelReport.jitAvailable) {
            hangDiagnosis = hang
            if reportedHangFailure != hang.failure {
                reportedHangFailure = hang.failure
                appendDisplayDiagnostic("BOOT_DIAGNOSIS \(hang.failure.rawValue): \(hang.explanation)")
            }
            if let hint = hang.hint { displayDetail = "\(hang.explanation) \(hint)" }
            else { displayDetail = hang.explanation }
            switch hang.failure {
            case .kernelUserspaceHang:
                serialFailureReported = true
                bootStage = .failed
                let diagnosis = DisplayFailureDiagnosis(
                    reason: .guestNoScanout,
                    explanation: hang.explanation,
                    fallback: "Capture the last serial lines and check the AEMU markers."
                )
                displayFailure = diagnosis
                displayPhase = .failed
                if let entry = displaySession.fail(reason: "BOOT_HANG: \(hang.explanation)") {
                    appendDisplayDiagnostic(entry.message)
                }
                persistDisplaySession()
                qmp?.disconnect()
                qmpActive = false
                shutdown?(2)
                return
            case .initRunningServicesFailed, .waitingForSurfaceFlinger:
                displayPhase = .androidBooting
            default:
                break
            }
        }

        guard elapsed >= displayTimeoutSeconds else { return }
        if let lastHeartbeatAt,
           Date().timeIntervalSince(lastHeartbeatAt) < max(bootTimeouts.heartbeatSeconds * 3, 15) {
            displayPhase = .androidBooting
            displayDetail = "Guest heartbeat is alive; still booting. \(bootPhase.phase.title): \(bootPhase.detail)"
            return
        }
        let serial = (try? String(contentsOf: serialURL ?? URL(fileURLWithPath: "/dev/null"),
                                  encoding: .utf8)) ?? ""
        let classified = BootFailureAnalyzer.analyze(
            serial: serial, stderr: stderrTail, stage: bootStage.rawValue,
            elapsed: elapsed, frameVerdict: displaySession.snapshot.lastVerdict,
            ladderStage: lastSettings.activeGraphicsStage.rawValue,
            previousAttempts: graphicsLadderAttempts
        )
        if scheduleGraphicsLadderRetry(classified) { return }
        let diagnosis = DisplayFailureDiagnosis(
            reason: .guestNoScanout,
            explanation: classified.detail,
            fallback: "Graphics ladder exhausted at \(lastSettings.activeGraphicsStage.rawValue)."
        )
        recordGraphicsFailure(stage: bootStage.rawValue, serial: serial, elapsed: elapsed)
        displayFailure = diagnosis
        qmp?.disconnect()
        qmpActive = false
    }

    private func advanceBootStage(_ stage: BootStage) {
        guard stage.rank > bootStage.rank else { return }
        bootStage = stage
        appendDisplayDiagnostic("BOOT_STAGE \(stage.rawValue)")
    }

    private func capturePreviousBootLog() {
        guard let serialURL,
              let text = try? String(contentsOf: serialURL, encoding: .utf8),
              !text.isEmpty else { return }
        serialHistory += "\n===== previous boot \(max(1, bootAttempt - 1)) =====\n" + text
        bootLogHistory = serialHistory
    }

    /// Moves to the next graphics step, preserving all evidence. Returns false
    /// when the ladder is exhausted so the caller can publish the classified
    /// unsupported/timeout diagnosis instead of a generic message.
    @discardableResult
    private func scheduleGraphicsLadderRetry(_ diagnosis: BootFailureDiagnosis) -> Bool {
        guard !graphicsRetryScheduled,
              lastSettings.autoFallback != false,
              let rom = lastRomURL, let format = lastFormat else { return false }
        if isZygoteCause(diagnosis.cause), scheduleZygoteLadderRetry(diagnosis) {
            return true
        }
        graphicsRetryScheduled = true
        let current = lastSettings.activeGraphicsStage
        guard let next = GraphicsBringupLadder().next(after: current) else { return false }
        graphicsLadderAttempts.append(GraphicsBringupAttempt(
            stage: current, result: "failed", cause: diagnosis.cause.rawValue,
            detail: diagnosis.detail
        ))
        graphicsDiagnosis = diagnosis
        let settings = lastSettings.applying(next)
        let message = "\(diagnosis.title). Retrying with graphics step \(next.title)."
        bootDiagnosis = BootDiagnosis(title: "Graphics bring-up: \(next.title)", detail: message)
        displayDetail = message
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self else { return }
            self.finishStop()
            self.lastSettings = settings
            self.start(romURL: rom, format: format, settings: settings)
            self.graphicsRetryScheduled = false
        }
        return true
    }

    private func isZygoteCause(_ cause: BootFailureCause) -> Bool {
        [.zygoteDied, .zygoteSegv, .zygoteAbort, .zygoteExit, .zygoteExecFailure,
         .zygoteDalvikHeap, .zygoteDexoptFailure, .zygoteBinderFailure, .zygoteOom].contains(cause)
    }

    /// A zygote failure is retried through its own ordered ladder before the
    /// graphics ladder. Each attempt changes one data-driven property or data
    /// directory, never a per-ROM patch.
    @discardableResult
    private func scheduleZygoteLadderRetry(_ diagnosis: BootFailureDiagnosis) -> Bool {
        guard !zygoteRetryScheduled,
              lastSettings.autoFallback != false,
              let rom = lastRomURL, let format = lastFormat else { return false }
        let current = lastSettings.activeZygoteStage
        guard let next = ZygoteRecoveryLadder().next(after: current) else { return false }
        zygoteRetryScheduled = true
        zygoteLadderAttempts.append(ZygoteRecoveryAttempt(
            stage: current, result: "failed", cause: diagnosis.cause.rawValue,
            detail: diagnosis.detail
        ))
        graphicsDiagnosis = diagnosis
        let settings = lastSettings.applying(next)
        let message = "\(diagnosis.title). Retrying with zygote step \(next.title)."
        bootDiagnosis = BootDiagnosis(title: "Zygote recovery: \(next.title)", detail: message)
        displayDetail = message
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self else { return }
            self.finishStop()
            self.lastSettings = settings
            self.start(romURL: rom, format: format, settings: settings)
            self.zygoteRetryScheduled = false
        }
        return true
    }

    private func recordGraphicsFailure(stage: String, serial: String, elapsed: TimeInterval) {
        let diagnosis = BootFailureAnalyzer.analyze(
            serial: serial,
            stderr: stderrTail,
            stage: stage,
            elapsed: elapsed,
            frameVerdict: displaySession.snapshot.lastVerdict,
            ladderStage: lastSettings.activeGraphicsStage.rawValue,
            previousAttempts: graphicsLadderAttempts
        )
        graphicsDiagnosis = diagnosis
        bootDiagnosis = BootDiagnosis(title: diagnosis.title, detail: diagnosis.detail)
        displayDetail = "\(diagnosis.title): \(diagnosis.detail)"
        if let entry = displaySession.fail(reason: "\(diagnosis.cause.rawValue): \(diagnosis.detail)") {
            appendDisplayDiagnostic(entry.message)
        }
        displayState = .graphicsFailed
        displayPhase = .failed
        persistDisplaySession()
    }

    private func scheduleFallbackRetry(_ loop: NativeServiceCrashLoop) {
        guard !fallbackRetryScheduled,
              lastSettings.autoFallback != false,
              let rom = lastRomURL, let format = lastFormat else { return }
        let current = lastSettings.activeFallbackStage
        guard let next = BootFallbackLadder().next(after: current) else { return }
        fallbackRetryScheduled = true
        let settings = lastSettings.applying(next)
        bootDiagnosis = BootDiagnosis(
            title: "Native services SIGSEGV — retrying",
            detail: "\(loop.summary). Next compatibility stage: \(next.title)."
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self else { return }
            self.finishStop()
            self.lastSettings = settings
            self.fallbackRetryScheduled = false
            self.start(romURL: rom, format: format, settings: settings)
        }
    }

    private func tail(_ text: String, lines: Int) -> String {
        let all = text.split(separator: "\n", omittingEmptySubsequences: false)
        return all.suffix(lines).joined(separator: "\n")
    }

    private func refreshLog() {
        guard let serialURL else { return }
        let rawSerial = (try? String(contentsOf: serialURL, encoding: .utf8)) ?? ""
        let serial = BootLogDeduplicator.deduplicate(rawSerial)
        let errors = errorURL.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        serialTail = tail(serial, lines: 50)
        stderrTail = tail(errors, lines: 50)
        bootLogHistory = serialHistory + "\n" + bootPreamble + serial

        if rawSerial != lastSerialText {
            lastSerialText = rawSerial
            lastSerialOutputAt = Date()
        }

        if !serial.isEmpty {
            if firstSerialAt == nil {
                firstSerialAt = Date()
                lastSerialOutputAt = Date()
                advanceBootStage(.firstSerialByte)
            }
            if serial.contains("aemu-init: stage=userspace") || serial.contains("aemu-init: stage=system-mounted") {
                advanceBootStage(.kernelUserspace)
            }
            if serial.contains("aemu-init: stage=fb0-present") || serial.contains("fb0:") || serial.contains("virtio_gpu") {
                advanceBootStage(.framebuffer)
            }
            if BootMarkerParser.hasUserspaceReached(serial) {
                if userspaceReachedAt == nil { userspaceReachedAt = Date() }
                advanceBootStage(.userspaceReached)
            }
            if BootMarkerParser.hasInitExec(serial) {
                initExecSeen = true
                advanceBootStage(.initExec)
            }
            if let parsed = BootMarkerParser.latestHeartbeat(in: serial) {
                if heartbeat?.uptimeSeconds != parsed.uptimeSeconds {
                    lastHeartbeatAt = Date()
                }
                heartbeat = parsed
                advanceBootStage(.heartbeat)
            }
            if serial.contains("aemu-init: stage=exec-userspace") || serial.contains("init: init first stage started") || serial.contains("init: starting service") {
                advanceBootStage(.initStarted)
            }
            if serial.contains("sys.boot_completed=1") || serial.contains("Boot completed") || serial.contains("init: starting service 'bootanim'") {
                frameWatchdog.markBootCompleted(at: Date())
                advanceBootStage(.bootCompleted)
                displayPhase = .androidUI
            }
        }

        if let loop = BootCrashLoopClassifier.classify(serial: serial) {
            if loop != crashLoop {
                crashLoop = loop
                graphicsDiagnosis = BootFailureAnalyzer.analyze(
                    serial: serial, stderr: stderrTail, stage: bootStage.rawValue,
                    elapsed: Date().timeIntervalSince(displayStartedAt),
                    frameVerdict: displaySession.snapshot.lastVerdict,
                    ladderStage: lastSettings.activeGraphicsStage.rawValue,
                    previousAttempts: graphicsLadderAttempts
                )
                bootDiagnosis = BootDiagnosis(
                    title: graphicsDiagnosis?.title ?? "Native services are restarting",
                    detail: "\(loop.summary). The property area and legacy ABI are the first checks; the compatibility ladder will retry automatically."
                )
                advanceBootStage(.initStarted)
                displayPhase = .failed
                displayDetail = bootDiagnosis?.detail ?? loop.summary
            }
            if running {
                if let diagnosis = graphicsDiagnosis,
                   ([.nativeServicesSegfault, .graphicsInitFailure, .surfaceFlingerDied] + [
                       .zygoteDied, .zygoteSegv, .zygoteAbort, .zygoteExit, .zygoteExecFailure,
                       .zygoteDalvikHeap, .zygoteDexoptFailure, .zygoteBinderFailure, .zygoteOom
                   ]).contains(diagnosis.cause),
                   scheduleGraphicsLadderRetry(diagnosis) {
                    return
                }
                scheduleFallbackRetry(loop)
            }
        }

        if let diagnosis = BootFailureClassifier.classify(serial: serial) {
            if diagnosis != bootDiagnosis { bootDiagnosis = diagnosis }
            if let power = diagnosis.power, powerDiagnosis == nil {
                handleGuestPower(request: power.request, reason: power.reason)
            }
        }

        if !serial.isEmpty {
            bootPhase = phaseTracker.update(serial: serial, heartbeat: heartbeat)
        }
        if bootPhase.phase == .launcher {
            displayPhase = .androidUI
            displayDetail = "Launcher reached. \(bootPhase.detail)"
            if snapshotSettings.saveStateOnStop, !didAutoSaveSnapshot, snapshotPlan != nil {
                didAutoSaveSnapshot = true
                saveSnapshotNow(automatic: true)
            }
        } else if bootPhase.phase == .zygotePreload, let progress = bootPhase.progress {
            displayDetail = "Zygote preload \(Int(progress * 100))% (\(bootPhase.preloadedClasses)/\(bootPhase.expectedPreloadedClasses) classes)"
        }

        var text = bootLogHistory
        if !errors.isEmpty {
            text += "\n--- QEMU stderr ---\n" + errors
        }
        if !text.isEmpty, text != log {
            log = text
        }
    }
}
