import Foundation
import UIKit

#if !targetEnvironment(simulator)
/// Device-only bridge to the in-process ARM engine. The static library is
/// linked for the iphoneos SDK; simulator builds keep the UI testable without
/// a device slice.
final class NativeGuestEngine {
    struct Result {
        let exitCode: Int32
        let output: String
        let error: String?
        var image: UIImage? = nil
    }

    private final class Capture {
        var output = Data()
        var logs: [String] = []
        var statuses: [String] = []
        var frameReady = false
    }

    static func run(elf: Data, sandbox: URL, useJIT: Bool) -> Result {
        let capture = Capture()
        let user = Unmanaged.passUnretained(capture).toOpaque()

        let onOutput: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, Int) -> Void = { user, bytes, length in
            guard let user, let bytes, length > 0 else { return }
            let capture = Unmanaged<Capture>.fromOpaque(user).takeUnretainedValue()
            capture.output.append(contentsOf: UnsafeRawBufferPointer(start: bytes, count: length))
        }
        let onLog: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?) -> Void = { user, message in
            guard let user, let message else { return }
            let capture = Unmanaged<Capture>.fromOpaque(user).takeUnretainedValue()
            capture.logs.append(String(cString: message))
        }
        let onStatus: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?) -> Void = { user, message in
            guard let user, let message else { return }
            let capture = Unmanaged<Capture>.fromOpaque(user).takeUnretainedValue()
            capture.statuses.append(String(cString: message))
        }

        var callbacks = aemu_callbacks(user: user, on_output: onOutput, on_log: onLog, on_status: onStatus)
        var config = aemu_config()
        let result: Int32 = elf.withUnsafeBytes { raw in
            sandbox.path.withCString { sandboxPath in
                config.elf = raw.bindMemory(to: UInt8.self).baseAddress
                config.elf_size = raw.count
                config.use_jit = useJIT ? 1 : 0
                config.sandbox_root = sandboxPath
                return withUnsafeMutablePointer(to: &callbacks) { callbacksPointer in
                    aemu_run(&config, callbacksPointer)
                }
            }
        }

        let error: String? = result < 0 ? String(cString: aemu_last_error()) : nil
        return Result(exitCode: result,
                      output: String(decoding: capture.output, as: UTF8.self),
                      error: error)
    }

    static func runFramebufferTest(elf: Data, width: Int = 128, height: Int = 128) -> Result {
        let capture = Capture()
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let user = Unmanaged.passUnretained(capture).toOpaque()
        let onPresent: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<UInt8>?, UInt32, UInt32, UInt32) -> Void = { user, _, _, _, _ in
            guard let user else { return }
            Unmanaged<Capture>.fromOpaque(user).takeUnretainedValue().frameReady = true
        }
        var framebuffer = aemu_framebuffer(width: UInt32(width), height: UInt32(height),
                                           stride: UInt32(width * 4), pixels: nil,
                                           present: onPresent, user: user)
        var config = aemu_config()
        var result: Int32 = -1
        pixels.withUnsafeMutableBytes { raw in
            framebuffer.pixels = raw.bindMemory(to: UInt8.self).baseAddress
            withUnsafeMutablePointer(to: &framebuffer) { framebufferPointer in
                elf.withUnsafeBytes { elfRaw in
                    config.elf = elfRaw.bindMemory(to: UInt8.self).baseAddress
                    config.elf_size = elfRaw.count
                    config.use_jit = 1
                    config.framebuffer = framebufferPointer
                    result = aemu_run(&config, nil)
                }
            }
        }
        let error: String? = result < 0 ? String(cString: aemu_last_error()) : nil
        let image: UIImage?
        if result == 0, capture.frameReady {
            let provider = CGDataProvider(data: Data(pixels) as CFData)
            image = provider.flatMap { provider in
                CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                        bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                        provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
            }.map { UIImage(cgImage: $0) }
        } else {
            image = nil
        }
        return Result(exitCode: result, output: image.map { _ in "framebuffer" } ?? "", error: error, image: image)
    }
}
#endif
