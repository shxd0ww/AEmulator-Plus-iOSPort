import Foundation

/// A parsed subset of an Android edify `updater-script`.
///
/// Recovery ZIPs do not reliably store Unix modes or owners. The script is the
/// authoritative source for those attributes, so the importer has to replay it
/// instead of trusting the ZIP central directory alone.
public enum EdifyCommand: Equatable, Sendable {
    case setPerm(uid: UInt32, gid: UInt32, mode: UInt32, paths: [String])
    case setPermRecursive(uid: UInt32, gid: UInt32, dirMode: UInt32, fileMode: UInt32, paths: [String])
    case setMetadata(path: String, values: [String: String])
    case setMetadataRecursive(path: String, values: [String: String])
    case symlink(target: String, links: [String])
    case delete(paths: [String])
    case deleteRecursive(paths: [String])
    case packageExtractDir(source: String, destination: String)
    case packageExtractFile(source: String, destination: String)
    case ignored(name: String, arguments: [String])
}

public enum EdifyScript {
    public static func parse(_ text: String) -> [EdifyCommand] {
        let source = stripComments(text)
        var commands: [EdifyCommand] = []
        var index = source.startIndex

        while index < source.endIndex {
            skipWhitespace(source, &index)
            guard index < source.endIndex else { break }
            if source[index] == ";" {
                index = source.index(after: index)
                continue
            }
            let nameStart = index
            while index < source.endIndex,
                  source[index].isLetter || source[index].isNumber || source[index] == "_" {
                index = source.index(after: index)
            }
            let name = String(source[nameStart..<index])
            skipWhitespace(source, &index)
            guard !name.isEmpty, index < source.endIndex, source[index] == "(" else {
                if index < source.endIndex { index = source.index(after: index) }
                continue
            }
            index = source.index(after: index)
            let argumentStart = index
            var depth = 1
            var quoted = false
            var escaped = false
            while index < source.endIndex {
                let character = source[index]
                if escaped {
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == "\"" {
                    quoted.toggle()
                } else if !quoted {
                    if character == "(" {
                        depth += 1
                    } else if character == ")" {
                        depth -= 1
                        if depth == 0 { break }
                    }
                }
                index = source.index(after: index)
            }
            guard index < source.endIndex else { break }
            let argumentText = String(source[argumentStart..<index])
            index = source.index(after: index)
            if index < source.endIndex, source[index] == ";" {
                index = source.index(after: index)
            }
            let arguments = splitArguments(argumentText)
            if let command = makeCommand(name: name, arguments: arguments) {
                commands.append(command)
            }
        }
        return commands
    }

    private static func stripComments(_ text: String) -> String {
        var output = ""
        var quoted = false
        var escaped = false
        for character in text {
            if escaped {
                output.append(character)
                escaped = false
            } else if character == "\\" {
                output.append(character)
                escaped = true
            } else if character == "\"" {
                output.append(character)
                quoted.toggle()
            } else if character == "#", !quoted {
                while let last = output.last, last != "\n" { output.removeLast() }
                output.append("\n")
            } else {
                output.append(character)
            }
        }
        return output
    }

    private static func skipWhitespace(_ text: String, _ index: inout String.Index) {
        while index < text.endIndex, text[index].isWhitespace {
            index = text.index(after: index)
        }
    }

    private static func splitArguments(_ text: String) -> [String] {
        var result: [String] = []
        var current = ""
        var quoted = false
        var escaped = false
        var depth = 0
        for character in text {
            if escaped {
                current.append(character)
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "\"" {
                quoted.toggle()
            } else if !quoted, character == "(" {
                depth += 1
                current.append(character)
            } else if !quoted, character == ")" {
                depth = max(0, depth - 1)
                current.append(character)
            } else if !quoted, depth == 0, character == "," {
                result.append(cleanArgument(current))
                current = ""
            } else {
                current.append(character)
            }
        }
        let tail = cleanArgument(current)
        if !tail.isEmpty { result.append(tail) }
        return result
    }

    private static func cleanArgument(_ value: String) -> String {
        var text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("\""), text.hasSuffix("\""), text.count >= 2 {
            text.removeFirst()
            text.removeLast()
        }
        return text
            .replacingOccurrences(of: "\\\"", with: "\"")
            .replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\\\", with: "\\")
    }

    private static func makeCommand(name: String, arguments: [String]) -> EdifyCommand? {
        switch name {
        case "set_perm":
            guard arguments.count >= 4,
                  let uid = number(arguments[0]),
                  let gid = number(arguments[1]),
                  let mode = number(arguments[2]) else { return .ignored(name: name, arguments: arguments) }
            return .setPerm(uid: uid, gid: gid, mode: mode & 0o7777,
                            paths: Array(arguments.dropFirst(3)))
        case "set_perm_recursive":
            guard arguments.count >= 5,
                  let uid = number(arguments[0]),
                  let gid = number(arguments[1]),
                  let dirMode = number(arguments[2]),
                  let fileMode = number(arguments[3]) else { return .ignored(name: name, arguments: arguments) }
            return .setPermRecursive(uid: uid, gid: gid, dirMode: dirMode & 0o7777,
                                     fileMode: fileMode & 0o7777,
                                     paths: Array(arguments.dropFirst(4)))
        case "set_metadata":
            guard let first = arguments.first else { return .ignored(name: name, arguments: arguments) }
            return .setMetadata(path: first, values: pairs(Array(arguments.dropFirst())))
        case "set_metadata_recursive":
            guard let first = arguments.first else { return .ignored(name: name, arguments: arguments) }
            return .setMetadataRecursive(path: first, values: pairs(Array(arguments.dropFirst())))
        case "symlink":
            guard arguments.count >= 2 else { return .ignored(name: name, arguments: arguments) }
            return .symlink(target: arguments[0], links: Array(arguments.dropFirst()))
        case "delete":
            return .delete(paths: arguments)
        case "delete_recursive":
            return .deleteRecursive(paths: arguments)
        case "package_extract_dir":
            guard arguments.count >= 2 else { return .ignored(name: name, arguments: arguments) }
            return .packageExtractDir(source: arguments[0], destination: arguments[1])
        case "package_extract_file":
            guard arguments.count >= 2 else { return .ignored(name: name, arguments: arguments) }
            return .packageExtractFile(source: arguments[0], destination: arguments[1])
        default:
            return .ignored(name: name, arguments: arguments)
        }
    }

    private static func pairs(_ arguments: [String]) -> [String: String] {
        var result: [String: String] = [:]
        var index = 0
        while index + 1 < arguments.count {
            result[arguments[index].lowercased()] = arguments[index + 1]
            index += 2
        }
        return result
    }

    static func number(_ text: String) -> UInt32? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("0x") || trimmed.hasPrefix("0X") {
            return UInt32(trimmed.dropFirst(2), radix: 16)
        }
        if trimmed.count > 1, trimmed.hasPrefix("0") {
            return UInt32(trimmed.dropFirst(), radix: 8)
        }
        return UInt32(trimmed)
    }
}

/// Applies Android's filesystem defaults and an optional edify script to a
/// system tree. The same policy is used by every container format.
public enum AndroidFilesystemPolicy {
    public static func normalizePath(_ raw: String) -> String? {
        var path = raw.replacingOccurrences(of: "\\", with: "/")
        while path.hasPrefix("./") { path.removeFirst(2) }
        while path.hasPrefix("/") { path.removeFirst() }
        if path == "system" { return "" }
        if path.hasPrefix("system/") { path.removeFirst("system/".count) }
        let components = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !components.contains("..") else { return nil }
        return components.joined(separator: "/")
    }

    public static func isExecutablePath(_ path: String) -> Bool {
        let components = path.split(separator: "/").map(String.init)
        guard let first = components.first else { return false }
        if ["bin", "xbin", "sbin", "vendor/bin"].contains(first) { return true }
        if components.count >= 2, components[0] == "etc", components[1] == "init.d" { return true }
        return path.hasSuffix(".sh")
    }

    public static func isExecutablePayload(_ data: Data, path: String) -> Bool {
        if data.count >= 4, data[0] == 0x7F, data[1] == 0x45, data[2] == 0x4C, data[3] == 0x46 {
            return true
        }
        if data.count >= 2, data[0] == 0x23, data[1] == 0x21 { return true }
        return isExecutablePath(path)
    }

    public static func defaultMode(path: String, isDirectory: Bool, isSymlink: Bool,
                                   existingMode: UInt32, executablePayload: Bool) -> UInt32 {
        let type: UInt32 = isDirectory ? 0o040000 : (isSymlink ? 0o120000 : 0o100000)
        var permissions = existingMode & 0o7777
        if isSymlink {
            permissions = 0o777
        } else if isDirectory {
            if permissions == 0 { permissions = 0o755 }
        } else if executablePayload {
            if permissions & 0o7000 != 0 {
                permissions |= 0o755
            } else {
                permissions = 0o755
            }
        } else if permissions == 0 {
            permissions = 0o644
        }
        let basename = path.split(separator: "/").last.map(String.init) ?? path
        if basename == "su", !isDirectory, !isSymlink {
            permissions = (permissions & 0o7000) | 0o6755
        }
        if basename == "run-as", !isDirectory, !isSymlink {
            permissions = (permissions & 0o7000) | 0o755
        }
        return type | permissions
    }

    public static func defaultOwner(path: String, isDirectory: Bool, executable: Bool) -> (UInt32, UInt32) {
        let components = path.split(separator: "/").map(String.init)
        let basename = components.last ?? path
        if basename == "su" { return (0, 0) }
        if executable || (isDirectory && components.first.map { ["bin", "xbin", "sbin"].contains($0) } == true) {
            return (0, 2000)
        }
        return (0, 0)
    }

    /// Applies defaults first. The edify replay runs afterwards so an explicit
    /// set_perm/set_metadata in the ROM always wins over the fallback.
    public static func applyDefaults(to entries: inout [SystemImageEntry],
                                     read: (SystemImageEntry) throws -> Data) {
        for index in entries.indices {
            let entry = entries[index]
            if entry.isSymlink {
                entries[index].mode = 0o120777
                continue
            }
            let executable = !entry.isDirectory && isExecutablePayload((try? read(entry)) ?? Data(), path: entry.path)
            entries[index].mode = defaultMode(path: entry.path, isDirectory: entry.isDirectory,
                                              isSymlink: entry.isSymlink, existingMode: entry.mode,
                                              executablePayload: executable)
            let owner = defaultOwner(path: entry.path, isDirectory: entry.isDirectory, executable: executable)
            entries[index].uid = owner.0
            entries[index].gid = owner.1
        }
    }
}

public struct EdifyApplicationResult: Sendable {
    public var scriptFound: Bool
    public var appliedCommands: Int
    public var warnings: [String]
}

public enum EdifyApplier {
    public static func apply(script: String?,
                             entries: inout [SystemImageEntry],
                             archiveNames: [String],
                             readArchive: (String) -> Data?,
                             isDirectory: (String) -> Bool = { _ in false }) -> EdifyApplicationResult {
        guard let script, !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return EdifyApplicationResult(scriptFound: false, appliedCommands: 0, warnings: [])
        }
        let commands = EdifyScript.parse(script)
        var applied = 0
        var warnings: [String] = []

        func normalize(_ path: String) -> String? {
            AndroidFilesystemPolicy.normalizePath(path)
        }

        func matchingIndices(_ rawPath: String) -> [Int] {
            guard let path = normalize(rawPath) else { return [] }
            if path.contains("*") || path.contains("?") {
                let pattern = "^" + NSRegularExpression.escapedPattern(for: path)
                    .replacingOccurrences(of: "\\*", with: ".*")
                    .replacingOccurrences(of: "\\?", with: ".") + "$"
                let regex = try? NSRegularExpression(pattern: pattern)
                return entries.indices.filter { index in
                    let value = entries[index].path
                    let range = NSRange(value.startIndex..<value.endIndex, in: value)
                    return regex?.firstMatch(in: value, range: range) != nil
                }
            }
            return entries.indices.filter { entries[$0].path == path }
        }

        func recursiveIndices(_ rawPath: String) -> [Int] {
            guard let path = normalize(rawPath), !path.isEmpty else { return Array(entries.indices) }
            return entries.indices.filter {
                entries[$0].path == path || entries[$0].path.hasPrefix(path + "/")
            }
        }

        func setMode(_ index: Int, mode: UInt32, uid: UInt32? = nil, gid: UInt32? = nil) {
            let type = entries[index].mode & 0o170000
            entries[index].mode = type | (mode & 0o7777)
            if let uid { entries[index].uid = uid }
            if let gid { entries[index].gid = gid }
        }

        func value(_ values: [String: String], _ key: String) -> UInt32? {
            values[key].flatMap(EdifyScript.number)
        }

        for command in commands {
            switch command {
            case .setPerm(let uid, let gid, let mode, let paths):
                for path in paths {
                    for index in matchingIndices(path) {
                        setMode(index, mode: mode, uid: uid, gid: gid)
                    }
                }
                applied += 1
            case .setPermRecursive(let uid, let gid, let dirMode, let fileMode, let paths):
                for path in paths {
                    for index in recursiveIndices(path) {
                        setMode(index, mode: entries[index].isDirectory ? dirMode : fileMode, uid: uid, gid: gid)
                    }
                }
                applied += 1
            case .setMetadata(let path, let values):
                let uid = value(values, "uid")
                let gid = value(values, "gid")
                let mode = value(values, "mode")
                for index in matchingIndices(path) {
                    if let mode { setMode(index, mode: mode, uid: uid, gid: gid) }
                    else {
                        if let uid { entries[index].uid = uid }
                        if let gid { entries[index].gid = gid }
                    }
                }
                if values["capabilities"] != nil || values["selabel"] != nil {
                    warnings.append("edify set_metadata capabilities/selinux label for \(path) is not represented in ext2")
                }
                applied += 1
            case .setMetadataRecursive(let path, let values):
                let uid = value(values, "uid")
                let gid = value(values, "gid")
                let mode = value(values, "mode")
                for index in recursiveIndices(path) {
                    if let mode { setMode(index, mode: mode, uid: uid, gid: gid) }
                    else {
                        if let uid { entries[index].uid = uid }
                        if let gid { entries[index].gid = gid }
                    }
                }
                if values["capabilities"] != nil || values["selabel"] != nil {
                    warnings.append("edify recursive metadata capabilities/selinux label for \(path) is not represented in ext2")
                }
                applied += 1
            case .symlink(let target, let links):
                for link in links {
                    guard let path = normalize(link) else { continue }
                    entries.removeAll { $0.path == path }
                    entries.append(SystemImageEntry(
                        path: path,
                        mode: 0o120777,
                        size: target.utf8.count,
                        isDirectory: false,
                        isSymlink: true,
                        symlinkTarget: target
                    ))
                }
                applied += 1
            case .delete(let paths):
                for path in paths {
                    guard let normalized = normalize(path) else { continue }
                    entries.removeAll { $0.path == normalized }
                }
                applied += 1
            case .deleteRecursive(let paths):
                for path in paths {
                    guard let normalized = normalize(path) else { continue }
                    entries.removeAll { $0.path == normalized || $0.path.hasPrefix(normalized + "/") }
                }
                applied += 1
            case .packageExtractDir(let source, let destination):
                guard let sourcePath = normalize(source) else { continue }
                let destinationPath = normalize(destination) ?? ""
                for name in archiveNames {
                    guard let archivePath = normalize(name) else { continue }
                    guard archivePath == sourcePath || archivePath.hasPrefix(sourcePath + "/") else { continue }
                    let relative = String(archivePath.dropFirst(sourcePath.count))
                        .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                    guard !relative.isEmpty else { continue }
                    let path = [destinationPath, relative].filter { !$0.isEmpty }.joined(separator: "/")
                    if entries.contains(where: { $0.path == path }) { continue }
                    let data = readArchive(name) ?? Data()
                    let directory = isDirectory(name)
                    let executable = !directory && AndroidFilesystemPolicy.isExecutablePayload(data, path: path)
                    let owner = AndroidFilesystemPolicy.defaultOwner(path: path, isDirectory: directory,
                                                                     executable: executable)
                    entries.append(SystemImageEntry(
                        path: path,
                        mode: AndroidFilesystemPolicy.defaultMode(
                            path: path, isDirectory: directory, isSymlink: false,
                            existingMode: 0, executablePayload: executable),
                        size: data.count,
                        isDirectory: directory,
                        isSymlink: false,
                        uid: owner.0,
                        gid: owner.1,
                        inlineData: data
                    ))
                }
                applied += 1
            case .packageExtractFile(let source, let destination):
                guard let path = normalize(destination), let data = readArchive(source) else { continue }
                let executable = AndroidFilesystemPolicy.isExecutablePayload(data, path: path)
                let owner = AndroidFilesystemPolicy.defaultOwner(path: path, isDirectory: false,
                                                                 executable: executable)
                entries.removeAll { $0.path == path }
                entries.append(SystemImageEntry(
                    path: path,
                    mode: AndroidFilesystemPolicy.defaultMode(
                        path: path, isDirectory: false, isSymlink: false,
                        existingMode: 0, executablePayload: executable),
                    size: data.count,
                    isDirectory: false,
                    isSymlink: false,
                    uid: owner.0,
                    gid: owner.1,
                    inlineData: data
                ))
                applied += 1
            case .ignored(let name, _):
                if !["mount", "ui_print", "run_program", "apply_patch", "assert", "getprop",
                     "show_progress", "set_progress", "format", "abort"].contains(name) {
                    warnings.append("edify command \(name) is not applied")
                }
            }
        }
        return EdifyApplicationResult(scriptFound: true, appliedCommands: applied, warnings: warnings)
    }
}
