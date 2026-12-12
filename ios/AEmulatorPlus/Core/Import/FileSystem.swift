// Read-only filesystems found inside Android firmware. Every reader exposes the same interface so
// the importer can verify a system image, list it and extract it without knowing the format.
import Foundation

struct FsNode {
    let path: String          // absolute path inside the image, no leading slash
    let isDirectory: Bool
    let size: Int64
    let mode: UInt32?
    let mtime: Date?
    var name: String { (path as NSString).lastPathComponent }
}

enum FsError: LocalizedError {
    case unsupported(String)
    case corrupt(String)

    var errorDescription: String? {
        switch self {
        case .unsupported(let detail): return "Filesystem: \(detail)"
        case .corrupt(let detail): return "Filesystem: \(detail)"
        }
    }
}

protocol ReadableFileSystem: AnyObject {
    var kind: String { get }
    var label: String? { get }
    var byteCount: Int64 { get }
    func list() throws -> [FsNode]
    func copyFile(_ path: String, to destination: URL, progress: ((Int64) -> Void)?) throws
    /// Symlink target for `path`, when the filesystem stores symlinks.
    func linkTarget(of path: String) -> String?
}

extension ReadableFileSystem {
    func linkTarget(of path: String) -> String? { nil }
}

extension ReadableFileSystem {
    func read(_ path: String, limit: Int = 4 << 20) -> Data? {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("aemu-fs-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        guard (try? copyFile(path, to: temp, progress: nil)) != nil else { return nil }
        guard let data = try? Data(contentsOf: temp, options: .mappedIfSafe) else { return nil }
        return data.prefix(limit)
    }

    func exists(_ path: String) -> Bool {
        (try? list())?.contains { $0.path == path } ?? false
    }

    func extract(to directory: URL, progress: ((String, Double) -> Void)? = nil) throws {
        let nodes = try list()
        for node in nodes where node.isDirectory {
            try? FileManager.default.createDirectory(at: directory.appendingPathComponent(Extraction.sanitized(node.path)),
                                                     withIntermediateDirectories: true)
        }
        let files = nodes.filter { !$0.isDirectory }
        for (index, node) in files.enumerated() {
            let target = directory.appendingPathComponent(Extraction.sanitized(node.path))
            let parent = target.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: parent.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else { continue }
            if let link = linkTarget(of: node.path) {
                try? FileManager.default.removeItem(at: target)
                try? FileManager.default.createSymbolicLink(atPath: target.path, withDestinationPath: link)
            } else {
                // A damaged image can name a file and a directory the same; the file wins and the
                // stale directory is dropped instead of failing the whole extraction.
                try? FileManager.default.removeItem(at: target)
                try copyFile(node.path, to: target, progress: nil)
            }
            progress?(node.path, Double(index + 1) / Double(max(files.count, 1)))
        }
    }
}

enum Extraction {
    /// A damaged or legacy image can carry names the host cannot create: control characters, a
    /// colon, a component longer than a file system allows, or a bare "." / "..".
    static func sanitized(_ path: String) -> String {
        path.split(separator: "/").map { component -> String in
            let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-+@,=#()[] ~!")
            let name = String(component.map { character -> Character in
                allowed.contains(character) ? character : "_"
            })
            if name == "." || name == ".." { return "_" }
            return name.count > 200 ? String(name.prefix(200)) : name
        }.joined(separator: "/")
    }
}

enum FileSystemFactory {
    /// Sniffs the superblock magic. The image is a plain (unsparsed) file.
    static func open(_ url: URL) -> ReadableFileSystem? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 4096)) ?? Data()
        let bytes = [UInt8](head)

        func u32(_ offset: Int) -> UInt32 {
            guard offset + 4 <= bytes.count else { return 0 }
            return UInt32(bytes[offset]) | (UInt32(bytes[offset + 1]) << 8)
                | (UInt32(bytes[offset + 2]) << 16) | (UInt32(bytes[offset + 3]) << 24)
        }

        func u16(_ offset: Int) -> UInt16 {
            guard offset + 2 <= bytes.count else { return 0 }
            return UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
        }

        if u32(0) == 0x7371_7368 { return SquashfsReader(url) }         // "hsqs"
        if u32(0) == 0x28CD_3D45 { return CramfsReader(url) }           // cramfs
        // The ext4 magic is a 16-bit field at 1024 + 0x38; the next field (s_state) is not zero
        // on a cleanly unmounted image, so this must not be read as a 32-bit word.
        if u16(1080) == 0xEF53 { return Ext4Reader2(url) }
        if u32(1024) == 0xF2F5_2010 { return F2fsReader(url) }          // f2fs
        if u32(1024) == 0xE0F5_E1E2 { return ErofsReader(url) }         // erofs
        if u32(0) == 0xED26_FF3A { return nil }                         // Android sparse, unsparse first
        if Yaffs2Reader.looksLikeYaffs(url) { return Yaffs2Reader(url) }
        return nil
    }

    static func describe(_ url: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "unreadable" }
        defer { try? handle.close() }
        let head = [UInt8]((try? handle.read(upToCount: 4096)) ?? Data())
        func u32(_ offset: Int) -> UInt32 {
            guard offset + 4 <= head.count else { return 0 }
            return UInt32(head[offset]) | (UInt32(head[offset + 1]) << 8)
                | (UInt32(head[offset + 2]) << 16) | (UInt32(head[offset + 3]) << 24)
        }
        switch u32(0) {
        case 0x7371_7368: return "squashfs"
        case 0x28CD_3D45: return "cramfs"
        case 0xED26_FF3A: return "android sparse"
        default: break
        }
        switch u32(1024) {
        case 0xF2F5_2010: return "f2fs"
        case 0xE0F5_E1E2: return "erofs"
        default: break
        }
        func u16(_ offset: Int) -> UInt16 {
            guard offset + 2 <= head.count else { return 0 }
            return UInt16(head[offset]) | (UInt16(head[offset + 1]) << 8)
        }
        if u16(1080) == 0xEF53 { return "ext4" }
        if Yaffs2Reader.looksLikeYaffs(url) { return "yaffs2" }
        return "unknown"
    }
}

/// Bridges the existing ext4 reader (which expects a memory-mapped Data) to the protocol.
final class Ext4Reader2: ReadableFileSystem {
    private let reader: Ext4Reader
    let kind = "ext4"
    let byteCount: Int64

    init?(_ url: URL) {
        guard let reader = Ext4Reader(url: url) else { return nil }
        self.reader = reader
        byteCount = Int64(reader.sb.blocksCount) * Int64(reader.sb.blockSize)
    }

    var label: String? { reader.sb.volumeName }

    func list() throws -> [FsNode] {
        var nodes: [FsNode] = []
        try walk(inode: 2, prefix: "", into: &nodes)
        return nodes
    }

    private func walk(inode: UInt32, prefix: String, into nodes: inout [FsNode]) throws {
        guard nodes.count < 200_000 else { throw FsError.corrupt("too many entries") }
        for entry in reader.list(inode) {
            if entry.name == "." || entry.name == ".." { continue }
            let path = prefix.isEmpty ? entry.name : prefix + "/" + entry.name
            let child = reader.inode(entry.inode)
            let isDirectory = (child.u16(at: 0) & 0xF000) == 0x4000
            nodes.append(FsNode(path: path, isDirectory: isDirectory,
                                size: isDirectory ? 0 : Int64(child.u32(at: 4)),
                                mode: UInt32(child.u16(at: 0)), mtime: nil))
            if isDirectory { try walk(inode: entry.inode, prefix: path, into: &nodes) }
        }
    }

    func copyFile(_ path: String, to destination: URL, progress: ((Int64) -> Void)?) throws {
        guard let inode = reader.inodeForPath(path) else { throw FsError.corrupt("missing \(path)") }
        guard let data = reader.readFile(inode, limit: 1 << 30) else {
            throw FsError.corrupt("cannot read \(path)")
        }
        try data.write(to: destination)
        progress?(Int64(data.count))
    }
}
