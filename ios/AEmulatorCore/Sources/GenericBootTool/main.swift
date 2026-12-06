import AEmulatorCore
import Foundation

@main
struct GenericBootTool {
    static func main() {
        let args = CommandLine.arguments
        guard args.count >= 5 else {
            FileHandle.standardError.write(Data("usage: GenericBootTool <rom> <output-dir> <kernel> <boot-assets-dir>\n".utf8))
            exit(2)
        }
        let rom = URL(fileURLWithPath: args[1])
        let output = URL(fileURLWithPath: args[2])
        let kernel = URL(fileURLWithPath: args[3])
        let assetsDir = URL(fileURLWithPath: args[4])
        do {
            let assets = try BootRamdiskAssets(
                initBinary: Data(contentsOf: assetsDir.appendingPathComponent("aemu-init")),
                initRC: String(contentsOf: assetsDir.appendingPathComponent("init.rc"), encoding: .utf8),
                ueventdRC: String(contentsOf: assetsDir.appendingPathComponent("ueventd.rc"), encoding: .utf8),
                defaultProp: String(contentsOf: assetsDir.appendingPathComponent("default.prop"), encoding: .utf8),
                goldfishRC: String(contentsOf: assetsDir.appendingPathComponent("init.goldfish.rc"), encoding: .utf8)
            )
            let prepared = try GenericBootPipeline.prepare(
                romURL: rom, outputDirectory: output, kernelURL: kernel, assets: assets
            )
            let summary: [String: Any] = [
                "format": prepared.format.rawValue,
                "architecture": prepared.report.kernelArchitecture?.rawValue ?? "unknown",
                "kernel_family": prepared.kernel.family,
                "hardware": prepared.hardware,
                "system_image": prepared.systemImageURL?.path ?? "",
                "initrd": prepared.initrdURL.path,
                "data_image": prepared.dataImageURL.path,
                "cmdline": prepared.cmdline,
                "is_direct_iso": prepared.isDirectISO,
                "notes": prepared.notes,
            ]
            let json = try JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys])
            FileHandle.standardOutput.write(json)
            FileHandle.standardOutput.write(Data("\n".utf8))
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}
