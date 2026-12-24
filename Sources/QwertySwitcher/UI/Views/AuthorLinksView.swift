import SwiftUI
import AppKit

/// Links to the author's portfolio, storefront and Telegram, on the «О программе» page.
struct AuthorLinksView: View {
    @Environment(\.appTheme) private var theme

    /// Exposed so `AuthorLinksViewTests` can assert every URL/handle is
    /// present without duplicating the literals in the test file.
    static let links: [(icon: String, title: String, subtitle: String, url: String)] = [
        (
            "person.text.rectangle", "Портфолио: просто",
            "Понятным языком: что могу сделать для вас",
            "https://shulgin.is-a.dev/store/prosto/"
        ),
        (
            "chevron.left.forwardslash.chevron.right", "Портфолио: профи",
            "Для технической аудитории: код, проекты, пруфы",
            "https://shulgin.is-a.dev/"
        ),
        (
            "bag", "Витрина",
            "Приложения, готовый код и услуги",
            "https://shulgin.is-a.dev/store/"
        ),
        (
            "paperplane", "Написать в Telegram",
            "@Aleksandr_NFA: вопросы, идеи, заказы",
            "https://t.me/Aleksandr_NFA"
        ),
    ]

    var body: some View {
        SettingsGroup(title: "Автор и проекты") {
            ForEach(Array(Self.links.enumerated()), id: \.offset) { index, link in
                if index > 0 { RowDivider() }
                AuthorLinkRow(icon: link.icon, title: link.title, subtitle: link.subtitle, url: link.url)
            }
        }
    }
}

private struct AuthorLinkRow: View {
    @Environment(\.appTheme) private var theme
    let icon: String
    let title: String
    let subtitle: String
    let url: String
    @State private var isHovered = false

    var body: some View {
        Button {
            guard let target = URL(string: url) else { return }
            NSWorkspace.shared.open(target)
        } label: {
            HStack(spacing: 12) {
                KeyIcon(systemName: icon)
                RowText(title: title, subtitle: subtitle)
                Spacer()
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(theme.textMuted)
            }
            .settingsRowPadding()
            .contentShape(Rectangle())
            .background(theme.textPrimary.opacity(isHovered ? 0.04 : 0))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}
