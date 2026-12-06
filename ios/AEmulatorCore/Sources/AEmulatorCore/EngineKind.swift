import Foundation

/// The execution path used to run a firmware image.
///
/// Only `system` is locally available in this build. `remote` and `userMode`
/// are explicit boundaries: they must report why they cannot start instead of
/// falling back to a different engine and pretending the ROM booted.
public enum EngineKind: String, CaseIterable, Codable, Identifiable, Sendable {
    case system
    case remote
    case userMode

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .system: return "Full-system QEMU"
        case .remote: return "Remote engine"
        case .userMode: return "User-mode engine (experimental)"
        }
    }

    public var detail: String {
        switch self {
        case .system:
            return "Boots a real kernel with UTM SE QEMU. Works with Android-x86, AOSP/GSI and custom kernels built for pc or virt."
        case .remote:
            return "Runs the upstream Linux user-mode engine on a separate host and streams its display and input to this app."
        case .userMode:
            return "Runs Android userland in-process like AEmulator Plus. Needs the Darwin host layer, bionic, binder and HAL bridges."
        }
    }

    public var isLocallyAvailable: Bool { self == .system }
}
