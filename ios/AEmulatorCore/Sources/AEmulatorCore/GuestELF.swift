import Foundation

public enum GuestELFError: Error, Equatable, Sendable {
    case tooShort
    case badMagic
    case unsupportedClass
    case unsupportedEndianness
    case unsupportedMachine(UInt16)
    case unsupportedType(UInt16)
    case badHeader
    case badProgramHeader
}

public struct GuestELFSegment: Equatable, Sendable {
    public let virtualAddress: UInt32
    public let fileOffset: UInt32
    public let fileSize: UInt32
    public let memorySize: UInt32
    public let flags: UInt32

    public init(virtualAddress: UInt32, fileOffset: UInt32, fileSize: UInt32, memorySize: UInt32, flags: UInt32) {
        self.virtualAddress = virtualAddress
        self.fileOffset = fileOffset
        self.fileSize = fileSize
        self.memorySize = memorySize
        self.flags = flags
    }
}

/// Minimal ELF32 little-endian ARM loader used by the user-mode host layer.
/// It only reads the loadable segments; execution and syscall translation are
/// separate stages.
public struct GuestELF: Equatable, Sendable {
    public let entryPoint: UInt32
    public let machine: UInt16
    public let segments: [GuestELFSegment]

    public init(entryPoint: UInt32, machine: UInt16, segments: [GuestELFSegment]) {
        self.entryPoint = entryPoint
        self.machine = machine
        self.segments = segments
    }

    public static func parse(_ data: Data) throws -> GuestELF {
        let bytes = [UInt8](data)
        guard bytes.count >= 52 else { throw GuestELFError.tooShort }
        guard bytes[0] == 0x7F, bytes[1] == 0x45, bytes[2] == 0x4C, bytes[3] == 0x46 else {
            throw GuestELFError.badMagic
        }
        guard bytes[4] == 1 else { throw GuestELFError.unsupportedClass }
        guard bytes[5] == 1 else { throw GuestELFError.unsupportedEndianness }

        let type = read16(bytes, 16)
        guard type == 2 || type == 3 else { throw GuestELFError.unsupportedType(type) }
        let machine = read16(bytes, 18)
        guard machine == 40 else { throw GuestELFError.unsupportedMachine(machine) }

        let entry = read32(bytes, 24)
        let programOffset = read32(bytes, 28)
        let programEntrySize = read16(bytes, 42)
        let programCount = read16(bytes, 44)
        guard programEntrySize >= 32, programCount > 0, programCount <= 1024 else {
            throw GuestELFError.badHeader
        }

        var segments: [GuestELFSegment] = []
        for index in 0..<Int(programCount) {
            let base = Int(programOffset) + index * Int(programEntrySize)
            guard base >= 0, base + 32 <= bytes.count else { throw GuestELFError.badProgramHeader }
            let type = read32(bytes, base)
            guard type == 1 else { continue }
            let offset = read32(bytes, base + 4)
            let virtualAddress = read32(bytes, base + 8)
            let fileSize = read32(bytes, base + 16)
            let memorySize = read32(bytes, base + 20)
            let flags = read32(bytes, base + 24)
            guard fileSize <= memorySize else { throw GuestELFError.badProgramHeader }
            guard UInt64(offset) + UInt64(fileSize) <= UInt64(bytes.count) else {
                throw GuestELFError.badProgramHeader
            }
            guard UInt64(virtualAddress) + UInt64(memorySize) <= UInt64(UInt32.max) else {
                throw GuestELFError.badProgramHeader
            }
            segments.append(
                GuestELFSegment(
                    virtualAddress: virtualAddress,
                    fileOffset: offset,
                    fileSize: fileSize,
                    memorySize: memorySize,
                    flags: flags
                )
            )
        }
        guard !segments.isEmpty else { throw GuestELFError.badProgramHeader }
        return GuestELF(entryPoint: entry, machine: machine, segments: segments)
    }

    private static func read16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
    }

    private static func read32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | UInt32(bytes[offset + 1]) << 8
            | UInt32(bytes[offset + 2]) << 16
            | UInt32(bytes[offset + 3]) << 24
    }
}
