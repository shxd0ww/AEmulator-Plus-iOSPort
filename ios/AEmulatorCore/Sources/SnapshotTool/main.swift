import AEmulatorCore
import Foundation

@main
struct SnapshotTool {
    static func main() {
        let args = CommandLine.arguments
        guard args.count >= 3 else {
            FileHandle.standardError.write(Data("usage: SnapshotTool overlay <backing-image> <output.qcow2> | data <image> [bytes]\n".utf8))
            exit(2)
        }
        do {
            if args[1] == "overlay" && args.count >= 4 {
                let backing = URL(fileURLWithPath: args[2])
                let output = URL(fileURLWithPath: args[3])
                let size = try FileManager.default.attributesOfItem(atPath: backing.path)[.size] as? NSNumber
                guard let size, size.intValue > 0 else { throw SnapshotError.invalidDataImage(backing.lastPathComponent) }
                try Qcow2Image.createOverlay(at: output, backingFile: backing, virtualSize: size.intValue)
                print("created \(output.path) backing=\(backing.lastPathComponent) virtual=\(size.intValue)")
            } else if args[1] == "data" {
                let output = URL(fileURLWithPath: args[2])
                let bytes = args.count > 3 ? (Int(args[3]) ?? 64 * 1024 * 1024) : 64 * 1024 * 1024
                try? FileManager.default.removeItem(at: output)
                try SystemImageBuilder.build(entries: [], read: { _ in Data() }, to: output,
                                             minimumBytes: bytes)
                print("created empty ext2 \(output.path) minimum=\(bytes)")
            } else {
                throw SnapshotError.invalidDataImage(args[1])
            }
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}
