import CZlib
import Foundation

enum ZlibError: Error, LocalizedError {
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .failed(let message): return "zlib: \(message)"
        }
    }
}

enum Zlib {
    static func gunzip(_ data: Data) throws -> Data {
        try inflateStream(data, windowBits: 31)
    }

    static func inflateRaw(_ data: Data, expectedSize: Int) throws -> Data {
        let result = try inflateStream(data, windowBits: -15)
        if expectedSize > 0, result.count != expectedSize {
            throw ZlibError.failed("inflated \(result.count) bytes, expected \(expectedSize)")
        }
        return result
    }

    static func gzip(_ data: Data) throws -> Data {
        try deflateStream(data, windowBits: 31)
    }

    static func deflateRaw(_ data: Data) throws -> Data {
        try deflateStream(data, windowBits: -15)
    }

    private static func inflateStream(_ data: Data, windowBits: Int32) throws -> Data {
        var stream = z_stream()
        let initStatus = inflateInit2_(&stream, windowBits, zlibVersion(), Int32(MemoryLayout<z_stream>.size))
        guard initStatus == Z_OK else {
            throw ZlibError.failed("inflateInit2 returned \(initStatus)")
        }
        defer { inflateEnd(&stream) }

        var output = Data()
        let chunkSize = 64 * 1024
        var buffer = [UInt8](repeating: 0, count: chunkSize)

        try data.withUnsafeBytes { rawBuffer in
            guard let input = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return }
            stream.next_in = UnsafeMutablePointer(mutating: input)
            stream.avail_in = uInt(data.count)

            while true {
                var status: Int32 = Z_OK
                let produced = buffer.withUnsafeMutableBufferPointer { out -> Int in
                    stream.next_out = out.baseAddress
                    stream.avail_out = uInt(chunkSize)
                    status = CZlib.inflate(&stream, Z_NO_FLUSH)
                    return chunkSize - Int(stream.avail_out)
                }
                if produced > 0 {
                    output.append(contentsOf: buffer[0..<produced])
                }
                if status == Z_STREAM_END { break }
                if status != Z_OK {
                    throw ZlibError.failed("inflate returned \(status)")
                }
            }
        }
        return output
    }

    private static func deflateStream(_ data: Data, windowBits: Int32) throws -> Data {
        var stream = z_stream()
        let initStatus = deflateInit2_(
            &stream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            windowBits,
            8,
            Z_DEFAULT_STRATEGY,
            zlibVersion(),
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initStatus == Z_OK else {
            throw ZlibError.failed("deflateInit2 returned \(initStatus)")
        }
        defer { deflateEnd(&stream) }

        var output = Data()
        let chunkSize = 64 * 1024
        var buffer = [UInt8](repeating: 0, count: chunkSize)

        try data.withUnsafeBytes { rawBuffer in
            guard let input = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return }
            stream.next_in = UnsafeMutablePointer(mutating: input)
            stream.avail_in = uInt(data.count)

            while true {
                var status: Int32 = Z_OK
                let produced = buffer.withUnsafeMutableBufferPointer { out -> Int in
                    stream.next_out = out.baseAddress
                    stream.avail_out = uInt(chunkSize)
                    status = CZlib.deflate(&stream, Z_FINISH)
                    return chunkSize - Int(stream.avail_out)
                }
                if produced > 0 {
                    output.append(contentsOf: buffer[0..<produced])
                }
                if status == Z_STREAM_END { break }
                if status != Z_OK {
                    throw ZlibError.failed("deflate returned \(status)")
                }
            }
        }
        return output
    }
}
