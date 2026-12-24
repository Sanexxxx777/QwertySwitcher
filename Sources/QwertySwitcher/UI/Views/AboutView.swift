import SwiftUI

struct AboutView: View {
    let onDeleteLocalData: () -> Void
    @Environment(\.appTheme) private var theme
    @State private var showsPolicy = false

    var body: some View {
        SettingsPage(title: "О программе", subtitle: "Бесплатно, без подписки и рекламы") {
            SettingsGroup {
                infoRow("Словарь", "≈697 000 слов, русские и английские")
                RowDivider(inset: Space.md)
                infoRow("Как работает", "фильтр Блума и точная проверка по словарю")
                RowDivider(inset: Space.md)
                infoRow("Приватность", "ввод остаётся на Mac, телеметрии нет")
                RowDivider(inset: Space.md)
                infoRow("Автор", "Александр Шульгин, @Aleksandr_NFA")
            }

            AuthorLinksView()

            SettingsGroup(title: "Ваши данные") {
                HStack {
                    RowText(title: "Политика приватности", subtitle: "что хранится и что никуда не уходит")
                    Spacer()
                    LinkButton(showsPolicy ? "Свернуть" : "Прочитать") { showsPolicy.toggle() }
                }
                .settingsRowPadding()
                if showsPolicy {
                    RowDivider(inset: Space.md)
                    Text(PrivacyService.policyText)
                        .font(.appText(12))
                        .foregroundStyle(theme.textSecondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .settingsRowPadding()
                }
                RowDivider(inset: Space.md)
                HStack {
                    RowText(title: "Удалить всё", subtitle: "настройки, статистика, выученные слова и логи")
                    Spacer()
                    LinkButton("Удалить данные…", color: theme.accentRed, action: onDeleteLocalData)
                }
                .settingsRowPadding()
            }
        }
    }

    private func infoRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.md) {
            Text(label)
                .foregroundStyle(theme.textSecondary)
                .frame(width: 110, alignment: .leading)
            Text(value)
                .foregroundStyle(theme.textPrimary)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .font(.appText(13))
        .settingsRowPadding()
    }
}
