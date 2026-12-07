import AEmulatorCore
import Foundation

/// The remote engine is a real boundary, not a local fallback. A host running
/// the upstream Linux engine has to be configured before it can start.
struct RemoteEngine: EmulatorEngine {
    var availability: EngineAvailability {
        .unavailable(reason: "No remote engine host is configured. The upstream Linux user-mode engine must run on a Mac, Linux host or Android device; this iOS build does not execute it locally.")
    }

    func start(rom: Rom) throws {
        if let reason = availability.unavailableReason {
            throw EmulatorError.engineUnavailable(reason)
        }
    }
}

/// The local user-mode engine is blocked on the Darwin host layer. Keeping the
/// gate explicit prevents a full-system boot from being mistaken for the
/// AEmulator Plus user-mode engine.
struct UserModeEngine: EmulatorEngine {
    var availability: EngineAvailability {
        #if targetEnvironment(simulator)
        .unavailable(reason: "The in-process ARM engine is device-only. Build for an iPhone or iPad to link it.")
        #else
        EngineStatusRegistry.userModeAvailability
        #endif
    }

    func start(rom: Rom) throws {
        if let reason = availability.unavailableReason {
            throw EmulatorError.engineUnavailable(reason)
        }
    }
}
