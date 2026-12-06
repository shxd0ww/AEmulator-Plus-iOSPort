import Foundation

/// How far a ROM is expected (or known) to get. A tier is only raised to
/// `bootsToHome` when a supervisor run recorded a home frame and boot completion.
public enum CompatTier: String, Codable, CaseIterable, Sendable {
    case bootsToHome
    case bootsWithIssues
    case bootsToRecovery
    case doesNotBoot
    case unsupported
    case untested

    public var title: String {
        switch self {
        case .bootsToHome: return "Boots to home"
        case .bootsWithIssues: return "Boots with issues"
        case .bootsToRecovery: return "Recovery only"
        case .doesNotBoot: return "Does not boot"
        case .unsupported: return "Unsupported"
        case .untested: return "Not tested"
        }
    }
}

public enum OemFamily: String, Codable, CaseIterable, Sendable {
    case samsung, xiaomi, huawei, oppo, vivo, oneplus, motorola, htc, sony, lg, nokia, google, other, unknown

    public var title: String {
        switch self {
        case .samsung: return "Samsung"
        case .xiaomi: return "Xiaomi"
        case .huawei: return "Huawei"
        case .oppo: return "OPPO / Realme"
        case .vivo: return "vivo"
        case .oneplus: return "OnePlus"
        case .motorola: return "Motorola"
        case .htc: return "HTC"
        case .sony: return "Sony"
        case .lg: return "LG"
        case .nokia: return "Nokia"
        case .google: return "Google / AOSP"
        case .other: return "Other OEM"
        case .unknown: return "Unknown"
        }
    }
}

public struct PartitionInfo: Codable, Equatable, Sendable {
    public var name: String
    public var path: String
    public var byteCount: Int64?
    public var container: String
    public var isSparse: Bool

    public init(name: String, path: String, byteCount: Int64? = nil, container: String, isSparse: Bool = false) {
        self.name = name
        self.path = path
        self.byteCount = byteCount
        self.container = container
        self.isSparse = isSparse
    }
}

/// The read-only inspector result. It never contains the ROM itself.
public struct RomReport: Codable, Equatable, Sendable {
    public static let schemaVersion = 1

    public var schema: Int
    public var sourceName: String
    public var format: FirmwareFormat
    public var architecture: KernelArchitecture?
    public var abi: String
    public var sdk: Int?
    public var release: String?
    public var oem: OemFamily
    public var brand: String
    public var model: String
    public var buildFingerprint: String
    public var treble: Bool
    public var systemAsRoot: Bool
    public var dynamicPartitions: Bool
    public var vendorImage: Bool
    public var forceEncryption: Bool
    public var dmVerity: Bool
    public var abSlots: Bool
    public var hasBootImage: Bool
    public var kernelArchitecture: KernelArchitecture?
    /// Real CPU name from ELF attributes (for example ARMv6), not a guess
    /// based only on the kernel machine field.
    public var cpuArchitecture: String?
    public var elfABI: ELFAnalysis?
    public var nativeIntegrity: NativeLibraryIntegrityReport?
    public var partitions: [PartitionInfo]
    public var initScripts: [String]
    public var fstabFiles: [String]
    public var properties: [String: String]
    public var findings: [String]
    public var compatibility: CompatTier
    public var inspectedAt: Date

    public init(
        schema: Int = RomReport.schemaVersion,
        sourceName: String,
        format: FirmwareFormat,
        architecture: KernelArchitecture? = nil,
        abi: String = "",
        sdk: Int? = nil,
        release: String? = nil,
        oem: OemFamily = .unknown,
        brand: String = "",
        model: String = "",
        buildFingerprint: String = "",
        treble: Bool = false,
        systemAsRoot: Bool = false,
        dynamicPartitions: Bool = false,
        vendorImage: Bool = false,
        forceEncryption: Bool = false,
        dmVerity: Bool = false,
        abSlots: Bool = false,
        hasBootImage: Bool = false,
        kernelArchitecture: KernelArchitecture? = nil,
        cpuArchitecture: String? = nil,
        elfABI: ELFAnalysis? = nil,
        nativeIntegrity: NativeLibraryIntegrityReport? = nil,
        partitions: [PartitionInfo] = [],
        initScripts: [String] = [],
        fstabFiles: [String] = [],
        properties: [String: String] = [:],
        findings: [String] = [],
        compatibility: CompatTier = .untested,
        inspectedAt: Date = Date()
    ) {
        self.schema = schema
        self.sourceName = sourceName
        self.format = format
        self.architecture = architecture
        self.abi = abi
        self.sdk = sdk
        self.release = release
        self.oem = oem
        self.brand = brand
        self.model = model
        self.buildFingerprint = buildFingerprint
        self.treble = treble
        self.systemAsRoot = systemAsRoot
        self.dynamicPartitions = dynamicPartitions
        self.vendorImage = vendorImage
        self.forceEncryption = forceEncryption
        self.dmVerity = dmVerity
        self.abSlots = abSlots
        self.hasBootImage = hasBootImage
        self.kernelArchitecture = kernelArchitecture
        self.cpuArchitecture = cpuArchitecture
        self.elfABI = elfABI
        self.nativeIntegrity = nativeIntegrity
        self.partitions = partitions
        self.initScripts = initScripts
        self.fstabFiles = fstabFiles
        self.properties = properties
        self.findings = findings
        self.compatibility = compatibility
        self.inspectedAt = inspectedAt
    }

    /// Stable key for a compat profile. Never include a host path or user data.
    public var fingerprint: String {
        if !buildFingerprint.isEmpty { return buildFingerprint }
        let name = brand.isEmpty ? oem.rawValue : brand
        return [name, model, architecture?.rawValue ?? abi, sdk.map(String.init) ?? "sdk?", release ?? ""]
            .filter { !$0.isEmpty }
            .joined(separator: "|")
    }

    public var architectureLabel: String {
        cpuArchitecture ?? elfABI?.displayName ?? architecture?.displayName ?? "unknown ABI"
    }

    public var summary: String {
        var pieces = [oem.title]
        if let sdk { pieces.append("SDK \(sdk)") }
        if architecture != nil { pieces.append(architectureLabel) }
        if treble { pieces.append("Treble") }
        if dynamicPartitions { pieces.append("dynamic") }
        if forceEncryption { pieces.append("encrypted") }
        if dmVerity { pieces.append("verity") }
        return pieces.joined(separator: " · ")
    }

    public func write(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(self).write(to: url)
    }

    public var unsupportedReason: String? {
        if compatibility != .unsupported { return nil }
        guard let architecture else { return "The ABI could not be identified." }
        switch architecture {
        case .arm64, .arm, .x86, .x86_64: return nil
        }
    }
}
