import Foundation

/// Shapes of the navigation keys, mirroring the Android `GlyphSet` enum.
public enum GlyphSet: String, Codable, CaseIterable, Sendable {
    case material
    case sunset
    case gingerbread
    case honeycomb
    case holo
    case lollipop
}

/// An 8-bit-per-channel colour. Android stores ARGB ints, so `argb` bridges both ways.
public struct RGBAColor: Codable, Equatable, Hashable, Sendable {
    public var r: UInt8
    public var g: UInt8
    public var b: UInt8
    public var a: UInt8

    public init(r: UInt8, g: UInt8, b: UInt8, a: UInt8 = 255) {
        self.r = r
        self.g = g
        self.b = b
        self.a = a
    }

    /// `0xAARRGGBB`, the format `VmTheme` uses on Android.
    public init(argb: UInt32) {
        self.a = UInt8((argb >> 24) & 0xFF)
        self.r = UInt8((argb >> 16) & 0xFF)
        self.g = UInt8((argb >> 8) & 0xFF)
        self.b = UInt8(argb & 0xFF)
    }

    public var argb: UInt32 {
        (UInt32(a) << 24) | (UInt32(r) << 16) | (UInt32(g) << 8) | UInt32(b)
    }

    public static let white = RGBAColor(r: 255, g: 255, b: 255)
    public static let black = RGBAColor(r: 0, g: 0, b: 0)
    public static let clear = RGBAColor(r: 0, g: 0, b: 0, a: 0)
}

public enum AethemeError: Error, Equatable, CustomStringConvertible {
    case unsupportedFormatVersion(Int)
    case emptyName
    case iconScaleOutOfRange(Double)
    case screenCornerOutOfRange(Int)
    case malformed(String)

    public var description: String {
        switch self {
        case .unsupportedFormatVersion(let v):
            return "Unsupported .aetheme format version \(v) (this build reads up to \(Aetheme.currentFormatVersion))."
        case .emptyName:
            return "A theme needs a non-empty name."
        case .iconScaleOutOfRange(let v):
            return "Key size \(v) is outside 0.7...1.5."
        case .screenCornerOutOfRange(let v):
            return "Screen corner radius \(v) dp is outside 0...200."
        case .malformed(let reason):
            return "Malformed .aetheme file: \(reason)."
        }
    }
}

/// The portable subset of Android's `VmTheme`: the look of the navigation bar and
/// the frame around the guest screen. This never changes anything inside the guest.
public struct Aetheme: Codable, Equatable, Identifiable, Sendable {
    public static let fileExtension = "aetheme"
    public static let currentFormatVersion = 1

    public var formatVersion: Int
    public var id: UUID
    public var name: String
    public var glyphs: GlyphSet

    /// `nil` means "use the app theme's own colour" (the Original look).
    public var barColor: RGBAColor?
    /// `nil` means "use the app theme's own colour".
    public var iconColor: RGBAColor?
    public var pressColor: RGBAColor

    /// A radial glow on a pressed key instead of a filled rounded box.
    public var pressGlow: Bool
    /// A soft halo under each key line.
    public var halo: Bool
    /// A floating rounded bar instead of a flat edge-to-edge one.
    public var roundedBar: Bool
    /// Key size as a multiple of normal, 0.7...1.5.
    public var iconScale: Double

    public var frameColor: RGBAColor
    /// Rounded corners of the guest screen, in points (0 = square).
    public var screenCorner: Int

    public init(
        formatVersion: Int = Aetheme.currentFormatVersion,
        id: UUID = UUID(),
        name: String,
        glyphs: GlyphSet = .sunset,
        barColor: RGBAColor? = RGBAColor(argb: 0xF20B0B0B),
        iconColor: RGBAColor? = .white,
        pressColor: RGBAColor = RGBAColor(argb: 0x2EFFFFFF),
        pressGlow: Bool = false,
        halo: Bool = false,
        roundedBar: Bool = false,
        iconScale: Double = 1.0,
        frameColor: RGBAColor = .black,
        screenCorner: Int = 0
    ) {
        self.formatVersion = formatVersion
        self.id = id
        self.name = name
        self.glyphs = glyphs
        self.barColor = barColor
        self.iconColor = iconColor
        self.pressColor = pressColor
        self.pressGlow = pressGlow
        self.halo = halo
        self.roundedBar = roundedBar
        self.iconScale = iconScale
        self.frameColor = frameColor
        self.screenCorner = screenCorner
    }

    /// Returns a copy with values clamped into the ranges the editor enforces.
    public func clamped() -> Aetheme {
        var copy = self
        copy.iconScale = min(max(iconScale, 0.7), 1.5)
        copy.screenCorner = min(max(screenCorner, 0), 200)
        return copy
    }

    /// Validates a theme that came from an untrusted `.aetheme` file.
    public func validate() throws {
        guard formatVersion <= Aetheme.currentFormatVersion else {
            throw AethemeError.unsupportedFormatVersion(formatVersion)
        }
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AethemeError.emptyName
        }
        guard (0.7...1.5).contains(iconScale) else {
            throw AethemeError.iconScaleOutOfRange(iconScale)
        }
        guard (0...200).contains(screenCorner) else {
            throw AethemeError.screenCornerOutOfRange(screenCorner)
        }
    }
}

/// Reads and writes `.aetheme` files. The on-disk form is pretty-printed JSON with
/// stable key order so themes diff cleanly and round-trip exactly.
public enum AethemeCodec {
    private static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }

    public static func encode(_ theme: Aetheme) throws -> Data {
        try theme.validate()
        return try encoder().encode(theme)
    }

    public static func decode(_ data: Data) throws -> Aetheme {
        let theme: Aetheme
        do {
            theme = try JSONDecoder().decode(Aetheme.self, from: data)
        } catch {
            throw AethemeError.malformed(error.localizedDescription)
        }
        try theme.validate()
        return theme
    }

    public static func decode(contentsOf url: URL) throws -> Aetheme {
        try decode(Data(contentsOf: url))
    }

    public static func write(_ theme: Aetheme, to url: URL) throws {
        try encode(theme).write(to: url, options: .atomic)
    }

    /// A filesystem-safe default file name, e.g. `Sunset-Dark.aetheme`.
    public static func suggestedFileName(for theme: Aetheme) -> String {
        let spaced = theme.name.replacingOccurrences(of: "\\s+", with: "-", options: .regularExpression)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        var safe = String(spaced.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" })
        safe = safe.replacingOccurrences(of: "-+", with: "-", options: .regularExpression)
        safe = safe.trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
        let base = safe.isEmpty ? "Theme" : safe
        return "\(base).\(Aetheme.fileExtension)"
    }
}
