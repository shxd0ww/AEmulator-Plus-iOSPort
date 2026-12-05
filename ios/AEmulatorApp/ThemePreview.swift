import SwiftUI
import AEmulatorCore

/// A live, non-interactive preview of the VM screen: the frame around the guest
/// screen and the navigation bar, drawn from an `Aetheme`.
struct ThemePreview: View {
    let theme: Aetheme

    private var frameColor: Color { theme.frameColor.color }
    private var barColor: Color { (theme.barColor ?? RGBAColor(argb: 0xCC000000)).color }
    private var iconColor: Color { (theme.iconColor ?? .white).color }
    private var pressColor: Color { theme.pressColor.color }

    var body: some View {
        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            ZStack {
                RoundedRectangle(cornerRadius: side * 0.12, style: .continuous)
                    .fill(frameColor)
                    .overlay(
                        RoundedRectangle(cornerRadius: side * 0.12, style: .continuous)
                            .strokeBorder(.white.opacity(0.08))
                    )
                VStack(spacing: 0) {
                    screen
                    navBar
                        .padding(.horizontal, theme.roundedBar ? side * 0.06 : 0)
                        .padding(.bottom, side * 0.05)
                }
                .padding(side * 0.06)
            }
            .frame(width: side, height: side)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .aspectRatio(0.62, contentMode: .fit)
    }

    private var screen: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.10, green: 0.12, blue: 0.18),
                    Color(red: 0.03, green: 0.04, blue: 0.07)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            VStack(spacing: 6) {
                Image(systemName: "cpu").font(.largeTitle)
                Text("Guest screen").font(.caption)
            }
            .foregroundStyle(.white.opacity(0.7))
        }
        .clipShape(RoundedRectangle(cornerRadius: CGFloat(theme.screenCorner), style: .continuous))
        .padding(.bottom, 10)
    }

    private var navBar: some View {
        HStack(spacing: 0) {
            ForEach(glyphs.indices, id: \.self) { index in
                key(symbol: glyphs[index], pressed: index == glyphs.count / 2)
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, theme.roundedBar ? 10 : 0)
        .background {
            if theme.roundedBar {
                Capsule().fill(barColor)
            } else {
                Rectangle().fill(barColor)
            }
        }
        .overlay {
            if theme.halo {
                Capsule()
                    .strokeBorder(iconColor.opacity(0.18), lineWidth: 6)
                    .blur(radius: 6)
            }
        }
    }

    private func key(symbol: String, pressed: Bool) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 17 * theme.iconScale, weight: .medium))
            .foregroundStyle(iconColor)
            .frame(maxWidth: .infinity, minHeight: 30)
            .background {
                if pressed {
                    if theme.pressGlow {
                        Circle()
                            .fill(pressColor)
                            .blur(radius: 8)
                            .scaleEffect(1.4)
                    } else {
                        RoundedRectangle(cornerRadius: 8).fill(pressColor)
                    }
                }
            }
    }

    private var glyphs: [String] {
        switch theme.glyphs {
        case .material: return ["chevron.backward", "circle", "square"]
        case .sunset: return ["chevron.backward", "house.fill", "square.on.square"]
        case .gingerbread: return ["arrow.left", "house", "line.3.horizontal"]
        case .honeycomb: return ["chevron.left", "house", "square.grid.2x2"]
        case .holo: return ["chevron.left", "house.fill", "rectangle.on.rectangle"]
        case .lollipop: return ["chevron.left", "circle", "square"]
        }
    }
}
