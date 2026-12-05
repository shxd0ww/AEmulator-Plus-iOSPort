import Foundation

#if !targetEnvironment(simulator)
/// Device-only bridge to the in-process ARM engine. The static library is
/// linked for the iphoneos SDK; simulator builds keep the UI testable without
/// a device slice.
final class NativeGuestEngine {
    struct Result {
        let exitCode: Int32
        let output: String
        let error: String?
    }

    private final class Capture {
        var output = Data()
        var logs: [String] = []
        var statuses: [String] = []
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
}
#endif
