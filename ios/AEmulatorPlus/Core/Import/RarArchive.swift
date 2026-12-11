import Foundation

/// RAR extraction on top of the vendored libarchive, which decodes RAR 3 (RAR4) and RAR 5,
/// compressed or stored, including multi-volume sets that sit next to the archive.
enum RarArchive {
    struct Entry {
        let name: String
        let size: Int64
        let compressed: Bool
    }

    enum Failure: Error, CustomStringConvertible {
        case open(String)
        case nextHeader(String)
        case read(String)
        case noSystemImage

        var description: String {
            switch self {
            case .open(let detail): return "rar open: \(detail)"
            case .nextHeader(let detail): return "rar header: \(detail)"
            case .read(let detail): return "rar read: \(detail)"
            case .noSystemImage: return "rar: no system image inside"
            }
        }
    }

    static func entries(at url: URL) throws -> [Entry] {
        let handle = try open(url)
        defer { archive_read_free(handle) }
        var out: [Entry] = []
        while true {
            var entry: OpaquePointer?
            let status = archive_read_next_header(handle, &entry)
            if status == ARCHIVE_EOF { break }
            guard status == ARCHIVE_OK, let entry else {
                throw Failure.nextHeader(errorText(handle))
            }
            guard let name = archive_entry_pathname(entry).map({ String(cString: $0) }) else { continue }
            let filetype = Int(archive_entry_filetype(entry))
            if name.hasSuffix("/") || filetype == 0o040000 || filetype == 0o120000 {
                archive_read_data_skip(handle)
                continue
            }
            let size = archive_entry_size(entry)
            out.append(Entry(name: name, size: size, compressed: archive_filter_code(handle, 0) != ARCHIVE_FILTER_NONE))
            archive_read_data_skip(handle)
        }
        return out
    }

    /// Writes `member` to `destination`, replacing any existing file.
    static func extract(_ member: String, from url: URL, to destination: URL) throws {
        let handle = try open(url)
        defer { archive_read_free(handle) }
        var found = false
        while true {
            var entry: OpaquePointer?
            let status = archive_read_next_header(handle, &entry)
            if status == ARCHIVE_EOF { break }
            guard status == ARCHIVE_OK, let entry else { throw Failure.nextHeader(errorText(handle)) }
            let name = archive_entry_pathname(entry).map { String(cString: $0) } ?? ""
            guard name == member else {
                archive_read_data_skip(handle)
                continue
            }
            found = true
            FileManager.default.createFile(atPath: destination.path, contents: nil)
            guard let output = FileHandle(forWritingAtPath: destination.path) else {
                throw Failure.read("cannot write \(destination.lastPathComponent)")
            }
            defer { try? output.close() }
            var buffer = [UInt8](repeating: 0, count: 1 << 20)
            while true {
                let read = buffer.withUnsafeMutableBytes { pointer -> Int in
                    archive_read_data(handle, pointer.baseAddress, pointer.count)
                }
                if read == 0 { break }
                guard read > 0 else { throw Failure.read(errorText(handle)) }
                try output.write(contentsOf: Data(buffer[0..<read]))
            }
            return
        }
        if !found { throw Failure.read("\(member) is not in the archive") }
    }

    /// Extracts the largest member that looks like a system image, so a RAR of an Odin or
    /// recovery package yields something the boot path can use.
    static func extractSystem(from url: URL, to directory: URL) throws -> URL {
        let members = try entries(at: url)
        let images = members.filter { member in
            let lowered = member.name.lowercased()
            return ["system.img", "system.ext4", "system.img.ext4", "system.bin"].contains { lowered.hasSuffix($0) }
                || lowered.contains("system.img")
        }
        let pick = images.max(by: { $0.size < $1.size })
            ?? members.filter { $0.size > 16 << 20 }.max(by: { $0.size < $1.size })
        guard let chosen = pick else { throw Failure.noSystemImage }
        let destination = directory.appendingPathComponent("system.img")
        try extract(chosen.name, from: url, to: destination)
        return destination
    }

    private static func open(_ url: URL) throws -> OpaquePointer {
        guard let handle = archive_read_new() else { throw Failure.open("no reader") }
        archive_read_support_format_rar(handle)
        archive_read_support_format_rar5(handle)
        archive_read_support_filter_none(handle)
        archive_read_support_filter_gzip(handle)
        archive_read_support_filter_bzip2(handle)
        let status = archive_read_open_filename(handle, url.path, 1 << 20)
        guard status == ARCHIVE_OK else {
            let text = errorText(handle)
            archive_read_free(handle)
            throw Failure.open(text)
        }
        return handle
    }

    private static func errorText(_ handle: OpaquePointer) -> String {
        archive_error_string(handle).map { String(cString: $0) } ?? "unknown"
    }
}
