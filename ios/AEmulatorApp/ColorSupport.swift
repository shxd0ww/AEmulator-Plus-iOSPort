import SwiftUI
import UIKit
import AEmulatorCore

extension RGBAColor {
    var color: Color {
        Color(
            .sRGB,
            red: Double(r) / 255,
            green: Double(g) / 255,
            blue: Double(b) / 255,
            opacity: Double(a) / 255
        )
    }

    init(_ color: Color) {
        let ui = UIColor(color)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        ui.getRed(&r, green: &g, blue: &b, alpha: &a)
        self.init(
            r: UInt8((r * 255).rounded()),
            g: UInt8((g * 255).rounded()),
            b: UInt8((b * 255).rounded()),
            a: UInt8((a * 255).rounded())
        )
    }
}

extension Optional where Wrapped == RGBAColor {
    /// The colour to draw, falling back to the app's own colour when the theme
    /// says "use the system colour" (`nil`).
    func resolved(fallback: RGBAColor) -> RGBAColor {
        self ?? fallback
    }
}
