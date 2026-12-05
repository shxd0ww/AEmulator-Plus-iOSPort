import Foundation

/// Whether a guest engine can start a ROM in this build.
public enum EngineAvailability: Equatable, Sendable {
    case available
    case unavailable(reason: String)

    public var isAvailable: Bool {
        if case .available = self { return true }
        return false
    }

    public var unavailableReason: String? {
        if case .unavailable(let reason) = self { return reason }
        return nil
    }
}

public enum EmulatorError: Error, Equatable, Sendable {
    case engineUnavailable(String)
}

/// The boundary the UI launches ROMs through. The iOS port ships an
/// `UnavailableEngine` until the QEMU core is linked; swapping in a real engine
/// requires no UI change.
public protocol EmulatorEngine: Sendable {
    var availability: EngineAvailability { get }
    func start(rom: Rom) throws
}

public struct UnavailableEngine: EmulatorEngine {
    public let availability: EngineAvailability

    public init(reason: String = "The QEMU engine is not linked into this build yet.") {
        availability = .unavailable(reason: reason)
    }

    public func start(rom: Rom) throws {
        if let reason = availability.unavailableReason {
            throw EmulatorError.engineUnavailable(reason)
        }
    }
}
