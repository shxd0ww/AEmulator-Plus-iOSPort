import Foundation

/// Firmware container formats the importer accepts. Detection is by file name first,
/// then by magic bytes when the extension is ambiguous (e.g. a `.img` that is sparse).
public enum FirmwareFormat: String, Codable, CaseIterable, Sendable {
    case androidX86ISO
    case recoveryZip      // CWM / TWRP flashable ZIP
    case odinTar          // Samsung Odin .tar / .tar.md5
    case googleFactoryTgz // Google factory image .tgz
    case systemImage      // system.img, boot.img, raw partition image
    case otaNewDatBr      // OTA payload as system.new.dat.br
    case motorolaSbf      // Motorola SBF
    case sparseImage      // Android sparse image (magic 0x3AFF26ED)
    case edlImage         // Qualcomm EDL / rawprogram images
    case spreadtrumPac    // Spreadtrum/Unisoc .pac
    case htcNbh           // HTC .nbh
    case htcRuuexe        // HTC RUU .exe wrapper
    case rawNand          // mtd0.img, mtd1.img ... raw NAND dumps
    case unknown

    public var displayName: String {
        switch self {
        case .androidX86ISO: return "Android-x86 ISO"
        case .recoveryZip: return "Recovery ZIP (CWM/TWRP)"
        case .odinTar: return "Samsung Odin tar"
        case .googleFactoryTgz: return "Google factory image"
        case .systemImage: return "Partition / system image"
        case .otaNewDatBr: return "OTA system.new.dat.br"
        case .motorolaSbf: return "Motorola SBF"
        case .sparseImage: return "Android sparse image"
        case .edlImage: return "EDL image"
        case .spreadtrumPac: return "Spreadtrum PAC"
        case .htcNbh: return "HTC NBH"
        case .htcRuuexe: return "HTC RUU executable"
        case .rawNand: return "Raw NAND dump"
        case .unknown: return "Unknown"
        }
    }

    public var isBootableFirmware: Bool {
        switch self {
        case .androidX86ISO, .recoveryZip, .odinTar, .googleFactoryTgz,
             .systemImage, .otaNewDatBr, .motorolaSbf, .sparseImage,
             .edlImage, .spreadtrumPac, .htcNbh, .htcRuuexe, .rawNand:
            return true
        case .unknown:
            return false
        }
    }

    // MARK: Detection

    public static func detect(fileName: String, magic: [UInt8]? = nil) -> FirmwareFormat {
        let lower = fileName.lowercased()

        if lower.contains("system.new.dat.br") { return .otaNewDatBr }
        if lower.hasSuffix(".tar.md5") { return .odinTar }
        if lower.hasSuffix(".sbf") { return .motorolaSbf }
        if lower.hasSuffix(".pac") { return .spreadtrumPac }
        if lower.hasSuffix(".nbh") { return .htcNbh }
        if lower.hasSuffix(".exe") { return .htcRuuexe }
        if lower.hasSuffix(".iso") { return .androidX86ISO }
        if lower.hasSuffix(".tgz") || lower.hasSuffix(".tar.gz") { return .googleFactoryTgz }
        if lower.hasSuffix(".zip") { return .recoveryZip }
        if lower.hasSuffix(".tar") { return .odinTar }
        if lower.hasSuffix(".simg") { return .sparseImage }
        if isNandName(lower) { return .rawNand }
        if lower.hasSuffix(".img") {
            if let magic, isSparse(magic) { return .sparseImage }
            return .systemImage
        }
        if lower.hasSuffix(".bin") { return .edlImage }

        if let magic {
            if isZip(magic) { return .recoveryZip }
            if isGzip(magic) { return .googleFactoryTgz }
            if isSparse(magic) { return .sparseImage }
            if isAndroidBoot(magic) { return .systemImage }
            if isExt4(magic) { return .systemImage }
            if isTar(magic) { return .odinTar }
        }
        return .unknown
    }

    // MARK: Magic helpers

    static func isZip(_ b: [UInt8]) -> Bool {
        b.count >= 4 && b[0] == 0x50 && b[1] == 0x4B
            && (b[2] == 0x03 || b[2] == 0x05 || b[2] == 0x07)
    }

    static func isGzip(_ b: [UInt8]) -> Bool {
        b.count >= 2 && b[0] == 0x1F && b[1] == 0x8B
    }

    /// Android sparse image magic 0x3AFF26ED, stored little-endian.
    static func isSparse(_ b: [UInt8]) -> Bool {
        b.count >= 4 && b[0] == 0x3A && b[1] == 0xFF && b[2] == 0x26 && b[3] == 0xED
    }

    /// ext2/3/4 superblock magic 0xEF53 at byte 1024+56.
    static func isExt4(_ b: [UInt8]) -> Bool {
        b.count >= 1082 && b[1080] == 0x53 && b[1081] == 0xEF
    }

    /// Android boot image magic "ANDROID!".
    static func isAndroidBoot(_ b: [UInt8]) -> Bool {
        let sig: [UInt8] = Array("ANDROID!".utf8)
        return b.count >= sig.count && Array(b[0..<sig.count]) == sig
    }

    /// POSIX tar: "ustar" at byte offset 257.
    static func isTar(_ b: [UInt8]) -> Bool {
        guard b.count >= 262 else { return false }
        return b[257] == 0x75 && b[258] == 0x73 && b[259] == 0x74
            && b[260] == 0x61 && b[261] == 0x72
    }

    static func isNandName(_ lower: String) -> Bool {
        guard lower.hasSuffix(".img") else { return false }
        let base = (lower as NSString).lastPathComponent
        if base.hasPrefix("mtd") { return true }
        return lower.contains("nand")
    }
}
