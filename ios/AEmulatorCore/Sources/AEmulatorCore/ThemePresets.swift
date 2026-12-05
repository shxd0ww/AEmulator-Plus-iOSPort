import Foundation

/// The six built-in looks offered by the theme picker, plus the app's own plain look.
public enum ThemePresets {
    public static var all: [Aetheme] {
        [original, sunset, gingerbread, honeycomb, holo, lollipop]
    }

    /// The app's own look: colours follow the system theme, floating rounded bar.
    public static var original: Aetheme {
        Aetheme(
            name: "Original",
            glyphs: .material,
            barColor: nil,
            iconColor: nil,
            pressColor: RGBAColor(argb: 0x33000000),
            roundedBar: true,
            iconScale: 1.0,
            frameColor: RGBAColor(argb: 0xFF101014),
            screenCorner: 24
        )
    }

    public static var sunset: Aetheme {
        Aetheme(
            name: "Sunset",
            glyphs: .sunset,
            barColor: RGBAColor(argb: 0xF20B0B0B),
            iconColor: .white,
            pressColor: RGBAColor(argb: 0x2EFFFFFF),
            iconScale: 1.0,
            frameColor: .black,
            screenCorner: 0
        )
    }

    public static var gingerbread: Aetheme {
        Aetheme(
            name: "Gingerbread 2.x",
            glyphs: .gingerbread,
            barColor: RGBAColor(argb: 0xFF000000),
            iconColor: RGBAColor(argb: 0xFFBEBEBE),
            pressColor: RGBAColor(argb: 0x66FFFFFF),
            iconScale: 1.0,
            frameColor: RGBAColor(argb: 0xFF1A1A1A),
            screenCorner: 0
        )
    }

    public static var honeycomb: Aetheme {
        Aetheme(
            name: "Honeycomb 3.x",
            glyphs: .honeycomb,
            barColor: RGBAColor(argb: 0xCC000000),
            iconColor: RGBAColor(argb: 0xFFCFCFCF),
            pressColor: RGBAColor(argb: 0x55FFFFFF),
            halo: true,
            iconScale: 1.0,
            frameColor: RGBAColor(argb: 0xFF0E0E12),
            screenCorner: 0
        )
    }

    public static var holo: Aetheme {
        Aetheme(
            name: "Holo 4.x",
            glyphs: .holo,
            barColor: RGBAColor(argb: 0xE6000000),
            iconColor: RGBAColor(argb: 0xFF33B5E5),
            pressColor: RGBAColor(argb: 0x6633B5E5),
            pressGlow: true,
            halo: true,
            iconScale: 1.0,
            frameColor: .black,
            screenCorner: 0
        )
    }

    public static var lollipop: Aetheme {
        Aetheme(
            name: "Lollipop 5.x",
            glyphs: .lollipop,
            barColor: RGBAColor(argb: 0xF2000000),
            iconColor: .white,
            pressColor: RGBAColor(argb: 0x40FFFFFF),
            pressGlow: true,
            iconScale: 1.05,
            frameColor: RGBAColor(argb: 0xFF050505),
            screenCorner: 0
        )
    }
}
