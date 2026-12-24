import SwiftUI

// MARK: - Page

/// One settings page: title, one line saying what it is for, scrolling content.
/// The window never changes size — long pages scroll instead.
struct SettingsPage<Content: View>: View {
    @Environment(\.appTheme) private var theme
    let title: String
    let subtitle: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PageTitle(title: title, subtitle: subtitle)
            ScrollView {
                VStack(alignment: .leading, spacing: Space.lg, content: content)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Space.page)
                    .padding(.top, 2)
                    .padding(.bottom, Space.page)
            }
        }
    }
}

struct PageTitle: View {
    @Environment(\.appTheme) private var theme
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.appText(22, weight: .semibold))
                .foregroundStyle(theme.textPrimary)
                .accessibilityAddTraits(.isHeader)
            Text(subtitle)
                .font(.appText(12))
                .foregroundStyle(theme.textSecondary)
        }
        .padding(.horizontal, Space.page)
        .padding(.top, 30)
        .padding(.bottom, Space.lg)
    }
}

/// A titled group of rows on one card.
struct SettingsGroup<Content: View>: View {
    @Environment(\.appTheme) private var theme
    var title: String?
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let title {
                Text(title)
                    .font(.appText(12, weight: .semibold))
                    .foregroundStyle(theme.textSecondary)
                    .padding(.leading, 2)
                    .accessibilityAddTraits(.isHeader)
            }
            VStack(spacing: 0, content: content)
                .settingsCard()
        }
    }
}

struct RowDivider: View {
    @Environment(\.appTheme) private var theme
    var inset: CGFloat = 54

    var body: some View {
        Rectangle()
            .fill(theme.border)
            .frame(height: 1)
            .padding(.leading, inset)
    }
}

// MARK: - Rows

/// Title over subtitle, the same everywhere.
struct RowText: View {
    @Environment(\.appTheme) private var theme
    let title: String
    var subtitle: String?
    /// Longer explanation as a native tooltip on a small icon, only when the
    /// subtitle alone does not say what the setting does.
    var help: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                Text(title)
                    .font(.appText(13, weight: .medium))
                    .foregroundStyle(theme.textPrimary)
                if let help { HelpIcon(text: help) }
            }
            if let subtitle {
                Text(subtitle)
                    .font(.appText(11))
                    .foregroundStyle(theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .multilineTextAlignment(.leading)
    }
}

/// Icon on a key, text, anything on the right.
struct SettingRow<Trailing: View>: View {
    let icon: String
    var isLit = false
    let title: String
    var subtitle: String?
    var help: String?
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 12) {
            KeyIcon(systemName: icon, isLit: isLit)
            RowText(title: title, subtitle: subtitle, help: help)
            Spacer(minLength: Space.sm)
            trailing()
        }
        .settingsRowPadding()
    }
}

struct SettingToggleRow: View {
    let icon: String
    let title: String
    let subtitle: String
    var help: String?
    /// «было → стало» shown next to the switch.
    var example: (before: String, after: String)?
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            HStack(spacing: 12) {
                KeyIcon(systemName: icon, isLit: isOn)
                RowText(title: title, subtitle: subtitle, help: help)
                if let example {
                    Spacer(minLength: Space.sm)
                    BeforeAfter(before: example.before, after: example.after, isOn: isOn)
                }
            }
        }
        .toggleStyle(.pill)
        .settingsRowPadding()
        .accessibilityHint(help ?? subtitle)
    }
}

/// A shortcut row: the keys themselves instead of an icon.
struct ShortcutRow: View {
    @Environment(\.appTheme) private var theme
    let keys: [String]
    /// "+" for keys held together, nil for the same key pressed in a row.
    var joiner: String?
    let title: String
    let subtitle: String
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            HStack(spacing: 14) {
                HStack(spacing: 4) {
                    ForEach(Array(keys.enumerated()), id: \.offset) { index, key in
                        if index > 0, let joiner {
                            Text(joiner)
                                .font(.appText(11, weight: .medium))
                                .foregroundStyle(theme.textMuted)
                        }
                        KeyChip(label: key, height: 26, isLit: isOn)
                    }
                }
                .frame(width: 156, alignment: .leading)
                .accessibilityHidden(true)
                RowText(title: title, subtitle: subtitle)
            }
        }
        .toggleStyle(.pill)
        .settingsRowPadding()
        .accessibilityHint(subtitle)
    }
}

/// What an empty list says instead of nothing.
struct EmptyHint: View {
    @Environment(\.appTheme) private var theme
    let icon: String
    let title: String
    let text: String

    var body: some View {
        VStack(spacing: 6) {
            KeyIcon(systemName: icon, isLit: false)
                .scaleEffect(1.35)
                .padding(.bottom, 10)
            Text(title)
                .font(.appText(14, weight: .semibold))
                .foregroundStyle(theme.textPrimary)
            Text(text)
                .font(.appText(12))
                .foregroundStyle(theme.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.bottom, 40)
        .allowsHitTesting(false)
    }
}

/// Small text action inside a card or a page.
struct LinkButton: View {
    @Environment(\.appTheme) private var theme
    let title: String
    var color: Color?
    let action: () -> Void

    init(_ title: String, color: Color? = nil, action: @escaping () -> Void) {
        self.title = title
        self.color = color
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.appText(12, weight: .medium))
                .foregroundStyle(color ?? theme.accentText)
                .contentShape(Rectangle())
        }
        .buttonStyle(KeyPressStyle())
    }
}

/// Small `questionmark.circle` that shows a native tooltip on hover.
struct HelpIcon: View {
    @Environment(\.appTheme) private var theme
    let text: String

    var body: some View {
        Image(systemName: "questionmark.circle")
            .font(.system(size: 11))
            .foregroundStyle(theme.textMuted)
            .help(text)
    }
}

extension View {
    func settingsRowPadding() -> some View {
        padding(.horizontal, Space.md).padding(.vertical, 11)
    }
}

/// The one filled button: amber with dark ink (white on amber is 2.1:1).
struct AmberButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.appText(12, weight: .semibold))
            .foregroundStyle(Plate.amberInk)
            .padding(.horizontal, 14)
            .frame(height: 28)
            .background(KeySurface(isLit: true, radius: 8))
            .opacity(isEnabled ? 1 : 0.4)
            .offset(y: configuration.isPressed ? 1 : 0)
    }
}
