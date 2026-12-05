import Foundation

/// Maps an absolute Android guest path under the image root. It mirrors the
/// lexical normalization the upstream native engine performs before a host
/// syscall, and refuses paths that would climb out of the root.
public struct GuestPathResolver: Equatable, Sendable {
    public let root: String

    public init(root: String) {
        var value = root
        while value.count > 1, value.hasSuffix("/") {
            value.removeLast()
        }
        self.root = value
    }

    public func hostPath(forGuestPath path: String) -> String? {
        guard path.hasPrefix("/") else { return nil }
        var components: [String] = []
        for component in path.split(separator: "/", omittingEmptySubsequences: true) {
            switch component {
            case ".":
                continue
            case "..":
                guard !components.isEmpty else { return nil }
                components.removeLast()
            default:
                components.append(String(component))
            }
        }
        let relative = components.joined(separator: "/")
        if relative.isEmpty { return root }
        return root + "/" + relative
    }
}
