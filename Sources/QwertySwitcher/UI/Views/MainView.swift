import SwiftUI
import AppKit

// MARK: - Pages

/// Every setting has one place in the sidebar. Until 24.12.2026 the window had
/// three tabs with six folded groups inside the last one, plus three separate
/// windows (exceptions, about, author).
enum SettingsSection: String, CaseIterable, Identifiable {
    case home, corrections, shortcuts, words, games, sound, app, about
    var id: String { rawValue }

    var title: String {
        switch self {
        case .home: return "Главная"
        case .corrections: return "Исправления"
        case .shortcuts: return "Клавиши"
        case .words: return "Слова и шаблоны"
        case .games: return "Игры"
        case .sound: return "Звук"
        case .app: return "Программа"
        case .about: return "О программе"
        }
    }

    var icon: String {
        switch self {
        case .home: return "keyboard"
        case .corrections: return "wand.and.rays"
        case .shortcuts: return "command"
        case .words: return "text.book.closed"
        case .games: return "gamecontroller"
        case .sound: return "speaker.wave.2"
        case .app: return "gearshape"
        case .about: return "info.circle"
        }
    }
}

extension Notification.Name {
    static let settingsSectionRequested = Notification.Name(AppIdentity.keyPrefix + "settingsSectionRequested")
}

// MARK: - Window

struct MainView: View {
    static let windowSize = NSSize(width: 800, height: 600)

    @ObservedObject var viewModel: MainViewModel
    @ObservedObject var wordsModel: ExceptionsViewModel
    @State private var section: SettingsSection

    init(viewModel: MainViewModel, wordsModel: ExceptionsViewModel, section: SettingsSection = .home) {
        self.viewModel = viewModel
        self.wordsModel = wordsModel
        _section = State(initialValue: section)
    }

    var body: some View {
        HStack(spacing: 0) {
            Sidebar(selection: $section, needsAttention: viewModel.needsPermissionRepair)
                .frame(width: 204)
            Group {
                switch section {
                case .home: HomePage(viewModel: viewModel)
                case .corrections: CorrectionsPage(viewModel: viewModel, openWords: { section = .words })
                case .shortcuts: ShortcutsPage(viewModel: viewModel)
                case .words: ExceptionsView(viewModel: wordsModel)
                case .games: GamesPage(viewModel: viewModel)
                case .sound: SoundPage(viewModel: viewModel)
                case .app: AppPage(viewModel: viewModel)
                case .about: AboutView(onDeleteLocalData: { viewModel.onDeleteLocalData?() })
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(AppBackground())
        }
        .frame(width: Self.windowSize.width, height: Self.windowSize.height)
        .ignoresSafeArea()
        .onReceive(NotificationCenter.default.publisher(for: .settingsSectionRequested)) { note in
            if let requested = (note.object as? String).flatMap(SettingsSection.init(rawValue:)) { section = requested }
        }
    }
}

// MARK: - Sidebar

private struct Sidebar: View {
    @Environment(\.appTheme) private var theme
    @Binding var selection: SettingsSection
    let needsAttention: Bool

    private var version: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 38, height: 38)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Qwerty Switcher")
                        .font(.appText(13, weight: .semibold))
                        .foregroundStyle(theme.textPrimary)
                    Text("версия \(version)")
                        .font(.appText(11))
                        .foregroundStyle(theme.textSecondary)
                        .monospacedDigit()
                }
            }
            .padding(.leading, 4)
            .padding(.top, 50)
            .padding(.bottom, Space.lg)

            ForEach(SettingsSection.allCases) { item in
                SidebarRow(
                    item: item, isSelected: item == selection,
                    badge: item == .home && needsAttention
                ) { selection = item }
                if item == .words || item == .app {
                    Spacer().frame(height: Space.sm)
                }
            }
            Spacer()
        }
        .padding(.horizontal, 12)
        .frame(maxHeight: .infinity)
        .background(SidebarMaterial())
        .overlay(alignment: .trailing) {
            Rectangle().fill(theme.border).frame(width: 1)
        }
    }
}

private struct SidebarRow: View {
    @Environment(\.appTheme) private var theme
    let item: SettingsSection
    let isSelected: Bool
    let badge: Bool
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        // Both branches spelled as the same OptionSet type, or the type-checker
        // gives up on the body.
        let traits: AccessibilityTraits = isSelected ? [.isButton, .isSelected] : [.isButton]
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: item.icon)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(isSelected ? theme.accent : theme.textSecondary)
                    .frame(width: 20)
                Text(item.title)
                    .font(.appText(13, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(theme.textPrimary)
                Spacer(minLength: 0)
                if badge {
                    Circle().fill(theme.accentRed).frame(width: 7, height: 7)
                        .accessibilityLabel("требует внимания")
                }
            }
            .padding(.horizontal, 9)
            .frame(height: 31)
            .background(
                RoundedRectangle(cornerRadius: Radius.sidebarRow, style: .continuous)
                    .fill(isSelected ? theme.accent.opacity(theme.isDark ? 0.20 : 0.16)
                        : theme.textPrimary.opacity(isHovered ? 0.06 : 0))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(KeyPressStyle())
        .onHover { isHovered = $0 }
        .accessibilityAddTraits(traits)
    }
}

private struct SidebarMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

// MARK: - Главная

private struct HomePage: View {
    @ObservedObject var viewModel: MainViewModel
    @Environment(\.appTheme) private var theme

    private var isWorking: Bool {
        viewModel.eventTapHealth == .running && viewModel.isAutoSwitchEnabled
    }

    private var statusWord: String {
        guard viewModel.eventTapHealth == .running else { return viewModel.eventTapHealth.title }
        return viewModel.isAutoSwitchEnabled ? "Работает" : "На паузе"
    }

    private var statusLine: String {
        switch viewModel.eventTapHealth {
        case .running:
            guard viewModel.isAutoSwitchEnabled else { return "Слова остаются как набраны" }
            return viewModel.isInstantCorrectionEnabled
                ? "Исправляет раскладку прямо во время набора"
                : "Исправляет раскладку после пробела"
        case .secureInput: return "Открыто поле пароля, набор не читается"
        case .missingPermissions: return "macOS не даёт доступ к клавиатуре"
        case .starting, .unavailable, .stopped: return "Исправления сейчас не работают"
        }
    }

    private var lamp: Color {
        switch viewModel.eventTapHealth {
        case .running: return viewModel.isAutoSwitchEnabled ? Plate.green : Plate.inkSoft
        case .secureInput: return Plate.amber
        case .starting: return Plate.inkSoft
        case .missingPermissions, .unavailable, .stopped: return Plate.red
        }
    }

    private var correction: KeyboardDemo.Correction {
        guard isWorking else { return .never }
        return viewModel.isInstantCorrectionEnabled ? .instant : .atSpace
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.lg) {
                KeyboardHero(
                    title: statusWord, subtitle: statusLine, lamp: lamp,
                    isWorking: isWorking, correction: correction
                ) { controls }

                counters

                SettingsGroup(title: "Раскладки") {
                    LayoutPickerRow(
                        key: "Q", title: "Английская",
                        layouts: viewModel.englishLayouts, selection: $viewModel.selectedEnglishLayoutID
                    )
                    RowDivider()
                    LayoutPickerRow(
                        key: "Й", title: "Русская",
                        layouts: viewModel.russianLayouts, selection: $viewModel.selectedRussianLayoutID
                    )
                    RowDivider()
                    SettingToggleRow(
                        icon: "macwindow.on.rectangle",
                        title: "Своя раскладка у каждой программы",
                        subtitle: "русский в Telegram, английский в терминале",
                        help: "Помнит язык для каждой программы и возвращает его при переключении между "
                            + "окнами. Сохраняется только идентификатор приложения, сам текст никогда "
                            + "не сохраняется.",
                        isOn: $viewModel.isPerAppLayoutEnabled
                    )
                }
            }
            .padding(.horizontal, Space.page)
            .padding(.top, 26)
            .padding(.bottom, Space.page)
        }
    }

    @ViewBuilder private var controls: some View {
        if viewModel.needsPermissionRepair {
            Button(action: viewModel.openPermissionRepair) {
                Text("Выдать доступ…")
                    .font(.appText(12, weight: .semibold))
                    .foregroundStyle(Plate.amberInk)
                    .padding(.horizontal, 13)
                    .frame(height: 30)
                    .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Plate.amber))
            }
            .buttonStyle(KeyPressStyle())
        } else {
            HStack(spacing: 12) {
                if let label = viewModel.timedPauseLabel {
                    Button(label) { viewModel.resumeTimedPause() }
                        .buttonStyle(KeyPressStyle())
                        .font(.appText(12, weight: .medium))
                        .foregroundStyle(Plate.amber)
                        .help("Нажмите, чтобы возобновить сейчас")
                } else if viewModel.isAutoSwitchEnabled {
                    Menu {
                        Button("15 минут") { viewModel.pauseAutoSwitch(minutes: 15) }
                        Button("1 час") { viewModel.pauseAutoSwitch(minutes: 60) }
                        Button("2 часа") { viewModel.pauseAutoSwitch(minutes: 120) }
                    } label: {
                        Text("Пауза")
                            .font(.appText(12, weight: .medium))
                            .foregroundColor(Plate.inkSoft)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    // The plate is dark in the light theme too.
                    .environment(\.colorScheme, .dark)
                }
                Button {
                    viewModel.isAutoSwitchEnabled.toggle()
                } label: {
                    PillSwitch(isOn: viewModel.isAutoSwitchEnabled, height: 28,
                               onColor: Plate.amber, offColor: Color.white.opacity(0.18))
                }
                .buttonStyle(.plain)
                .accessibilityRepresentation {
                    Toggle("Автопереключение", isOn: $viewModel.isAutoSwitchEnabled)
                }
                .help("Автопереключение")
            }
        }
    }

    private var counters: some View {
        HStack(spacing: 0) {
            Counter(value: viewModel.autoSwitchCount, label: "слов исправлено")
            Counter(value: viewModel.doubleShiftCount, label: "через Double Shift")
            Counter(value: viewModel.shiftSwitchCount, label: "смен раскладки")
        }
        .padding(.horizontal, 2)
    }
}

private struct Counter: View {
    @Environment(\.appTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let value: Int
    let label: String

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(value.formatted())
                .font(.system(size: 26, weight: .semibold, design: .rounded))
                .foregroundStyle(theme.textPrimary)
                .monospacedDigit()
                .contentTransition(.numericText())
                .animation(reduceMotion ? nil : .easeOut(duration: 0.28), value: value)
                .lineLimit(1)
                .minimumScaleFactor(0.55)
            Text(label)
                .font(.appText(11))
                .foregroundStyle(theme.textSecondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(value) \(label)")
    }
}

private struct LayoutPickerRow: View {
    let key: String
    let title: String
    let layouts: [KeyboardLayout]
    @Binding var selection: String

    var body: some View {
        HStack(spacing: 12) {
            KeyChip(label: key, height: 28, isLit: true)
                .accessibilityHidden(true)
            RowText(title: title)
            Spacer()
            Picker(title, selection: $selection) {
                ForEach(layouts, id: \.id) { layout in
                    Text(layout.name).tag(layout.id)
                }
            }
            .labelsHidden()
            .frame(width: 190)
        }
        .settingsRowPadding()
    }
}
