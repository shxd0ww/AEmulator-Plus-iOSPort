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
    print("cmdline=\(boot.commandLine)")
    print("system=\(boot.systemFileCount)")
} catch {
    FileHandle.standardError.write(Data("error: \(error.localizedDescription)\n".utf8))
    exit(1)
}
