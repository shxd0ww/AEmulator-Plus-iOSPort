// LZ4 block and frame decoder. Used by .lz4 firmware images, LZ4-compressed squashfs/erofs and
// LZ4-packed 7z streams.
import Foundation

enum Lz4Error: LocalizedError {
    case corrupt(String)
    var errorDescription: String? {
        if case .corrupt(let detail) = self { return "LZ4: \(detail)" }
        return "LZ4"
    }
}

enum Lz4 {
    static func isFrame(_ data: [UInt8]) -> Bool {
        guard data.count >= 4 else { return false }
        let magic = UInt32(data[0]) | (UInt32(data[1]) << 8) | (UInt32(data[2]) << 16) | (UInt32(data[3]) << 24)
        return magic == 0x184D2204 || magic == 0x184C2102
    }

    /// Decodes one LZ4 block into `output` (appending).
    static func decodeBlock(_ input: ArraySlice<UInt8>, into output: inout [UInt8], expected: Int) throws {
        var index = input.startIndex
        let end = input.endIndex
        let startCount = output.count
        while index < end {
            let token = input[index]
            index += 1
            var literalLength = Int(token >> 4)
            if literalLength == 15 {
                while true {
                    guard index < end else { throw Lz4Error.corrupt("literal length") }
                    let byte = input[index]
                    index += 1
                    literalLength += Int(byte)
                    if byte != 255 { break }
                }
            }
            guard index + literalLength <= end else { throw Lz4Error.corrupt("literal run") }
            output.append(contentsOf: input[index..<(index + literalLength)])
            index += literalLength
            if index >= end { break }
            guard index + 2 <= end else { throw Lz4Error.corrupt("match offset") }
            let offset = Int(input[index]) | (Int(input[index + 1]) << 8)
            index += 2
            guard offset > 0, offset <= output.count else {
                throw Lz4Error.corrupt("match out of range")
            }
            var matchLength = Int(token & 0x0F) + 4
            if token & 0x0F == 15 {
                while true {
                    guard index < end else { throw Lz4Error.corrupt("match length") }
                    let byte = input[index]
                    index += 1
                    matchLength += Int(byte)
                    if byte != 255 { break }
                }
            }
            var source = output.count - offset
            for _ in 0..<matchLength {
                output.append(output[source])
                source += 1
            }
        }
        if expected > 0 && output.count - startCount != expected {
            throw Lz4Error.corrupt("block size \(output.count - startCount) != \(expected)")
        }
    }

    static func decompress(_ input: [UInt8]) throws -> [UInt8] {
        var result = [UInt8]()
        try decompress(input) { pointer, count in
            result.append(contentsOf: UnsafeBufferPointer(start: pointer, count: count))
        }
        return result
    }

    static func decompress(_ input: [UInt8], sink: (UnsafePointer<UInt8>, Int) -> Void) throws {
        var pos = 0
        while pos + 4 <= input.count {
            let magic = UInt32(input[pos]) | (UInt32(input[pos + 1]) << 8)
                | (UInt32(input[pos + 2]) << 16) | (UInt32(input[pos + 3]) << 24)
            if magic == 0x184C2102 {
                pos += 4
                while pos + 4 <= input.count {
                    let size = Int(UInt32(input[pos]) | (UInt32(input[pos + 1]) << 8)
                                   | (UInt32(input[pos + 2]) << 16) | (UInt32(input[pos + 3]) << 24))
                    pos += 4
                    if size == 0 { break }
                    guard pos + size <= input.count else { throw Lz4Error.corrupt("legacy block") }
                    var block = [UInt8]()
                    try decodeBlock(input[pos..<(pos + size)], into: &block, expected: 0)
                    block.withUnsafeBufferPointer { pointer in
                        sink(pointer.baseAddress!, block.count)
                    }
                    pos += size
                }
                continue
            }
            if magic & 0xFFFFFFF0 == 0x184D2A50 {
                // skippable frame
                guard pos + 8 <= input.count else { throw Lz4Error.corrupt("skippable header") }
                let size = Int(UInt32(input[pos + 4]) | (UInt32(input[pos + 5]) << 8)
                               | (UInt32(input[pos + 6]) << 16) | (UInt32(input[pos + 7]) << 24))
                pos += 8 + size
                continue
            }
            guard magic == 0x184D2204 else { throw Lz4Error.corrupt("bad frame magic") }
            guard pos + 7 <= input.count else { throw Lz4Error.corrupt("short frame header") }
            let flags = input[pos + 4]
            let blockIndependent = (flags & 0x20) != 0
            let blockChecksum = (flags & 0x10) != 0
            let hasContentSize = (flags & 0x08) != 0
            let contentChecksum = (flags & 0x04) != 0
            let hasDictID = (flags & 0x01) != 0
            var headerSize = 7
            if hasContentSize { headerSize += 8 }
            if hasDictID { headerSize += 4 }
            guard pos + headerSize <= input.count else { throw Lz4Error.corrupt("short frame header") }
            pos += headerSize

            var dictionary = [UInt8]()
            while pos + 4 <= input.count {
                let rawSize = UInt32(input[pos]) | (UInt32(input[pos + 1]) << 8)
                    | (UInt32(input[pos + 2]) << 16) | (UInt32(input[pos + 3]) << 24)
                pos += 4
                if rawSize == 0 { break }
                let uncompressed = (rawSize & 0x8000_0000) != 0
                let size = Int(rawSize & 0x7FFF_FFFF)
                guard pos + size <= input.count else { throw Lz4Error.corrupt("truncated block") }
                var block = [UInt8]()
                if uncompressed {
                    block = Array(input[pos..<(pos + size)])
                } else {
                    var combined = blockIndependent ? [] : dictionary
                    let seedCount = combined.count
                    try decodeBlock(input[pos..<(pos + size)], into: &combined, expected: 0)
                    block = Array(combined[seedCount...])
                }
                block.withUnsafeBufferPointer { pointer in
                    sink(pointer.baseAddress!, block.count)
                }
                pos += size
                if blockChecksum { pos += 4 }
                if !blockIndependent {
                    dictionary.append(contentsOf: block)
                    if dictionary.count > 64 << 10 {
                        dictionary.removeFirst(dictionary.count - (64 << 10))
                    }
                }
            }
            if contentChecksum { pos += 4 }
        }
        if pos < input.count && input.count - pos > 0 {
            throw Lz4Error.corrupt("trailing bytes")
        }
    }
}
