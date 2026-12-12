// What a firmware file really is, decided from its first bytes rather than from its name.
//
// The Android importer never trusts a suffix: it probes the file system, the partition table and
// the compression magic in a fixed order and reports what it found when nothing matches. This is
// the same probe, so a file called `system.img` that is really an EROFS image, and a file called
// `update.bin` that is really a gzip stream, both land on the right path.
import Foundation

enum ImageFormats {
    enum Kind: String {
        case zip, sevenZip, rar, tar, cpio, gzip, xz, lzma, lz4, lz4Legacy, bzip2, zstd, brotli
        case sparse, ext4, f2fs, erofs, squashfs, cramfs, yaffs2, ubifs, superLp, payload, androidBoot
        case mbr, gpt, iso9660, nbh, sin, kdz, dz, ozip, huaweiApp, lgtot, moto, unknown
    }

    /// Filesystems the guest cannot mount as they are, but which hold a system tree that can be
    /// read and rebuilt as ext4 — exactly what the Android importer does for a SquashFS system.
    static let convertible: Set<Kind> = [.erofs, .f2fs, .squashfs, .cramfs, .yaffs2, .ubifs]

    /// The compression formats the app has a decoder for. zstd is recognised but not decodable,
    /// so it is reported by name instead of being skipped.
    static let compressed: Set<Kind> = [.gzip, .xz, .lzma, .lz4, .lz4Legacy, .bzip2, .brotli]

    static func kind(of head: Data) -> Kind {
        let bytes = [UInt8](head.prefix(4096))
        func at(_ offset: Int, _ values: [UInt8]) -> Bool {
            guard offset >= 0, offset + values.count <= bytes.count else { return false }
            return Array(bytes[offset..<(offset + values.count)]) == values
        }
        func u32(_ offset: Int) -> UInt32? {
            guard offset >= 0, offset + 4 <= bytes.count else { return nil }
            return UInt32(bytes[offset]) | (UInt32(bytes[offset + 1]) << 8)
                | (UInt32(bytes[offset + 2]) << 16) | (UInt32(bytes[offset + 3]) << 24)
        }
        func u16(_ offset: Int) -> UInt16? {
            guard offset >= 0, offset + 2 <= bytes.count else { return nil }
            return UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
        }

        if at(0, [0x50, 0x4B, 0x03, 0x04]) || at(0, [0x50, 0x4B, 0x05, 0x06]) { return .zip }
        // HTC CLICIMG and similar put a fixed vendor header (256 bytes) in front of a normal zip.
        if at(256, [0x50, 0x4B, 0x03, 0x04]) { return .zip }
        if at(0, [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]) { return .sevenZip }
        if at(0, [0x52, 0x61, 0x72, 0x21, 0x1A]) { return .rar }
        if at(0, [0x1F, 0x8B]) { return .gzip }
        if at(0, [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00]) { return .xz }
        if at(0, [0x5D, 0x00, 0x00]) { return .lzma }
        if at(0, [0x04, 0x22, 0x4D, 0x18]) { return .lz4 }
        if at(0, [0x02, 0x21, 0x4C, 0x18]) { return .lz4Legacy }
        if at(0, [0x42, 0x5A, 0x68]) { return .bzip2 }
        if at(0, [0x28, 0xB5, 0x2F, 0xFD]) { return .zstd }
        if at(0, [0xCE, 0xB2, 0xCF, 0x81]) { return .brotli }
        if at(0, [0x30, 0x37, 0x30, 0x37, 0x30, 0x31]) || at(0, [0x30, 0x37, 0x30, 0x37, 0x30, 0x32])
            || at(0, [0x30, 0x37, 0x30, 0x37, 0x30, 0x37]) { return .cpio }
        if at(0, [0x41, 0x4E, 0x44, 0x52, 0x4F, 0x49, 0x44, 0x21]) { return .androidBoot }
        if u32(0) == 0xED26_FF3A { return .sparse }
        if u16(1080) == 0xEF53 { return .ext4 }
        if u32(1024) == 0xF2F5_2010 { return .f2fs }
        if u32(1024) == 0xE0F5_E1E2 { return .erofs }
        if u32(0) == 0x7371_7368 || u32(0) == 0x6873_7173 { return .squashfs }
        if u32(0) == 0x28CD_3D45 { return .cramfs }
        if bytes.count > 512, String(decoding: bytes[257..<262], as: UTF8.self) == "ustar" { return .tar }
        if bytes.count > 0x8006, String(decoding: bytes[0x8001..<0x8006], as: UTF8.self) == "CD001" { return .iso9660 }
        // LP metadata: the "LP" magic sits at the start of the geometry block, one page in.
        if u16(0x1000) == 0x4C50 || u16(4096) == 0x4C50 { return .superLp }
        return .unknown
    }

    /// The container a file is, by name and by magic, with a phrase a person can read.
    static func describe(name: String, head: Data) -> String {
        let kind = kind(of: head)
        if kind != .unknown { return kind.rawValue }
        let ext = (name as NSString).pathExtension.lowercased()
        if !ext.isEmpty { return "a file with the .\(ext) suffix and no recognised header" }
        let magic = head.prefix(4).map { String(format: "%02x", $0) }.joined(separator: " ")
        return "an unrecognised file (starts with \(magic))"
    }
}
