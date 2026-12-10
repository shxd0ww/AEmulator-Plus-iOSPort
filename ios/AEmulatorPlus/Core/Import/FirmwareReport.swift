// What the importer found inside a firmware archive: containers, partitions, the filesystem, the
// Android version and whether the files needed to boot are really there. The report is what the
// UI shows and what the tests assert on.
import Foundation

struct FirmwareReport {
    struct Partition {
        var name: String
        var bytes: Int64
        var filesystem: String?
    }

    struct Check {
        var path: String
        var present: Bool
    }

    var source = ""
    var container = ""
    var partitions: [Partition] = []
    var filesystem = ""
    var androidVersion = ""
    var apiLevel = 0
    var abi = ""
    var checks: [Check] = []
    var warnings: [String] = []
    var failures: [String] = []
    var entryCount = 0

    var isBootable: Bool { failures.isEmpty }

    var summary: String {
        var parts: [String] = []
        if !container.isEmpty { parts.append(container) }
        if !filesystem.isEmpty { parts.append(filesystem) }
        if !androidVersion.isEmpty { parts.append("Android \(androidVersion)") }
        if !abi.isEmpty { parts.append(abi) }
        if entryCount > 0 { parts.append("\(entryCount) files") }
        return parts.joined(separator: " · ")
    }
}

enum FirmwareInspector {
    /// A system partition image holds the tree at its root, so every path is checked with and
    /// without the `system/` prefix.
    static let keyPaths = [
        "system/build.prop", "build.prop", "system/system/build.prop",
        "system/framework/framework-res.apk", "system/framework",
        "system/bin/linker64", "bin/linker64", "system/bin/linker", "bin/linker",
        "system/bin/app_process", "bin/app_process", "system/framework/framework.jar",
        "framework/framework.jar",
    ]

    /// Opens a system image with whichever reader matches and fills in the report.
    static func inspectImage(_ url: URL, report: inout FirmwareReport) {
        guard let fs = FileSystemFactory.open(url) else {
            report.failures.append("unrecognised system image format")
            return
        }
        report.filesystem = fs.kind
        let nodes: [FsNode]
        do {
            nodes = try fs.list()
        } catch {
            report.failures.append("cannot read \(fs.kind): \(describe(error))")
            return
        }
        report.entryCount = nodes.count
        if nodes.isEmpty { report.failures.append("\(fs.kind) image has no entries") }
        let paths = Set(nodes.map { $0.path })
        for path in keyPaths {
            report.checks.append(.init(path: path, present: paths.contains(path)
                || paths.contains { $0.hasPrefix(path + "/") }))
        }
        if let data = readBuildProp(fs, paths: paths) {
            let props = BuildProp.parse(Data(data))
            let info = BuildProp.info(from: props)
            report.androidVersion = info.release
            report.apiLevel = info.api
            report.abi = info.abi
        }
        if report.abi.isEmpty {
            if paths.contains("system/bin/linker64") || paths.contains("bin/linker64") {
                report.abi = "arm64-v8a"
            } else if paths.contains("system/bin/linker") || paths.contains("bin/linker") {
                report.abi = "armeabi-v7a"
            }
        }
        // init lives in the boot ramdisk, not in /system: a system image proves it is Android by
        // carrying app_process and the framework jar.
        let framework = ["bin/app_process", "system/bin/app_process"]
        let jar = ["framework/framework.jar", "system/framework/framework.jar"]
        if !framework.contains(where: { paths.contains($0) }) && !jar.contains(where: { paths.contains($0) }) {
            report.failures.append("no app_process or framework.jar: this is not a bootable Android system")
        }
    }

    private static func readBuildProp(_ fs: ReadableFileSystem, paths: Set<String>) -> [UInt8]? {
        for candidate in ["system/build.prop", "build.prop", "system/system/build.prop"] {
            guard paths.contains(candidate) else { continue }
            let temp = FileManager.default.temporaryDirectory
                .appendingPathComponent("buildprop-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: temp) }
            if (try? fs.copyFile(candidate, to: temp, progress: nil)) != nil,
               let data = try? Data(contentsOf: temp) {
                return [UInt8](data)
            }
        }
        return nil
    }

    static func describe(_ error: Error) -> String {
        if let fsError = error as? FsError {
            switch fsError {
            case .corrupt(let detail): return "corrupt: \(detail)"
            case .unsupported(let detail): return "unsupported: \(detail)"
            }
        }
        return (error as NSError).localizedDescription
    }
}
