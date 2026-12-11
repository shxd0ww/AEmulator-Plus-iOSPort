import Foundation

public struct ELFAnalysis: Codable, Equatable, Sendable {
    public let bitness: Int
    public let machine: UInt16
    public let eabiVersion: Int
    public let interpreter: String?
    public let cpuArchitecture: Int?
    public let cpuArchitectureName: String?
    public let cpuProfile: String?
    public let attributes: [Int: Int]
    public let needed: [String]
    public let soname: String?
    public let isDynamic: Bool

    public init(bitness: Int, machine: UInt16, eabiVersion: Int, interpreter: String?,
                cpuArchitecture: Int?, cpuArchitectureName: String?, cpuProfile: String?,
                attributes: [Int: Int], needed: [String], soname: String?, isDynamic: Bool) {
        self.bitness = bitness
        self.machine = machine
        self.eabiVersion = eabiVersion
        self.interpreter = interpreter
        self.cpuArchitecture = cpuArchitecture
        self.cpuArchitectureName = cpuArchitectureName
        self.cpuProfile = cpuProfile
        self.attributes = attributes
        self.needed = needed
        self.soname = soname
        self.isDynamic = isDynamic
    }

    public var isARM: Bool { machine == 40 }
    public var isOldARM: Bool { isARM && (cpuArchitecture ?? 10) <= 6 }
    public var displayName: String {
        var pieces: [String] = []
        if let cpuArchitectureName { pieces.append(cpuArchitectureName) }
        else if isARM { pieces.append(bitness == 64 ? "ARM64" : "ARM32") }
        if isARM { pieces.append("EABI\(eabiVersion)") }
        if let cpuProfile { pieces.append("profile \(cpuProfile)") }
        return pieces.joined(separator: " ")
    }

    public static func cpuArchitectureName(_ value: Int) -> String {
        switch value {
        case 0: return "Pre-v4"
        case 1: return "ARMv4"
        case 2: return "ARMv4T"
        case 3: return "ARMv5T"
        case 4: return "ARMv5TE"
        case 5: return "ARMv5TEJ"
        case 6: return "ARMv6"
        case 7: return "ARMv6KZ"
        case 8: return "ARMv6T2"
        case 9: return "ARMv6K"
        case 10: return "ARMv7"
        case 11: return "ARMv6-M"
        case 12: return "ARMv6S-M"
        case 13: return "ARMv7E-M"
        case 14: return "ARMv8"
        case 15: return "ARMv8-R"
        case 16: return "ARMv8-M.baseline"
        case 17: return "ARMv8-M.mainline"
        case 18: return "ARMv8.1-A"
        case 19: return "ARMv8.2-A"
        case 20: return "ARMv8.3-A"
        case 21: return "ARMv8.4-A"
        case 22: return "ARMv8.5-A"
        case 23: return "ARMv8.6-A"
        default: return "ARM arch \(value)"
        }
    }
}

public enum ELFAnalyzer {
    public static func analyze(_ data: Data) -> ELFAnalysis? {
        let bytes = [UInt8](data)
        guard bytes.count >= 52, bytes[0] == 0x7F, bytes[1] == 0x45,
              bytes[2] == 0x4C, bytes[3] == 0x46 else { return nil }
        let is64 = bytes[4] == 2
        let little = bytes[5] == 1
        guard bytes[4] == 1 || is64 else { return nil }
        guard little else { return nil }
        let headerSize = is64 ? 64 : 52
        guard bytes.count >= headerSize else { return nil }

        let machine = u16(bytes, 18)
        let eabi = is64 ? 0 : Int(u32(bytes, 36) >> 24)
        let phoff = is64 ? Int(u64(bytes, 32)) : Int(u32(bytes, 28))
        let phentsize = Int(u16(bytes, is64 ? 54 : 42))
        let phnum = Int(u16(bytes, is64 ? 56 : 44))
        let shoff = is64 ? Int(u64(bytes, 40)) : Int(u32(bytes, 32))
        let shentsize = Int(u16(bytes, is64 ? 58 : 46))
        let shnum = Int(u16(bytes, is64 ? 60 : 48))
        let shstrndx = Int(u16(bytes, is64 ? 62 : 50))

        var interpreter: String?
        if phoff > 0, phentsize >= (is64 ? 56 : 32), phnum > 0, phnum < 4096 {
            for index in 0..<phnum {
                let base = phoff + index * phentsize
                guard base + (is64 ? 56 : 32) <= bytes.count else { break }
                let type = u32(bytes, base)
                if type == 3 { // PT_INTERP
                    let offset = is64 ? Int(u64(bytes, base + 8)) : Int(u32(bytes, base + 4))
                    interpreter = cString(bytes, offset)
                }
            }
        }

        var sections: [(name: String, type: UInt32, offset: Int, size: Int, link: Int, entsize: Int)] = []
        var shstr = ""
        if shoff > 0, shentsize >= (is64 ? 64 : 40), shnum > 0, shnum < 4096 {
            if shstrndx < shnum {
                let base = shoff + shstrndx * shentsize
                if base + shentsize <= bytes.count {
                    let offset = is64 ? Int(u64(bytes, base + 24)) : Int(u32(bytes, base + 16))
                    shstr = cString(bytes, offset) ?? ""
                }
            }
            for index in 0..<shnum {
                let base = shoff + index * shentsize
                guard base + shentsize <= bytes.count else { break }
                let nameOffset = Int(u32(bytes, base))
                let type = u32(bytes, base + 4)
                let offset = is64 ? Int(u64(bytes, base + 24)) : Int(u32(bytes, base + 16))
                let size = is64 ? Int(u64(bytes, base + 32)) : Int(u32(bytes, base + 20))
                let link = Int(u32(bytes, base + (is64 ? 40 : 24)))
                let entsize = is64 ? Int(u64(bytes, base + 56)) : Int(u32(bytes, base + 36))
                let name = stringAt(bytes, base: 0, stringTableOffset: nameOffset, table: shstr) ?? ""
                sections.append((name, type, offset, size, link, entsize))
            }
        }

        var attributes: [Int: Int] = [:]
        var cpuArch: Int?
        var cpuProfile: String?
        if let section = sections.first(where: { $0.name == ".ARM.attributes" || $0.type == 0x7000_0003 }) {
            let end = min(bytes.count, section.offset + section.size)
            attributes = parseAttributes(bytes, start: section.offset, end: end)
            cpuArch = attributes[6]
            if let profile = attributes[7] { cpuProfile = String(UnicodeScalar(UInt8(truncatingIfNeeded: profile))) }
        }

        var needed: [String] = []
        var soname: String?
        if let dynamic = sections.first(where: { $0.type == 6 }),
           dynamic.link < sections.count {
            let strtab = sections[dynamic.link]
            var offset = dynamic.offset
            let end = min(bytes.count, dynamic.offset + dynamic.size)
            let entrySize = dynamic.entsize > 0 ? dynamic.entsize : (is64 ? 16 : 8)
            while offset + entrySize <= end {
                let tag = is64 ? u64(bytes, offset) : UInt64(u32(bytes, offset))
                let value = is64 ? Int(u64(bytes, offset + 8)) : Int(u32(bytes, offset + 4))
                if tag == 0 { break }
                if tag == 1, let string = stringAt(bytes, base: 0, stringTableOffset: value, tableData: strtab, bytes: bytes) {
                    needed.append(string)
                }
                if tag == 14, let string = stringAt(bytes, base: 0, stringTableOffset: value, tableData: strtab, bytes: bytes) {
                    soname = string
                }
                offset += entrySize
            }
        }

        return ELFAnalysis(
            bitness: is64 ? 64 : 32,
            machine: machine,
            eabiVersion: eabi,
            interpreter: interpreter,
            cpuArchitecture: cpuArch,
            cpuArchitectureName: cpuArch.map(ELFAnalysis.cpuArchitectureName),
            cpuProfile: cpuProfile,
            attributes: attributes,
            needed: needed,
            soname: soname,
            isDynamic: !needed.isEmpty || soname != nil
        )
    }

    private static func parseAttributes(_ bytes: [UInt8], start: Int, end: Int) -> [Int: Int] {
        var offset = start
        var result: [Int: Int] = [:]
        while offset + 4 <= end {
            let length = Int(u32(bytes, offset))
            guard length >= 5, offset + length <= end else { break }
            let vendorStart = offset + 4
            guard let vendorEnd = bytes[vendorStart..<offset + length].firstIndex(of: 0) else { break }
            let vendor = String(decoding: bytes[vendorStart..<vendorEnd], as: UTF8.self)
            var cursor = vendorEnd + 1
            if vendor == "aeabi" {
                while cursor < offset + length {
                    guard let tag = uleb(bytes, &cursor, end: offset + length) else { break }
                    guard let value = uleb(bytes, &cursor, end: offset + length) else { break }
                    if tag == 1 { continue }
                    result[tag] = value
                }
            }
            offset += length
        }
        return result
    }

    private static func uleb(_ bytes: [UInt8], _ cursor: inout Int, end: Int) -> Int? {
        var result = 0
        var shift = 0
        while cursor < end {
            let byte = Int(bytes[cursor]); cursor += 1
            result |= (byte & 0x7f) << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
            if shift > 28 { return nil }
        }
        return nil
    }

    private static func cString(_ bytes: [UInt8], _ offset: Int) -> String? {
        guard offset >= 0, offset < bytes.count else { return nil }
        let end = bytes[offset...].firstIndex(of: 0) ?? bytes.count
        return String(decoding: bytes[offset..<end], as: UTF8.self)
    }

    private static func stringAt(_ bytes: [UInt8], base: Int, stringTableOffset: Int, table: String) -> String? {
        guard !table.isEmpty else { return nil }
        let tableBytes = Array(table.utf8)
        return cString(tableBytes, stringTableOffset)
    }

    private static func stringAt(_ bytes: [UInt8], base: Int, stringTableOffset: Int,
                                 tableData: (name: String, type: UInt32, offset: Int, size: Int, link: Int, entsize: Int),
                                 bytes unused: [UInt8]) -> String? {
        guard tableData.offset >= 0, tableData.offset + stringTableOffset < bytes.count else { return nil }
        return cString(bytes, tableData.offset + stringTableOffset)
    }

    private static func u16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        guard offset + 2 <= bytes.count else { return 0 }
        return UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
    }
    private static func u32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        guard offset + 4 <= bytes.count else { return 0 }
        return UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8
            | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
    }
    private static func u64(_ bytes: [UInt8], _ offset: Int) -> UInt64 {
        UInt64(u32(bytes, offset)) | UInt64(u32(bytes, offset + 4)) << 32
    }
}

public struct NativeLibraryIntegrityReport: Codable, Equatable, Sendable {
    public var checkedBinaries: [String]
    public var missingLibraries: [String]
    public var zeroLengthFiles: [String]
    public var nonELFFiles: [String]
    public var truncatedFiles: [String]
    public var unresolvedNeeded: [String]

    public init(checkedBinaries: [String] = [], missingLibraries: [String] = [],
                zeroLengthFiles: [String] = [], nonELFFiles: [String] = [],
                truncatedFiles: [String] = [], unresolvedNeeded: [String] = []) {
        self.checkedBinaries = checkedBinaries
        self.missingLibraries = missingLibraries
        self.zeroLengthFiles = zeroLengthFiles
        self.nonELFFiles = nonELFFiles
        self.truncatedFiles = truncatedFiles
        self.unresolvedNeeded = unresolvedNeeded
    }

    public var isHealthy: Bool {
        missingLibraries.isEmpty && zeroLengthFiles.isEmpty && nonELFFiles.isEmpty
            && truncatedFiles.isEmpty && unresolvedNeeded.isEmpty
    }

    public var summary: String {
        if isHealthy { return "All checked native binaries and DT_NEEDED libraries are complete." }
        var pieces: [String] = []
        if !missingLibraries.isEmpty { pieces.append("missing: \(missingLibraries.prefix(4).joined(separator: ", "))") }
        if !zeroLengthFiles.isEmpty { pieces.append("zero-length: \(zeroLengthFiles.prefix(4).joined(separator: ", "))") }
        if !nonELFFiles.isEmpty { pieces.append("not ELF: \(nonELFFiles.prefix(4).joined(separator: ", "))") }
        if !truncatedFiles.isEmpty { pieces.append("truncated: \(truncatedFiles.prefix(4).joined(separator: ", "))") }
        if !unresolvedNeeded.isEmpty { pieces.append("unresolved DT_NEEDED: \(unresolvedNeeded.prefix(4).joined(separator: ", "))") }
        return pieces.joined(separator: "; ")
    }
}

public enum NativeLibraryIntegrity {
    public static let defaultBinaries = [
        "system/bin/servicemanager", "system/bin/installd", "system/bin/keystore",
        "system/bin/debuggerd", "system/bin/app_process", "system/bin/surfaceflinger",
        "system/bin/linker",
    ]

    /// `declaredSizes` comes from the container (ZIP/TAR) and catches a packer
    /// that wrote fewer bytes than the archive says.
    public static func check(binaries: [String: Data], libraries: [String: Data],
                             declaredSizes: [String: Int] = [:]) -> NativeLibraryIntegrityReport {
        var report = NativeLibraryIntegrityReport()
        var available: [String: Data] = [:]
        for (path, data) in libraries { available[path] = data }
        for (path, data) in binaries { available[path] = data }

        for (path, data) in available {
            if data.isEmpty { report.zeroLengthFiles.append(path) }
            if let declared = declaredSizes[path], declared > data.count { report.truncatedFiles.append(path) }
        }

        for path in defaultBinaries where binaries[path] != nil {
            report.checkedBinaries.append(path)
        }
        if report.checkedBinaries.isEmpty {
            report.checkedBinaries = binaries.keys.sorted().prefix(8).map { $0 }
        }

        for path in report.checkedBinaries {
            guard let data = binaries[path], !data.isEmpty else { continue }
            guard let elf = ELFAnalyzer.analyze(data) else {
                report.nonELFFiles.append(path)
                continue
            }
            for needed in elf.needed {
                if !resolves(needed, in: available) {
                    report.unresolvedNeeded.append("\(path) -> \(needed)")
                }
            }
        }
        report.missingLibraries = Array(Set(report.missingLibraries)).sorted()
        report.zeroLengthFiles = Array(Set(report.zeroLengthFiles)).sorted()
        report.nonELFFiles = Array(Set(report.nonELFFiles)).sorted()
        report.truncatedFiles = Array(Set(report.truncatedFiles)).sorted()
        report.unresolvedNeeded = Array(Set(report.unresolvedNeeded)).sorted()
        return report
    }

    private static func resolves(_ name: String, in available: [String: Data]) -> Bool {
        if available[name] != nil { return true }
        let suffix = "/" + (name as NSString).lastPathComponent
        return available.keys.contains { $0.hasSuffix(suffix) || $0.hasSuffix(name) }
    }
}
