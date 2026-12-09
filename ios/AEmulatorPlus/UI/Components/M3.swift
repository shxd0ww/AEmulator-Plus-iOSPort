// Material 3 Expressive building blocks used by every screen, matching the Android app's components.
import SwiftUI

struct M3Card<Content: View>: View {
    @Environment(\.m3) private var m3
    var container: Color? = nil
    var corner: CGFloat = AppShape.large
    var padding: CGFloat = 16
    var onTap: (() -> Void)? = nil
    @ViewBuilder var content: () -> Content

    var body: some View {
        if let onTap {
            Button(action: onTap) { cardBody }.buttonStyle(.plain)
        } else {
            cardBody
        }
    }

    private var cardBody: some View {
        content()
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(container ?? m3.surfaceContainer)
            .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
    }
}

enum M3ButtonStyle { case filled, tonal, text, outlined, elevated }

struct M3Button: View {
    @Environment(\.m3) private var m3
    let title: String
    var icon: String? = nil
    var style: M3ButtonStyle = .filled
    var enabled: Bool = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if let icon { Image(systemName: icon).font(.system(size: 18, weight: .medium)) }
                Text(title).font(AppFont.labelLarge)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .frame(minHeight: 40)
            .foregroundStyle(foreground)
            .background(background)
            .clipShape(Capsule())
            .overlay { if style == .outlined { Capsule().stroke(m3.outline, lineWidth: 1) } }
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.38)
    }

    private var foreground: Color {
        switch style {
        case .filled: return m3.onPrimary
        case .tonal: return m3.onSecondaryContainer
        case .text: return m3.primary
        case .outlined: return m3.primary
        case .elevated: return m3.primary
        }
    }

    private var background: Color {
        switch style {
        case .filled: return m3.primary
        case .tonal: return m3.secondaryContainer
        case .text: return .clear
        case .outlined: return .clear
        case .elevated: return m3.surfaceContainerLow
        }
    }
}

struct M3IconButton: View {
    @Environment(\.m3) private var m3
    let icon: String
    var label: String? = nil
    var filled: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(filled ? m3.onPrimaryContainer : m3.onSurfaceVariant)
                .frame(width: 44, height: 44)
                .background(filled ? m3.primaryContainer : Color.clear)
                .clipShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label ?? icon)
    }
}

struct M3SwitchRow: View {
    @Environment(\.m3) private var m3
    let title: String
    var subtitle: String? = nil
    @Binding var isOn: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(AppFont.bodyLarge).foregroundStyle(m3.onSurface)
                if let subtitle {
                    Text(subtitle).font(AppFont.bodySmall).foregroundStyle(m3.onSurfaceVariant)
                }
            }
            Spacer(minLength: 8)
            Toggle("", isOn: $isOn).labelsHidden().tint(m3.primary)
        }
        .padding(.vertical, 8)
    }
}

struct M3ListRow<Trailing: View>: View {
    @Environment(\.m3) private var m3
    let title: String
    var subtitle: String? = nil
    var icon: String? = nil
    var action: (() -> Void)? = nil
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        if let action {
            Button(action: action) { row }.buttonStyle(.plain)
        } else {
            row
        }
    }

    private var row: some View {
        HStack(spacing: 14) {
            if let icon {
                Image(systemName: icon).font(.system(size: 20)).foregroundStyle(m3.onSurfaceVariant).frame(width: 28)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(AppFont.bodyLarge).foregroundStyle(m3.onSurface)
                if let subtitle {
                    Text(subtitle).font(AppFont.bodySmall).foregroundStyle(m3.onSurfaceVariant)
                }
            }
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }
}

struct M3SectionTitle: View {
    @Environment(\.m3) private var m3
    let text: String
    var body: some View {
        Text(text)
            .font(AppFont.titleSmall)
            .foregroundStyle(m3.primary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 18)
            .padding(.bottom, 2)
    }
}

struct M3Chip: View {
    @Environment(\.m3) private var m3
    let text: String
    var selected: Bool = false
    var action: (() -> Void)? = nil
    var body: some View {
        if let action {
            Button(action: action) { chip }.buttonStyle(.plain)
        } else {
            chip
        }
    }

    private var chip: some View {
        Text(text)
            .font(AppFont.labelLarge)
            .lineLimit(1)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .foregroundStyle(selected ? m3.onSecondaryContainer : m3.onSurfaceVariant)
            .background(selected ? m3.secondaryContainer : Color.clear)
            .clipShape(Capsule())
            .overlay(Capsule().stroke(selected ? Color.clear : m3.outlineVariant, lineWidth: 1))
    }
}

struct M3Segmented: View {
    @Environment(\.m3) private var m3
    let options: [String]
    @Binding var selection: Int

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(options.enumerated()), id: \.offset) { index, option in
                Button {
                    selection = index
                } label: {
                    Text(option)
                        .font(AppFont.labelLarge)
                        .lineLimit(1)
                        .padding(.vertical, 9)
                        .frame(maxWidth: .infinity)
                        .foregroundStyle(selection == index ? m3.onSecondaryContainer : m3.onSurfaceVariant)
                        .background(selection == index ? m3.secondaryContainer : Color.clear)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(m3.surfaceContainerHighest)
        .clipShape(Capsule())
    }
}

struct M3TextField: View {
    @Environment(\.m3) private var m3
    let label: String
    @Binding var text: String
    var supporting: String? = nil
    var keyboard: UIKeyboardType = .default
    var monospaced: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(AppFont.bodySmall).foregroundStyle(m3.onSurfaceVariant)
            TextField(label, text: $text)
                .font(monospaced ? AppFont.mono : AppFont.bodyLarge)
                .keyboardType(keyboard)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(m3.surfaceContainerHighest)
                .clipShape(RoundedRectangle(cornerRadius: AppShape.extraSmall, style: .continuous))
            if let supporting {
                Text(supporting).font(AppFont.bodySmall).foregroundStyle(m3.onSurfaceVariant)
            }
        }
    }
}

struct M3Dialog<Content: View>: View {
    @Environment(\.m3) private var m3
    let title: String
    var confirmTitle: String = L("ok")
    var dismissTitle: String = L("cancel")
    var destructive: Bool = false
    var confirm: (() -> Void)? = nil
    var dismiss: (() -> Void)? = nil
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title).font(AppFont.headlineSmall).foregroundStyle(m3.onSurface)
            content().font(AppFont.bodyMedium).foregroundStyle(m3.onSurfaceVariant)
            HStack {
                Spacer()
                if let dismiss {
                    M3Button(title: dismissTitle, style: .text, action: dismiss)
                }
                if let confirm {
                    M3Button(title: confirmTitle, style: .text, action: confirm)
                        .foregroundStyle(destructive ? m3.error : m3.primary)
                }
            }
        }
        .padding(24)
        .background(m3.surfaceContainerHigh)
        .clipShape(RoundedRectangle(cornerRadius: AppShape.extraLarge, style: .continuous))
        .padding(28)
    }
}

struct M3SheetHeader: View {
    @Environment(\.m3) private var m3
    let title: String
    var subtitle: String? = nil
    var onClose: () -> Void

    var body: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(AppFont.headlineSmall).foregroundStyle(m3.onSurface)
                if let subtitle {
                    Text(subtitle).font(AppFont.bodySmall).foregroundStyle(m3.onSurfaceVariant)
                }
            }
            Spacer()
            M3IconButton(icon: "xmark", label: L("close"), filled: true, action: onClose)
        }
    }
}

struct M3Sheet<Content: View>: View {
    @Environment(\.m3) private var m3
    let title: String
    var subtitle: String? = nil
    var onClose: () -> Void
    @ViewBuilder var content: () -> Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                M3SheetHeader(title: title, subtitle: subtitle, onClose: onClose)
                content()
            }
            .padding(20)
            .padding(.bottom, 24)
        }
        .background(m3.surfaceContainerLow)
    }
}

struct M3Snackbar: View {
    @Environment(\.m3) private var m3
    let text: String
    var body: some View {
        Text(text)
            .font(AppFont.bodyMedium)
            .foregroundStyle(m3.inverseOnSurface)
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(m3.inverseSurface)
            .clipShape(RoundedRectangle(cornerRadius: AppShape.small, style: .continuous))
            .padding(.horizontal, 16)
    }
}

struct M3Progress: View {
    @Environment(\.m3) private var m3
    var value: Double? = nil
    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(m3.surfaceContainerHighest)
                if let value {
                    Capsule().fill(m3.primary).frame(width: max(6, proxy.size.width * min(max(value, 0), 1)))
                } else {
                    TimelineView(.animation) { context in
                        let phase = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.6) / 1.6
                        Capsule().fill(m3.primary)
                            .frame(width: proxy.size.width * 0.35)
                            .offset(x: (proxy.size.width * 1.35) * phase - proxy.size.width * 0.35)
                            .clipShape(Capsule())
                    }
                }
            }
        }
        .frame(height: 6)
        .clipShape(Capsule())
    }
}

/// The collapsible top app bar of the library (Material 3 large flexible app bar).
struct M3TopBar<Actions: View>: View {
    @Environment(\.m3) private var m3
    let title: String
    var collapsed: Bool
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        HStack(alignment: .center) {
            Text(title)
                .font(collapsed ? AppFont.titleLarge : AppFont.headlineMedium)
                .foregroundStyle(m3.onSurface)
                .lineLimit(1)
            Spacer()
            actions()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, collapsed ? 6 : 12)
        .background(m3.background)
    }
}
