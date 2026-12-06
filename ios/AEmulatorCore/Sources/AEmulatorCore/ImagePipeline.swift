import Foundation

public enum ImagePipelineError: Error, LocalizedError {
    case badTransferList
    case unsupportedTransferVersion(Int)
    case blockOutOfRange(Int)
    case outputTooLarge
    case unsupportedCompression(String)

    public var errorDescription: String? {
        switch self {
        case .badTransferList: return "The OTA transfer list is malformed."
        case .unsupportedTransferVersion(let version): return "OTA transfer-list version \(version) is not supported."
        case .blockOutOfRange(let block): return "OTA block \(block) is outside the output image."
        case .outputTooLarge: return "The converted image is too large."
        case .unsupportedCompression(let name): return "Compression \(name) is not supported in this build."
        }
    }
}

/// Streaming conversions used by the image pipeline. Every output is written
/// under the app sandbox; the source ROM is opened read-only.
public enum ImagePipeline {
    public static let blockSize = 4096
    public static let maxImageBytes = 16 * 1024 * 1024 * 1024

    public static func expandSparse(fileAt source: URL, to destination: URL) throws {
        let data = try Data(contentsOf: source, options: .mappedIfSafe)
        let raw = try SparseImage.expand(data)
        try raw.write(to: destination, options: .atomic)
    }

    /// Converts a full-OTA `system.new.dat` plus `system.transfer.list` into a
    /// raw ext4 image. `.dat.br` needs the brotli wrapper, which is not in this
    /// build yet; it fails explicitly rather than guessing.
    public static func convertSystemNewDat(datURL: URL, transferURL: URL, to destination: URL) throws {
        let list = try String(contentsOf: transferURL, encoding: .utf8)
        let lines = list.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard lines.count >= 2, let version = Int(lines[0]), let totalBlocks = Int(lines[1]), totalBlocks > 0 else {
            throw ImagePipelineError.badTransferList
        }
        guard (1...4).contains(version) else { throw ImagePipelineError.unsupportedTransferVersion(version) }
        let totalBytes = totalBlocks * blockSize
        guard totalBytes <= maxImageBytes else { throw ImagePipelineError.outputTooLarge }

        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
        fm.createFile(atPath: destination.path, contents: nil)
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        try output.truncate(atOffset: UInt64(totalBytes))

        let input = try FileHandle(forReadingFrom: datURL)
        defer { try? input.close() }
        var nextInputBlock = 0
        for line in lines.dropFirst(2) {
            let parts = line.split(separator: " ").map(String.init)
            guard let command = parts.first else { continue }
            switch command {
            case "erase", "free":
                continue
            case "zero":
                guard parts.count >= 2, let count = Int(parts[1]) else { throw ImagePipelineError.badTransferList }
                _ = count
            case "new":
                guard parts.count >= 3, let count = Int(parts[1]) else { throw ImagePipelineError.badTransferList }
                let blocks = try parseBlocks(parts[2], count: count, totalBlocks: totalBlocks)
                for block in blocks {
                    let data = input.readData(ofLength: blockSize)
                    guard data.count == blockSize else { throw ImagePipelineError.badTransferList }
                    try output.seek(toOffset: UInt64(block * blockSize))
                    try output.write(contentsOf: data)
                    nextInputBlock += 1
                }
            default:
                continue
            }
        }
        try output.synchronize()
    }

    private static func parseBlocks(_ spec: String, count: Int, totalBlocks: Int) throws -> [Int] {
        var blocks: [Int] = []
        for token in spec.split(separator: ",") {
            let pieces = token.split(separator: "-", omittingEmptySubsequences: false)
            if pieces.count == 2, let start = Int(pieces[0]), let end = Int(pieces[1]), start <= end {
                blocks.append(contentsOf: start...end)
            } else if let block = Int(token) {
                blocks.append(block)
            } else {
                throw ImagePipelineError.badTransferList
            }
        }
        guard blocks.count == count else { throw ImagePipelineError.badTransferList }
        for block in blocks where block < 0 || block >= totalBlocks {
            throw ImagePipelineError.blockOutOfRange(block)
        }
        return blocks
    }
}
