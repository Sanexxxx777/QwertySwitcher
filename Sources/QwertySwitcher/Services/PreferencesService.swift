import Foundation

final class PreferencesService {
    private let defaults: UserDefaults
    private let keyPrefix = AppIdentity.keyPrefix

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var isAutoSwitchEnabled: Bool {
        get { defaults.object(forKey: keyPrefix + "autoEnabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: keyPrefix + "autoEnabled") }
    }

    var isSoundEnabled: Bool {
        get { defaults.object(forKey: keyPrefix + "soundEnabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: keyPrefix + "soundEnabled") }
    }

    /// Separate from `isSoundEnabled`, which stays the master gate (off → silent
    /// everywhere). This one only toggles the layout-switch/auto-correction cue.
    var isLayoutSoundEnabled: Bool {
        get { defaults.object(forKey: keyPrefix + "layoutSoundEnabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: keyPrefix + "layoutSoundEnabled") }
    }

    /// Which system sound (see `SoundService.systemSoundNames`, or
    /// `SoundService.noSoundName` for "Без звука") plays on layout switch and
    /// auto-correction. Default "Pop" — short and neutral, doesn't read as an
    /// error/alert the way Basso/Sosumi do, and isn't a notification chime
    /// like Glass/Hero — picked so a first-run user isn't startled either way.
    var layoutSoundName: String {
        get { defaults.string(forKey: keyPrefix + "layoutSoundName") ?? "Pop" }
        set { defaults.set(newValue, forKey: keyPrefix + "layoutSoundName") }
    }

    var isYoficatorEnabled: Bool {
        get { defaults.object(forKey: keyPrefix + "yoficator") as? Bool ?? false }
        set { defaults.set(newValue, forKey: keyPrefix + "yoficator") }
    }

    var isSplitShiftEnabled: Bool {
        get { defaults.object(forKey: keyPrefix + "splitShift") as? Bool ?? true }
        set { defaults.set(newValue, forKey: keyPrefix + "splitShift") }
    }

    var isPasteNoFormatEnabled: Bool {
        get { defaults.object(forKey: keyPrefix + "pasteNoFormat") as? Bool ?? true }
        set { defaults.set(newValue, forKey: keyPrefix + "pasteNoFormat") }
    }

    /// Single Shift → switch layout (and CapsLock as alt trigger)
    var isSingleShiftEnabled: Bool {
        get { defaults.object(forKey: keyPrefix + "singleShift") as? Bool ?? true }
        set { defaults.set(newValue, forKey: keyPrefix + "singleShift") }
    }

    /// Double Shift — convert the current or last completed buffered word
    var isDoubleShiftEnabled: Bool {
        get { defaults.object(forKey: keyPrefix + "doubleShift") as? Bool ?? true }
        set { defaults.set(newValue, forKey: keyPrefix + "doubleShift") }
    }

    /// Caps Lock is deliberately independent from Single Shift.
    var isCapsLockSwitchEnabled: Bool {
        get { defaults.object(forKey: keyPrefix + "capsLockSwitch") as? Bool ?? false }
        set { defaults.set(newValue, forKey: keyPrefix + "capsLockSwitch") }
    }

    /// Correct a confidently-mistyped word mid-word (before space/punctuation),
    /// like Caramba Switcher. When off, only the boundary path corrects words.
    var isInstantCorrectionEnabled: Bool {
        get { defaults.object(forKey: keyPrefix + "instantCorrection") as? Bool ?? true }
        set { defaults.set(newValue, forKey: keyPrefix + "instantCorrection") }
    }

    /// Expands user-authored short triggers into local text snippets when a
    /// word boundary is typed. The snippet content never leaves the Mac.
    var isSnippetExpansionEnabled: Bool {
        get { defaults.object(forKey: keyPrefix + "snippetExpansion") as? Bool ?? true }
        set { defaults.set(newValue, forKey: keyPrefix + "snippetExpansion") }
    }

    /// Normalizes an accidentally held Shift in the first two letters and
    /// capitalizes the next plain word after `.?!`. Off by default.
    var isSmartCaseEnabled: Bool {
        get { defaults.object(forKey: keyPrefix + "smartCase") as? Bool ?? false }
        set { defaults.set(newValue, forKey: keyPrefix + "smartCase") }
    }

    /// Judges a word that is in neither dictionary by its letter order
    /// (`LetterModel`) instead of the junk-override heuristic. Off by default
    /// until the owner has field numbers.
    var isLetterModelEnabled: Bool {
        get { defaults.object(forKey: keyPrefix + "letterModel") as? Bool ?? false }
        set { defaults.set(newValue, forKey: keyPrefix + "letterModel") }
    }

    /// Adds per-word telemetry (`detect: noSwitch`, `word too short`) to the
    /// debug log — off by default, since it made up 72% of a real user's log
    /// and drowned out the events worth reading. Key shared with `DebugLog`.
    var isVerboseLogEnabled: Bool {
        get { defaults.object(forKey: keyPrefix + "verboseLog") as? Bool ?? false }
        set { defaults.set(newValue, forKey: keyPrefix + "verboseLog") }
    }

    /// Island (restore the layout after a single corrected foreign word) in
    /// terminals (`TerminalApps.bundleIDs`). Default on — field 25.09: 12 of
    /// 14 lone ru→en corrections in Ghostty were followed by a return to
    /// Russian, 0 continued in English. No UI toggle: rollback valve is
    /// `defaults write tech.sasha.qwertyswitch tech.sasha.qwertyswitch.islandInTerminals -bool false`
    /// (domain = the installed bundle id, NOT `QwertySwitcher`, which is the
    /// unbundled `swift run` binary's domain).
    var isIslandInTerminalsEnabled: Bool {
        get { defaults.object(forKey: keyPrefix + "islandInTerminals") as? Bool ?? true }
        set { defaults.set(newValue, forKey: keyPrefix + "islandInTerminals") }
    }

    /// Exactly two supported layouts take part in detection and manual switching.
    var activeLayoutIDs: [String] {
        get { defaults.stringArray(forKey: keyPrefix + "activeLayoutIDs") ?? [] }
        set { defaults.set(Array(newValue.prefix(2)), forKey: keyPrefix + "activeLayoutIDs") }
    }

    /// Mechanism A/B/C (learning_spec.md — обучение на паттернах поведения):
    /// gates recording AND application in all three learning modules
    /// (`LearnedWordsStore`, `PersonalFrequencyStore`,
    /// `CorrectionFeedbackTracker`). Default true, same "on unless it gets
    /// in the way" posture as `isAutoSwitchEnabled`.
    var isLearningEnabled: Bool {
        get { defaults.object(forKey: keyPrefix + "learningEnabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: keyPrefix + "learningEnabled") }
    }

    /// Game Mode (gamemode-spec-20260831.md): master switch, mirrored into
    /// `GameModeState.shared`'s injected `isEnabled` closure. Default true,
    /// same "on unless it gets in the way" posture as `isLearningEnabled`.
    var isGameModeEnabled: Bool {
        get { defaults.object(forKey: keyPrefix + "gameModeEnabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: keyPrefix + "gameModeEnabled") }
    }

    /// Light / Dark / System — default follows the OS.
    var themePreference: ThemePreference {
        get { ThemePreference(rawValue: defaults.string(forKey: keyPrefix + "themePreference") ?? "") ?? .system }
        set { defaults.set(newValue.rawValue, forKey: keyPrefix + "themePreference") }
    }

    // MARK: - Updates (opt-in auto-updater, wave W1-B)

    static let defaultUpdateFeedURL = "https://shulgin.is-a.dev/store/downloads/qwertyswitcher/appcast.json"

    /// Master switch: once a day, fetch one JSON from the feed URL. Off by
    /// default — see the onboarding prompt in `AppDelegate`.
    var updatesAutoCheck: Bool {
        get { defaults.object(forKey: keyPrefix + "updates.autoCheck") as? Bool ?? false }
        set { defaults.set(newValue, forKey: keyPrefix + "updates.autoCheck") }
    }

    /// Install a staged update without asking, once it's safe to (see
    /// `UpdatePolicy.shouldInstallNow`). Off by default and only reachable
    /// from the UI while `updatesAutoCheck` is on.
    var updatesAutoInstall: Bool {
        get { defaults.object(forKey: keyPrefix + "updates.autoInstall") as? Bool ?? false }
        set { defaults.set(newValue, forKey: keyPrefix + "updates.autoInstall") }
    }

    /// Set only on a SUCCESSFUL check (feed reachable, signature verified) —
    /// a failed check updates `updatesLastFailureAt` instead, so the 6h
    /// failure backoff isn't hidden behind the 24h success cadence.
    var updatesLastCheckAt: Date? {
        get { defaults.object(forKey: keyPrefix + "updates.lastCheckAt") as? Date }
        set { defaults.set(newValue, forKey: keyPrefix + "updates.lastCheckAt") }
    }

    var updatesLastFailureAt: Date? {
        get { defaults.object(forKey: keyPrefix + "updates.lastFailureAt") as? Date }
        set { defaults.set(newValue, forKey: keyPrefix + "updates.lastFailureAt") }
    }

    /// Anti-rollback floor: the highest `CFBundleVersion` this Mac has ever
    /// successfully started, written by `UpdateStartupGuard` on normal
    /// launch. `UpdatePolicy.evaluate` refuses to offer a signed manifest
    /// whose `build` is below this, even if it's above the CURRENTLY
    /// installed build (a stale feed rollback).
    var updatesLastSeenBuild: Int {
        get { defaults.object(forKey: keyPrefix + "updates.lastSeenBuild") as? Int ?? 0 }
        set { defaults.set(newValue, forKey: keyPrefix + "updates.lastSeenBuild") }
    }

    /// Whether the one-time "Проверять обновления автоматически?" alert has
    /// already been shown (see `AppDelegate`).
    var updatesPromptSeen: Bool {
        get { defaults.object(forKey: keyPrefix + "updates.promptSeen") as? Bool ?? false }
        set { defaults.set(newValue, forKey: keyPrefix + "updates.promptSeen") }
    }

    /// Override for the feed URL — `UpdatePolicy.isAcceptableFeedURL` only
    /// accepts `https://` or `http://127.0.0.1` / `http://localhost` (local
    /// e2e testing), so this can never be pointed at an arbitrary http host.
    var updatesFeedURL: String {
        get { defaults.string(forKey: keyPrefix + "updates.feedURL") ?? Self.defaultUpdateFeedURL }
        set { defaults.set(newValue, forKey: keyPrefix + "updates.feedURL") }
    }
}
