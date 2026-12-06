import Foundation

/// Generic signature carver for vendor containers that do not publish a
/// simple partition table (SBF, NBH, PAC, RUU, EDL dumps, raw NAND).
public enum FirmwareCarver {
    public enum Kind: Equatable { case ext4, sparse, zip }
    public struct Payload {
        public var kind: Kind
        public var data: Data
    }

    public static func carve(data: Data, baseName: String) -> Payload? {
        let bytes = [UInt8](data.prefix(min(data.count, 512 * 1024 * 1024)))
        if let index = findZip(bytes) {
            return Payload(kind: .zip, data: data.subdata(in: index..<data.count))
        }
        if let index = findSparse(bytes) {
            return Payload(kind: .sparse, data: data.subdata(in: index..<data.count))
        }
        if let index = findExt4(bytes) {
            return Payload(kind: .ext4, data: data.subdata(in: index..<data.count))
        }
        return nil
    }

    private static func findZip(_ bytes: [UInt8]) -> Int? {
        guard bytes.count >= 4 else { return nil }
        for i in 0..<(bytes.count - 3) where bytes[i] == 0x50 && bytes[i + 1] == 0x4B
            && bytes[i + 2] == 0x03 && bytes[i + 3] == 0x04 { return i }
        return nil
    }

    private static func findSparse(_ bytes: [UInt8]) -> Int? {
        guard bytes.count >= 4 else { return nil }
        for i in 0..<(bytes.count - 3) where bytes[i] == 0x3A && bytes[i + 1] == 0xFF
            && bytes[i + 2] == 0x26 && bytes[i + 3] == 0xED { return i }
        return nil
    }

    private static func findExt4(_ bytes: [UInt8]) -> Int? {
        guard bytes.count > 1082 else { return nil }
        for i in 0...(bytes.count - 1082) where bytes[i + 1080] == 0x53 && bytes[i + 1081] == 0xEF {
            return i
        }
        return nil
    }
}
