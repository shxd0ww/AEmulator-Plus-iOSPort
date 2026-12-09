// Material 3 Expressive theme of AEmulator Plus, ported 1:1 from app/src/main/java/app/aemu/ui/Theme.kt.
// Colours, shapes and type scale come from the Android source; the sunset-orange palette is the default.
import SwiftUI

// MARK: - Localisation

/// Runtime language switching, like the Android app's `AppPrefs.wrap(context)`.
/// The .lproj folders are generated from the Android `values*/strings*.xml` resources.
enum Loc {
    static private(set) var language: String = ""
    private static var bundle: Bundle = .main

    static func setLanguage(_ code: String) {
        language = code
        guard !code.isEmpty,
              let path = Bundle.main.path(forResource: code, ofType: "lproj"),
              let localised = Bundle(path: path) else {
            bundle = .main
            return
        }
        bundle = localised
    }

    static func t(_ key: String) -> String {
        bundle.localizedString(forKey: key, value: key, table: nil)
    }
}

func L(_ key: String) -> String { Loc.t(key) }

func LF(_ key: String, _ args: CVarArg...) -> String {
    String(format: Loc.t(key), arguments: args)
}

func LP(_ key: String, _ count: Int) -> String {
    String(format: Loc.t("\(key)_\(count == 1 ? "one" : "other")"), count)
}

// MARK: - Colour helpers

extension Color {
    init(hex: UInt32, alpha: Double = 1) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: alpha)
    }

    var components: (r: Double, g: Double, b: Double, a: Double) {
        #if canImport(UIKit)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(self).getRed(&r, green: &g, blue: &b, alpha: &a)
        return (Double(r), Double(g), Double(b), Double(a))
        #else
        return (0, 0, 0, 1)
        #endif
    }

    var luminance: Double {
        func channel(_ c: Double) -> Double {
            c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        let c = components
        return 0.2126 * channel(c.r) + 0.7152 * channel(c.g) + 0.0722 * channel(c.b)
    }

    func opacityIf(_ condition: Bool, _ value: Double) -> Color {
        condition ? self.opacity(value) : self
    }
}

private func hsl(_ h: Double, _ s: Double, _ l: Double) -> Color {
    // Same conversion as androidx ColorUtils.HSLToColor used by Theme.kt.
    let hue = ((h.truncatingRemainder(dividingBy: 360)) + 360).truncatingRemainder(dividingBy: 360)
    let sat = min(max(s, 0), 1)
    let light = min(max(l, 0), 1)
    let c = (1 - abs(2 * light - 1)) * sat
    let hp = hue / 60
    let x = c * (1 - abs(hp.truncatingRemainder(dividingBy: 2) - 1))
    var rgb: (Double, Double, Double)
    switch hp {
    case 0..<1: rgb = (c, x, 0)
    case 1..<2: rgb = (x, c, 0)
    case 2..<3: rgb = (0, c, x)
    case 3..<4: rgb = (0, x, c)
    case 4..<5: rgb = (x, 0, c)
    default: rgb = (c, 0, x)
    }
    let m = light - c / 2
    return Color(.sRGB, red: rgb.0 + m, green: rgb.1 + m, blue: rgb.2 + m, opacity: 1)
}

private func hslOf(_ color: Color) -> (h: Double, s: Double, l: Double) {
    let c = color.components
    let maxV = max(c.r, max(c.g, c.b))
    let minV = min(c.r, min(c.g, c.b))
    let l = (maxV + minV) / 2
    let d = maxV - minV
    guard d > 0 else { return (0, 0, l) }
    let s = l > 0.5 ? d / (2 - maxV - minV) : d / (maxV + minV)
    var h: Double
    if maxV == c.r {
        h = (c.g - c.b) / d + (c.g < c.b ? 6 : 0)
    } else if maxV == c.g {
        h = (c.b - c.r) / d + 2
    } else {
        h = (c.r - c.g) / d + 4
    }
    h *= 60
    return (h, s, l)
}

private func onColor(_ color: Color) -> Color {
    color.luminance > 0.5 ? Color(hex: 0x1B1B1B) : .white
}

// MARK: - Material 3 colour roles

struct M3Colors {
    var primary: Color
    var onPrimary: Color
    var primaryContainer: Color
    var onPrimaryContainer: Color
    var secondary: Color
    var onSecondary: Color
    var secondaryContainer: Color
    var onSecondaryContainer: Color
    var tertiary: Color
    var onTertiary: Color
    var tertiaryContainer: Color
    var onTertiaryContainer: Color
    var background: Color
    var surface: Color
    var surfaceContainerLow: Color
    var surfaceContainer: Color
    var surfaceContainerHigh: Color
    var surfaceContainerHighest: Color
    var onSurface: Color
    var onSurfaceVariant: Color
    var outline: Color
    var outlineVariant: Color
    var error: Color
    var onError: Color
    var errorContainer: Color
    var onErrorContainer: Color
    var inverseSurface: Color
    var inverseOnSurface: Color

    /// Default palette: Theme.kt `Light`.
    static let sunsetLight = M3Colors(
        primary: Color(hex: 0xF4511E), onPrimary: .white,
        primaryContainer: Color(hex: 0xFFDBCF), onPrimaryContainer: Color(hex: 0x3B0900),
        secondary: Color(hex: 0x77574D), onSecondary: .white,
        secondaryContainer: Color(hex: 0xFFDBCF), onSecondaryContainer: Color(hex: 0x2C150F),
        tertiary: Color(hex: 0x6D5D2F), onTertiary: .white,
        tertiaryContainer: Color(hex: 0xF7E2A7), onTertiaryContainer: Color(hex: 0x231B00),
        background: Color(hex: 0xFFF8F5), surface: Color(hex: 0xFFF8F5),
        surfaceContainerLow: Color(hex: 0xFFF1EC), surfaceContainer: Color(hex: 0xF8ECE7),
        surfaceContainerHigh: Color(hex: 0xF2E6E1), surfaceContainerHighest: Color(hex: 0xECE0DB),
        onSurface: Color(hex: 0x1D1B1A), onSurfaceVariant: Color(hex: 0x53433F),
        outline: Color(hex: 0x85736E), outlineVariant: Color(hex: 0xD8C2BC),
        error: Color(hex: 0xBA1A1A), onError: .white,
        errorContainer: Color(hex: 0xFFDAD6), onErrorContainer: Color(hex: 0x410002),
        inverseSurface: Color(hex: 0x322F2E), inverseOnSurface: Color(hex: 0xF5DED8)
    )

    /// Default palette: Theme.kt `Dark`.
    static let sunsetDark = M3Colors(
        primary: Color(hex: 0xFFB59F), onPrimary: Color(hex: 0x5F1600),
        primaryContainer: Color(hex: 0x862200), onPrimaryContainer: Color(hex: 0xFFDBCF),
        secondary: Color(hex: 0xE7BDB0), onSecondary: Color(hex: 0x442A22),
        secondaryContainer: Color(hex: 0x5D4037), onSecondaryContainer: Color(hex: 0xFFDBCF),
        tertiary: Color(hex: 0xDAC68D), onTertiary: Color(hex: 0x3B2F05),
        tertiaryContainer: Color(hex: 0x534619), onTertiaryContainer: Color(hex: 0xF7E2A7),
        background: Color(hex: 0x18120F), surface: Color(hex: 0x18120F),
        surfaceContainerLow: Color(hex: 0x211A17), surfaceContainer: Color(hex: 0x251D1A),
        surfaceContainerHigh: Color(hex: 0x302825), surfaceContainerHighest: Color(hex: 0x3B322F),
        onSurface: Color(hex: 0xEDE0DC), onSurfaceVariant: Color(hex: 0xD8C2BC),
        outline: Color(hex: 0xA08C87), outlineVariant: Color(hex: 0x53433F),
        error: Color(hex: 0xFFB4AB), onError: Color(hex: 0x690005),
        errorContainer: Color(hex: 0x93000A), onErrorContainer: Color(hex: 0xFFDAD6),
        inverseSurface: Color(hex: 0xEDE0DC), inverseOnSurface: Color(hex: 0x322F2E)
    )

    /// Theme.kt `schemeFromSeed`: a full Material 3 scheme from one accent colour.
    static func fromSeed(_ seed: Color, dark: Bool) -> M3Colors {
        let hslSeed = hslOf(seed)
        let h = hslSeed.h
        let s = min(max(hslSeed.s, 0.25), 1)
        let ns = min(s * 0.3, 0.16)
        if !dark {
            let primary = seed
            return M3Colors(
                primary: primary, onPrimary: onColor(primary),
                primaryContainer: hsl(h, s, 0.90), onPrimaryContainer: hsl(h, s, 0.12),
                secondary: hsl(h, s * 0.28, 0.38), onSecondary: .white,
                secondaryContainer: hsl(h, s * 0.45, 0.90), onSecondaryContainer: hsl(h, s * 0.4, 0.12),
                tertiary: hsl(h + 60, s * 0.3, 0.38), onTertiary: .white,
                tertiaryContainer: hsl(h + 60, s * 0.5, 0.88), onTertiaryContainer: hsl(h + 60, s * 0.4, 0.12),
                background: hsl(h, ns, 0.98), surface: hsl(h, ns, 0.98),
                surfaceContainerLow: hsl(h, ns, 0.96), surfaceContainer: hsl(h, ns, 0.94),
                surfaceContainerHigh: hsl(h, ns, 0.92), surfaceContainerHighest: hsl(h, ns, 0.90),
                onSurface: hsl(h, ns, 0.10), onSurfaceVariant: hsl(h, s * 0.15, 0.35),
                outline: hsl(h, s * 0.2, 0.50), outlineVariant: hsl(h, s * 0.2, 0.80),
                error: Color(hex: 0xBA1A1A), onError: .white,
                errorContainer: Color(hex: 0xFFDAD6), onErrorContainer: Color(hex: 0x410002),
                inverseSurface: hsl(h, ns, 0.20), inverseOnSurface: hsl(h, ns, 0.95)
            )
        }
        let primary = hsl(h, s, 0.78)
        return M3Colors(
            primary: primary, onPrimary: hsl(h, s, 0.16),
            primaryContainer: hsl(h, s, 0.26), onPrimaryContainer: hsl(h, s, 0.90),
            secondary: hsl(h, s * 0.4, 0.80), onSecondary: hsl(h, s * 0.3, 0.16),
            secondaryContainer: hsl(h, s * 0.3, 0.26), onSecondaryContainer: hsl(h, s * 0.45, 0.90),
            tertiary: hsl(h + 60, s * 0.4, 0.78), onTertiary: hsl(h + 60, s * 0.3, 0.16),
            tertiaryContainer: hsl(h + 60, s * 0.3, 0.26), onTertiaryContainer: hsl(h + 60, s * 0.5, 0.88),
            background: hsl(h, ns, 0.08), surface: hsl(h, ns, 0.08),
            surfaceContainerLow: hsl(h, ns, 0.10), surfaceContainer: hsl(h, ns, 0.13),
            surfaceContainerHigh: hsl(h, ns, 0.17), surfaceContainerHighest: hsl(h, ns, 0.21),
            onSurface: hsl(h, ns, 0.92), onSurfaceVariant: hsl(h, s * 0.2, 0.80),
            outline: hsl(h, s * 0.25, 0.60), outlineVariant: hsl(h, s * 0.25, 0.30),
            error: Color(hex: 0xFFB4AB), onError: Color(hex: 0x690005),
            errorContainer: Color(hex: 0x93000A), onErrorContainer: Color(hex: 0xFFDAD6),
            inverseSurface: hsl(h, ns, 0.92), inverseOnSurface: hsl(h, ns, 0.10)
        )
    }
}

private struct M3Key: EnvironmentKey {
    static let defaultValue = M3Colors.sunsetLight
}

extension EnvironmentValues {
    var m3: M3Colors {
        get { self[M3Key.self] }
        set { self[M3Key.self] = newValue }
    }
}

// MARK: - Type scale (M3 defaults, Roboto)

enum AppFont {
    static let family = "Roboto"

    static func regular(_ size: CGFloat) -> Font {
        .custom(family, size: size)
    }

    static func medium(_ size: CGFloat) -> Font {
        .custom("Roboto-Medium", size: size)
    }

    static func bold(_ size: CGFloat) -> Font {
        .custom("Roboto-Bold", size: size)
    }

    // Material 3 type scale, as used by the Android app.
    static let displaySmall = bold(36)
    static let headlineLarge = bold(32)
    static let headlineMedium = bold(28)
    static let headlineSmall = regular(24)
    static let titleLarge = medium(22)
    static let titleMedium = medium(16)
    static let titleSmall = medium(14)
    static let bodyLarge = regular(16)
    static let bodyMedium = regular(14)
    static let bodySmall = regular(12)
    static let labelLarge = medium(14)
    static let labelMedium = medium(12)
    static let labelSmall = medium(11)
    static let mono = Font.system(size: 11, design: .monospaced)
}

// MARK: - Shapes (Theme.kt AppShapes)

enum AppShape {
    static let extraSmall: CGFloat = 8
    static let small: CGFloat = 12
    static let medium: CGFloat = 20
    static let large: CGFloat = 28
    static let extraLarge: CGFloat = 36
}

// MARK: - Theme environment

struct AemuThemeModifier: ViewModifier {
    @Environment(\.colorScheme) private var systemScheme
    @ObservedObject var prefs: AppPrefs

    func body(content: Content) -> some View {
        let dark: Bool
        switch prefs.theme {
        case AppPrefs.themeLight: dark = false
        case AppPrefs.themeDark: dark = true
        default: dark = systemScheme == .dark
        }
        let colors: M3Colors
        if let accent = prefs.accentColor {
            colors = M3Colors.fromSeed(Color(hex: accent), dark: dark)
        } else {
            colors = dark ? .sunsetDark : .sunsetLight
        }
        return content
            .environment(\.m3, colors)
            .environment(\.locale, prefs.locale)
            .preferredColorScheme(prefs.theme == AppPrefs.themeSystem ? nil : (dark ? .dark : .light))
            .tint(colors.primary)
    }
}

extension View {
    func aemuTheme(_ prefs: AppPrefs) -> some View {
        modifier(AemuThemeModifier(prefs: prefs))
    }
}
