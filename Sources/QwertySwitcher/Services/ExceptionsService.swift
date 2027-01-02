import Foundation
import AppKit

struct AppProfile: Codable, Equatable {
    var blockAutoSwitch: Bool
    var blockInstantCorrection: Bool
    var blockHotkeys: Bool

    init(
        blockAutoSwitch: Bool = true,
        blockInstantCorrection: Bool = false,
        blockHotkeys: Bool = false
    ) {
        self.blockAutoSwitch = blockAutoSwitch
        self.blockInstantCorrection = blockInstantCorrection
        self.blockHotkeys = blockHotkeys
    }

    var isEmpty: Bool {
        !blockAutoSwitch && !blockInstantCorrection && !blockHotkeys
    }
}

final class ExceptionsService {
    private let defaults: UserDefaults
    private let wordExceptionsKey = AppIdentity.keyPrefix + "wordExceptions"
    private let appExceptionsKey = AppIdentity.keyPrefix + "appExceptions"
    private let appProfilesKey = AppIdentity.keyPrefix + "appProfiles.v1"
    private let autoLearnedKey = AppIdentity.keyPrefix + "autoLearned"

    /// Decoded-value caches for the hot path (`profile(for:)` is called on
    /// every keyDown). Filled lazily on first read, replaced write-through
    /// in each setter, and invalidated by `UserDefaults.didChangeNotification`
    /// as a backstop for writes from another `ExceptionsService` instance on
    /// the same suite (e.g. UI vs. monitor, or two test instances).
    private var cachedWordExceptions: Set<String>?
    private var cachedAppProfiles: [String: AppProfile]?
    private var cachedAutoLearned: [String: String]?
    private let maxAutoLearnedEntries = 1000
    private var defaultsChangeObserver: NSObjectProtocol?
    private var appActivationObserver: NSObjectProtocol?
    private var lastNonSelfBundleID: String?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let ownID = Bundle.main.bundleIdentifier ?? AppIdentity.bundleIdentifier
        if let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier, front != ownID {
            self.lastNonSelfBundleID = front
        }
        // `queue: .main`, not `nil`: every cache read happens on the main
        // thread (the tap callback runs on the main run loop), so
        // invalidation must be serialized with those reads — a write from a
        // background queue (e.g. an updater's network completion writing
        // `updates.*` keys) would otherwise mutate the cache vars
        // concurrently with a main-thread read, a data race. A
        // cross-instance write becomes visible on the next main-thread
        // turn; same-instance writes are already write-through and don't
        // depend on this notification at all.
        defaultsChangeObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: defaults,
            queue: .main
        ) { [weak self] _ in
            self?.cachedWordExceptions = nil
            self?.cachedAppProfiles = nil
            self?.cachedAutoLearned = nil
        }
        appActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  let bundleID = app.bundleIdentifier else { return }
            self?.recordActivatedApp(bundleID: bundleID)
        }
    }

    deinit {
        if let defaultsChangeObserver {
            NotificationCenter.default.removeObserver(defaultsChangeObserver)
        }
        if let appActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(appActivationObserver)
        }
    }

    func recordActivatedApp(bundleID: String) {
        let ownID = Bundle.main.bundleIdentifier ?? AppIdentity.bundleIdentifier
        guard bundleID != ownID else { return }
        lastNonSelfBundleID = bundleID
    }

    /// Last active application that is NOT Qwerty Switcher itself — used by
    /// the Settings button «+ Текущее приложение» (where `frontmostApplication`
    /// is always Qwerty Switcher because the Settings window is frontmost).
    func lastExternalAppBundleID() -> String? {
        if let front = currentAppBundleID(),
           front != (Bundle.main.bundleIdentifier ?? AppIdentity.bundleIdentifier) {
            lastNonSelfBundleID = front
            return front
        }
        return lastNonSelfBundleID
    }

    // MARK: - Word Exceptions (user-added words to never switch)

    var wordExceptions: Set<String> {
        get {
            if let cachedWordExceptions { return cachedWordExceptions }
            let value = Set(defaults.stringArray(forKey: wordExceptionsKey) ?? [])
            cachedWordExceptions = value
            return value
        }
        set {
            cachedWordExceptions = newValue
            defaults.set(Array(newValue).sorted(), forKey: wordExceptionsKey)
        }
    }

    /// One token without spaces: a nickname, a command, a code with digits and symbols.
    /// No backslash: that key ends the token in `KeyboardMonitor`, such an entry could never match.
    func isValidException(_ word: String) -> Bool {
        let w = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard w.count >= 2, w.count <= 64 else { return false }
        guard !w.contains(where: \.isWhitespace), !w.contains("\\") else { return false }
        // Must contain at least one letter
        return w.unicodeScalars.contains { CharacterSet.letters.contains($0) }
    }

    @discardableResult
    func addWordException(_ word: String) -> Bool {
        let cleaned = word.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard isValidException(cleaned) else { return false }
        var current = wordExceptions
        current.insert(cleaned)
        wordExceptions = current
        return true
    }

    func removeWordException(_ word: String) {
        var current = wordExceptions
        current.remove(word.lowercased())
        wordExceptions = current
    }

    func isWordExcepted(_ word: String) -> Bool {
        wordExceptions.contains(word.lowercased())
    }

    // MARK: - App Exceptions (bundle IDs to skip auto-switch)

    var appProfiles: [String: AppProfile] {
        get {
            if let cachedAppProfiles { return cachedAppProfiles }
            let value: [String: AppProfile]
            if let data = defaults.data(forKey: appProfilesKey),
               let decoded = try? JSONDecoder().decode([String: AppProfile].self, from: data) {
                value = decoded
            } else {
                let legacy = defaults.stringArray(forKey: appExceptionsKey) ?? defaultAppExceptions
                value = Dictionary(uniqueKeysWithValues: legacy.map { ($0, AppProfile()) })
            }
            cachedAppProfiles = value
            return value
        }
        set {
            let normalized = newValue.filter { !$0.key.isEmpty && !$0.value.isEmpty }
            guard let data = try? JSONEncoder().encode(normalized) else { return }
            cachedAppProfiles = normalized
            defaults.set(data, forKey: appProfilesKey)
            defaults.removeObject(forKey: appExceptionsKey)
        }
    }

    /// Compatibility surface for the old all-or-nothing app exception list.
    /// Existing installs migrate lazily into profiles on the first mutation.
    var appExceptions: Set<String> {
        get { Set(appProfiles.compactMap { $0.value.blockAutoSwitch ? $0.key : nil }) }
        set {
            var profiles = appProfiles
            for bundleID in Array(profiles.keys) {
                profiles[bundleID]?.blockAutoSwitch = newValue.contains(bundleID)
            }
            for bundleID in newValue where profiles[bundleID] == nil {
                profiles[bundleID] = AppProfile()
            }
            appProfiles = profiles
        }
    }

    private let defaultAppExceptions = TerminalApps.defaultBlockedBundleIDs

    func addAppException(_ bundleID: String) {
        var profiles = appProfiles
        var profile = profiles[bundleID] ?? AppProfile()
        profile.blockAutoSwitch = true
        profiles[bundleID] = profile
        appProfiles = profiles
    }

    func removeAppException(_ bundleID: String) {
        var profiles = appProfiles
        guard var profile = profiles[bundleID] else { return }
        profile.blockAutoSwitch = false
        profiles[bundleID] = profile.isEmpty ? nil : profile
        appProfiles = profiles
    }

    func setProfile(_ profile: AppProfile, for bundleID: String) {
        guard !bundleID.isEmpty else { return }
        var profiles = appProfiles
        profiles[bundleID] = profile.isEmpty ? nil : profile
        appProfiles = profiles
    }

    func removeProfiles(for bundleIDs: Set<String>) {
        var profiles = appProfiles
        for bundleID in bundleIDs { profiles.removeValue(forKey: bundleID) }
        appProfiles = profiles
    }

    func profile(for bundleID: String) -> AppProfile? {
        appProfiles[bundleID]
    }

    func blocksAutoSwitch(bundleID: String) -> Bool {
        appProfiles[bundleID]?.blockAutoSwitch ?? false
    }

    func blocksInstantCorrection(bundleID: String) -> Bool {
        appProfiles[bundleID]?.blockInstantCorrection ?? false
    }

    func blocksHotkeys(bundleID: String) -> Bool {
        appProfiles[bundleID]?.blockHotkeys ?? false
    }

    func areHotkeysBlockedForCurrentApp() -> Bool {
        guard let bundleID = currentAppBundleID() else { return false }
        return blocksHotkeys(bundleID: bundleID)
    }

    /// Non-hot-path only: `StatusBarController.currentBlockReason()` calls
    /// this from its ~500ms health-timer refresh to explain an otherwise
    /// silent `.none` — never from `KeyboardMonitor`'s per-keystroke path,
    /// which already has its own cached `activeAppBundleID` for this check.
    func isCurrentAppExcepted() -> Bool {
        guard let bundleID = currentAppBundleID() else { return false }
        return blocksAutoSwitch(bundleID: bundleID)
    }

    /// Same non-hot-path contract as `isCurrentAppExcepted()` above.
    func isInstantCorrectionBlockedForCurrentApp() -> Bool {
        guard let bundleID = currentAppBundleID() else { return false }
        return blocksInstantCorrection(bundleID: bundleID)
    }

    func currentAppBundleID() -> String? {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier
    }

    func currentAppName() -> String? {
        NSWorkspace.shared.frontmostApplication?.localizedName
    }

    // MARK: - Auto-Learned Exceptions (from user corrections via backspace)

    var autoLearned: [String: String] {
        get {
            if let cachedAutoLearned { return cachedAutoLearned }
            let value = defaults.dictionary(forKey: autoLearnedKey) as? [String: String] ?? [:]
            cachedAutoLearned = value
            return value
        }
        set {
            cachedAutoLearned = newValue
            defaults.set(newValue, forKey: autoLearnedKey)
        }
    }

    /// Record that user cancelled auto-switch by pressing backspace after correction.
    /// Capped at `maxAutoLearnedEntries`: once full, a NEW key is refused (an
    /// update to an already-learned key still goes through).
    func learnException(original: String, corrected: String) {
        var learned = autoLearned
        let key = original.lowercased()
        if learned[key] == nil && learned.count >= maxAutoLearnedEntries {
            DebugLog.shared.log("AUTOLEARN", "exception store full")
            return
        }
        learned[key] = corrected.lowercased()
        autoLearned = learned
        DebugLog.shared.log(
            "AUTOLEARN",
            "exception stored originalLen=\(original.count) replacementLen=\(corrected.count)"
        )
    }

    func isAutoLearned(_ word: String) -> Bool {
        autoLearned[word.lowercased()] != nil
    }

    func removeAutoLearned(_ word: String) {
        var learned = autoLearned
        learned.removeValue(forKey: word.lowercased())
        autoLearned = learned
    }
}
