import Foundation

public enum KernelArchitecture: String, Codable, Sendable, CaseIterable {
    case x86
    case x86_64
    case arm64
    case arm

    public var displayName: String {
        switch self {
        case .x86: return "x86"
        case .x86_64: return "x86_64"
        case .arm64: return "ARM64"
        case .arm: return "ARMv7"
        }
    }
}

public enum KernelArchitectureDetector {
    public static func detect(_ kernel: Data) -> KernelArchitecture? {
        detect(kernel, depth: 0)
    }

    private static func detect(_ kernel: Data, depth: Int) -> KernelArchitecture? {
        guard kernel.count >= 4 else { return nil }

        if kernel[0] == 0x7F, kernel.ascii(1..<4) == "ELF" {
            guard kernel.count >= 20 else { return nil }
            switch kernel.le16(18) {
            case 3: return .x86
            case 62: return .x86_64
            case 40: return .arm
            case 183: return .arm64
            default: return nil
            }
        }

        if kernel.count >= 0x206,
           kernel[0x1FE] == 0x55, kernel[0x1FF] == 0xAA,
           kernel.ascii(0x202..<0x206) == "HdrS" {
            return .x86
        }

        if kernel.count >= 0x3C,
           kernel[0x38] == 0x41, kernel[0x39] == 0x52,
           kernel[0x3A] == 0x4D, kernel[0x3B] == 0x64 {
            return .arm64
        }

        if kernel.count >= 0x28, kernel.le32(0x24) == 0x016F_2818 {
            return .arm
        }

        if kernel.count >= 2, kernel[0] == 0x1F, kernel[1] == 0x8B, depth < 2,
           let raw = try? Zlib.gunzip(kernel) {
            return detect(raw, depth: depth + 1)
        }

        return nil
    }
}
