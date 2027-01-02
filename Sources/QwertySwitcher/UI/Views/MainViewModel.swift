import SwiftUI
import AppKit
import UniformTypeIdentifiers

final class MainViewModel: ObservableObject {
    private let statsService: StatisticsService
    private let prefsService: PreferencesService
    private let inputSourceManager: InputSourceManager
    private let perAppLayoutService: PerAppLayoutService
    private let keyboardMonitor: KeyboardMonitor
    private let autoStartService: AutoStartService
    private let timedPauseService: TimedPauseService
    private let settingsBackupService: SettingsBackupService
    private let permissionsService = PermissionsService()
    let updateController: UpdateController
    private var isSyncingAutoSwitch = false
    var onDeleteLocalData: (() -> Void)?

    @Published var autoSwitchCount: Int = 0
    @Published var shiftSwitchCount: Int = 0
    @Published var doubleShiftCount: Int = 0
    @Published var eventTapHealth: EventTapHealth
    @Published var settingsBackupMessage: String?

    @Published var isAutoSwitchEnabled: Bool {
        didSet {
            prefsService.isAutoSwitchEnabled = isAutoSwitchEnabled
            // `onAutoSwitchUpdated` below reassigns this same property to sync
            // it after a toggle that came from the menu or the L+R Shift combo
            // — without the guard, that reassignment would fire `didSet` again
            // and mislabel someone else's toggle as "(window)" in the log,
            // defeating the point of tagging the source at all.
            guard !isSyncingAutoSwitch else { return }
            timedPauseService.cancelScheduledResume()
            DebugLog.shared.log("UI", "auto-switch → \(isAutoSwitchEnabled ? "ON" : "OFF") (window)")
            NotificationCenter.default.post(name: .autoSwitchToggled, object: nil)
        }
    }
    @Published var isSplitShiftEnabled: Bool {
        didSet { prefsService.isSplitShiftEnabled = isSplitShiftEnabled }
    }
    @Published var isPasteNoFormatEnabled: Bool {
        didSet { prefsService.isPasteNoFormatEnabled = isPasteNoFormatEnabled }
    }
    @Published var isYoficatorEnabled: Bool {
        didSet { prefsService.isYoficatorEnabled = isYoficatorEnabled }
    }
    @Published var isSoundEnabled: Bool {
        didSet { prefsService.isSoundEnabled = isSoundEnabled }
    }
    @Published var isLayoutSoundEnabled: Bool {
        didSet { prefsService.isLayoutSoundEnabled = isLayoutSoundEnabled }
    }
    @Published var layoutSoundName: String {
        didSet { prefsService.layoutSoundName = layoutSoundName }
    }
    @Published var isSingleShiftEnabled: Bool {
        didSet { prefsService.isSingleShiftEnabled = isSingleShiftEnabled }
    }
    @Published var isDoubleShiftEnabled: Bool {
        didSet { prefsService.isDoubleShiftEnabled = isDoubleShiftEnabled }
    }
    @Published var isCapsLockSwitchEnabled: Bool {
        didSet { prefsService.isCapsLockSwitchEnabled = isCapsLockSwitchEnabled }
    }
    @Published var isInstantCorrectionEnabled: Bool {
        didSet { prefsService.isInstantCorrectionEnabled = isInstantCorrectionEnabled }
    }
    @Published var isSnippetExpansionEnabled: Bool {
        didSet { prefsService.isSnippetExpansionEnabled = isSnippetExpansionEnabled }
    }
    @Published var isSmartCaseEnabled: Bool {
        didSet { prefsService.isSmartCaseEnabled = isSmartCaseEnabled }
    }
    @Published var isLetterModelEnabled: Bool {
        didSet { prefsService.isLetterModelEnabled = isLetterModelEnabled }
    }
    /// Mechanism A/B/C (learning_spec.md — обучение на паттернах). Beyond
    /// the plain preference write every other toggle here does, this one
    /// also has to reach `KeyboardMonitor`'s already-live `LearnedWordsStore`/
    /// `PersonalFrequencyStore` — `Preferences.isLearningEnabled` alone is
    /// re-checked live everywhere EXCEPT the boundary-path word provider,
    /// which reads each store's own `isEnabled` (see
    /// `KeyboardMonitor.setLearningEnabled` for why).
    @Published var isLearningEnabled: Bool {
        didSet {
            prefsService.isLearningEnabled = isLearningEnabled
            keyboardMonitor.setLearningEnabled(isLearningEnabled)
        }
    }
    @Published var isVerboseLogEnabled: Bool {
        didSet { prefsService.isVerboseLogEnabled = isVerboseLogEnabled }
    }
    /// Game Mode (gamemode-spec-20260831.md). `GameModeState` reads this
    /// live off `PreferencesService` through its own `isEnabled` closure
    /// (`GameModeState.shared`'s default argument), so — unlike
    /// `isLearningEnabled` — there is no second live store to reach into
    /// here; the plain preference write is the whole story. It doesn't see
    /// the flip on its own, though (spec's open question from wave 1), so
    /// turning it off logs the one event `GameModeState` itself can't.
    @Published var isGameModeEnabled: Bool {
        didSet {
            prefsService.isGameModeEnabled = isGameModeEnabled
            guard !isGameModeEnabled else { return }
            DebugLog.shared.log("GM", "game mode OFF reason=disabled")
        }
    }
    /// "Распознанные игры" list (wave 3) — a snapshot, refreshed after the
    /// one action that can change it from this window (`denyGame`). Same
    /// non-live-polling posture `ExceptionsViewModel.autoLearned` already
    /// has for its own snapshot-on-init dictionary.
    @Published var recognizedGames: [String] = []
    @Published var isPerAppLayoutEnabled: Bool {
        didSet { perAppLayoutService.isEnabled = isPerAppLayoutEnabled }
    }
    @Published var isAutoStartEnabled: Bool {
        didSet {
            guard isAutoStartEnabled != autoStartService.isEnabled else { return }
            let wanted = isAutoStartEnabled
            try? autoStartService.setEnabled(wanted)
            isAutoStartEnabled = autoStartService.isEnabled
            // macOS can require the user's own approval; without this the switch just sprang back.
            if wanted, !isAutoStartEnabled { autoStartService.openLoginItemsSettings() }
        }
    }
    @Published var themePreference: ThemePreference {
        didSet {
            prefsService.themePreference = themePreference
            NotificationCenter.default.post(name: .themePreferenceChanged, object: nil)
        }
    }
    @Published var selectedEnglishLayoutID: String {
        didSet { persistActiveLayouts() }
    }
    @Published var selectedRussianLayoutID: String {
        didSet { persistActiveLayouts() }
    }
    /// The "install automatically" row below is only interactive while this
    /// is on (see `MainView`) — turning this off does NOT itself clear a
    /// previously saved `isUpdatesAutoInstallEnabled`, matching the rest of
    /// this view model's plain "one property, one preference" pattern.
    @Published var isUpdatesAutoCheckEnabled: Bool {
        didSet {
            prefsService.updatesAutoCheck = isUpdatesAutoCheckEnabled
            updateController.settingsChanged()
        }
    }
    @Published var isUpdatesAutoInstallEnabled: Bool {
        didSet {
            prefsService.updatesAutoInstall = isUpdatesAutoInstallEnabled
            updateController.settingsChanged()
        }
    }
    @Published var diagnosticsMessage: String?

    var englishLayouts: [KeyboardLayout] {
        inputSourceManager.supportedLayouts.filter { $0.isEnglish }
    }

    var russianLayouts: [KeyboardLayout] {
        inputSourceManager.supportedLayouts.filter { $0.isRussian }
    }

    /// True only when the event tap can't run because Accessibility or Input
    /// Monitoring was revoked after launch — the one case the in-window
    /// status can't self-heal without sending the user to System Settings.
    var needsPermissionRepair: Bool { eventTapHealth == .missingPermissions }

    /// Same sequencing as onboarding: prompt first, System Settings only as the
    /// fallback. Firing both at once put two foreign windows in front of ours.
    func openPermissionRepair() {
        switch OnboardingStateMachine.pendingPermission(for: permissionsStatus) {
        case .accessibility:
            permissionsService.requestAccessibilityThenSettings()
        case .inputMonitoring:
            permissionsService.requestInputMonitoringThenSettings()
        case nil:
            break
        }
    }

    private var permissionsStatus: OnboardingStatus {
        OnboardingStatus(
            hasAccessibility: permissionsService.hasAccessibility,
            hasInputMonitoring: permissionsService.hasInputMonitoring,
            isInterceptionRunning: eventTapHealth == .running || eventTapHealth == .secureInput
        )
    }

    /// Last ~20 lines of the debug log, for the in-window log preview.
    var logTail: String {
        let lines = DebugLog.shared.currentContents.split(separator: "\n", omittingEmptySubsequences: true)
        return lines.suffix(20).joined(separator: "\n")
    }

    func openLogFile() {
        NSWorkspace.shared.open(DebugLog.shared.fileURL)
    }

    func revealLogFolder() {
        NSWorkspace.shared.activateFileViewerSelecting([DebugLog.shared.fileURL])
    }

    init(statsService: StatisticsService, prefsService: PreferencesService,
         inputSourceManager: InputSourceManager,
         perAppLayoutService: PerAppLayoutService,
         keyboardMonitor: KeyboardMonitor,
         autoStartService: AutoStartService,
         timedPauseService: TimedPauseService,
         settingsBackupService: SettingsBackupService,
         updateController: UpdateController) {
        self.statsService = statsService
        self.prefsService = prefsService
        self.inputSourceManager = inputSourceManager
        self.perAppLayoutService = perAppLayoutService
        self.keyboardMonitor = keyboardMonitor
        self.autoStartService = autoStartService
        self.timedPauseService = timedPauseService
        self.settingsBackupService = settingsBackupService
        self.updateController = updateController

        isSyncingAutoSwitch = true
        self.isAutoSwitchEnabled = prefsService.isAutoSwitchEnabled
        isSyncingAutoSwitch = false
        self.isSplitShiftEnabled = prefsService.isSplitShiftEnabled
        self.isPasteNoFormatEnabled = prefsService.isPasteNoFormatEnabled
        self.isYoficatorEnabled = prefsService.isYoficatorEnabled
        self.isSoundEnabled = prefsService.isSoundEnabled
        self.isLayoutSoundEnabled = prefsService.isLayoutSoundEnabled
        self.layoutSoundName = prefsService.layoutSoundName
        self.isSingleShiftEnabled = prefsService.isSingleShiftEnabled
        self.isDoubleShiftEnabled = prefsService.isDoubleShiftEnabled
        self.isCapsLockSwitchEnabled = prefsService.isCapsLockSwitchEnabled
        self.isInstantCorrectionEnabled = prefsService.isInstantCorrectionEnabled
        self.isSnippetExpansionEnabled = prefsService.isSnippetExpansionEnabled
        self.isSmartCaseEnabled = prefsService.isSmartCaseEnabled
        self.isLetterModelEnabled = prefsService.isLetterModelEnabled
        self.isLearningEnabled = prefsService.isLearningEnabled
        self.isVerboseLogEnabled = prefsService.isVerboseLogEnabled
        self.isGameModeEnabled = prefsService.isGameModeEnabled
        self.recognizedGames = GameModeState.shared.recognizedGames
        self.isPerAppLayoutEnabled = perAppLayoutService.isEnabled
        self.isAutoStartEnabled = autoStartService.isEnabled
        self.themePreference = prefsService.themePreference
        let activeLayouts = inputSourceManager.resolvedActiveLayouts(
            preferredIDs: prefsService.activeLayoutIDs
        )
        self.selectedEnglishLayoutID = activeLayouts.first(where: \.isEnglish)?.id
            ?? inputSourceManager.supportedLayouts.first(where: \.isEnglish)?.id
            ?? ""
        self.selectedRussianLayoutID = activeLayouts.first(where: \.isRussian)?.id
            ?? inputSourceManager.supportedLayouts.first(where: \.isRussian)?.id
            ?? ""
        self.eventTapHealth = keyboardMonitor.health
        self.settingsBackupMessage = nil
        self.isUpdatesAutoCheckEnabled = prefsService.updatesAutoCheck
        self.isUpdatesAutoInstallEnabled = prefsService.updatesAutoInstall
        self.diagnosticsMessage = nil
        refreshStats()

        NotificationCenter.default.addObserver(
            self, selector: #selector(onStatsUpdated),
            name: .statsUpdated, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(onAutoSwitchUpdated),
            name: .autoSwitchToggled, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(onHealthUpdated),
            name: .eventTapHealthChanged, object: nil
        )
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    @objc private func onStatsUpdated() {
        DispatchQueue.main.async {
            self.refreshStats()
        }
    }

    @objc private func onAutoSwitchUpdated() {
        DispatchQueue.main.async {
            let value = self.prefsService.isAutoSwitchEnabled
            if self.isAutoSwitchEnabled != value {
                self.isSyncingAutoSwitch = true
                self.isAutoSwitchEnabled = value
                self.isSyncingAutoSwitch = false
            }
        }
    }

    @objc private func onHealthUpdated() {
        DispatchQueue.main.async {
            self.eventTapHealth = self.keyboardMonitor.health
        }
    }

    private func persistActiveLayouts() {
        let ids = [selectedEnglishLayoutID, selectedRussianLayoutID].filter { !$0.isEmpty }
        guard ids.count == 2 else { return }
        prefsService.activeLayoutIDs = ids
        NotificationCenter.default.post(name: .activeLayoutsChanged, object: nil)
    }

    /// Plays the currently selected layout sound so the owner can audition
    /// choices in Settings without needing to trigger a real layout switch.
    func previewLayoutSound() {
        SoundService.shared.previewLayoutSound(named: layoutSoundName)
    }

    var timedPauseLabel: String? { timedPauseService.resumeLabel() }

    func pauseAutoSwitch(minutes: Int) {
        timedPauseService.pause(for: TimeInterval(minutes * 60))
    }

    func resumeTimedPause() {
        timedPauseService.resumeNow()
    }

    /// "Это не игра" — per-entry action for the "Распознанные игры" list.
    /// Permanent (spec §5: DENIED overrides declared/persisted/behavioral
    /// alike, no undo surface in v1), same one-way delete shape as
    /// `ExceptionsViewModel.removeAutoLearned`.
    func denyGame(_ bundleID: String) {
        GameModeState.shared.deny(bundleID)
        recognizedGames = GameModeState.shared.recognizedGames
    }

    func checkForUpdatesNow() {
        updateController.checkNow()
    }

    func installAvailableUpdate() {
        updateController.installAvailableUpdate()
    }

    /// "Собрать отчёт" — writes a zip to ~/Downloads and reveals it in
    /// Finder; the message doubles as this row's only feedback surface.
    func collectDiagnosticsReport() {
        do {
            let url = try DiagnosticsExportService().export()
            NSWorkspace.shared.activateFileViewerSelecting([url])
            diagnosticsMessage = "Отчёт сохранён: \(url.lastPathComponent). Отправьте файл в Telegram: t.me/Aleksandr_NFA"
        } catch {
            diagnosticsMessage = "Не удалось собрать отчёт: \(error.localizedDescription)"
        }
    }

    func exportSettings() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "QwertySwitcher-settings.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try settingsBackupService.encodedBackup().write(to: url, options: .atomic)
            settingsBackupMessage = "Резервная копия сохранена"
        } catch {
            settingsBackupMessage = "Ошибка экспорта: \(error.localizedDescription)"
        }
    }

    func importSettings() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try Data(contentsOf: url)
            _ = try settingsBackupService.decodeAndValidate(data)
            let confirmation = NSAlert()
            confirmation.messageText = "Импортировать настройки?"
            confirmation.informativeText = "Текущие настройки, исключения, шаблоны, выученные слова и профили приложений будут заменены. Логи не изменятся."
            confirmation.addButton(withTitle: "Импортировать")
            confirmation.addButton(withTitle: "Отмена")
            guard confirmation.runModal() == .alertFirstButtonReturn else { return }
            try settingsBackupService.importBackup(data)
            reloadSettingsFromServices()
            settingsBackupMessage = "Настройки импортированы"
        } catch {
            settingsBackupMessage = "Ошибка импорта: \(error.localizedDescription)"
        }
    }

    private func reloadSettingsFromServices() {
        isSyncingAutoSwitch = true
        isAutoSwitchEnabled = prefsService.isAutoSwitchEnabled
        isSyncingAutoSwitch = false
        isSplitShiftEnabled = prefsService.isSplitShiftEnabled
        isPasteNoFormatEnabled = prefsService.isPasteNoFormatEnabled
        isYoficatorEnabled = prefsService.isYoficatorEnabled
        isSoundEnabled = prefsService.isSoundEnabled
        isLayoutSoundEnabled = prefsService.isLayoutSoundEnabled
        layoutSoundName = prefsService.layoutSoundName
        isSingleShiftEnabled = prefsService.isSingleShiftEnabled
        isDoubleShiftEnabled = prefsService.isDoubleShiftEnabled
        isCapsLockSwitchEnabled = prefsService.isCapsLockSwitchEnabled
        isInstantCorrectionEnabled = prefsService.isInstantCorrectionEnabled
        isSnippetExpansionEnabled = prefsService.isSnippetExpansionEnabled
        isSmartCaseEnabled = prefsService.isSmartCaseEnabled
        isLetterModelEnabled = prefsService.isLetterModelEnabled
        isLearningEnabled = prefsService.isLearningEnabled
        isVerboseLogEnabled = prefsService.isVerboseLogEnabled
        isGameModeEnabled = prefsService.isGameModeEnabled
        isPerAppLayoutEnabled = perAppLayoutService.isEnabled
        themePreference = prefsService.themePreference
        let activeLayouts = inputSourceManager.resolvedActiveLayouts(preferredIDs: prefsService.activeLayoutIDs)
        selectedEnglishLayoutID = activeLayouts.first(where: \.isEnglish)?.id ?? selectedEnglishLayoutID
        selectedRussianLayoutID = activeLayouts.first(where: \.isRussian)?.id ?? selectedRussianLayoutID
    }

    func resetStats() {
        statsService.resetAll()
        refreshStats()
    }

    func refreshStats() {
        autoSwitchCount = statsService.autoSwitchCount
        shiftSwitchCount = statsService.shiftSwitchCount
        doubleShiftCount = statsService.optionSwitchCount
    }
}

extension Notification.Name {
    static let activeLayoutsChanged = Notification.Name(AppIdentity.keyPrefix + "activeLayoutsChanged")
}
