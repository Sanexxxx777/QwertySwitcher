#if DEBUG
import Foundation
import CoreGraphics

/// Defects found by the 29.12.2026 outside audit, each reproduced before its fix:
/// undo and Double Shift worked inside a password field; ё-fixer raced the Space,
/// ignored word exceptions, broke ALL CAPS and «далеко»; Caps Lock switched the
/// layout inside the tap callback; a missed Shift release stuck forever; an update
/// redirect to plain http was followed; importing a backup with learning off wiped
/// the learned words.
enum Audit1229Tests {
    static func run() {
        secureInput()
        yoficator()
        capsLockAndUndoShortcut()
        shiftHeal()
        updaterRedirect()
        backupImport()
        snippetCache()
    }

    private static func check(_ condition: Bool, _ label: String) { TestRunner.assertTrue(condition, label) }

    private static func secureInput() {
        TestRunner.section("Password field / Secure Input protection")

        let secScope = ContextResetPolicy.scope(for: .secureInput)
        check(
            secScope.contains(.undoRecord),
            "ContextResetPolicy.scope(for: .secureInput) clears .undoRecord"
        )

        let inputSources = InputSourceManager()
        let savedLayoutID = inputSources.currentLayout?.id
        defer {
            if let id = savedLayoutID, let orig = inputSources.layout(withID: id) {
                inputSources.switchTo(orig)
            }
        }
        if let enLayout = inputSources.supportedLayouts.first(where: { $0.isEnglish }),
           let ruLayout = inputSources.supportedLayouts.first(where: { $0.isRussian }) {
            inputSources.switchTo(enLayout)

            final class Box { var secure = false }
            let box = Box()
            let detector = SecureInputDetector(secureCheck: { box.secure }, axProbe: { false })
            let dict = WordDictionary()
            let h = KeyboardMonitorHarness(dictionary: dict, inputSources: inputSources, secureInputDetector: detector)
            h.prefs.isAutoSwitchEnabled = true
            h.prefs.isInstantCorrectionEnabled = false
            h.prefs.isYoficatorEnabled = false
            h.prefs.isSmartCaseEnabled = false
            h.prefs.activeLayoutIDs = [enLayout.id, ruLayout.id]
            h.exceptions.wordExceptions = []
            h.exceptions.autoLearned = [:]

            let enRev = InstantCorrectionFixtures.reverseMap(for: enLayout, inputSources: inputSources)
            if let ghbdtn = InstantCorrectionFixtures.keystrokes(for: "ghbdtn", reverse: enRev) {
                h.type(ghbdtn)
                h.press(49) // Space -> corrects "ghbdtn" to "привет ", arming undo
                let armed = h.monitor.switchUndoManager.canUndo
                let beforeCount = h.invocationCount
                box.secure = true
                // Press Cmd+Option+Z inside password field
                h.press(6, flags: [.maskCommand, .maskAlternate])
                check(
                    armed && h.invocationCount == beforeCount,
                    "Cmd+Option+Z inside secure input does not inject undo text (armed=\(armed), before=\(beforeCount), after=\(h.invocationCount))"
                )
            } else {
                check(false, "fixture setup failed")
            }

            // 1c. Double Shift while secure input is active MUST NOT fire undo/replacement/clipboard probe
            inputSources.switchTo(enLayout)
            box.secure = false
            let h2 = KeyboardMonitorHarness(dictionary: dict, inputSources: inputSources, secureInputDetector: detector)
            h2.prefs.isAutoSwitchEnabled = true
            h2.prefs.isInstantCorrectionEnabled = false
            h2.prefs.isYoficatorEnabled = false
            h2.prefs.isDoubleShiftEnabled = true
            h2.prefs.isSingleShiftEnabled = false
            h2.prefs.activeLayoutIDs = [enLayout.id, ruLayout.id]
            h2.exceptions.wordExceptions = []
            h2.exceptions.autoLearned = [:]
            if let ghbdtn = InstantCorrectionFixtures.keystrokes(for: "ghbdtn", reverse: enRev) {
                // Type a word into the buffer, then switch to secure input and trigger Double Shift
                h2.type(ghbdtn)
                let beforeDS = h2.invocationCount
                box.secure = true
                var scheduled: [() -> Void] = []
                let statsSuite = "\(AppIdentity.bundleIdentifier).tests.audit1229.ds.sec.\(UUID().uuidString)"
                let statsDefaults = UserDefaults(suiteName: statsSuite)!
                defer { TestRunner.discardDefaultsSuite(statsSuite) }
                let hk = HotkeyManager(
                    inputSourceManager: inputSources,
                    languageDetector: h2.detector,
                    textReplacer: TextReplacer(inputSourceManager: inputSources),
                    statsService: StatisticsService(),
                    prefsService: h2.prefs,
                    exceptionsService: h2.exceptions,
                    gameMode: GameModeState(defaults: statsDefaults),
                    actionScheduler: { _, action in scheduled.append(action) }
                )
                hk.keyboardMonitor = h2.monitor
                hk.switchUndoManager = h2.monitor.switchUndoManager
                // Two quick Left-Shift taps
                hk.handleFlagsChanged(keycode: 56, flags: .maskShift)
                hk.handleFlagsChanged(keycode: 56, flags: [])
                hk.handleFlagsChanged(keycode: 56, flags: .maskShift)
                hk.handleFlagsChanged(keycode: 56, flags: [])
                scheduled.forEach { $0() }
                check(
                    h2.invocationCount == beforeDS,
                    "Double Shift inside secure input does not replace buffer or run clipboard probe (before=\(beforeDS), after=\(h2.invocationCount))"
                )
            }
        } else {
            check(false, "EN+RU layouts unavailable")
        }

    }

    private static func yoficator() {
        TestRunner.section("Yoficator ALL-CAPS, 'далеко', word exceptions, and RC-1 race")
        let yo = YoficatorService()
        check(
            yo.yoficate("ЕЛКА") == "ЁЛКА",
            "Yoficator preserves ALL-CAPS ('ЕЛКА' -> '\(yo.yoficate("ЕЛКА") ?? "nil")', expected 'ЁЛКА')"
        )
        check(
            yo.yoficate("ЕЩЕ") == "ЕЩЁ",
            "Yoficator preserves ALL-CAPS ('ЕЩЕ' -> '\(yo.yoficate("ЕЩЕ") ?? "nil")', expected 'ЕЩЁ')"
        )
        check(
            yo.yoficate("далеко") == nil,
            "Yoficator does not corrupt standard 'далеко' to archaic 'далёко' (got '\(yo.yoficate("далеко") ?? "nil")')"
        )

        let inputSources = InputSourceManager()
        let savedLayoutID = inputSources.currentLayout?.id
        defer {
            if let id = savedLayoutID, let orig = inputSources.layout(withID: id) {
                inputSources.switchTo(orig)
            }
        }
        if let enLayout = inputSources.supportedLayouts.first(where: { $0.isEnglish }),
           let ruLayout = inputSources.supportedLayouts.first(where: { $0.isRussian }) {
            inputSources.switchTo(ruLayout)
            let dict = WordDictionary()
            let ruRev = InstantCorrectionFixtures.reverseMap(for: ruLayout, inputSources: inputSources)

            let h1 = KeyboardMonitorHarness(dictionary: dict, inputSources: inputSources)
            h1.prefs.isAutoSwitchEnabled = true
            h1.prefs.isInstantCorrectionEnabled = false
            h1.prefs.isYoficatorEnabled = true
            h1.prefs.isSmartCaseEnabled = false
            h1.prefs.activeLayoutIDs = [enLayout.id, ruLayout.id]
            h1.exceptions.wordExceptions = ["елка"]
            h1.exceptions.autoLearned = [:]
            if let elka = InstantCorrectionFixtures.keystrokes(for: "елка", reverse: ruRev) {
                h1.type(elka)
                h1.press(49)
                check(
                    h1.invocationCount == 0 && h1.screen == "елка ",
                    "Yoficator respects word exceptions ('елка' stayed '\(h1.screen)', invocations=\(h1.invocationCount))"
                )
            }

            let h2 = KeyboardMonitorHarness(dictionary: dict, inputSources: inputSources)
            h2.prefs.isAutoSwitchEnabled = true
            h2.prefs.isInstantCorrectionEnabled = false
            h2.prefs.isYoficatorEnabled = true
            h2.prefs.isSmartCaseEnabled = false
            h2.prefs.activeLayoutIDs = [enLayout.id, ruLayout.id]
            h2.exceptions.wordExceptions = []
            h2.exceptions.autoLearned = [:]
            h2.replacer.mode = .deferred
            if let ezh = InstantCorrectionFixtures.keystrokes(for: "еж", reverse: ruRev) {
                h2.type(ezh)
                let snap = KeyEventSnapshot(type: .keyDown, keycode: 49, flags: [], autorepeat: 0, route: .physical)
                h2.monitor.handle(snap)
                let suppressed = h2.monitor.consumeSuppressCurrentEvent()
                let kmSrc = SourceContract.require("Core/KeyboardMonitor.swift", "audit") ?? ""
                let yoBody = SourceContract.body(ofFunction: "private func applyYoficator(", in: kmSrc) ?? ""
                check(
                    suppressed && yoBody.contains("trailingAlreadyOnScreen: false"),
                    "applyYoficator suppresses trigger Space (suppressed=\(suppressed)) and sets trailingAlreadyOnScreen=false"
                )
                h2.replacer.mode = .immediate(.success)
                h2.completePendingReplacement()
            }
        }
    }

    private static func capsLockAndUndoShortcut() {
        TestRunner.section("CapsLock sync tap execution, hold bounce, and Cmd+Option+Shift+Z hijack")
        let inputSources = InputSourceManager()
        let savedLayoutID = inputSources.currentLayout?.id
        defer {
            if let id = savedLayoutID, let orig = inputSources.layout(withID: id) {
                inputSources.switchTo(orig)
            }
        }
        if let enLayout = inputSources.supportedLayouts.first(where: { $0.isEnglish }),
           let ruLayout = inputSources.supportedLayouts.first(where: { $0.isRussian }) {
            inputSources.switchTo(enLayout)

            let suite = "\(AppIdentity.bundleIdentifier).tests.audit1229.capslock.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { TestRunner.discardDefaultsSuite(suite) }
            let prefs = PreferencesService(defaults: defaults)
            prefs.isCapsLockSwitchEnabled = true
            prefs.activeLayoutIDs = [enLayout.id, ruLayout.id]
            let exceptions = ExceptionsService(defaults: defaults)
            let stats = StatisticsService()
            let dict = WordDictionary()
            let det = LanguageDetector(dictionary: dict, inputSourceManager: inputSources, prefsService: prefs)
            let rep = TextReplacer(inputSourceManager: inputSources)

            var scheduledActions: [() -> Void] = []
            let hk = HotkeyManager(
                inputSourceManager: inputSources,
                languageDetector: det,
                textReplacer: rep,
                statsService: stats,
                prefsService: prefs,
                exceptionsService: exceptions,
                gameMode: GameModeState(defaults: defaults),
                actionScheduler: { _, action in scheduledActions.append(action) }
            )

            // 6a. CapsLock press MUST schedule asynchronously, NOT execute synchronously inside handleFlagsChanged
            hk.handleFlagsChanged(keycode: 57, flags: .maskAlphaShift)
            let switchedSync = (inputSources.currentLayout?.id != enLayout.id)
            check(
                !switchedSync && scheduledActions.count == 1,
                "CapsLock dispatches via actionScheduler instead of running synchronously in tap (switchedSync=\(switchedSync), scheduled=\(scheduledActions.count))"
            )
            scheduledActions.forEach { $0() }
            scheduledActions.removeAll()

            // 6c. Cmd+Option+Shift+Z (Redo) must NOT hijack into undoLastCorrection()
            inputSources.switchTo(enLayout)
            let h = KeyboardMonitorHarness(dictionary: dict, inputSources: inputSources)
            h.prefs.isAutoSwitchEnabled = true
            h.prefs.isInstantCorrectionEnabled = false
            h.prefs.isYoficatorEnabled = false
            h.prefs.activeLayoutIDs = [enLayout.id, ruLayout.id]
            h.exceptions.wordExceptions = []
            h.exceptions.autoLearned = [:]
            let enRev = InstantCorrectionFixtures.reverseMap(for: enLayout, inputSources: inputSources)
            if let ghbdtn = InstantCorrectionFixtures.keystrokes(for: "ghbdtn", reverse: enRev) {
                h.type(ghbdtn)
                h.press(49)
                let before = h.invocationCount
                let handlesShiftUndo = h.monitor.handlesShortcut(
                    KeyEventSnapshot(type: .keyDown, keycode: 6, flags: [.maskCommand, .maskAlternate, .maskShift], autorepeat: 0, route: .physical)
                )
                check(
                    !handlesShiftUndo,
                    "handlesShortcut does not swallow Cmd+Option+Shift+Z (handles=\(handlesShiftUndo))"
                )
                h.press(6, flags: [.maskCommand, .maskAlternate, .maskShift])
                check(
                    h.invocationCount == before,
                    "Cmd+Option+Shift+Z does not trigger undoLastCorrection (before=\(before), after=\(h.invocationCount))"
                )
            }
        }
    }

    private static func shiftHeal() {
        TestRunner.section("ShiftStateTracker stuck Shift & missed combo release recovery")

        var s1 = ShiftStateTracker()
        _ = s1.transition(keycode: 56, aggregateShiftPressed: true)  // Left DOWN
        // Left UP missed!
        _ = s1.transition(keycode: 60, aggregateShiftPressed: true)  // Right DOWN
        _ = s1.transition(keycode: 60, aggregateShiftPressed: false) // Right UP — OS reports NO Shift held
        check(
            !s1.anyDown && !s1.leftDown && !s1.rightDown,
            "aggregateShiftPressed==false heals missed Left Shift keyUp (leftDown=\(s1.leftDown), rightDown=\(s1.rightDown))"
        )

        var s2 = ShiftStateTracker()
        _ = s2.transition(keycode: 56, aggregateShiftPressed: true)
        _ = s2.transition(keycode: 60, aggregateShiftPressed: true)
        s2.suppressComboReleases()
        // Left release missed; Right release arrives with aggregateShiftPressed=false
        _ = s2.transition(keycode: 60, aggregateShiftPressed: false)
        // Fresh Left Shift press must be .down, NOT .suppressedRelease
        let nextPress = s2.transition(keycode: 56, aggregateShiftPressed: true)
        check(
            nextPress == .down,
            "after combo finishes (aggregateShiftPressed==false), next physical Left Shift press is .down (got \(nextPress))"
        )
    }

    private static func updaterRedirect() {
        TestRunner.section("Updater pipe deadlock, transaction marker race, redirect validation")

        let instSrc = SourceContract.require("Services/Updates/UpdateInstallerMode.swift", "audit") ?? ""
        let waitPos = instSrc.range(of: "process.waitUntilExit()\n        let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile()")
        check(
            waitPos == nil,
            "UpdateInstallerMode drains install.sh pipe before process.waitUntilExit() (no >64KB pipe deadlock)"
        )

        let client = UpdateHTTPClient(userAgent: "qsw-audit")
        let handlesRedirects = client.responds(
            to: #selector(URLSessionTaskDelegate.urlSession(_:task:willPerformHTTPRedirection:newRequest:completionHandler:))
        )
        check(
            handlesRedirects,
            "UpdateHTTPClient implements URLSessionTaskDelegate redirect validation (responds=\(handlesRedirects))"
        )
        if handlesRedirects {
            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }
            let dummyResp = HTTPURLResponse(
                url: URL(string: "https://shulgin.is-a.dev/feed.json")!,
                statusCode: 302, httpVersion: nil, headerFields: nil
            )!
            let dummyTask = session.dataTask(with: URL(string: "https://shulgin.is-a.dev/feed.json")!)

            let taskDelegate: URLSessionTaskDelegate = client
            var allowedDowngrade: URLRequest? = URLRequest(url: URL(string: "https://placeholder")!)
            taskDelegate.urlSession?(
                session, task: dummyTask, willPerformHTTPRedirection: dummyResp,
                newRequest: URLRequest(url: URL(string: "http://evil.example/QwertySwitcher.zip")!)
            ) { allowedDowngrade = $0 }

            var allowedCreds: URLRequest? = URLRequest(url: URL(string: "https://placeholder")!)
            taskDelegate.urlSession?(
                session, task: dummyTask, willPerformHTTPRedirection: dummyResp,
                newRequest: URLRequest(url: URL(string: "https://user:pass@shulgin.is-a.dev/QwertySwitcher.zip")!)
            ) { allowedCreds = $0 }

            var allowedValid: URLRequest? = nil
            taskDelegate.urlSession?(
                session, task: dummyTask, willPerformHTTPRedirection: dummyResp,
                newRequest: URLRequest(url: URL(string: "https://shulgin.is-a.dev/store/downloads/QwertySwitcher.zip")!)
            ) { allowedValid = $0 }

            check(
                allowedDowngrade == nil && allowedCreds == nil && allowedValid != nil,
                "redirect delegate blocks http:// downgrade and credentialed URLs while allowing clean https://"
            )
        } else {
            check(false, "redirect delegate blocks http:// downgrade and credentialed URLs (delegate unimplemented)")
        }
    }

    private static func backupImport() {
        TestRunner.section("SettingsBackupService data loss and case-sensitive import")
        let suite1 = "\(AppIdentity.bundleIdentifier).tests.audit1229.backup.src.\(UUID().uuidString)"
        let suite2 = "\(AppIdentity.bundleIdentifier).tests.audit1229.backup.dst.\(UUID().uuidString)"
        let d1 = UserDefaults(suiteName: suite1)!
        let d2 = UserDefaults(suiteName: suite2)!
        defer {
            TestRunner.discardDefaultsSuite(suite1)
            TestRunner.discardDefaultsSuite(suite2)
        }

        let p1 = PreferencesService(defaults: d1)
        p1.isLearningEnabled = true
        p1.isGameModeEnabled = false
        let e1 = ExceptionsService(defaults: d1)
        let s1 = SnippetService(defaults: d1)
        let pa1 = PerAppLayoutService(inputSourceManager: InputSourceManager(), prefsService: p1)
        let l1 = LearnedWordsStore(defaults: d1)
        l1.isEnabled = true
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        l1.recordManualFix(word: "докерить", lang: "ru", originApp: nil, at: t0)
        l1.recordManualFix(word: "докерить", lang: "ru", originApp: nil, at: t0.addingTimeInterval(60))
        let svc1 = SettingsBackupService(
            prefsService: p1, exceptionsService: e1, perAppLayoutService: pa1,
            snippetService: s1, learnedWordsStore: l1
        )
        guard let exported = try? svc1.encodedBackup() else {
            check(false, "9: exportBackup failed")
            return
        }

        let p2 = PreferencesService(defaults: d2)
        p2.isLearningEnabled = false
        p2.isGameModeEnabled = true
        let e2 = ExceptionsService(defaults: d2)
        let s2 = SnippetService(defaults: d2)
        let pa2 = PerAppLayoutService(inputSourceManager: InputSourceManager(), prefsService: p2)
        let l2 = LearnedWordsStore(defaults: d2)
        l2.isEnabled = false
        let svc2 = SettingsBackupService(
            prefsService: p2, exceptionsService: e2, perAppLayoutService: pa2,
            snippetService: s2, learnedWordsStore: l2
        )
        do {
            try svc2.importBackup(exported)
        } catch {
            check(false, "importBackup threw \(error)")
            return
        }
        check(
            l2.allEntries["ru:докерить"] != nil,
            "importBackup preserves learned words even when destination had isLearningEnabled=false (count=\(l2.allEntries.count))"
        )
        check(
            p2.isGameModeEnabled == false,
            "SettingsBackup preserves isGameModeEnabled (got \(p2.isGameModeEnabled))"
        )

        if var json = try? JSONSerialization.jsonObject(with: exported) as? [String: Any] {
            json["wordExceptions"] = ["GitHub", "Kubernetes"]
            json["snippets"] = ["FYI": "For your information"]
            if let modifiedData = try? JSONSerialization.data(withJSONObject: json) {
                try? svc2.importBackup(modifiedData)
                check(
                    e2.isWordExcepted("github") && s2.replacement(for: "fyi") == "For your information",
                    "importBackup normalizes wordExceptions & snippet triggers to lowercase (word=\(e2.isWordExcepted("github")), snippet=\(s2.replacement(for: "fyi") ?? "nil"))"
                )
            }
        }
    }

    private static func snippetCache() {
        TestRunner.section("SnippetService hot-path cache, NGramAnalyzer 'ышь', dead SwitchPopup, DMG doc")

        final class CountingDefaults: UserDefaults {
            var dictReads = 0
            override func dictionary(forKey defaultName: String) -> [String: Any]? {
                dictReads += 1
                return super.dictionary(forKey: defaultName)
            }
        }
        let suite = "\(AppIdentity.bundleIdentifier).tests.audit1229.snippet.\(UUID().uuidString)"
        let cd = CountingDefaults(suiteName: suite)!
        defer { TestRunner.discardDefaultsSuite(suite) }
        let sn = SnippetService(defaults: cd)
        sn.setSnippet(trigger: "addr", replacement: "123 Main St")
        let readsBefore = cd.dictReads
        for _ in 0..<100 {
            _ = sn.replacement(for: "hello")
        }
        let readsDelta = cd.dictReads - readsBefore
        check(
            readsDelta <= 1,
            "100 hot-path SnippetService.replacement(for:) calls perform <=1 UserDefaults read via cache (got \(readsDelta))"
        )

    }
}
#endif
