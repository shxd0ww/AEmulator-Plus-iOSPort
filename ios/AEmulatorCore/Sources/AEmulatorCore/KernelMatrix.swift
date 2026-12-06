import Foundation

public struct KernelEntry: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var architecture: KernelArchitecture
    public var sdkMin: Int
    public var sdkMax: Int
    public var config: String
    public var status: String

    public var isBuildOnDemand: Bool { status == "build-on-demand" }
}

public struct KernelCatalog: Codable, Sendable {
    public var schema: Int
    public var kernels: [KernelEntry]
}

public struct KernelSelection: Codable, Equatable, Sendable {
    public var family: String
    public var architecture: KernelArchitecture
    public var sdkRange: ClosedRange<Int>
    public var configPath: String
    public var status: String
    public var reason: String

    public var isAvailable: Bool { status == "bundled" }
}

public enum KernelMatrix {
    public static func load() -> [KernelEntry] {
        guard let url = Bundle.module.url(forResource: "kernels", withExtension: "json", subdirectory: "Kernels")
                ?? Bundle.module.url(forResource: "kernels", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let catalog = try? JSONDecoder().decode(KernelCatalog.self, from: data)
        else { return builtIn }
        return catalog.kernels
    }

    public static func select(for report: RomReport) -> KernelSelection {
        let architecture = report.architecture ?? report.kernelArchitecture ?? .arm
        let sdk = report.sdk ?? defaultSDK(for: architecture)
        let candidates = load().filter { $0.architecture == architecture }
        let exact = candidates.first { sdk >= $0.sdkMin && sdk <= $0.sdkMax }
        let fallback = candidates.min { abs($0.sdkMin - sdk) < abs($1.sdkMin - sdk) }
        guard let entry = exact ?? fallback else {
            return KernelSelection(family: "none", architecture: architecture, sdkRange: sdk...sdk,
                                   configPath: "", status: "missing", reason: "No kernel family is defined for this ABI.")
        }
        return KernelSelection(
            family: entry.id,
            architecture: architecture,
            sdkRange: entry.sdkMin...entry.sdkMax,
            configPath: entry.config,
            status: entry.status,
            reason: exact == nil
                ? "No exact kernel for SDK \(sdk); nearest family \(entry.id) selected."
                : "SDK \(sdk) matches \(entry.id)."
        )
    }

    private static func defaultSDK(for architecture: KernelArchitecture) -> Int {
        switch architecture {
        case .arm: return 25
        case .arm64: return 34
        case .x86, .x86_64: return 28
        }
    }

    public static let builtIn: [KernelEntry] = [
        KernelEntry(id: "android-3.4-arm32", architecture: .arm, sdkMin: 1, sdkMax: 8, config: "compat/kernel-configs/arm32-3.4.config", status: "build-on-demand"),
        KernelEntry(id: "android-4.19-arm32", architecture: .arm, sdkMin: 9, sdkMax: 28, config: "compat/kernel-configs/arm32-4.19.config", status: "bundled"),
        KernelEntry(id: "android-4.4-arm32", architecture: .arm, sdkMin: 20, sdkMax: 25, config: "compat/kernel-configs/arm32-4.4.config", status: "build-on-demand"),
        KernelEntry(id: "gki-4.19", architecture: .arm64, sdkMin: 29, sdkMax: 30, config: "compat/kernel-configs/arm64-4.19.config", status: "build-on-demand"),
        KernelEntry(id: "gki-5.10", architecture: .arm64, sdkMin: 31, sdkMax: 33, config: "compat/kernel-configs/arm64-5.10.config", status: "build-on-demand"),
        KernelEntry(id: "gki-5.15", architecture: .arm64, sdkMin: 34, sdkMax: 99, config: "compat/kernel-configs/arm64-5.15.config", status: "build-on-demand"),
        KernelEntry(id: "android-x86-4.19", architecture: .x86_64, sdkMin: 21, sdkMax: 99, config: "compat/kernel-configs/x86_64-4.19.config", status: "build-on-demand"),
    ]
}
