#if DEBUG
import AppKit
import SwiftUI

/// `QwertySwitcher --test --render-ui <dir>`: every page of the settings window
/// as PNG, both themes, without starting the app (no event tap, isolated
/// defaults, no focus). For design review and store screenshots.
/// `QSW_RENDER_STATS=corrections,layouts,doubleShift` fills the counters,
/// `QSW_RENDER_SCALE=4` doubles the usual 2x (video close-ups).
enum UIRender {
    private static let scale = Int(ProcessInfo.processInfo.environment["QSW_RENDER_SCALE"] ?? "") ?? 2

    static func run(to directory: URL) -> Int {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let icon = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/AppIcon-1024.png")
        if let image = NSImage(contentsOf: icon) { app.applicationIconImage = image }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let suite = AppIdentity.bundleIdentifier + ".tests.render." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else { return 1 }
        defer { TestRunner.discardDefaultsSuite(suite) }

        var failures = 0
        for theme in [ThemePreference.dark, .light] {
            for section in SettingsSection.allCases {
                for paused in section == .home ? [false, true] : [false] {
                    let models = makeModels(defaults: defaults, paused: paused)
                    let root = MainView(viewModel: models.0, wordsModel: models.1, section: section)
                        .environment(\.appTheme, .resolve(theme.colorScheme ?? .dark))
                        .preferredColorScheme(theme.colorScheme)
                    let name = "\(section.rawValue)\(paused ? "-paused" : "")-\(theme.rawValue).png"
                    if !snapshot(root, theme: theme, to: directory.appendingPathComponent(name)) { failures += 1 }
                }
            }
        }
        for theme in [ThemePreference.dark, .light] {
            let scheme = theme.colorScheme ?? .dark
            let words = makeModels(defaults: defaults, paused: false).1
            for tab in 1...4 {
                let page = ExceptionsView(viewModel: words, tab: tab)
                    .background(AppBackground())
                    .environment(\.appTheme, .resolve(scheme)).preferredColorScheme(scheme)
                if !snapshot(page, theme: theme, to: directory.appendingPathComponent("tab\(tab)-\(theme.rawValue).png")) {
                    failures += 1
                }
            }
            let watcher = PermissionsWatcher()
            watcher.hasAccessibility = true
            let onboarding = OnboardingView(
                watcher: watcher, onContinue: {}, onGrantAccessibility: {}, onGrantInputMonitoring: {},
                onCheckAgain: {}, onRestart: {}
            ).environment(\.appTheme, .resolve(scheme)).preferredColorScheme(scheme)
            if !snapshot(onboarding, theme: theme, to: directory.appendingPathComponent("onboarding-\(theme.rawValue).png")) {
                failures += 1
            }
        }
        print("render-ui: \(failures == 0 ? "ok" : "\(failures) failed") → \(directory.path)")
        return failures
    }

    private static func snapshot<V: View>(_ view: V, theme: ThemePreference, to url: URL) -> Bool {
        let size = MainView.windowSize
        let window = StatusBarController.makeSettingsWindow(view)
        window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
        // Ordered in so the views appear and animate, but never seen.
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderFrontRegardless()
        // Long enough for the keyboard demo to reach its resting frame.
        RunLoop.main.run(until: Date().addingTimeInterval(url.lastPathComponent.hasPrefix("home") ? 2.6 : 0.5))
        defer { window.orderOut(nil); window.contentView = nil }

        // Drawn in-process, not with `screencapture`: that needs an unlocked screen.
        guard let frame = window.contentView?.superview ?? window.contentView,
              let bitmap = NSBitmapImageRep(
                  bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale, pixelsHigh: Int(size.height) * scale,
                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                  colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
              ) else { return false }
        bitmap.size = size
        frame.cacheDisplay(in: frame.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { return false }
        return (try? png.write(to: url)) != nil
    }

    private static func makeModels(defaults: UserDefaults, paused: Bool) -> (MainViewModel, ExceptionsViewModel) {
        let prefs = PreferencesService(defaults: defaults)
        prefs.isAutoSwitchEnabled = !paused
        prefs.isInstantCorrectionEnabled = true
        prefs.isLetterModelEnabled = true
        prefs.isLearningEnabled = true
        prefs.isYoficatorEnabled = true
        prefs.isDoubleShiftEnabled = true
        prefs.isSplitShiftEnabled = true
        let sources = InputSourceManager()
        let exceptions = ExceptionsService(defaults: defaults)
        let snippets = SnippetService(defaults: defaults)
        let perApp = PerAppLayoutService(inputSourceManager: sources, prefsService: prefs)
        let harness = KeyboardMonitorHarness(dictionary: WordDictionary(), inputSources: sources)
        let updates = UpdateController(
            prefsService: prefs, safetySnapshotProvider: { (0, false, false) }, secureInputProvider: { false }
        )
        let main = MainViewModel(
            statsService: StatisticsService(), prefsService: prefs, inputSourceManager: sources,
            perAppLayoutService: perApp, keyboardMonitor: harness.monitor, autoStartService: AutoStartService(),
            timedPauseService: TimedPauseService(prefsService: prefs, defaults: defaults, schedulesTimers: false),
            settingsBackupService: SettingsBackupService(
                prefsService: prefs, exceptionsService: exceptions, perAppLayoutService: perApp, snippetService: snippets
            ),
            updateController: updates
        )
        main.eventTapHealth = .running
        let stats = (ProcessInfo.processInfo.environment["QSW_RENDER_STATS"] ?? "0,0,0")
            .split(separator: ",").compactMap { Int($0) }
        if stats.count == 3 {
            main.autoSwitchCount = stats[0]
            main.shiftSwitchCount = stats[1]
            main.doubleShiftCount = stats[2]
        }
        return (main, ExceptionsViewModel(exceptionsService: exceptions, snippetService: snippets))
    }
}
#endif
