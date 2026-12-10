// LZO1X decompressor (lzo1x_decompress_safe). Squashfs stores lzo blocks as raw lzo1x streams,
// and Android vendor images occasionally ship them.
import Foundation

enum Lzo {
    private enum Step {
        case top, match, firstLiteralRun, matchDone, matchNext, end
    }

    static func decompress(_ input: [UInt8], expected: Int) throws -> [UInt8] {
        guard !input.isEmpty else { throw FsError.corrupt("lzo: empty input") }
        var out: [UInt8] = []
        out.reserveCapacity(max(expected, 1))
        var ip = 0
        let end = input.count
        var t = 0

        func byte() throws -> Int {
            guard ip < end else { throw FsError.corrupt("lzo: input overrun") }
            defer { ip += 1 }
            return Int(input[ip])
        }

        func literals(_ count: Int) throws {
            guard count >= 0, count <= end - ip else { throw FsError.corrupt("lzo: literal overrun") }
            out.append(contentsOf: input[ip..<(ip + count)])
            ip += count
        }

        func match(distance: Int, length: Int) throws {
            guard distance > 0, distance <= out.count, length >= 0 else {
                throw FsError.corrupt("lzo: bad match")
            }
            var source = out.count - distance
            for _ in 0..<length {
                out.append(out[source])
                source += 1
            }
        }

        var step: Step
        if input[0] > 17 {
            t = Int(input[0]) - 17
            ip = 1
            try literals(t)
            if t < 4 {
                t = try byte()
                step = .match
            } else {
                step = .firstLiteralRun
            }
        } else {
            step = .top
        }

        while true {
            switch step {
            case .top:
                t = try byte()
                if t >= 16 { step = .match; continue }
                if t == 0 {
                    while ip < end, input[ip] == 0 { t += 255; ip += 1 }
                    t += 15 + (try byte())
                }
                try literals(t + 3)
                step = .firstLiteralRun

            case .firstLiteralRun:
                t = try byte()
                if t >= 16 { step = .match; continue }
                let distance = 0x0801 + (t >> 2) + ((try byte()) << 2)
                try match(distance: distance, length: 3)
                step = .matchDone

            case .match:
                if t >= 64 {
                    let distance = 1 + ((t >> 2) & 7) + ((try byte()) << 3)
                    try match(distance: distance, length: (t >> 5) + 1)
                    step = .matchDone
                } else if t >= 32 {
                    t &= 31
                    if t == 0 {
                        while ip < end, input[ip] == 0 { t += 255; ip += 1 }
                        t += 31 + (try byte())
                    }
                    guard ip + 2 <= end else { throw FsError.corrupt("lzo: match offset overrun") }
                    let word = Int(input[ip]) | (Int(input[ip + 1]) << 8)
                    ip += 2
                    try match(distance: 1 + (word >> 2), length: t + 2)
                    step = .matchDone
                } else if t >= 16 {
                    var length = t & 7
                    let high = (t & 8) << 11
                    if length == 0 {
                        while ip < end, input[ip] == 0 { length += 255; ip += 1 }
                        length += 7 + (try byte())
                    }
                    guard ip + 2 <= end else { throw FsError.corrupt("lzo: match offset overrun") }
                    let word = Int(input[ip]) | (Int(input[ip + 1]) << 8)
                    ip += 2
                    let base = high + (word >> 2)
                    if base == 0 { step = .end; continue }
                    try match(distance: base + 0x4000, length: length + 2)
                    step = .matchDone
                } else {
                    let distance = 1 + (t >> 2) + ((try byte()) << 2)
                    try match(distance: distance, length: 2)
                    step = .matchDone
                }

            case .matchDone:
                let trailing = ip >= 2 ? Int(input[ip - 2]) & 3 : 0
                if trailing == 0 {
                    step = .top
                } else {
                    t = trailing
                    step = .matchNext
                }

            case .matchNext:
                try literals(t)
                t = try byte()
                step = .match

            case .end:
                return out
            }
        }
    }
}
