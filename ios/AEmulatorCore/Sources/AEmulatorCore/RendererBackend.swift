import Foundation

/// Which backend the iOS host GL server hands the guest's GLES traffic to.
///
/// Both options go through ANGLE (so the guest-facing GLES contract is identical);
/// only ANGLE's own backend differs. This is the user-facing "Renderer" setting.
public enum RendererBackend: String, Codable, CaseIterable, Identifiable, Sendable {
    case angleMetal = "angle-metal"
    case angleOpenGL = "angle-opengl"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .angleMetal: return "ANGLE (Metal)"
        case .angleOpenGL: return "ANGLE (OpenGL)"
        }
    }

    /// The `EGL_PLATFORM_ANGLE_TYPE_*` value the host passes to `eglGetPlatformDisplayEXT`.
    public var anglePlatformType: String {
        switch self {
        case .angleMetal: return "EGL_PLATFORM_ANGLE_TYPE_METAL_ANGLE"
        case .angleOpenGL: return "EGL_PLATFORM_ANGLE_TYPE_OPENGL_ANGLE"
        }
    }

    /// Metal is the default: it is the supported, performant path on modern iOS.
    public static let defaultBackend: RendererBackend = .angleMetal

    public var isDefault: Bool { self == Self.defaultBackend }
}

/// Persists the chosen renderer. Kept tiny and Foundation-only so it can be unit
/// tested and reused by both the SwiftUI shell and the native host.
public struct RendererPreference {
    public static let defaultsKey = "renderer.backend"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var backend: RendererBackend {
        get {
            guard let raw = defaults.string(forKey: Self.defaultsKey),
                  let value = RendererBackend(rawValue: raw) else {
                return .defaultBackend
            }
            return value
        }
        nonmutating set {
            defaults.set(newValue.rawValue, forKey: Self.defaultsKey)
        }
    }
}
