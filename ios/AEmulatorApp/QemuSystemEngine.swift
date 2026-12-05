import AEmulatorCore
import Foundation

/// Availability gate for the embedded QEMU system engine. `AppModel` owns the
/// `QemuRunner` that performs the actual launch.
struct QemuSystemEngine: EmulatorEngine {
    var availability: EngineAvailability {
        #if targetEnvironment(simulator)
        return .unavailable(reason: "QEMU system emulation is device-only: the UTM frameworks are iOS arm64 dylibs and cannot load in the simulator.")
        #else
        guard let frameworks = Bundle.main.privateFrameworksURL else {
            return .unavailable(reason: "The app bundle has no Frameworks directory.")
        }
        let framework = frameworks.appendingPathComponent("qemu-x86_64-softmmu.framework/qemu-x86_64-softmmu")
        guard FileManager.default.fileExists(atPath: framework.path) else {
            return .unavailable(reason: "The QEMU frameworks are not embedded. Run scripts/fetch-utm-qemu.sh before building.")
        }
        return .available
        #endif
    }

    func start(rom: Rom) throws {
        if let reason = availability.unavailableReason {
            throw EmulatorError.engineUnavailable(reason)
        }
    }
}
