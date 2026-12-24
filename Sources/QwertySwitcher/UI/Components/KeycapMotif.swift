import SwiftUI

// MARK: - The app's one graphic idea: a key
//
// The icon is a key, the main screen is a keyboard, so everything small in the
// window is a key too: shortcuts are drawn with the keys you press, setting
// icons sit on a key that is lit while the setting is on.

/// One small key in the window's own theme (white on light, graphite on dark).
struct KeyChip: View {
    @Environment(\.appTheme) private var theme
    let label: String
    /// Wide keys (Shift, Caps Lock) grow with their text; letters stay square.
    var height: CGFloat = 24
    var isLit = false

    var body: some View {
        Text(label)
            .font(.system(size: height * 0.5, weight: .semibold, design: .rounded))
            .foregroundStyle(isLit ? Plate.amberInk : theme.textPrimary)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, height * 0.3)
            .frame(minWidth: height)
            .frame(height: height)
            .background(KeySurface(isLit: isLit, radius: height * 0.28))
    }
}

/// Setting icon on a key: lit = on.
struct KeyIcon: View {
    @Environment(\.appTheme) private var theme
    let systemName: String
    var isLit = false

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(isLit ? Plate.amberInk : theme.textSecondary)
            .frame(width: 28, height: 28)
            .background(KeySurface(isLit: isLit, radius: 8))
            .accessibilityHidden(true)
    }
}

/// Key body: a darker base with the top face sitting 2pt above it.
struct KeySurface: View {
    @Environment(\.appTheme) private var theme
    var isLit = false
    let radius: CGFloat

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(isLit ? Plate.amberDeep : theme.keyBase)
            RoundedRectangle(cornerRadius: radius - 0.5, style: .continuous)
                .fill(LinearGradient(
                    colors: isLit ? [Plate.amberLight, Plate.amber] : [theme.keyTop, theme.keyBottom],
                    startPoint: .top, endPoint: .bottom
                ))
                .padding(.bottom, 2)
                .padding([.top, .horizontal], 0.5)
        }
    }
}

/// «было → стало» next to a setting: what it does, without reading.
struct BeforeAfter: View {
    @Environment(\.appTheme) private var theme
    let before: String
    let after: String
    let isOn: Bool

    var body: some View {
        HStack(spacing: 6) {
            Text(before)
                .foregroundStyle(theme.textSecondary)
            Image(systemName: "arrow.right")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(isOn ? theme.accent : theme.textMuted)
            Text(after)
                .foregroundStyle(isOn ? theme.textPrimary : theme.textSecondary)
        }
        .font(.system(size: 12, weight: .medium, design: .rounded))
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(theme.textPrimary.opacity(0.07)))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Пример: \(before) станет \(after)")
    }
}
