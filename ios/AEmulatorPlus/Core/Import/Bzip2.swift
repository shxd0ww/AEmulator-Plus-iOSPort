// bzip2 decompression through libbz2 (part of the iOS SDK). Payload operations and .tar.bz2
// firmware use it.
import Foundation

enum Bzip2 {
    static func decompress(_ data: [UInt8], sink: (UnsafePointer<UInt8>, Int) -> Void) throws {
        var stream = bz_stream()
        guard BZ2_bzDecompressInit(&stream, 0, 0) == BZ_OK else {
            throw FsError.corrupt("bzip2 init")
        }
        defer { BZ2_bzDecompressEnd(&stream) }

        let chunk = 256 * 1024
        var output = [UInt8](repeating: 0, count: chunk)
        try data.withUnsafeBufferPointer { input in
            guard let base = input.baseAddress else { return }
            stream.next_in = UnsafeMutableRawPointer(mutating: base)
                .assumingMemoryBound(to: CChar.self)
            stream.avail_in = UInt32(data.count)
            while true {
                let result: Int32 = output.withUnsafeMutableBufferPointer { buffer in
                    guard let base = buffer.baseAddress else { return BZ_PARAM_ERROR }
                    stream.next_out = UnsafeMutableRawPointer(base)
                        .assumingMemoryBound(to: CChar.self)
                    stream.avail_out = UInt32(chunk)
                    return BZ2_bzDecompress(&stream)
                }
                let produced = chunk - Int(stream.avail_out)
                if produced > 0 {
                    output.withUnsafeBufferPointer { pointer in
                        sink(pointer.baseAddress!, produced)
                    }
                }
                if result == BZ_STREAM_END { return }
                guard result == BZ_OK else { throw FsError.corrupt("bzip2 error \(result)") }
                if produced == 0 && stream.avail_in == 0 {
                    throw FsError.corrupt("bzip2 truncated")
                }
            }
        }
    }

    static func decompress(_ data: [UInt8]) throws -> [UInt8] {
        var result = [UInt8]()
        try decompress(data) { pointer, count in
            result.append(contentsOf: UnsafeBufferPointer(start: pointer, count: count))
        }
        return result
    }
}
