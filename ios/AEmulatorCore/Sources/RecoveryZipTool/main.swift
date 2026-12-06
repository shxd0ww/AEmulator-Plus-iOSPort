import AEmulatorCore
import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif

let arguments = CommandLine.arguments
guard arguments.count == 3 else {
    FileHandle.standardError.write(Data("usage: RecoveryZipTool <zip> <output-directory>\n".utf8))
    exit(2)
}

do {
    let boot = try RecoveryZip.prepare(
        zipURL: URL(fileURLWithPath: arguments[1]),
        outputDirectory: URL(fileURLWithPath: arguments[2])
    )
    print("arch=\(boot.architecture.rawValue)")
    print("kernel=\(boot.kernelURL.path)")
    print("ramdisk=\(boot.ramdiskURL.path)")
    print("system-image=\(boot.systemImageURL.path)")
    print("vendor-init-bytes=\(boot.vendorInit.count)")
    print("cmdline=\(boot.commandLine)")

    if let assetsPath = ProcessInfo.processInfo.environment["AEMU_BOOT_ASSETS"] {
        let assetsURL = URL(fileURLWithPath: assetsPath, isDirectory: true)
        let assets = BootRamdiskAssets(
            initBinary: try Data(contentsOf: assetsURL.appendingPathComponent("aemu-init")),
            initRC: try String(contentsOf: assetsURL.appendingPathComponent("init.rc"), encoding: .utf8),
            ueventdRC: try String(contentsOf: assetsURL.appendingPathComponent("ueventd.rc"), encoding: .utf8),
            defaultProp: try String(contentsOf: assetsURL.appendingPathComponent("default.prop"), encoding: .utf8),
            goldfishRC: try String(contentsOf: assetsURL.appendingPathComponent("init.goldfish.rc"), encoding: .utf8)
        )
        let initramfs = GenericBootRamdisk.build(vendorInit: boot.vendorInit, assets: assets)
        let output = URL(fileURLWithPath: arguments[2], isDirectory: true)
            .appendingPathComponent("initramfs.cpio")
        try initramfs.write(to: output)
        print("initramfs=\(output.path)")
    }
    print("system=\(boot.systemFileCount)")
} catch {
    FileHandle.standardError.write(Data("error: \(error.localizedDescription)\n".utf8))
    exit(1)
}
