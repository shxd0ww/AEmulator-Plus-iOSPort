import Darwin
import Foundation
import UIKit

/// Loads the JIT-less QEMU system framework and runs one kernel with VNC as
/// the display. This is the same entry-point contract UTM uses on iOS:
/// dlopen, qemu_init, qemu_main_loop, qemu_cleanup.
final class QemuRunner: ObservableObject {
    @Published private(set) var log = "Idle."
    @Published private(set) var running = false
    @Published private(set) var frame: UIImage?
    @Published private(set) var guestSize = CGSize(width: 640, height: 480)
    @Published private(set) var vncStatus = ""

    private var thread: Thread?
    private var timer: Timer?
    private var serialURL: URL?
    private var errorURL: URL?
    private let vnc = VNCClient()

    func start() {
        guard !running else { return }

        guard let frameworks = Bundle.main.privateFrameworksURL else {
            log = "The app bundle has no Frameworks directory."
            return
        }
        let framework = frameworks.appendingPathComponent("qemu-x86_64-softmmu.framework/qemu-x86_64-softmmu")
        guard FileManager.default.fileExists(atPath: framework.path) else {
            log = "QEMU is missing. Run scripts/fetch-utm-qemu.sh before building."
            return
        }
        guard let handle = dlopen(framework.path, RTLD_NOW | RTLD_LOCAL) else {
            log = "dlopen failed: \(String(cString: dlerror()))"
            return
        }
        guard let initSymbol = dlsym(handle, "qemu_init"),
              let loopSymbol = dlsym(handle, "qemu_main_loop"),
              let cleanupSymbol = dlsym(handle, "qemu_cleanup") else {
            log = "The QEMU framework does not export qemu_init/qemu_main_loop/qemu_cleanup."
            return
        }

        typealias InitFunction = @convention(c) (Int32, UnsafePointer<UnsafePointer<CChar>?>?, UnsafePointer<UnsafePointer<CChar>?>?) -> Int32
        typealias VoidFunction = @convention(c) () -> Void
        let qemuInit = unsafeBitCast(initSymbol, to: InitFunction.self)
        let qemuMainLoop = unsafeBitCast(loopSymbol, to: VoidFunction.self)
        let qemuCleanup = unsafeBitCast(cleanupSymbol, to: VoidFunction.self)

        guard let kernel = Bundle.main.url(forResource: "vmlinuz", withExtension: nil),
              let initrd = Bundle.main.url(forResource: "initramfs", withExtension: nil),
              let resources = Bundle.main.resourceURL else {
            log = "vmlinuz, initramfs, or the bundle resources are missing."
            return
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

        let arguments = [
            "qemu-system-x86_64",
            "-machine", "pc",
            "-accel", "tcg,thread=single,tb-size=128",
            "-m", "512",
            "-nodefaults",
            "-vga", "std",
            "-vnc", "127.0.0.1:0",
            "-serial", "file:\(serial.path)",
            "-monitor", "none",
            "-no-reboot",
            "-L", bios.path,
            "-kernel", kernel.path,
            "-initrd", initrd.path,
            "-append", "console=tty0 console=ttyS0 panic=-1",
        ]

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
            DispatchQueue.main.async { self?.frame = uiImage }
        }
        vnc.onSize = { [weak self] size in
            DispatchQueue.main.async { self?.guestSize = size }
        }
        vnc.onStatus = { [weak self] status in
            DispatchQueue.main.async { self?.vncStatus = status }
        }

        running = true
        log = "Booting the probe kernel…\n"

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
                self.vnc.disconnect()
                self.refreshLog()
                if result != 0 {
                    self.log += "\nqemu_init returned \(result).\n"
                }
            }
            allocatedArguments.forEach { free(UnsafeMutableRawPointer($0)) }
            allocatedEnvironment.forEach { free(UnsafeMutableRawPointer($0)) }
        }
        worker.name = "qemu-system-x86_64"
        worker.stackSize = 8 << 20
        thread = worker
        worker.start()

        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.refreshLog()
        }

        vnc.connect()
    }

    func sendPointer(x: Int, y: Int, buttons: UInt8) {
        vnc.sendPointer(x: x, y: y, buttons: buttons)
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
