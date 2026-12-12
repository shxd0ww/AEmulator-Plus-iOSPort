// LZMA / LZMA2 / .xz decoder. Firmware ships .xz payloads (payload.bin), .tar.xz archives and
// LZMA-compressed 7z streams, and iOS has no liblzma, so the decoder lives here.
//
// The range decoder, the probability models and the state machine follow the LZMA specification;
// output goes through a sliding window so a 4 GiB image does not have to fit in memory.
import Foundation

enum LzmaError: LocalizedError {
    case corrupt(String)
    case unsupported(String)

    var errorDescription: String? {
        switch self {
        case .corrupt(let detail): return "LZMA: \(detail)"
        case .unsupported(let detail): return "LZMA: \(detail)"
        }
    }
}

// MARK: - Range decoder

final class RangeDecoder {
    private let data: [UInt8]
    private var pos: Int
    var range: UInt32 = 0xFFFF_FFFF
    var code: UInt32 = 0
    private(set) var overrun = false

    init(_ data: [UInt8], pos: Int = 0) {
        self.data = data
        self.pos = pos
    }

    /// The five initialisation bytes: a zero byte, then the big-endian code.
    func reset() throws {
        guard pos + 5 <= data.count, data[pos] == 0 else { throw LzmaError.corrupt("range coder header") }
        pos += 1
        code = 0
        for _ in 0..<4 {
            code = (code << 8) | UInt32(data[pos])
            pos += 1
        }
        range = 0xFFFF_FFFF
    }

    @inline(__always) private func nextByte() -> UInt8 {
        if pos < data.count {
            let byte = data[pos]
            pos += 1
            return byte
        }
        overrun = true
        return 0
    }

    @inline(__always) private func normalize() {
        if range < (1 << 24) {
            range <<= 8
            code = (code << 8) | UInt32(nextByte())
        }
    }

    @inline(__always) func decodeBit(_ prob: inout UInt16) -> UInt32 {
        let p = UInt32(prob)
        let bound = (range >> 11) &* p
        if code < bound {
            range = bound
            prob = UInt16(p + ((2048 - p) >> 5))
            normalize()
            return 0
        }
        range -= bound
        code -= bound
        prob = UInt16(p - (p >> 5))
        normalize()
        return 1
    }

    @inline(__always) func decodeDirectBits(_ count: Int) -> UInt32 {
        var result: UInt32 = 0
        for _ in 0..<count {
            range >>= 1
            var bit: UInt32 = 0
            if code >= range {
                code -= range
                bit = 1
            }
            result = (result << 1) | bit
            normalize()
        }
        return result
    }

    @inline(__always) func bitTree(_ probs: inout [UInt16], offset: Int, bits: Int) -> UInt32 {
        var m: UInt32 = 1
        for _ in 0..<bits {
            m = (m << 1) | decodeBit(&probs[offset + Int(m)])
        }
        return m - (1 << bits)
    }

    @inline(__always) func reverseBitTree(_ probs: inout [UInt16], offset: Int, bits: Int) -> UInt32 {
        var m: UInt32 = 1
        var symbol: UInt32 = 0
        for index in 0..<bits {
            let bit = decodeBit(&probs[offset + Int(m)])
            m = (m << 1) | bit
            symbol |= bit << index
        }
        return symbol
    }
}

// MARK: - Output window

/// Append-only output with a sliding window: bytes older than the dictionary size are handed to the
/// sink and dropped, so memory stays bounded.
final class LzmaOutput {
    private(set) var total: Int = 0
    private var base: Int = 0
    private var buffer: [UInt8] = []
    private(set) var dictSize: Int
    private let sink: (UnsafePointer<UInt8>, Int) -> Void
    private var flushThreshold: Int

    init(dictSize: Int, sink: @escaping (UnsafePointer<UInt8>, Int) -> Void) {
        self.dictSize = max(dictSize, 1)
        self.sink = sink
        self.flushThreshold = max(self.dictSize + (1 << 20), 8 << 20)
        buffer.reserveCapacity(min(flushThreshold, 64 << 20))
    }

    /// The window has to hold everything a match may reach back to, so it follows the dictionary
    /// size in the stream's properties rather than the size guessed before the first chunk.
    func reserveDictionary(_ size: Int) {
        guard size > dictSize else { return }
        dictSize = min(size, 512 << 20)
        flushThreshold = max(dictSize + (1 << 20), 8 << 20)
    }

    /// Bytes still held in memory; a match farther back than this cannot be rebuilt.
    var retained: Int { total - base }

    @inline(__always) func byte(at absolute: Int) -> UInt8 {
        let index = absolute - base
        guard index >= 0 else { return 0 }
        return buffer[index < buffer.count ? index : buffer.count - 1]
    }

    @inline(__always) func append(_ byte: UInt8) {
        buffer.append(byte)
        total += 1
        if buffer.count >= flushThreshold { flush() }
    }

    private func flush() {
        let keep = min(dictSize, buffer.count)
        let writeCount = buffer.count - keep
        guard writeCount > 0 else { return }
        buffer.withUnsafeBufferPointer { pointer in
            sink(pointer.baseAddress!, writeCount)
        }
        buffer.removeFirst(writeCount)
        base += writeCount
    }

    func finish() {
        if !buffer.isEmpty {
            buffer.withUnsafeBufferPointer { pointer in
                sink(pointer.baseAddress!, buffer.count)
            }
            base += buffer.count
            buffer.removeAll(keepingCapacity: false)
        }
    }
}

// MARK: - LZMA decoder

final class LzmaDecoder {
    private var lc = 3
    private var lp = 0
    private var pb = 2
    private var state = 0
    private var rep0 = 0
    private var rep1 = 0
    private var rep2 = 0
    private var rep3 = 0

    private var isMatch = [UInt16]()
    private var isRep = [UInt16]()
    private var isRepG0 = [UInt16]()
    private var isRepG1 = [UInt16]()
    private var isRepG2 = [UInt16]()
    private var isRep0Long = [UInt16]()
    private var posSlot = [UInt16]()
    private var specPos = [UInt16]()
    private var align = [UInt16]()
    private var lenChoice = [UInt16]()
    private var lenChoice2 = [UInt16]()
    private var lenLow = [UInt16]()
    private var lenMid = [UInt16]()
    private var lenHigh = [UInt16]()
    private var repLenChoice = [UInt16]()
    private var repLenChoice2 = [UInt16]()
    private var repLenLow = [UInt16]()
    private var repLenMid = [UInt16]()
    private var repLenHigh = [UInt16]()
    private var literal = [UInt16]()
    private let out: LzmaOutput

    init(output: LzmaOutput) {
        out = output
        resetModels()
    }

    private static let probTotal = 1024

    private func resetModels() {
        isMatch = [UInt16](repeating: 1024, count: 12 * 16)
        isRep = [UInt16](repeating: 1024, count: 12)
        isRepG0 = [UInt16](repeating: 1024, count: 12)
        isRepG1 = [UInt16](repeating: 1024, count: 12)
        isRepG2 = [UInt16](repeating: 1024, count: 12)
        isRep0Long = [UInt16](repeating: 1024, count: 12 * 16)
        posSlot = [UInt16](repeating: 1024, count: 4 * 64)
        specPos = [UInt16](repeating: 1024, count: 115)
        align = [UInt16](repeating: 1024, count: 16)
        lenChoice = [UInt16](repeating: 1024, count: 2)
        lenChoice2 = [UInt16](repeating: 1024, count: 2)
        lenLow = [UInt16](repeating: 1024, count: 16 * 8)
        lenMid = [UInt16](repeating: 1024, count: 16 * 8)
        lenHigh = [UInt16](repeating: 1024, count: 256)
        repLenChoice = [UInt16](repeating: 1024, count: 2)
        repLenChoice2 = [UInt16](repeating: 1024, count: 2)
        repLenLow = [UInt16](repeating: 1024, count: 16 * 8)
        repLenMid = [UInt16](repeating: 1024, count: 16 * 8)
        repLenHigh = [UInt16](repeating: 1024, count: 256)
        literal = [UInt16](repeating: 1024, count: 0x300 << (lc + lp))
    }

    /// Sets the LZMA properties from the five-byte .lzma header encoding (lc, lp, pb, dictSize).
    func setProperties(lc: Int, lp: Int, pb: Int) {
        self.lc = lc
        self.lp = lp
        self.pb = pb
        resetModels()
    }

    /// LZMA2 properties encode the dictionary size: 2 MiB to 1.5 GiB in 2^n / 3*2^n steps.
    static func dictionarySize(from byte: UInt8) -> Int {
        let value = Int(byte)
        if value < 40 { return (2 | (value & 1)) << (value / 2 + 11) }
        return Int(UInt32.max)
    }

    static func properties(from byte: UInt8) -> (lc: Int, lp: Int, pb: Int) {
        let value = Int(byte)
        return (value % 9, (value / 9) % 5, value / 45)
    }

    /// Drops the dictionary state (an LZMA2 dictionary reset).
    func resetDictionary() {
        resetState()
        dictBase = out.total
    }

    /// An LZMA2 state reset: the models, the state machine and the rep distances all start over.
    /// The dictionary itself survives, so `dictBase` stays where it was.
    func resetState() {
        resetModels()
        state = 0
        rep0 = 0
        rep1 = 0
        rep2 = 0
        rep3 = 0
    }

    /// Where the live dictionary starts; a match may not reach behind it.
    private(set) var dictBase = 0

    private func decodeLength(_ rd: inout RangeDecoder, choice: inout [UInt16], choice2: inout [UInt16],
                              low: inout [UInt16], mid: inout [UInt16], high: inout [UInt16],
                              posState: Int) -> Int {
        if rd.decodeBit(&choice[0]) == 0 {
            return Int(rd.bitTree(&low, offset: posState * 8, bits: 3))
        }
        if rd.decodeBit(&choice2[0]) == 0 {
            return 8 + Int(rd.bitTree(&mid, offset: posState * 8, bits: 3))
        }
        return 16 + Int(rd.bitTree(&high, offset: 0, bits: 8))
    }

    func decode(_ rd: inout RangeDecoder, size: Int) throws {
        let posStateMask = (1 << pb) - 1
        let literalShift = 8 - lc
        var remaining = size
        while remaining > 0 {
            let posState = out.total & posStateMask
            if rd.decodeBit(&isMatch[(state << 4) + posState]) == 0 {
                let prev = out.total > 0 ? out.byte(at: out.total - 1) : 0
                let litState = ((out.total & ((1 << lp) - 1)) << lc) + (Int(prev) >> literalShift)
                let base = 0x300 * litState
                var symbol: UInt32 = 1
                if state >= 7 {
                    var matchByte = Int(out.byte(at: out.total - rep0 - 1))
                    var offs = 0x100
                    while symbol < 0x100 {
                        matchByte = (matchByte << 1) & 0x1FF
                        let bit = matchByte & offs
                        let decoded = rd.decodeBit(&literal[base + offs + bit + Int(symbol)])
                        symbol = (symbol << 1) | decoded
                        offs &= decoded == 0 ? ~bit : bit
                    }
                } else {
                    while symbol < 0x100 {
                        symbol = (symbol << 1) | rd.decodeBit(&literal[base + Int(symbol)])
                    }
                }
                out.append(UInt8(symbol & 0xFF))
                state = state < 4 ? 0 : (state < 10 ? state - 3 : state - 6)
                remaining -= 1
                continue
            }

            var length: Int
            if rd.decodeBit(&isRep[state]) == 1 {
                if rd.decodeBit(&isRepG0[state]) == 0 {
                    if rd.decodeBit(&isRep0Long[(state << 4) + posState]) == 0 {
                        state = state < 7 ? 9 : 11
                        guard rep0 < min(out.retained, out.total - dictBase) else {
                            throw LzmaError.corrupt("short rep out of range")
                        }
                        out.append(out.byte(at: out.total - rep0 - 1))
                        remaining -= 1
                        continue
                    }
                } else {
                    var distance: Int
                    if rd.decodeBit(&isRepG1[state]) == 0 {
                        distance = rep1
                    } else {
                        if rd.decodeBit(&isRepG2[state]) == 0 {
                            distance = rep2
                        } else {
                            distance = rep3
                            rep3 = rep2
                        }
                        rep2 = rep1
                    }
                    rep1 = rep0
                    rep0 = distance
                }
                length = decodeLength(&rd, choice: &repLenChoice, choice2: &repLenChoice2,
                                      low: &repLenLow, mid: &repLenMid, high: &repLenHigh,
                                      posState: posState) + 2
                state = state < 7 ? 8 : 11
            } else {
                rep3 = rep2
                rep2 = rep1
                rep1 = rep0
                length = decodeLength(&rd, choice: &lenChoice, choice2: &lenChoice2,
                                      low: &lenLow, mid: &lenMid, high: &lenHigh,
                                      posState: posState) + 2
                state = state < 7 ? 7 : 10
                let lengthState = min(length - 2, 3)
                let slot = rd.bitTree(&posSlot, offset: lengthState * 64, bits: 6)
                if slot < 4 {
                    rep0 = Int(slot)
                } else {
                    let directBits = (Int(slot) >> 1) - 1
                    rep0 = (2 | (Int(slot) & 1)) << directBits
                    if slot < 14 {
                        rep0 += Int(rd.reverseBitTree(&specPos, offset: rep0 - Int(slot) - 1,
                                                      bits: directBits))
                    } else {
                        rep0 += Int(rd.decodeDirectBits(directBits - 4)) << 4
                        rep0 += Int(rd.reverseBitTree(&align, offset: 0, bits: 4))
                    }
                }
                if rep0 == 0xFFFF_FFFF { return }
            }

            guard rep0 < min(out.retained, out.total - dictBase) else {
                throw LzmaError.corrupt("distance out of range")
            }
            var count = min(length, remaining)
            while count > 0 {
                out.append(out.byte(at: out.total - rep0 - 1))
                count -= 1
                remaining -= 1
            }
        }
    }
}

// MARK: - LZMA2

enum Lzma2 {
    /// Decodes an LZMA2 stream into `output`. Properties are carried in the chunk headers.
    static func decode(_ input: [UInt8], into output: LzmaOutput, initialProperties: (Int, Int, Int)? = nil) throws {
        var decoder = LzmaDecoder(output: output)
        if let initialProperties {
            decoder.setProperties(lc: initialProperties.0, lp: initialProperties.1, pb: initialProperties.2)
        }
        var index = 0
        while index < input.count {
            let control = input[index]
            index += 1
            if control == 0 { return }
            if control == 1 || control == 2 {
                guard index + 2 <= input.count else { throw LzmaError.corrupt("short uncompressed chunk") }
                let size = (Int(input[index]) << 8 | Int(input[index + 1])) + 1
                index += 2
                guard index + size <= input.count else { throw LzmaError.corrupt("truncated uncompressed chunk") }
                if control == 1 { decoder.resetDictionary() }
                for byte in input[index..<(index + size)] { output.append(byte) }
                index += size
                // liblzma keeps the LZMA state across an uncompressed chunk; only an explicit
                // reset bit in the next compressed chunk clears it. 7z and xz streams rely on that.
                continue
            }
            guard control >= 0x80 else { throw LzmaError.corrupt("unknown control byte") }
            guard index + 4 <= input.count else { throw LzmaError.corrupt("short chunk header") }
            let unpackSize = ((Int(control & 0x1F) << 16) | (Int(input[index]) << 8) | Int(input[index + 1])) + 1
            let packSize = (Int(input[index + 2]) << 8 | Int(input[index + 3])) + 1
            index += 4
            let resetMode = Int((control >> 5) & 0x03)
            if resetMode >= 2 {
                guard index < input.count else { throw LzmaError.corrupt("missing properties") }
                let propertyByte = input[index]
                let props = LzmaDecoder.properties(from: propertyByte)
                output.reserveDictionary(LzmaDecoder.dictionarySize(from: propertyByte))
                index += 1
                decoder.setProperties(lc: props.lc, lp: props.lp, pb: props.pb)
            }
            if resetMode >= 1 { decoder.resetState() }
            if resetMode == 3 { decoder.resetDictionary() }
            guard index + packSize <= input.count else { throw LzmaError.corrupt("truncated chunk") }
            var chunk = Array(input[index..<(index + packSize)])
            chunk.append(contentsOf: [UInt8](repeating: 0, count: 8))
            index += packSize
            var rangeDecoder = RangeDecoder(chunk)
            try rangeDecoder.reset()
            try decoder.decode(&rangeDecoder, size: unpackSize)
        }
    }
}

// MARK: - Filters used by .xz and 7z

enum LzmaFilters {
    /// x86 BCJ (LZMA SDK Bra86.c): call/jump offsets are relative to the instruction, the filter
    /// turns them into absolute values so LZMA sees a stable pattern. `encoding: false` undoes it.
    static func bcjX86(_ data: [UInt8], encoding: Bool = false, ip: UInt32 = 0) -> [UInt8] {
        let maskToAllowed: [Bool] = [true, true, true, false, true, false, false, false]
        let maskToBit: [Int] = [0, 1, 2, 2, 3, 3, 3, 3]
        func testMSByte(_ byte: UInt8) -> Bool { byte == 0 || byte == 0xFF }

        var out = data
        guard out.count >= 5 else { return out }
        let size = out.count
        var bufferPos = 0
        var prevMask: UInt32 = 0
        var prevPosT = Int.max
        let base = ip &+ 5
        var prevPos = 0

        while true {
            var scan = bufferPos
            let limit = size - 4
            while scan < limit && (out[scan] & 0xFE) != 0xE8 { scan += 1 }
            bufferPos = scan
            if scan >= limit { break }
            prevPosT = bufferPos - prevPos
            if prevPosT > 3 || prevPosT < 0 {
                prevMask = 0
            } else {
                prevMask = (prevMask << UInt32(max(prevPosT - 1, 0))) & 0x7
                if prevMask != 0 {
                    let byte = out[bufferPos + 4 - maskToBit[Int(prevMask)]]
                    if !maskToAllowed[Int(prevMask)] || testMSByte(byte) {
                        prevPos = bufferPos
                        prevMask = ((prevMask << 1) & 0x7) | 1
                        bufferPos += 1
                        continue
                    }
                }
            }
            prevPos = bufferPos

            if testMSByte(out[bufferPos + 4]) {
                var src = (UInt32(out[bufferPos + 4]) << 24) | (UInt32(out[bufferPos + 3]) << 16)
                    | (UInt32(out[bufferPos + 2]) << 8) | UInt32(out[bufferPos + 1])
                var dest: UInt32 = 0
                while true {
                    let position = base &+ UInt32(bufferPos)
                    dest = encoding ? position &+ src : src &- position
                    if prevMask == 0 { break }
                    let index = maskToBit[Int(prevMask)] * 8
                    let byte = UInt8((dest >> UInt32(24 - index)) & 0xFF)
                    if !testMSByte(byte) { break }
                    src = dest ^ ((1 << UInt32(32 - index)) &- 1)
                }
                out[bufferPos + 4] = UInt8((~(((dest >> 24) & 1) &- 1)) & 0xFF)
                out[bufferPos + 3] = UInt8((dest >> 16) & 0xFF)
                out[bufferPos + 2] = UInt8((dest >> 8) & 0xFF)
                out[bufferPos + 1] = UInt8(dest & 0xFF)
                bufferPos += 5
            } else {
                prevMask = ((prevMask << 1) & 0x7) | 1
                bufferPos += 1
            }
        }
        return out
    }

    /// ARM (A32) BCJ: undoes the branch offset pre-filtering.
    static func bcjArm(_ data: [UInt8]) -> [UInt8] {
        var out = data
        var i = 0
        let size = out.count
        while i + 4 <= size {
            if out[i + 3] == 0xEB {
                var src = UInt32(out[i]) | (UInt32(out[i + 1]) << 8) | (UInt32(out[i + 2]) << 16)
                src = src &<< 2
                let dest = src &- UInt32(truncatingIfNeeded: i + 8)
                let value = dest >> 2
                out[i] = UInt8(value & 0xFF)
                out[i + 1] = UInt8((value >> 8) & 0xFF)
                out[i + 2] = UInt8((value >> 16) & 0xFF)
                i += 4
                continue
            }
            i += 4
        }
        return out
    }

    static func delta(_ data: [UInt8], distance: Int) -> [UInt8] {
        guard distance > 0 else { return data }
        var out = data
        for index in 0..<out.count {
            let source = index >= distance ? out[index - distance] : 0
            out[index] = out[index] &+ source
        }
        return out
    }
}

// MARK: - .xz container

enum Xz {
    private struct Reader {
        let bytes: [UInt8]
        var pos = 0

        mutating func byte() throws -> UInt8 {
            guard pos < bytes.count else { throw LzmaError.corrupt("unexpected end of xz stream") }
            defer { pos += 1 }
            return bytes[pos]
        }

        mutating func bytes(_ count: Int) throws -> [UInt8] {
            guard pos + count <= bytes.count else { throw LzmaError.corrupt("truncated xz stream") }
            defer { pos += count }
            return Array(bytes[pos..<(pos + count)])
        }

        mutating func u32() throws -> UInt32 {
            let value = try bytes(4)
            return UInt32(value[0]) | (UInt32(value[1]) << 8) | (UInt32(value[2]) << 16) | (UInt32(value[3]) << 24)
        }

        mutating func varInt() throws -> Int {
            var result = 0
            var shift = 0
            while true {
                let byte = try byte()
                result |= Int(byte & 0x7F) << shift
                if byte & 0x80 == 0 { break }
                shift += 7
                if shift > 63 { throw LzmaError.corrupt("xz integer too long") }
            }
            return result
        }
    }

    static func isXz(_ data: [UInt8]) -> Bool {
        data.count > 6 && data[0] == 0xFD && data[1] == 0x37 && data[2] == 0x7A
            && data[3] == 0x58 && data[4] == 0x5A && data[5] == 0x00
    }

    /// Decodes a single-stream .xz file (the shape firmware uses). The index at the end gives the
    /// block sizes, so blocks without stored sizes still decode.
    /// Decodes the first block of a stream that is only partly available (a ranged read). The
    /// index and footer are missing, so decoding stops when the input runs out; what was produced
    /// is still valid for a magic check.
    static func decodePrefix(_ input: [UInt8], sink: @escaping (UnsafePointer<UInt8>, Int) -> Void) {
        guard isXz(input), input.count > 24 else { return }
        let headerSize = (Int(input[12]) + 1) * 4
        let start = 12 + headerSize
        guard start < input.count else { return }
        let output = LzmaOutput(dictSize: 1 << 26, sink: sink)
        try? Lzma2.decode(Array(input[start...]), into: output)
    }

    static func decompress(_ input: [UInt8], sink: (UnsafePointer<UInt8>, Int) -> Void) throws {
        var end = input.count
        while end > 0 && input[end - 1] == 0 { end -= 1 }
        guard end >= 12 else { throw LzmaError.corrupt("too short") }
        let footer = Array(input[(end - 12)..<end])
        guard footer[10] == 0x59, footer[11] == 0x5A else { throw LzmaError.corrupt("bad xz footer") }
        let backward = UInt32(footer[4]) | (UInt32(footer[5]) << 8) | (UInt32(footer[6]) << 16)
            | (UInt32(footer[7]) << 24)
        let indexEnd = end - 12
        let indexStart = indexEnd - (Int(backward) + 1) * 4
        guard indexStart >= 12 else { throw LzmaError.corrupt("bad xz index offset") }

        var reader = Reader(bytes: input)
        let header = try reader.bytes(6)
        guard header[0] == 0xFD, header[1] == 0x37, header[2] == 0x7A,
              header[3] == 0x58, header[4] == 0x5A, header[5] == 0x00 else {
            throw LzmaError.corrupt("bad xz magic")
        }
        let flags = try reader.bytes(2)
        _ = try reader.u32()
        let checkSizes = [0, 4, 4, 4, 8, 8, 8, 16, 16, 16, 32, 32, 32, 64, 64, 64]
        let checkSize = checkSizes[Int(flags[1] & 0x0F)]

        var indexReader = Reader(bytes: input)
        indexReader.pos = indexStart
        guard try indexReader.byte() == 0x00 else { throw LzmaError.corrupt("missing xz index") }
        let recordCount = try indexReader.varInt()
        var records: [(unpadded: Int, uncompressed: Int)] = []
        for _ in 0..<recordCount {
            let unpadded = try indexReader.varInt()
            let uncompressed = try indexReader.varInt()
            records.append((unpadded, uncompressed))
        }

        for record in records {
            guard reader.pos < indexStart else { throw LzmaError.corrupt("block past index") }
            let headerSizeByte = try reader.byte()
            let headerTotal = (Int(headerSizeByte) + 1) * 4
            // The size byte and the CRC32 are part of the block header size.
            let headerBody = try reader.bytes(headerTotal - 1)
            var block = Array(headerBody.dropLast(4))
            var blockReader = Reader(bytes: block)
            let blockFlags = try blockReader.byte()
            let filters = Int(blockFlags & 0x03) + 1
            let hasCompressedSize = (blockFlags & 0x40) != 0
            let hasUncompressedSize = (blockFlags & 0x80) != 0
            let storedCompressed = hasCompressedSize ? try blockReader.varInt() : nil
            let storedUncompressed = hasUncompressedSize ? try blockReader.varInt() : nil
            var filterList: [(id: Int, props: [UInt8])] = []
            for _ in 0..<filters {
                let id = try blockReader.varInt()
                let propsSize = try blockReader.varInt()
                let props = try blockReader.bytes(propsSize)
                filterList.append((id, props))
            }
            block = []

            let compressedSize = storedCompressed ?? (record.unpadded - headerTotal - checkSize)
            guard compressedSize >= 0 else { throw LzmaError.corrupt("bad block size") }
            let payload = try reader.bytes(compressedSize)
            let expected = storedUncompressed ?? record.uncompressed
            let plain = try decodeBlock(filters: filterList, payload: payload, expected: expected)
            if !plain.isEmpty {
                plain.withUnsafeBufferPointer { pointer in
                    sink(pointer.baseAddress!, plain.count)
                }
            }
            let padding = (4 - (reader.pos % 4)) % 4
            if padding > 0 { _ = try reader.bytes(padding) }
            _ = try reader.bytes(checkSize)
        }
        guard reader.pos <= indexStart else { throw LzmaError.corrupt("block overran the index") }
    }

    private static func decodeBlock(filters: [(id: Int, props: [UInt8])], payload: [UInt8],
                                    expected: Int) throws -> [UInt8] {
        guard let last = filters.last else { throw LzmaError.unsupported("empty filter chain") }
        var plain = [UInt8]()
        plain.reserveCapacity(min(expected, 64 << 20))
        let window = LzmaOutput(dictSize: 64 << 20) { pointer, count in
            plain.append(contentsOf: UnsafeBufferPointer(start: pointer, count: count))
        }
        switch last.id {
        case 0x21:
            try Lzma2.decode(payload, into: window)
        case 0x03:
            let distance = last.props.first.map { Int($0) + 1 } ?? 1
            var filtered = [UInt8]()
            let inner = LzmaOutput(dictSize: 1 << 20) { pointer, count in
                filtered.append(contentsOf: UnsafeBufferPointer(start: pointer, count: count))
            }
            try Lzma2.decode(payload, into: inner)
            inner.finish()
            plain = LzmaFilters.delta(filtered, distance: distance)
        default:
            throw LzmaError.unsupported("xz filter \(last.id)")
        }
        window.finish()
        for filter in filters.dropLast().reversed() {
            switch filter.id {
            case 0x03:
                let distance = filter.props.first.map { Int($0) + 1 } ?? 1
                plain = LzmaFilters.delta(plain, distance: distance)
            case 0x04:
                plain = LzmaFilters.bcjX86(plain)
            case 0x05:
                plain = LzmaFilters.bcjArm(plain)
            default:
                throw LzmaError.unsupported("xz filter \(filter.id)")
            }
        }
        if expected > 0 && plain.count != expected {
            throw LzmaError.corrupt("block size \(plain.count) != \(expected)")
        }
        return plain
    }

    static func decompress(_ input: [UInt8]) throws -> [UInt8] {
        var result = [UInt8]()
        try decompress(input) { pointer, count in
            result.append(contentsOf: UnsafeBufferPointer(start: pointer, count: count))
        }
        return result
    }
}
