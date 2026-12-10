// Sony SIN images, as found inside an FTF (a zip of .sin files). A SIN is a big-endian header with
// a block-hash table, then an MMCF container with a partition table, then the raw partition. The
// partition is located by its ext4 or sparse superblock, which is what the importer needs.
import Foundation

enum SinImage {
    static let magic: [UInt8] = [0x03, 0x53, 0x49, 0x4E]   // 0x03 "SIN"

    static func isSin(_ head: Data) -> Bool {
        head.count >= 8 && Array(head.prefix(4)) == magic
    }

    /// Byte offset of the payload: the big-endian header length at offset 4.
    static func payloadOffset(_ head: Data) -> Int? {
        guard isSin(head) else { return nil }
        let size = (Int(head[4]) << 24) | (Int(head[5]) << 16) | (Int(head[6]) << 8) | Int(head[7])
        return size >= 8 && size < 64 << 20 ? size : nil
    }

    /// Copies the partition out of a SIN into `out`, skipping the SIN and MMCF headers.
    @discardableResult
    static func extractSystem(from url: URL, to out: URL) throws -> Bool {
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        guard let head = try input.read(upToCount: 4096), isSin(head),
              let payload = payloadOffset(head) else { return false }
        try? FileManager.default.removeItem(at: out)
        FileManager.default.createFile(atPath: out.path, contents: nil)
        let output = try FileHandle(forWritingTo: out)
        defer { try? output.close() }
        try input.seek(toOffset: UInt64(payload))
        while let chunk = try input.read(upToCount: 4 << 20), !chunk.isEmpty {
            try output.write(contentsOf: chunk)
        }
        try trimToPartition(out)
        return true
    }

    /// Drops the MMCF header (and any padding) so the file starts at the ext4 or sparse superblock.
    private static func trimToPartition(_ url: URL) throws {
        let handle = try FileHandle(forReadingFrom: url)
        guard let head = try handle.read(upToCount: 1 << 20) else { try handle.close(); return }
        try handle.close()
        if head.u32(at: 0) == AndroidSparse.magic || head.u16(at: 1080) == 0xEF53 { return }
        var offset = 0
        while offset + 2048 < head.count {
            if head.u16(at: offset + 1080) == 0xEF53 || head.u32(at: offset) == AndroidSparse.magic {
                break
            }
            offset += 512
        }
        guard offset > 0, offset + 2048 < head.count else { return }
        let temp = url.deletingLastPathComponent()
            .appendingPathComponent(url.lastPathComponent + ".trim")
        FileManager.default.createFile(atPath: temp.path, contents: nil)
        let input = try FileHandle(forReadingFrom: url)
        let output = try FileHandle(forWritingTo: temp)
        try input.seek(toOffset: UInt64(offset))
        while let chunk = try input.read(upToCount: 4 << 20), !chunk.isEmpty {
            try output.write(contentsOf: chunk)
        }
        try input.close()
        try output.close()
        try FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: temp, to: url)
    }
}
