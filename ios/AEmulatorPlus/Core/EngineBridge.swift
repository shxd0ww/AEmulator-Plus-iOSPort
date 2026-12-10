// Swift wrapper over the C engine: framebuffer, input, audio, binder and statistics.
import Foundation
import CoreGraphics
#if canImport(MetalKit)
import MetalKit
#endif
import UIKit

final class EngineBridge: ObservableObject {
    @Published var frame: CGImage? = nil
    @Published var hasScanout = false
    @Published var status: String = ""
    @Published var booted = false
    @Published var failed = false
    @Published var fps: Double = 0
    @Published var instructions: UInt64 = 0
    @Published var uptime: TimeInterval = 0

    private var vm: OpaquePointer?
    private var timer: Timer?
    private var lastImage: CGImage?
    private var lastGeneration: UInt64 = 0
    private var started = Date()

    private(set) var width: Int
    private(set) var height: Int
    let image: GuestImage
    private var audio: AudioOutput?
    private var audioScratch = [Int16]()

    init(image: GuestImage, width: Int, height: Int) {
        self.image = image
        self.width = width
        self.height = height
    }

    deinit {
        timer?.invalidate()
        if let vm {
            aemu_vm_stop(vm)
            aemu_vm_destroy(vm)
        }
    }

    func start() -> String? {
        guard vm == nil else { return nil }
        let directory = image.dir
        let settings = image.settings
        var config = AemuConfig()
        config.width = Int32(width)
        config.height = Int32(height)
        config.dpi = Int32(settings.density)
        config.ram_mb = Int32(settings.ramMb)
        config.api_level = Int32(image.api)
        config.gpu = settings.gpu ? 1 : 0
        config.jit = settings.jit ? 1 : 0
        config.cores = 4
        config.fb_hz = Int32(settings.fbHz)
        config.stage_timeout_ms = 120000

        var error = [CChar](repeating: 0, count: 256)
        let system = (directory as NSString).appendingPathComponent("system.img")
        let data = (directory as NSString).appendingPathComponent("data.img")
        let cache = (directory as NSString).appendingPathComponent("cache.img")
        let kernel = (directory as NSString).appendingPathComponent("kernel")
        let ramdisk = (directory as NSString).appendingPathComponent("ramdisk")
        let dtb = (directory as NSString).appendingPathComponent("dtb")
        let cacheDir = (directory as NSString).appendingPathComponent("bootcache")
        let generic = (directory as NSString).appendingPathComponent("generic-kernel.img")
        let patched = (directory as NSString).appendingPathComponent("patched-system.img")
        let hasGeneric = FileManager.default.fileExists(atPath: generic)
        let hasPatched = FileManager.default.fileExists(atPath: patched)
        let created: OpaquePointer? = "console=ttyAMA0 androidboot.hardware=aemu".withCString { cmdlinePtr in
        system.withCString { systemPtr in
            data.withCString { dataPtr in
                cache.withCString { cachePtr in
                    kernel.withCString { kernelPtr in
                        ramdisk.withCString { ramdiskPtr in
                            dtb.withCString { dtbPtr in
                            cacheDir.withCString { cachePtr2 in
                            generic.withCString { genericPtr in
                            patched.withCString { patchedPtr in
                                config.system_path = systemPtr
                                config.data_path = dataPtr
                                config.cache_path = cachePtr
                                config.kernel_path = kernelPtr
                                config.ramdisk_path = ramdiskPtr
                                config.dtb_path = dtbPtr
                                config.cmdline = cmdlinePtr
                                config.cache_dir = cachePtr2
                                if hasGeneric { config.generic_kernel_path = genericPtr }
                                if hasPatched { config.patched_system_path = patchedPtr }
                                return error.withUnsafeMutableBufferPointer { buffer in
                                    aemu_vm_create(&config, buffer.baseAddress, buffer.count)
                                }
                            }
                            }
                            }
                            }
                        }
                    }
                }
            }
        }
        }
        guard let created else {
            return String(cString: error)
        }
        vm = created
        started = Date()
        if aemu_vm_start(created) != 0 {
            aemu_vm_destroy(created)
            vm = nil
            return "engine thread failed to start"
        }
        audio = AudioOutput(bridge: self)
        audio?.start()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            self?.poll()
        }
        if let timer { RunLoop.main.add(timer, forMode: .common) }
        return nil
    }

    private func poll() {
        guard let vm else { return }
        var stats = AemuStats()
        aemu_vm_stats(vm, &stats)
        status = withUnsafePointer(to: &stats.status) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: 160) { String(cString: $0) }
        }
        booted = stats.booted != 0
        failed = stats.failed != 0
        fps = stats.fps
        instructions = stats.instructions
        uptime = Date().timeIntervalSince(started)

        var w: Int32 = 0
        var h: Int32 = 0
        var generation: UInt64 = 0
        if let pixels = aemu_vm_gpu_frame(vm, &w, &h, &generation), w > 0, h > 0 {
            hasScanout = true
            // The Metal view reads the scanout directly; the CGImage is only for screenshots.
            if !EngineBridge.metalAvailable, generation != lastGeneration || lastImage == nil {
                lastGeneration = generation
                lastImage = EngineBridge.makeImage(pixels, Int(w), Int(h))
                frame = lastImage
            }
        }
    }

    static var metalAvailable: Bool {
        #if canImport(MetalKit)
        return MTLCreateSystemDefaultDevice() != nil
        #else
        return false
        #endif
    }

    func captureImage() -> CGImage? {
        guard let pixels = gpuPixels(), let size = gpuSize() else { return nil }
        return EngineBridge.makeImage(pixels, size.width, size.height)
    }

    static func makeImage(_ pixels: UnsafePointer<UInt32>, _ width: Int, _ height: Int) -> CGImage? {
        let count = width * height * 4
        let data = Data(bytes: pixels, count: count)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue)
            .union(.byteOrder32Little)
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: info, provider: provider, decode: nil,
                       shouldInterpolate: false, intent: .defaultIntent)
    }

    func stop() {
        audio?.stop()
        audio = nil
        guard let vm else { return }
        aemu_vm_stop(vm)
        timer?.invalidate()
        timer = nil
    }

    // MARK: - GPU scanout (Metal path)

    func gpuSize() -> (width: Int, height: Int)? {
        guard let vm else { return nil }
        var w: Int32 = 0
        var h: Int32 = 0
        var generation: UInt64 = 0
        guard let pixels = aemu_vm_gpu_frame(vm, &w, &h, &generation), w > 0, h > 0 else { return nil }
        _ = pixels
        return (Int(w), Int(h))
    }

    func gpuPixels() -> UnsafePointer<UInt32>? {
        guard let vm else { return nil }
        var w: Int32 = 0
        var h: Int32 = 0
        var generation: UInt64 = 0
        return aemu_vm_gpu_frame(vm, &w, &h, &generation)
    }

    // MARK: - audio

    func audioSampleRate() -> Int {
        guard let vm else { return 48000 }
        return Int(aemu_vm_audio_rate(vm))
    }

    func readAudio(into samples: UnsafeMutablePointer<Float>, frames: Int) {
        guard let vm, frames > 0 else {
            if frames > 0 { samples.update(repeating: 0, count: frames * 2) }
            return
        }
        if audioScratch.count < frames * 2 { audioScratch = [Int16](repeating: 0, count: frames * 2) }
        let read = audioScratch.withUnsafeMutableBufferPointer { buffer -> Int in
            Int(aemu_vm_audio_read(vm, buffer.baseAddress, Int32(frames)))
        }
        for index in 0..<(frames * 2) {
            samples[index] = index < read * 2 ? Float(audioScratch[index]) / 32768.0 : 0
        }
    }

    func setPaused(_ paused: Bool) {
        guard let vm else { return }
        aemu_vm_pause(vm, paused ? 1 : 0)
    }

    func touch(action: Int, x: Int, y: Int, pointer: Int = 0) {
        guard let vm else { return }
        aemu_vm_touch(vm, Int32(action), Int32(x), Int32(y), Int32(pointer))
    }

    func key(_ code: Int, down: Bool) {
        guard let vm else { return }
        aemu_vm_key(vm, Int32(code), down ? 1 : 0)
    }

    func volume(up: Bool) {
        guard let vm else { return }
        aemu_vm_volume(vm, up ? 1 : 0)
    }

    func power(longPress: Bool) {
        guard let vm else { return }
        aemu_vm_power(vm, longPress ? 1 : 0)
    }

    func rotate(_ degrees: Int) {
        guard let vm else { return }
        aemu_vm_rotate(vm, Int32(degrees))
    }

    func log() -> String {
        guard let vm else { return "" }
        var buffer = [CChar](repeating: 0, count: 65536)
        _ = aemu_vm_log(vm, &buffer, buffer.count)
        return String(cString: buffer)
    }

    func clearLog() {
        guard let vm else { return }
        aemu_vm_clear_log(vm)
    }

    func networkStats() -> (rx: UInt64, tx: UInt64, ip: String) {
        guard let vm else { return (0, 0, "") }
        var rx: UInt64 = 0
        var tx: UInt64 = 0
        var ip: UInt32 = 0
        aemu_vm_network_stats(vm, &rx, &tx, &ip)
        let text = "\(ip >> 24 & 0xFF).\(ip >> 16 & 0xFF).\(ip >> 8 & 0xFF).\(ip & 0xFF)"
        return (rx, tx, text)
    }

    func binderPing() -> String {
        guard let vm else { return "no engine" }
        var request = AemuBinderRequest()
        request.handle = 0
        request.code = 1
        let payload = Array("ping".utf8)
        request.data_size = UInt32(payload.count)
        withUnsafeMutableBytes(of: &request.data) { raw in
            raw.copyBytes(from: payload)
        }
        var reply = AemuBinderReply()
        let status = aemu_binder_transaction(vm, &request, &reply)
        return status == 0 ? "binder: \(reply.data_size) bytes" : "binder: no context manager"
    }
}
