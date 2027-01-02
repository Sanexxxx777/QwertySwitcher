import SwiftUI

// MARK: - Исправления

struct CorrectionsPage: View {
    @ObservedObject var viewModel: MainViewModel
    let openWords: () -> Void

    var body: some View {
        SettingsPage(title: "Исправления", subtitle: "Что чинить и в какой момент") {
            SettingsGroup(title: "Раскладка") {
                SettingToggleRow(
                    icon: "bolt",
                    title: "Мгновенная коррекция",
                    subtitle: "с четвёртой буквы, не дожидаясь пробела",
                    help: "Исправляет прямо во время набора. Если мешает в терминале, выключи её здесь.",
                    example: ("ghbd", "прив"),
                    isOn: $viewModel.isInstantCorrectionEnabled
                )
                RowDivider()
                SettingToggleRow(
                    icon: "character.book.closed",
                    title: "Незнакомые слова",
                    subtitle: "жаргон и имена, которых нет в словаре",
                    help: "Смотрит, какие буквы обычно стоят рядом в русских и английских словах. "
                        + "Срабатывает после пробела, в терминалах не работает. "
                        + "Выключено по умолчанию.",
                    example: ("ljyfnbnm", "донатить"),
                    isOn: $viewModel.isLetterModelEnabled
                )
                RowDivider()
                SettingToggleRow(
                    icon: "brain.head.profile",
                    title: "Учиться на моих исправлениях",
                    subtitle: "после двух ваших правок чинит само",
                    help: "Слово, дважды исправленное Double Shift в течение 30 дней, начинает "
                        + "исправляться само. Список: «Слова и шаблоны» → «Выученные».",
                    isOn: $viewModel.isLearningEnabled
                )
            }

            SettingsGroup(title: "Текст") {
                SettingToggleRow(
                    icon: "textformat.size",
                    title: "Умный регистр",
                    subtitle: "залипший Shift и заглавная после точки",
                    help: "Исправляет случайно удержанный Shift в первых двух буквах и "
                        + "делает заглавной следующее обычное слово после точки, ! или ?. "
                        + "Выключено по умолчанию.",
                    example: ("ПРивет", "Привет"),
                    isOn: $viewModel.isSmartCaseEnabled
                )
                RowDivider()
                SettingToggleRow(
                    icon: "textformat",
                    title: "Ёфикатор",
                    subtitle: "возвращает букву ё",
                    example: ("еще", "ещё"),
                    isOn: $viewModel.isYoficatorEnabled
                )
                RowDivider()
                SettingToggleRow(
                    icon: "text.badge.plus",
                    title: "Текстовые шаблоны",
                    subtitle: "короткая команда вместо длинного текста",
                    help: "Например, команда «addr» может вставлять полный адрес. "
                        + "Шаблоны хранятся только на этом Mac и поддерживают несколько строк.",
                    example: ("addr", "адрес"),
                    isOn: $viewModel.isSnippetExpansionEnabled
                )
            }

            LinkButton("Исключения, выученные слова и шаблоны…", action: openWords)
        }
    }
}

// MARK: - Клавиши

struct ShortcutsPage: View {
    @ObservedObject var viewModel: MainViewModel

    var body: some View {
        SettingsPage(title: "Клавиши", subtitle: "Когда хочется сделать руками") {
            SettingsGroup {
                ShortcutRow(
                    keys: ["⇧", "⇧"],
                    title: "Double Shift",
                    subtitle: "переделать последнее слово или выделенный текст",
                    isOn: $viewModel.isDoubleShiftEnabled
                )
                RowDivider(inset: Space.md)
                ShortcutRow(
                    keys: ["⇧"],
                    title: "Одиночный Shift",
                    subtitle: "сменить раскладку",
                    isOn: $viewModel.isSingleShiftEnabled
                )
                RowDivider(inset: Space.md)
                ShortcutRow(
                    keys: ["⇪"],
                    title: "Caps Lock",
                    subtitle: "сменить раскладку, не включая верхний регистр",
                    isOn: $viewModel.isCapsLockSwitchEnabled
                )
                RowDivider(inset: Space.md)
                ShortcutRow(
                    keys: ["⇧ левый", "⇧ правый"],
                    title: "Оба Shift вместе",
                    subtitle: "включить или выключить автопереключение",
                    isOn: $viewModel.isSplitShiftEnabled
                )
                RowDivider(inset: Space.md)
                ShortcutRow(
                    keys: ["⌘", "⌥", "⇧", "V"],
                    title: "Вставить без оформления",
                    subtitle: "только текст: без шрифтов, цветов и ссылок",
                    isOn: $viewModel.isPasteNoFormatEnabled
                )
            }
        }
    }
}

// MARK: - Игры

struct GamesPage: View {
    @ObservedObject var viewModel: MainViewModel
    @Environment(\.appTheme) private var theme

    var body: some View {
        SettingsPage(title: "Игры", subtitle: "WASD это не слово, и чинить его не надо") {
            SettingsGroup {
                SettingToggleRow(
                    icon: "gamecontroller",
                    title: "Не трогать раскладку в играх",
                    subtitle: "игра определяется сама",
                    help: "Пока приложение похоже на игру (по типу или по стилю набора), "
                        + "Qwerty Switcher не переключает раскладку и не исправляет слова.",
                    isOn: $viewModel.isGameModeEnabled
                )
            }

            // Shows what Game Mode has locked onto: a silent pause with no
            // visible reason reads as "broken". «Это не игра» is permanent.
            SettingsGroup(title: "Распознанные игры") {
                if viewModel.recognizedGames.isEmpty {
                    Text("Пока ни одной. Игра появится здесь после первого запуска.")
                        .font(.appText(12))
                        .foregroundStyle(theme.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .settingsRowPadding()
                } else {
                    ForEach(Array(viewModel.recognizedGames.enumerated()), id: \.element) { index, bundleID in
                        if index > 0 { RowDivider(inset: Space.md) }
                        HStack(spacing: Space.sm) {
                            Text(bundleID)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(theme.textPrimary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            LinkButton("Это не игра") { viewModel.denyGame(bundleID) }
                        }
                        .settingsRowPadding()
                    }
                }
            }
        }
    }
}

// MARK: - Звук

struct SoundPage: View {
    @ObservedObject var viewModel: MainViewModel
    @Environment(\.appTheme) private var theme

    private var options: [String] { [SoundService.noSoundName] + SoundService.systemSoundNames }

    var body: some View {
        SettingsPage(title: "Звук", subtitle: "Слышно, что раскладка сменилась") {
            SettingsGroup {
                SettingToggleRow(
                    icon: "speaker.wave.2",
                    title: "Звуки",
                    subtitle: "подтверждать исправления и смену раскладки",
                    isOn: $viewModel.isSoundEnabled
                )
                RowDivider()
                SettingToggleRow(
                    icon: "waveform",
                    title: "Звук смены раскладки",
                    subtitle: "и тихий сигнал после автоматического исправления",
                    isOn: $viewModel.isLayoutSoundEnabled
                )
                RowDivider()
                SettingRow(
                    icon: "music.note",
                    isLit: viewModel.isLayoutSoundEnabled && viewModel.layoutSoundName != SoundService.noSoundName,
                    title: "Мелодия", subtitle: "системные звуки macOS"
                ) {
                    Button { viewModel.previewLayoutSound() } label: {
                        Image(systemName: "play.fill")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(theme.accentText)
                            .frame(width: 26, height: 26)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(KeyPressStyle())
                    .disabled(viewModel.layoutSoundName == SoundService.noSoundName)
                    .help("Прослушать выбранный звук")
                    .accessibilityLabel("Прослушать выбранный звук")

                    // Choosing a sound plays it: the point is to pick by ear.
                    Picker("Мелодия", selection: Binding(
                        get: { viewModel.layoutSoundName },
                        set: { viewModel.layoutSoundName = $0; viewModel.previewLayoutSound() }
                    )) {
                        ForEach(options, id: \.self) { name in
                            Text(name == SoundService.noSoundName ? "Без звука" : name).tag(name)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 140)
                }
            }
        }
    }
}

// MARK: - Программа

struct AppPage: View {
    @ObservedObject var viewModel: MainViewModel
    @Environment(\.appTheme) private var theme

    var body: some View {
        SettingsPage(title: "Программа", subtitle: "Запуск, обновления, данные") {
            SettingsGroup {
                SettingToggleRow(
                    icon: "power",
                    title: "Запускать при входе в систему",
                    subtitle: "приложение сразу готово после включения Mac",
                    isOn: $viewModel.isAutoStartEnabled
                )
                RowDivider()
                SettingRow(icon: "circle.lefthalf.filled", title: "Тема") {
                    Picker("Тема", selection: $viewModel.themePreference) {
                        ForEach(ThemePreference.allCases, id: \.self) { pref in
                            Text(pref.label).tag(pref)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 220)
                }
            }

            SettingsGroup(title: "Обновления") {
                SettingToggleRow(
                    icon: "arrow.down.circle",
                    title: "Проверять автоматически",
                    subtitle: "раз в сутки, один запрос к shulgin.is-a.dev, без данных о вас",
                    isOn: $viewModel.isUpdatesAutoCheckEnabled
                )
                RowDivider()
                SettingToggleRow(
                    icon: "checkmark.circle",
                    title: "Устанавливать автоматически",
                    subtitle: "когда вы не печатаете; права доступа сохраняются",
                    isOn: $viewModel.isUpdatesAutoInstallEnabled
                )
                .disabled(!viewModel.isUpdatesAutoCheckEnabled)
                .opacity(viewModel.isUpdatesAutoCheckEnabled ? 1 : 0.4)
                RowDivider()
                UpdateStatusRow(viewModel: viewModel)
            }

            SettingsGroup(title: "Резервная копия") {
                SettingRow(
                    icon: "externaldrive",
                    title: "Настройки, исключения и профили",
                    subtitle: viewModel.settingsBackupMessage ?? "логи и набранный текст в копию не попадают"
                ) {
                    HStack(spacing: Space.md) {
                        LinkButton("Сохранить…") { viewModel.exportSettings() }
                        LinkButton("Загрузить…") { viewModel.importSettings() }
                    }
                }
            }

            logs
        }
    }

    private var logs: some View {
        SettingsGroup(title: "Логи") {
            SettingToggleRow(
                icon: "text.magnifyingglass",
                title: "Подробный лог",
                subtitle: "каждое слово и коды нажатых клавиш, хранится 5 дней",
                help: "Включайте, если нужно прислать диагностику или разобрать ошибку. "
                    + "Пока выключен, нажатия клавиш на диск не попадают. Включённым он пишет "
                    + "и коды клавиш: файл доступен только вашей учётной записи, а кнопка "
                    + "«Собрать отчёт» эти строки вырезает.",
                isOn: $viewModel.isVerboseLogEnabled
            )
            RowDivider()
            VStack(alignment: .leading, spacing: Space.sm) {
                HStack(spacing: Space.md) {
                    LinkButton("Показать лог") { viewModel.openLogFile() }
                    LinkButton("Открыть папку") { viewModel.revealLogFolder() }
                    LinkButton("Собрать отчёт") { viewModel.collectDiagnosticsReport() }
                    Spacer()
                }
                if let message = viewModel.diagnosticsMessage {
                    Text(message)
                        .font(.appText(11))
                        .foregroundStyle(theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ScrollView {
                    Text(viewModel.logTail.isEmpty ? "Пока пусто" : viewModel.logTail)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(theme.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(height: 92)
                .padding(Space.xs + 2)
                .background(theme.bgInput)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .settingsRowPadding()
        }
    }
}

/// Status line + action of the opt-in updater. Observes `UpdateController`
/// itself, so a background check finishing repaints the open window.
private struct UpdateStatusRow: View {
    @ObservedObject var viewModel: MainViewModel
    @ObservedObject private var controller: UpdateController

    init(viewModel: MainViewModel) {
        self.viewModel = viewModel
        self._controller = ObservedObject(wrappedValue: viewModel.updateController)
    }

    var body: some View {
        SettingRow(icon: "arrow.triangle.2.circlepath", title: controller.displayStatusText) {
            if controller.canOfferInstallButton {
                LinkButton("Установить") { viewModel.installAvailableUpdate() }
            } else if controller.needsManualDownload {
                LinkButton("Скачать с сайта") { NSWorkspace.shared.open(UpdateController.storeURL) }
            } else {
                LinkButton("Проверить сейчас") { viewModel.checkForUpdatesNow() }
            }
        }
    }
}
