// Minimal protobuf wire-format reader. OTA payloads describe themselves with update_metadata.proto;
// only the fields the importer needs are decoded, everything else is skipped.
import Foundation

struct ProtoReader {
    private let bytes: [UInt8]
    private(set) var pos: Int

    init(_ bytes: [UInt8], pos: Int = 0) {
        self.bytes = bytes
        self.pos = pos
    }

    var isAtEnd: Bool { pos >= bytes.count }

    mutating func varint() throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while true {
            guard pos < bytes.count else { throw FsError.corrupt("protobuf varint") }
            let byte = bytes[pos]
            pos += 1
            result |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
            if shift > 63 { throw FsError.corrupt("protobuf varint overflow") }
        }
    }

    /// Returns (field number, wire type).
    mutating func tag() throws -> (field: Int, wire: Int) {
        let key = try varint()
        return (Int(key >> 3), Int(key & 0x07))
    }

    mutating func lengthDelimited() throws -> [UInt8] {
        let length = Int(try varint())
        guard length >= 0, pos + length <= bytes.count else {
            throw FsError.corrupt("protobuf length")
        }
        defer { pos += length }
        return Array(bytes[pos..<(pos + length)])
    }

    mutating func skip(wire: Int) throws {
        switch wire {
        case 0: _ = try varint()
        case 1:
            guard pos + 8 <= bytes.count else { throw FsError.corrupt("protobuf fixed64") }
            pos += 8
        case 2: _ = try lengthDelimited()
        case 5:
            guard pos + 4 <= bytes.count else { throw FsError.corrupt("protobuf fixed32") }
            pos += 4
        default: throw FsError.corrupt("protobuf wire type \(wire)")
        }
    }
}

extension Array where Element == UInt8 {
    /// Decodes a protobuf message, handing every field to the closure.
    func forEachProtoField(_ body: (Int, Int, inout ProtoReader) throws -> Bool) rethrows {
        var reader = ProtoReader(self)
        while !reader.isAtEnd {
            guard let (field, wire) = try? reader.tag() else { return }
            let handled = try body(field, wire, &reader)
            if !handled {
                guard (try? reader.skip(wire: wire)) != nil else { return }
            }
        }
    }

    func protoString() -> String { String(decoding: self, as: UTF8.self) }
}
