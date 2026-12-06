import AEmulatorCore
import Foundation

let args = CommandLine.arguments
guard args.count == 3 else {
    FileHandle.standardError.write(Data("usage: SystemImageTool <directory> <image>\n".utf8))
    exit(2)
}
let root = URL(fileURLWithPath: args[1], isDirectory: true)
let destination = URL(fileURLWithPath: args[2])
let fm = FileManager.default
var entries: [SystemImageEntry] = []
var contents: [String: Data] = [:]
if let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: nil) {
    for case let url as URL in enumerator {
        let relative = url.path.replacingOccurrences(of: root.path + "/", with: "")
        guard !relative.isEmpty else { continue }
        let attributes = try fm.attributesOfItem(atPath: url.path)
        let type = attributes[.type] as? FileAttributeType
        let isDirectory = type == .typeDirectory
        let isSymlink = type == .typeSymbolicLink
        let size: Int
        if isSymlink {
            size = (try? Data(contentsOf: url).count) ?? 0
        } else {
            size = (attributes[.size] as? NSNumber)?.intValue ?? 0
        }
        let permissions = (attributes[.posixPermissions] as? NSNumber)?.uint32Value ?? (isDirectory ? 0o755 : 0o644)
        let fullMode = (isDirectory ? 0o040000 : (isSymlink ? 0o120000 : 0o100000)) | (permissions & 0o7777)
        entries.append(SystemImageEntry(path: relative, mode: fullMode, size: size, isDirectory: isDirectory, isSymlink: isSymlink))
        if !isDirectory { contents[relative] = try Data(contentsOf: url) }
    }
}
try SystemImageBuilder.build(entries: entries, read: { contents[$0.path] ?? Data() }, to: destination)
print("wrote \(entries.count) entries to \(destination.path)")
