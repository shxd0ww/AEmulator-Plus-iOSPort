import Foundation

/// Ordered, data-driven graphics bring-up ladder. The same sequence is used by
/// the app and by the Linux ROM matrix so a CI failure names the exact step.
public enum GraphicsBringupStage: String, Codable, CaseIterable, Hashable, Sendable {
    case baseline
    case softwareGralloc = "software-gralloc"
    case hwcDisabled = "hwc-disabled"
    case fbRGB565 = "fb-rgb565"
    case fbRGBA8888 = "fb-rgba8888"
    case fbBGRA = "fb-bgra"
    case lowerResolution = "lower-resolution"
    case moreGuestRAM = "more-ram"
    case dalvikJITOff = "dalvik-jit-off"
    case armv6GraphicsCompat = "armv6-compat"
    case alternateKernelCPU = "alternate-kernel"

    public var title: String {
        switch self {
        case .baseline: return "Baseline graphics profile"
        case .softwareGralloc: return "Software gralloc + software GLES (debug.sf.hw=0)"
        case .hwcDisabled: return "Hardware composer disabled"
        case .fbRGB565: return "Framebuffer RGB565"
        case .fbRGBA8888: return "Framebuffer RGBA8888"
        case .fbBGRA: return "Framebuffer BGRA"
        case .lowerResolution: return "Lower resolution and density"
        case .moreGuestRAM: return "More guest RAM"
        case .dalvikJITOff: return "Dalvik JIT off"
        case .armv6GraphicsCompat: return "ARMv6 compatibility sysctls"
        case .alternateKernelCPU: return "Alternate kernel/CPU profile"
        }
    }

    public var next: GraphicsBringupStage? {
        switch self {
        case .baseline: return .softwareGralloc
        case .softwareGralloc: return .hwcDisabled
        case .hwcDisabled: return .fbRGB565
        case .fbRGB565: return .fbRGBA8888
        case .fbRGBA8888: return .fbBGRA
        case .fbBGRA: return .lowerResolution
        case .lowerResolution: return .moreGuestRAM
        case .moreGuestRAM: return .dalvikJITOff
        case .dalvikJITOff: return .armv6GraphicsCompat
        case .armv6GraphicsCompat: return .alternateKernelCPU
        case .alternateKernelCPU: return nil
        }
    }
}

public struct GraphicsBringupLadder: Sendable {
    public init() {}

    public func next(after stage: GraphicsBringupStage) -> GraphicsBringupStage? {
        stage.next
    }

    public func stages(after stage: GraphicsBringupStage) -> [GraphicsBringupStage] {
        var result: [GraphicsBringupStage] = []
        var current = stage.next
        while let value = current {
            result.append(value)
            current = value.next
        }
        return result
    }
}

public struct GraphicsBringupAttempt: Codable, Equatable, Sendable {
    public var stage: GraphicsBringupStage
    public var result: String
    public var cause: String?
    public var detail: String?

    public init(stage: GraphicsBringupStage, result: String,
                cause: String? = nil, detail: String? = nil) {
        self.stage = stage
        self.result = result
        self.cause = cause
        self.detail = detail
    }
}
