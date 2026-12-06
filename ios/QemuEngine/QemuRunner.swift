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
    private var frameDirectory: URL?
    private var shutdown: (@convention(c) (Int32) -> Void)?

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
        machine: "virt",
        console: "ttyAMA0",
        cpu: "max",
        usesVirtioGPU: true
    )

    /// AArch64 QEMU also carries the 32-bit ARM CPUs; `virt` boots an
    /// ARMv7 zImage with `-cpu cortex-a15` (aarch64=off).
    private static let armTarget = QemuTarget(
        binary: "qemu-system-aarch64",
        framework: "qemu-aarch64-softmmu",
        machine: "virt",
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
        guard let kernel = Bundle.main.url(forResource: "vmlinuz", withExtension: nil),
              let initrd = Bundle.main.url(forResource: "initramfs", withExtension: nil) else {
            log = "vmlinuz or initramfs is missing from the probe bundle."
            return
        }
        guard let arguments = baseArguments(target: Self.x86Target, memory: "512", settings: RomSettings()) else { return }
        run(
            arguments: arguments + [
                "-kernel", kernel.path,
                "-initrd", initrd.path,
                "-append", "console=tty0 console=ttyS0 panic=-1",
            ],
            framework: Self.x86Target.framework,
            bootMessage: "Booting the probe kernel…\n"
        )
    }

    /// Main app entry point: Android-x86 ISO or a CWM/TWRP ZIP with boot.img.
    func start(romURL: URL, format: FirmwareFormat, settings: RomSettings = RomSettings()) {
        guard !running else { return }
        switch format {
        case .androidX86ISO:
            guard let arguments = baseArguments(target: Self.x86Target, memory: "2048", settings: settings) else { return }
            run(
                arguments: arguments + ["-cdrom", romURL.path, "-boot", "d"],
                framework: Self.x86Target.framework,
                bootMessage: "Booting \(romURL.lastPathComponent)…\n"
            )
        case .recoveryZip:
            prepareRecoveryZip(romURL, settings: settings)
        default:
            log = "This build boots Android-x86 ISO and CWM/TWRP ZIP images. \(format.displayName) support is not wired to the engine yet."
            vncStatus = "ISO and recovery ZIP only"
        }
    }

    private func prepareRecoveryZip(_ romURL: URL, settings: RomSettings) {
        log = "Reading \(romURL.lastPathComponent)…\n"
        vncStatus = "Preparing recovery ZIP"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            do {
                let directory = FileManager.default.temporaryDirectory
                    .appendingPathComponent("recovery-\(UUID().uuidString)", isDirectory: true)
                let boot = try RecoveryZip.prepare(zipURL: romURL, outputDirectory: directory) { [weak self] phase in
                    DispatchQueue.main.async {
                        self?.log = "\(phase)\n"
                    }
                }
                DispatchQueue.main.async {
                    self.startRecovery(boot, romURL: romURL, settings: settings)
                }
            } catch {
                DispatchQueue.main.async {
                    self.log = "Recovery ZIP: \(error.localizedDescription)\n"
                    self.vncStatus = "Cannot boot ZIP"
                }
            }
        }
    }

    private func startRecovery(_ boot: RecoveryZipBoot, romURL: URL, settings: RomSettings) {
        guard !running else { return }
        guard let target = Self.target(for: boot.architecture) else {
            log = "The kernel architecture \(boot.architecture.displayName) is not available in the shipped QEMU frameworks.\n"
            vncStatus = "Unsupported kernel"
            return
        }
        guard let arguments = baseArguments(target: target, memory: "1536", settings: settings) else { return }
        var append = boot.commandLine
        if !append.contains("console=tty0") {
            append += (append.isEmpty ? "" : " ") + "console=tty0"
        }
        if !append.contains("console=\(target.console)") {
            append += (append.isEmpty ? "" : " ") + "console=\(target.console)"
        }
        run(
            arguments: arguments + [
                "-kernel", boot.kernelURL.path,
                "-initrd", boot.ramdiskURL.path,
                "-append", append,
            ],
            framework: target.framework,
            bootMessage: "Booting \(romURL.lastPathComponent) (\(boot.architecture.displayName), \(boot.systemFileCount) system files)…\n"
        )
    }

    func stop() {
        qmpFallback?.cancel()
        qmpFallback = nil
        displayWatchdog?.invalidate()
        displayWatchdog = nil
        qmp?.disconnect()
        qmp = nil
        qmpActive = false
        shutdown?(2)
        vnc.disconnect()
        displayPhase = .starting
        displayDetail = "Stopped."
        lastValidFrameAt = nil
    }

    func sendPointer(x: Int, y: Int, buttons: UInt8) {
        if qmpActive {
            qmp?.sendPointer(x: x, y: y, buttons: buttons)
        } else {
            vnc.sendPointer(x: x, y: y, buttons: buttons)
        }
    }

    private func baseArguments(target: QemuTarget, memory: String, settings: RomSettings) -> [String]? {
        guard let resources = Bundle.main.resourceURL else {
            log = "The app bundle has no resources directory."
            return nil
        }
        let bios = resources.appendingPathComponent("qemu", isDirectory: true)
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let serial = documents.appendingPathComponent("serial.log")
        let errors = documents.appendingPathComponent("qemu-stderr.log")
        try? FileManager.default.removeItem(at: serial)
        try? FileManager.default.removeItem(at: errors)
        serialURL = serial
        errorURL = errors
        errors.path.withCString { path in
            _ = freopen(path, "w", stderr)
        }

        qmpPort = UInt16.random(in: UInt16(20_000)...UInt16(30_000))
        vncPort = UInt16.random(in: UInt16(5_901)...UInt16(5_999))
        let vncDisplay = vncPort - 5_900
        let ram = settings.ramMB > 0 ? "\(settings.ramMB)" : memory
        var arguments = [
            target.binary,
            "-machine", target.machine,
            "-accel", "tcg,thread=single,tb-size=128",
            "-smp", "\(max(1, settings.cpuCores))",
            "-m", ram,
            "-nodefaults",
            "-display", "none",
            "-vnc", "127.0.0.1:\(vncDisplay)",
            "-qmp", "tcp:127.0.0.1:\(qmpPort),server=on,wait=off",
            "-serial", "file:\(serial.path)",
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
        if let cpu = target.cpu {
            arguments += ["-cpu", cpu]
        }
        return arguments
    }

    private func run(arguments: [String], framework: String, bootMessage: String) {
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
        log = bootMessage
        displayPhase = .waitingForGraphics
        displayDetail = "QEMU started; waiting for a real guest scanout…"
        displayDiagnostics = []
        displayStartedAt = Date()
        lastValidFrameAt = nil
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
        qmp = display
        display.connect()
    }

    private func acceptGuestFrame(_ image: UIImage, source: String) {
        frame = image
        lastValidFrameAt = Date()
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
        if !report.isUsable {
            appendDisplayDiagnostic("\(source) rejected \(report.verdict.rawValue): \(report.reason)")
        }
    }

    private func appendDisplayDiagnostic(_ message: String) {
        displayDiagnostics.append("\(Int(Date().timeIntervalSince(displayStartedAt)))s \(message)")
        if displayDiagnostics.count > 40 {
            displayDiagnostics.removeFirst(displayDiagnostics.count - 40)
        }
    }

    private func checkDisplayWatchdog() {
        guard running, frame == nil else { return }
        let elapsed = Int(Date().timeIntervalSince(displayStartedAt))
        let serial = (try? String(contentsOf: serialURL ?? URL(fileURLWithPath: "/dev/null"),
                                  encoding: .utf8)) ?? ""
        let lastLine = serial.split(separator: "\n").last.map(String.init) ?? ""

        // TCG on iOS can take several minutes to reach Android's first
        // framebuffer. Keep waiting while the serial console is moving; an
        // early "failed" state made a healthy boot look broken.
        if elapsed == 10 {
            displayPhase = .waitingForGraphics
            displayDetail = "Waiting for the guest to initialize a scanout (T+10s). QMP is enumerating display devices."
            appendDisplayDiagnostic("watchdog T+10s: no valid frame yet")
        } else if elapsed == 30 {
            displayPhase = .waitingForGraphics
            displayDetail = serial.contains("Linux version")
                ? "Kernel is running; waiting for the first guest framebuffer (T+30s)."
                : "Waiting for BIOS/kernel output (T+30s)."
            appendDisplayDiagnostic("watchdog T+30s: \(lastLine.isEmpty ? "no serial output" : lastLine)")
        } else if elapsed >= 300, displayPhase != .failed {
            displayPhase = .failed
            displayDetail = "No guest framebuffer after 5 minutes. Open Diagnostics and share serial.log/qemu-stderr.log."
            appendDisplayDiagnostic("watchdog T+300s: no valid frame")
        }
    }

    private func refreshLog() {
        guard let serialURL else { return }
        let serial = (try? String(contentsOf: serialURL, encoding: .utf8)) ?? ""
        let errors = errorURL.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""

        var text = serial
        if !errors.isEmpty {
            text += "\n--- QEMU stderr ---\n" + errors
        }
        if !text.isEmpty, text != log {
            log = text
        }
    }
}
