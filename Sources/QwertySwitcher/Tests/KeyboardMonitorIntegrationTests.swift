#if DEBUG
import Foundation
import CoreGraphics
import CryptoKit
import AppKit


// MARK: - KeyboardMonitor integration harness (headless — no GUI, no real CGEventTap)
//
// Everything above tests pure functions or components in isolation. This
// section drives a REAL `KeyboardMonitor` with synthetic CGEvents through
// the exact contract the live CGEventTap callback uses (`eventTapCallback`
// at the bottom of KeyboardMonitor.swift), and substitutes a `TextReplacing`
// fake that models "what's on screen" as a plain string instead of posting
// real CGEvents. This is the missing layer between unit tests
// (LanguageDetector/InstantCorrectionAnalyzer, above) and a live GUI — it
// catches bugs that only exist at the STITCH between buffering, leading-
// symbol tracking and the backspace/retype transaction, which is exactly
// where the ".yexit" bug lived: `swapLastWordInBuffer` never read
// `pendingLeadingSymbols` at all (fixed in KeyboardMonitor.swift alongside
// this harness).

/// Deterministic stand-in for `TextReplacer`: models "what's on screen" as a
/// plain string instead of posting real CGEvents. Interprets `length`/
/// `trailing`/`trailingAlreadyOnScreen` via the SAME `TextReplacementPlan`
/// production code uses, so a wrong backspace-count formula in
/// `KeyboardMonitor` shows up here exactly as it would on a real screen.
final class FakeTextReplacer: TextReplacing {
    /// How `replaceCurrentWord` resolves. Default mirrors the ONLY behaviour
    /// this class had before plan 004 (synchronous success), so every
    /// pre-existing test keeps running byte-for-byte the same. `.deferred`
    /// holds the transaction open (`KeyboardMonitor.isPaused` stays true)
    /// until the test explicitly calls
    /// `KeyboardMonitorHarness.completePendingReplacement` — modelling a
    /// replacement genuinely in flight while more keys arrive, which no
    /// synchronous-only fake could ever reach.
    enum CompletionMode {
        case immediate(TextReplacer.Result)
        case deferred
    }

    private(set) var screen: String = ""
    private(set) var invocationCount = 0
    /// Characters AFTER the caret (0 = caret at the end, the default every older
    /// test relies on). Backspaces and the payload apply at the caret.
    var caretFromEnd = 0
    private let inputSources: InputSourceManager
    var mode: CompletionMode = .immediate(.success)

    /// Set only while a `.deferred` call is waiting on `completePending`;
    /// consumed (and cleared) by it. Holds the ORIGINAL completion so it can
    /// be invoked later with whichever result the test picks, plus the
    /// screen mutation — applied only for `.success`, since a real failure
    /// happens before the first destructive step (layout switch
    /// verification, in `TextReplacer`) and changes nothing on screen.
    private var pending: (completion: (TextReplacer.Result) -> Void, applySuccess: () -> Bool)?

    init(inputSources: InputSourceManager) {
        self.inputSources = inputSources
    }

    func replaceCurrentWord(
        length: Int, replacement: String, targetLayout: KeyboardLayout,
        trailing: String?, trailingAlreadyOnScreen: Bool,
        verifyBeforeErase: (() -> Bool)?,
        completion: @escaping (TextReplacer.Result) -> Void
    ) {
        invocationCount += 1
        /// false = the caller's pre-erase check refused (nothing erased), as in TextReplacer.
        let applySuccess: () -> Bool = { [weak self] in
            guard let self else { return false }
            // The real TextReplacer switches the input source FIRST, before any
            // backspace/retype — matters here too: any further keys the harness
            // presses after this correction (mid-word instant-correction cases
            // keep typing the rest of the word) must render under the NEW
            // layout, exactly like a real app would see them.
            self.inputSources.switchTo(targetLayout)
            // Same order as TextReplacer: layout first, then the pre-erase check, then the erase.
            if let verifyBeforeErase, !verifyBeforeErase() { return false }
            let plan = TextReplacementPlan(
                originalLength: length, replacement: replacement, trailing: trailing,
                trailingAlreadyOnScreen: trailingAlreadyOnScreen
            )
            // Clamped to what's actually on screen — exactly what a real text
            // field does once there's nothing left to delete. A backspace count
            // that's too high WITHIN the existing text (the interesting bug
            // class) still eats into whatever precedes the word, same as live.
            let tail = String(self.screen.suffix(self.caretFromEnd))
            var head = String(self.screen.dropLast(self.caretFromEnd))
            let backspaces = min(plan.backspaceCount, head.count)
            head.removeLast(backspaces)
            self.screen = head + plan.payload + tail
            return true
        }
        switch mode {
        case .immediate(var result):
            if result == .success, !applySuccess() { result = .cancelled }
            completion(result)
        case .deferred:
            pending = (completion: completion, applySuccess: applySuccess)
        }
    }

    /// Resolves the transaction `replaceCurrentWord` left open under
    /// `.deferred`: applies the screen mutation for `.success` only, then
    /// calls the ORIGINAL completion with `result`. A no-op if nothing is
    /// pending.
    func completePending(with result: TextReplacer.Result = .success) {
        guard let pending else { return }
        self.pending = nil
        var result = result
        if result == .success, !pending.applySuccess() { result = .cancelled }
        pending.completion(result)
    }

    func cancelCurrentReplacement() {}

    /// Called by `KeyboardMonitorHarness.press` for a physical keystroke that
    /// was NOT suppressed by a firing correction — i.e. what a real app
    /// would have rendered on its own, outside any backspace/retype
    /// transaction.
    func appendPhysicalChar(_ text: String) {
        screen += text
    }

    /// What the app does with `count` Backspace presses (the harness's keyDown path does not model it).
    func deleteBackward(_ count: Int) {
        screen.removeLast(min(count, screen.count))
    }
}


/// Drives a real `KeyboardMonitor` with synthetic CGEvents. No XCTest, no
/// Accessibility API, no real focused app — `screen` is the only "display".
final class KeyboardMonitorHarness {
    let prefs = PreferencesService()
    let exceptions = ExceptionsService()
    let replacer: FakeTextReplacer
    let monitor: KeyboardMonitor
    /// The detector the monitor was built with — plan 004b reads its island ring
    /// (`contextSlots`) straight from here; the monitor keeps its own reference private.
    let detector: LanguageDetector
    private let inputSources: InputSourceManager
    var screen: String { replacer.screen }
    /// How many replacements the monitor actually attempted — the only way to
    /// assert "it left correct text alone" rather than "it happened to put the
    /// same characters back".
    var invocationCount: Int { replacer.invocationCount }

    /// Wave 2 (gamemode-spec-20260831.md) additive param — defaults to a
    /// fresh, real (`UserDefaults.standard`-backed) store, byte-for-byte the
    /// same as every pre-existing call site got implicitly before this
    /// param existed. Tests that need to control promotion (Bug A fix) pass
    /// their own isolated-suite instance instead.
    init(
        dictionary: WordDictionary, inputSources: InputSourceManager,
        secureInputDetector: SecureInputDetector = SecureInputDetector(secureCheck: { false }, axProbe: { false }),
        learnedWordsStore: LearnedWordsStore = LearnedWordsStore()
    ) {
        self.inputSources = inputSources
        let replacer = FakeTextReplacer(inputSources: inputSources)
        self.replacer = replacer
        let detector = LanguageDetector(
            dictionary: dictionary, inputSourceManager: inputSources, prefsService: prefs
        )
        self.detector = detector
        let analyzer = InstantCorrectionAnalyzer(dictionary: dictionary)
        let perApp = PerAppLayoutService(inputSourceManager: inputSources, prefsService: prefs)
        let snippetSuite = AppIdentity.bundleIdentifier + ".tests.keyboard-monitor-snippets." + UUID().uuidString
        TestRunner.discardDefaultsSuite(snippetSuite)
        let snippetDefaults = UserDefaults(suiteName: snippetSuite)!
        let snippets = SnippetService(defaults: snippetDefaults)
        snippets.snippets = [:]
        monitor = KeyboardMonitor(
            languageDetector: detector, textReplacer: replacer,
            statsService: StatisticsService(), prefsService: prefs,
            exceptionsService: exceptions, yoficatorService: YoficatorService(),
            switchUndoManager: SwitchUndoManager(), perAppLayoutService: perApp,
            instantCorrectionAnalyzer: analyzer, snippetService: snippets,
            // The real IsSecureEventInputEnabled() is a GLOBAL OS flag, not
            // scoped to this test process — forcing it off here is what
            // makes this harness deterministic regardless of whatever's
            // actually focused on the machine running the tests. `axProbe`
            // is also forced off so this headless harness never dispatches a
            // real AX call to whatever happens to be focused on the machine
            // running the tests.
            secureInputDetector: secureInputDetector,
            learnedWordsStore: learnedWordsStore
        )
        // Delivery only — what the app would render when production posts the
        // queued event back downstream of our tap. The ANALYSIS of a queued
        // key lives in `KeyboardMonitor.finishReplacement`'s drain (plan 013,
        // step A); this closure must NOT call `handle` again, or the key would
        // be analyzed twice and the harness would hide the very defect that
        // drain fixes (it used to re-dispatch here, which production never did).
        monitor.replaySink = { [weak self] snapshot in
            guard let self, snapshot.type == .keyDown else { return } // production delivers a keyUp without inserting text
            if let rendered = self.inputSources.currentLayout.flatMap({
                self.inputSources.characterForKeycode(snapshot.keycode, layout: $0, flags: snapshot.flags)
            }) {
                self.replacer.appendPhysicalChar(rendered)
            }
        }
        // Terminal-like: no AX inside this headless harness (a CLI test
        // binary has no focused element to read). A test that needs an
        // AX-backed run-resync sets its own provider instead.
        monitor.focusedTextProvider = { nil }
    }

    /// Renders `keycode`/`flags` as they'd appear on screen right now (the
    /// currently active layout) unless the tap suppressed them — used for a
    /// fresh physical keydown (a replayed one is analyzed and delivered by
    /// `KeyboardMonitor.finishReplacement` itself). Mirrors
    /// `eventTapCallback` (KeyboardMonitor.swift) branch for branch:
    /// `route == .ours` is passed straight through (rendered, never
    /// analyzed — the real tap does this for our own synthetic events);
    /// `queueIfReplacementActive` swallows a key that arrives mid-pause (the
    /// real app never sees it until it's replayed); everything else is
    /// handled + suppression-checked exactly as before.
    private func dispatch(_ snapshot: KeyEventSnapshot) {
        let rendered = inputSources.currentLayout.flatMap {
            inputSources.characterForKeycode(snapshot.keycode, layout: $0, flags: snapshot.flags)
        }
        if snapshot.route == .ours {
            if let rendered { replacer.appendPhysicalChar(rendered) }
            return
        }
        if monitor.queueIfReplacementActive(snapshot) { return }
        monitor.handle(snapshot)
        let suppressed = monitor.consumeSuppressCurrentEvent()
        if !suppressed, let rendered {
            replacer.appendPhysicalChar(rendered)
        }
    }

    /// Simulate one physical keydown. Mirrors `eventTapCallback`: run the
    /// same analysis `handle` does, then only render the character if the
    /// tap wouldn't have suppressed it — a firing correction suppresses the
    /// just-typed trigger letter and retypes it itself as part of its own
    /// payload (RC-1 in KeyboardMonitor.swift), so it must NOT also land on
    /// screen via the normal path.
    ///
    /// `autorepeat` (wave 2, gamemode-spec-20260831.md): sets the OS
    /// autorepeat field a real held-down key carries — additive, defaults
    /// to false so every pre-existing call renders exactly as before.
    func press(_ keycode: UInt16, flags: CGEventFlags = [], autorepeat: Bool = false) {
        dispatch(KeyEventSnapshot(type: .keyDown, keycode: keycode, flags: flags, autorepeat: autorepeat ? 1 : 0))
    }

    /// Simulates a Shift transition (kc56 left / kc60 right). A flagsChanged event is never
    /// queued by the tap (`queueIfReplacementActive`), so it goes straight to `handle`.
    /// `flags` is the aggregate modifier state AFTER the transition (`.maskShift` while the other
    /// Shift is still held, `[]` once both are up).
    func shiftDown(keycode: UInt16 = 56) {
        monitor.handle(KeyEventSnapshot(type: .flagsChanged, keycode: CGKeyCode(keycode), flags: .maskShift))
    }

    func shiftUp(keycode: UInt16 = 56, otherShiftStillHeld: Bool = false) {
        monitor.handle(KeyEventSnapshot(
            type: .flagsChanged, keycode: CGKeyCode(keycode), flags: otherShiftStillHeld ? .maskShift : []
        ))
    }

    /// The frontmost app changed (what `NSWorkspace.didActivateApplicationNotification` delivers;
    /// the bundle id is not read under `TestRunMode`). Clears the typing context like production.
    func activateApp() {
        monitor.appDidActivate(Notification(name: NSWorkspace.didActivateApplicationNotification))
    }

    /// Simulate one physical keyup through the same `dispatch` path as `press` — the real tap
    /// queues a keyUp that arrives mid-replacement exactly like a keyDown (plan 004b, A5).
    func release(_ keycode: UInt16, flags: CGEventFlags = []) {
        dispatch(KeyEventSnapshot(type: .keyUp, keycode: keycode, flags: flags))
    }

    func press(_ stroke: BufferedKeystroke) { press(stroke.keycode, flags: stroke.flags) }
    func type(_ strokes: [BufferedKeystroke]) { strokes.forEach { press($0) } }

    /// An EXTERNAL layout change as the monitor sees it: macOS (not us) flipped the layout —
    /// the simulated active source moves, then the same `.layoutChanged` notification
    /// `InputSourceManager` posts in production (`selfInitiated: false`). Posting it twice
    /// models the duplicate macOS sends (production filters it in `classifyChange`; the
    /// monitor must still survive one that reaches it).
    func externalLayoutChange(to layout: KeyboardLayout, selfInitiated: Bool = false) {
        inputSources.switchTo(layout)
        NotificationCenter.default.post(
            name: .layoutChanged, object: nil,
            userInfo: [InputSourceManager.selfInitiatedKey: selfInitiated]
        )
    }

    /// Completes a replacement the test put on hold via `replacer.mode =
    /// .deferred` — the harness's hand-crank for what happens automatically,
    /// later, in production. The queued keys drain inside the completion's
    /// own `finishReplacement()`, through the production drain.
    func completePendingReplacement(with result: TextReplacer.Result = .success) {
        replacer.completePending(with: result)
    }
}


/// Snapshots the exact UserDefaults keys these tests flip, plus the Mac's
/// real active input source, and restores both unconditionally — same
/// hygiene as `PreferencesServiceTests` above, extended to the layout:
/// `KeyboardMonitor` reads `InputSourceManager.currentLayout` live from the
/// OS with no injection seam, so exercising real ru/en typing means actually
/// switching it for the duration of these tests.
private final class KeyboardMonitorTestEnvironment {
    private let inputSources: InputSourceManager
    private let originalLayoutID: String?
    private let defaults = UserDefaults.standard
    private let originalValues: [(key: String, value: Any?)]

    init(inputSources: InputSourceManager) {
        self.inputSources = inputSources
        originalLayoutID = inputSources.currentLayout?.id
        let prefix = AppIdentity.keyPrefix
        let keys = [
            prefix + "autoEnabled", prefix + "instantCorrection", prefix + "yoficator",
            prefix + "activeLayoutIDs", prefix + "wordExceptions", prefix + "appExceptions",
            prefix + "autoLearned",
        ]
        originalValues = keys.map { ($0, UserDefaults.standard.object(forKey: $0)) }
    }

    func restore() {
        for (key, value) in originalValues {
            if let value {
                defaults.set(value, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }
        if let originalLayoutID, let layout = inputSources.layout(withID: originalLayoutID) {
            inputSources.switchTo(layout)
        }
    }
}


enum KeyboardMonitorIntegrationTests {
    static func run() {
        TestRunner.section("KeyboardMonitor integration — headless typed-sequence → screen (no GUI)")

        let inputSources = InputSourceManager()
        guard let enLayout = inputSources.supportedLayouts.first(where: { $0.isEnglish }),
              let ruLayout = inputSources.supportedLayouts.first(where: { $0.isRussian }) else {
            TestRunner.skip("EN + RU layouts are required for the KeyboardMonitor integration harness")
            return
        }
        let dictionary = WordDictionary()
        dictionary.waitUntilPrefixIndexReady()
        let enReverse = InstantCorrectionFixtures.reverseMap(for: enLayout, inputSources: inputSources)
        let ruReverse = InstantCorrectionFixtures.reverseMap(for: ruLayout, inputSources: inputSources)

        let environment = KeyboardMonitorTestEnvironment(inputSources: inputSources)
        defer { environment.restore() }

        func harness(autoSwitch: Bool) -> KeyboardMonitorHarness {
            let h = KeyboardMonitorHarness(dictionary: dictionary, inputSources: inputSources)
            h.prefs.isAutoSwitchEnabled = autoSwitch
            h.prefs.isInstantCorrectionEnabled = true
            h.prefs.isYoficatorEnabled = false
            h.prefs.activeLayoutIDs = [enLayout.id, ruLayout.id]
            h.exceptions.appExceptions = []
            h.exceptions.wordExceptions = []
            h.exceptions.autoLearned = [:]
            return h
        }

        // --- "/exit" — the reported ".yexit" defect, task minimum -----------
        // Double Shift with auto-switch OFF: this is exactly how the live bug
        // was hit — Terminal.app is in ExceptionsService's default app-
        // exception list, so manual Double Shift is the ONLY correction path
        // available there, never the automatic ones.
        TestRunner.section("Double Shift folds a leading symbol — \"/exit\" (live \".yexit\" defect)")
        inputSources.switchTo(ruLayout)
        do {
            let h = harness(autoSwitch: false)
            h.press(44) // "/" → "." under ru
            if let exit = InstantCorrectionFixtures.keystrokes(for: "exit", reverse: enReverse) {
                h.type(exit)
                TestRunner.assertEqual(
                    h.screen, ".учше",
                    "sanity: on-screen text before Double Shift matches the live debug.log verbatim"
                )
                TestRunner.assertTrue(h.monitor.swapLastWordInBuffer(), "Double Shift reports a conversion")
                TestRunner.assertEqual(
                    h.screen, "/exit",
                    "fix: leading '/' converts together with the word — no dropped symbol, no extra character"
                )
            } else {
                TestRunner.assertTrue(false, "'exit': EN fixture can type every character")
            }
        }

        // --- symbol keys that are letters in Russian -------------------------
        // 39.6% of Russian words >=3 letters contain at least one of б ю х ж ё
        // э ъ, which live on `,` `.` `[` `;` `` ` `` `'` `]`. Those keys used to
        // close the word on the spot, so the head got corrected alone and the
        // tail started a new word: "до так;е" (owner, 05.08).
        TestRunner.section("Symbol keys stay inside the word — \"также\", \"колбаса\"")
        inputSources.switchTo(enLayout)
        do {
            let h = harness(autoSwitch: true)
            if let takzhe = InstantCorrectionFixtures.keystrokes(for: "также", reverse: ruReverse) {
                h.type(takzhe)
                h.press(49) // space — the real boundary, where the decision belongs
                TestRunner.assertEqual(
                    h.screen, "также ",
                    "fix: the whole word converts — red was \"так;е \", corrected at the ';' key"
                )
            } else {
                TestRunner.assertTrue(false, "'также': RU fixture can type every character")
            }
        }
        inputSources.switchTo(enLayout)
        do {
            let h = harness(autoSwitch: true)
            if let kolbasa = InstantCorrectionFixtures.keystrokes(for: "колбаса", reverse: ruReverse) {
                h.type(kolbasa)
                h.press(49)
                TestRunner.assertEqual(
                    h.screen, "колбаса ",
                    "fix: 'б' (the ',' key) no longer splits the word after the dictionary word 'кол'"
                )
            } else {
                TestRunner.assertTrue(false, "'колбаса': RU fixture can type every character")
            }
        }

        // --- English must not become Russian ---------------------------------
        // The above is only safe because the detector scores the LETTER CORE and
        // reads a trailing ambiguous key both ways. Without that, "key." renders
        // as the real Russian word "луню" and wins unopposed — and with the old
        // contextBias of 15 (larger than the 10-point collision gap) a preceding
        // Russian word was enough to open the gate on its own.
        TestRunner.section("English survives the symbol run — \"key.\", \"bye.\", \"next.\"")
        inputSources.switchTo(ruLayout)
        do {
            let h = harness(autoSwitch: true)
            // Prime the context with a Russian word, the worst case for English.
            if let privet = InstantCorrectionFixtures.keystrokes(for: "привет", reverse: ruReverse) {
                h.type(privet)
                h.press(49)
            }
            inputSources.switchTo(enLayout)
            let h2 = harness(autoSwitch: true)
            for word in ["key", "bye", "next"] {
                if let strokes = InstantCorrectionFixtures.keystrokes(for: word, reverse: enReverse) {
                    h2.type(strokes)
                    h2.press(47) // "." — a letter (ю) in Russian
                    h2.press(49)
                } else {
                    TestRunner.assertTrue(false, "'\(word)': EN fixture can type every character")
                }
            }
            TestRunner.assertEqual(
                h2.screen, "key. bye. next. ",
                "correctly typed English with trailing punctuation is left alone"
            )
            TestRunner.assertEqual(
                h2.invocationCount, 0,
                "not a single replacement was attempted on correct English"
            )
        }

        // --- ambiguousKeyRecent unblocks mid-word once 1 plain letter follows
        // (narrowed from 2 on 21.08.2026 — see the property's doc comment)
        // "работа" = "hf,jnf" on EN keys — the ambiguous ',' ('б') sits at
        // index 3. Instant correction stays gated at index 3 (the ambiguous
        // key IS the last keystroke) and is free to fire again at index 4
        // ("hf,j" = "рабо", a confident dictionary prefix) — i.e. before the
        // word is even finished, let alone before a word boundary. A sticky
        // whole-run flag (the old `runHasAmbiguousKey`) would keep this
        // blocked all the way to the end of the word instead.
        TestRunner.section("Instant correction unblocks past an ambiguous key once 1 letter follows — \"работа\"")
        inputSources.switchTo(enLayout)
        do {
            let h = harness(autoSwitch: true)
            if let rabota = InstantCorrectionFixtures.keystrokes(for: "работа", reverse: ruReverse) {
                for stroke in rabota.dropLast() { h.press(stroke) } // "hf,jn" — everything but the last "f"
                TestRunner.assertEqual(
                    h.invocationCount, 1,
                    "instant correction already fired mid-word, before the final letter and before any space"
                )
                TestRunner.assertEqual(
                    h.screen, "работ",
                    "on-screen text is the corrected Russian prefix — fixed before the word was even finished"
                )
                h.press(rabota.last!) // the trailing "f" ("а") — types normally on the now-switched layout
                TestRunner.assertEqual(
                    h.invocationCount, 1,
                    "the word boundary/gate path does not fire a second correction on the same word"
                )
                TestRunner.assertEqual(h.screen, "работа", "the rest of the word completes correctly on the new layout")
            } else {
                TestRunner.assertTrue(false, "'работа': ru fixture can type every character")
            }
        }

        // --- ambiguousKeyRecent still blocks while the key is in the last 2 -
        // "key." — the "." (kc47) is a letter in Russian ("ю") and joins the
        // word buffer as its own defense (see the comment above), landing
        // right at the last keystroke. Instant correction must NOT misread
        // it as the real Russian word "луню" while it's still that recent —
        // the full word-boundary scorer (which reads the trailing key both
        // ways) is what safely resolves "key." as English, not the looser
        // instant path.
        TestRunner.section("Instant correction stays gated with the ambiguous key in the last 2 keystrokes — \"key.\"")
        inputSources.switchTo(enLayout)
        do {
            let h = harness(autoSwitch: true)
            if let key = InstantCorrectionFixtures.keystrokes(for: "key", reverse: enReverse) {
                h.type(key)
                h.press(47) // "." — a letter (ю) in Russian; joins the buffer, not a boundary
                TestRunner.assertEqual(
                    h.invocationCount, 0,
                    "instant correction stays blocked while '.' is still within the last 2 keystrokes"
                )
                TestRunner.assertEqual(h.screen, "key.", "on-screen text is exactly what was typed, untouched so far")
            } else {
                TestRunner.assertTrue(false, "'key': EN fixture can type every character")
            }
        }

        // --- Trailing trigger renders on the TARGET layout, not the source --
        // Shift+kc44 is '?' on QWERTY but ',' on ЙЦУКЕН (same physical key);
        // Shift+kc26 is '&' on QWERTY but '?' on ЙЦУКЕН. The trigger that
        // closes an auto-corrected word used to render on the layout it was
        // PRESSED on (before the switch) instead of the one the word lands
        // in — "Да" + Shift+kc44 in en printed "Да?" instead of "Да,".
        // Instant correction is switched off in all three cases below: it
        // fires MID-WORD and would flip the layout before the trigger key is
        // even pressed, masking the bug this test targets — the trigger
        // that closes the word at the BOUNDARY (processCurrentWord).
        TestRunner.section("Trailing trigger converts with the word — \"Да,\" not \"Да?\"")
        inputSources.switchTo(enLayout)
        do {
            let h = harness(autoSwitch: true)
            h.prefs.isInstantCorrectionEnabled = false
            if let privet = InstantCorrectionFixtures.keystrokes(for: "ghbdtn", reverse: enReverse) {
                h.type(privet)
                h.press(44, flags: .maskShift) // '?' on QWERTY, ',' on ЙЦУКЕН
                TestRunner.assertEqual(
                    h.screen, "привет,",
                    "fix: trailing renders on the TARGET (ru) layout — was \"привет?\""
                )
            } else {
                TestRunner.assertTrue(false, "'ghbdtn': EN fixture can type every character")
            }
        }
        // Mirror direction: ru → en.
        inputSources.switchTo(ruLayout)
        do {
            let h = harness(autoSwitch: true)
            h.prefs.isInstantCorrectionEnabled = false
            if let what = InstantCorrectionFixtures.keystrokes(for: "what", reverse: enReverse) {
                h.type(what)
                h.press(44, flags: .maskShift)
                TestRunner.assertEqual(
                    h.screen, "what?",
                    "fix: trailing renders on the TARGET (en) layout — was \"what,\""
                )
            } else {
                TestRunner.assertTrue(false, "'what': EN fixture can type every character")
            }
        }
        // Second trigger key on the same physical row, same direction as the
        // first case (en → ru) — the bug's other reported instance ("Что&"
        // instead of "Что?").
        inputSources.switchTo(enLayout)
        do {
            let h = harness(autoSwitch: true)
            h.prefs.isInstantCorrectionEnabled = false
            if let dela = InstantCorrectionFixtures.keystrokes(for: "дела", reverse: ruReverse) {
                h.type(dela)
                h.press(26, flags: .maskShift) // '&' on QWERTY, '?' on ЙЦУКЕН
                TestRunner.assertEqual(
                    h.screen, "дела?",
                    "fix: Shift+kc26 also renders on the TARGET (ru) layout — was \"дела&\""
                )
            } else {
                TestRunner.assertTrue(false, "'дела': RU fixture can type every character")
            }
        }

        // --- lone "b" → "и" — the 05.08.2026 report ------------------------
        // Owner pressed Double Shift five times on a single latin "b" in
        // Ghostty and nothing happened (log 07:49:54-57, five consecutive
        // "no selection/buffer/history/caret word"). Cause: every path had a
        // 2-character floor. Single letters are ordinary Russian words.
        TestRunner.section("Double Shift converts a SINGLE-letter word — lone \"b\" → \"и\"")
        inputSources.switchTo(enLayout)
        do {
            let h = harness(autoSwitch: false)
            h.press(11) // "b" under en → "и" under ru
            TestRunner.assertEqual(h.screen, "b", "sanity: a lone latin letter is on screen")
            TestRunner.assertTrue(
                h.monitor.swapLastWordInBuffer(),
                "Double Shift reports a conversion for a one-letter word"
            )
            TestRunner.assertEqual(
                h.screen, "и",
                "fix: the single letter converts instead of being silently skipped"
            )
        }

        // A one-letter LIVE buffer must win over an older history slot —
        // otherwise the fix above would convert the previous word instead of
        // the letter the user is actually looking at.
        // The block above ends with the layout switched to ru (that is what a
        // conversion does) — reset it, or "hello" gets typed as "руддщ".
        inputSources.switchTo(enLayout)
        do {
            let h = harness(autoSwitch: false)
            if let hello = InstantCorrectionFixtures.keystrokes(for: "hello", reverse: enReverse) {
                h.type(hello)
                h.press(49) // space — "hello" moves into the history slot
                h.press(11) // "b" — a new, one-character live buffer
                TestRunner.assertEqual(h.screen, "hello b", "sanity: both words are on screen before the swap")
                TestRunner.assertTrue(h.monitor.swapLastWordInBuffer(), "conversion happens")
                TestRunner.assertEqual(
                    h.screen, "hello и",
                    "the live one-letter buffer is converted, the history word is left alone"
                )
            } else {
                TestRunner.assertTrue(false, "'hello': EN fixture can type every character")
            }
        }

        // A one-letter word that has already been closed by a space must stay
        // reachable: the history slot used to carry a 2-character floor, so
        // "b" converted while "b " did not — the same lone-"b" report one
        // keystroke later (log 13.08.2026, four "no selection/buffer/history/
        // caret word" skips in Ghostty).
        inputSources.switchTo(enLayout)
        do {
            let h = harness(autoSwitch: false)
            h.press(11) // "b"
            h.press(49) // space — the word moves into the history slot
            TestRunner.assertEqual(h.screen, "b ", "sanity: the closed one-letter word is on screen")
            TestRunner.assertTrue(
                h.monitor.swapLastWordInBuffer(),
                "Double Shift reaches a one-letter word through the history slot"
            )
            TestRunner.assertEqual(
                h.screen, "и ",
                "fix: the closed single letter converts, its trailing space is preserved"
            )
        }

        // A lone SYMBOL is convertible too — the run path used to require two
        // characters, so "ю" typed where "." was meant had no path at all:
        // auto-correction never touches a single character, and the scored
        // path has no word to score.
        inputSources.switchTo(enLayout)
        do {
            guard let ruLayout = inputSources.supportedLayouts.first(where: { $0.isRussian }) else {
                TestRunner.skip("RU layout required")
                return
            }
            inputSources.switchTo(ruLayout)
            let h = harness(autoSwitch: false)
            h.press(47) // "." in Latin, the LETTER "ю" in Cyrillic
            TestRunner.assertEqual(h.screen, "ю", "sanity: a lone Cyrillic letter-symbol on screen")
            TestRunner.assertTrue(
                h.monitor.swapLastWordInBuffer(),
                "Double Shift converts a one-character run"
            )
            TestRunner.assertEqual(h.screen, ".", "fix: the single symbol converts key-for-key")
        }

        // The same for a key that is punctuation in BOTH alphabets and so
        // never enters the letter buffer at all — keycode 44 is "/" in Latin
        // and "." in Cyrillic. Only the run path can reach it, and that path
        // used to require two characters.
        do {
            guard let ruLayout = inputSources.supportedLayouts.first(where: { $0.isRussian }) else {
                TestRunner.skip("RU layout required")
                return
            }
            inputSources.switchTo(ruLayout)
            let h = harness(autoSwitch: false)
            h.press(44) // "/" in Latin, "." in Cyrillic
            TestRunner.assertEqual(h.screen, ".", "sanity: a lone punctuation key on screen")
            TestRunner.assertTrue(
                h.monitor.swapLastWordInBuffer(),
                "Double Shift converts a one-character run of pure punctuation"
            )
            TestRunner.assertEqual(h.screen, "/", "fix: «.» typed where «/» was meant is reachable")
        }

        // --- "7ю6с" → "7.6s" — a run the dictionary cannot judge -------------
        // Owner typed "7.6s" with the Russian layout active, got "7ю6с", and
        // pressed Double Shift three times with nothing happening at all (log
        // 09:07:51–09:08:08, every press "no selection/buffer/history/caret
        // word"). The digits slice the run into three fragments — "ю", "с" —
        // none of which is a word, so the scored path had nothing to work
        // with. An explicit gesture is not a request for a judgement.
        TestRunner.section("Double Shift converts a whole run with digits — «7ю6с» → «7.6c»")
        do {
            guard let ruLayout = inputSources.supportedLayouts.first(where: { $0.isRussian }) else {
                TestRunner.skip("RU layout required")
                return
            }
            inputSources.switchTo(ruLayout)
            let h = harness(autoSwitch: false)
            h.press(26) // 7
            h.press(47) // "." in en, "ю" in ru
            h.press(22) // 6
            h.press(8)  // "c" in en, "с" in ru
            TestRunner.assertEqual(h.screen, "7ю6с", "sanity: the run is on screen in the wrong alphabet")
            TestRunner.assertTrue(
                h.monitor.swapLastWordInBuffer(),
                "Double Shift reports a conversion for a digits-and-letters run"
            )
            TestRunner.assertEqual(
                h.screen, "7.6c",
                "the WHOLE run converts key-for-key, digits kept, nothing left behind"
            )
        }

        // --- lone "b" + space auto-corrects, but "rm -f" does NOT -------------
        // Owner: typed "b", pressed space, expected "и", got nothing — the
        // floor was 3 letters, so the single-letter Russian words (и в с к я а
        // о у) were unreachable for automatic correction. The pair below is
        // the whole justification for lowering it: the same change would turn
        // "rm -f" into "rm -а" if a leading symbol didn't block it, because
        // "а" is a genuine Russian word and wins the scoring fairly.
        do {
            guard let ruLayout = inputSources.supportedLayouts.first(where: { $0.isRussian }) else {
                TestRunner.skip("RU layout required")
                return
            }
            TestRunner.section("Auto-correction reaches one-letter words — «b » → «и », but «-f » stays")
            inputSources.switchTo(enLayout)
            let h = harness(autoSwitch: true)
            h.press(11) // "b" on en
            h.press(49) // space — the word boundary
            TestRunner.assertEqual(h.screen, "и ", "a lone «b» becomes the Russian word «и»")

            inputSources.switchTo(enLayout)
            let flags = harness(autoSwitch: true)
            flags.press(27) // "-"
            flags.press(3)  // "f"
            flags.press(49) // space
            TestRunner.assertEqual(
                flags.screen, "-f ",
                "a flag is left alone — the leading symbol keeps the short-word path shut"
            )
            _ = ruLayout
        }

        // --- "ы1" → "s1" — one letter plus a digit ----------------------------
        // Owner, 20:01:50. Auto-correction can't help here (a single letter is
        // far under the 3-letter floor), so Double Shift is the ONLY way to fix
        // it — and it answered "no selection/buffer/history/caret word".
        do {
            guard let ruLayout = inputSources.supportedLayouts.first(where: { $0.isRussian }) else {
                TestRunner.skip("RU layout required")
                return
            }
            TestRunner.section("Double Shift on «ы1» — one letter and a digit")
            inputSources.switchTo(ruLayout)
            let h = harness(autoSwitch: false)
            h.press(1)  // "s" in en, "ы" in ru
            h.press(18) // "1"
            TestRunner.assertEqual(h.screen, "ы1", "sanity: letter plus digit on screen")
            TestRunner.assertTrue(h.monitor.swapLastWordInBuffer(), "Double Shift reports a conversion")
            TestRunner.assertEqual(h.screen, "s1", "the pair converts — the digit stays, the letter moves")
        }

        // --- "./exit" typed on RU — the leading "." is a LETTER there ---------
        // Owner typed "./exit" with the Russian layout active and got
        // "./exit" back with a stray dot in front (log 18:43:06,
        // "doubleShift via run len=5" — five characters counted where six
        // were typed). Keycode 47 is "." in Latin but the LETTER "ю" in
        // Cyrillic, so the run starts with a letter and continues through a
        // symbol; nothing about that may drop a keystroke.
        do {
            guard let ruLayout = inputSources.supportedLayouts.first(where: { $0.isRussian }) else {
                TestRunner.skip("RU layout required")
                return
            }
            TestRunner.section("Double Shift on «ю.учше» typed for «./exit» — nothing dropped")
            inputSources.switchTo(ruLayout)
            let h = harness(autoSwitch: false)
            for code in [UInt16(47), 44, 14, 7, 34, 17] { h.press(code) }
            TestRunner.assertEqual(
                h.screen, "ю.учше", "sanity: six keystrokes, six characters on screen"
            )
            TestRunner.assertTrue(h.monitor.swapLastWordInBuffer(), "Double Shift reports a conversion")
            TestRunner.assertEqual(
                h.screen, "./exit",
                "all six convert — no character left stranded in front"
            )
        }

        // --- "на 300$" — history must not outlive the caret ------------------
        // Double Shift's history fallback rewrites text AT THE CARET. Owner
        // typed "на" + space + "300$" and pressed Double Shift: the stale "на"
        // was converted and retyped at the caret, eating the digits and
        // producing "на 30yf" (log 08:26:04, "doubleShift via history:
        // ru→en len=2" with four leading symbols already typed after it).
        TestRunner.section("Digits kill the history slot — the \"на 300$\" corruption")
        inputSources.switchTo(ruLayout)
        do {
            let h = harness(autoSwitch: false)
            if let na = InstantCorrectionFixtures.keystrokes(for: "на", reverse: ruReverse) {
                h.type(na)
                h.press(49)  // space — "на" moves into the history slot
                h.press(29)  // "3"
                h.press(26)  // "0"
                h.press(26)  // "0"
                let before = h.screen
                TestRunner.assertTrue(
                    !h.monitor.swapLastWordInBuffer(),
                    "Double Shift refuses: the history word is no longer next to the caret"
                )
                TestRunner.assertEqual(
                    h.screen, before,
                    "fix: nothing is rewritten — the digits stay intact instead of being eaten"
                )
            } else {
                TestRunner.assertTrue(false, "'на': RU fixture can type every character")
            }
        }

        // --- "$GRAF", "/model" — same fold-in via the automatic paths -------
        TestRunner.section("Auto-correct folds a leading symbol — \"/model\", \"$GRAF\"")
        inputSources.switchTo(ruLayout)
        do {
            let h = harness(autoSwitch: true)
            h.press(44) // "/"
            if let model = InstantCorrectionFixtures.keystrokes(for: "model", reverse: enReverse) {
                h.type(model)
                // Trailing space flushes the boundary path if instant didn't
                // already fire — since 19.08.2026 "model" is exactly that
                // case: its own ru reading is CLEAN (junk-gate), so instant
                // now defers here (same trade-off InstantCorrectionAnalyzerTests'
                // "руддщ" case documents) and the boundary path is what
                // actually folds the leading "/" in this run.
                h.press(49)
                TestRunner.assertEqual(
                    h.screen, "/model ",
                    "'/model' converts with the leading '/' intact (Ghostty 03.08.2026 regression, integration level)"
                )
            } else {
                TestRunner.assertTrue(false, "'model': EN fixture can type every character")
            }
        }
        inputSources.switchTo(ruLayout)
        do {
            // Named case is "$GRAF" (field report); reproduced here as
            // "$HELLO" — "graf" itself is too short/uncommon a word for the
            // dictionary/spellchecker to confidently score at either the
            // instant or the boundary threshold (same substitution
            // LeadingSymbolRunGuardTests already documents above for the
            // exact same citation), which would make this a scoring-
            // calibration test rather than a leading-symbol-fold-in test.
            // "hello" is one of the suite's proven golden words.
            let h = harness(autoSwitch: true)
            h.press(21, flags: .maskShift) // shift+4 → ";" under ru
            if let hello = InstantCorrectionFixtures.keystrokes(for: "hello", reverse: enReverse) {
                for stroke in hello { h.press(stroke.keycode, flags: .maskShift) } // HELLO, all-caps
                h.press(49) // trailing space — flushes the boundary path if instant didn't already fire
                TestRunner.assertEqual(
                    h.screen, "$HELLO ",
                    "'$HELLO' converts with the leading '$' intact ('$GRAF'-style leading-symbol citation)"
                )
            } else {
                TestRunner.assertTrue(false, "'hello': EN fixture can type every character")
            }
        }

        // --- «марже»-class direction/drift bug, integration level -----------
        // Named regression is «марже» (MarzheDoubleShiftRegressionTests); reproduced here with
        // «привет» instead — «марже» contains "ж", which physically sits on
        // the ";" key, itself a real EN word-boundary trigger
        // (InputBuffer.cyrillicOnlyLetterCodes) — typing it while EN is
        // active would legitimately split the buffer mid-word regardless of
        // this bug, which is a separate, pre-existing interaction outside
        // this fix's scope (documented in the final report). «привет» avoids
        // that letter entirely while exercising the exact same primitive
        // (`swapTarget` resolving direction from the CAPTURED typed layout,
        // never "whatever's active now") that `MarzheDoubleShiftRegressionTests`
        // already pins at the unit level.
        TestRunner.section("Double Shift history survives an active-layout drift — «марже»-class bug, integration level")
        inputSources.switchTo(enLayout)
        do {
            let h = harness(autoSwitch: false)
            if let privet = InstantCorrectionFixtures.keystrokes(for: "привет", reverse: ruReverse) {
                h.type(privet)
                h.press(49) // space — completes the word into history, buffer clears
                TestRunner.assertTrue(
                    !h.screen.contains("привет"),
                    "sanity: EN-active typing renders «привет»'s physical keys as Latin garbage"
                )

                // Active layout drifts to ru BETWEEN word completion and the
                // Double Shift press — direction must resolve from the
                // CAPTURED typed layout (en), never "whatever's active now".
                inputSources.switchTo(ruLayout)

                TestRunner.assertTrue(
                    h.monitor.swapLastWordInBuffer(), "Double Shift reports a conversion from history"
                )
                TestRunner.assertEqual(
                    h.screen, "привет ",
                    "fix: direction resolves from the layout the word was TYPED on, not the drifted active layout"
                )
            } else {
                TestRunner.assertTrue(false, "«привет»: ru fixture can type every character")
            }
        }

        // --- Toggle: two presses return the original, a third converts again
        TestRunner.section("Double Shift toggle — two presses return the original, a third converts again")
        inputSources.switchTo(ruLayout)
        do {
            let h = harness(autoSwitch: false)
            if let helloAsRu = InstantCorrectionFixtures.keystrokes(for: "руддщ", reverse: ruReverse) {
                h.type(helloAsRu)
                TestRunner.assertEqual(h.screen, "руддщ", "sanity: on-screen text before any Double Shift press")

                TestRunner.assertTrue(h.monitor.swapLastWordInBuffer(), "1st press reports a conversion")
                TestRunner.assertEqual(h.screen, "hello", "1st press: ru→en gives 'hello'")

                TestRunner.assertTrue(h.monitor.swapLastWordInBuffer(), "2nd press reports a conversion")
                TestRunner.assertEqual(h.screen, "руддщ", "2nd press: converts BACK to the original on-screen text")

                TestRunner.assertTrue(h.monitor.swapLastWordInBuffer(), "3rd press reports a conversion")
                TestRunner.assertEqual(h.screen, "hello", "3rd press: converts again — one press per result, never stuck")
            } else {
                TestRunner.assertTrue(false, "'руддщ': ru fixture can type every character")
            }
        }

        // --- Live typing: spaces not eaten, words not glued -----------------
        TestRunner.section("Live typing — spaces are not eaten, words are not glued (\"и самое главное\")")
        inputSources.switchTo(ruLayout)
        do {
            let h = harness(autoSwitch: true) // correctly-typed ru words — must never fire
            let phrase = "и самое главное"
            var typedOK = true
            for ch in phrase {
                if ch == " " {
                    h.press(49)
                } else if let kc = ruReverse[ch] {
                    h.press(kc)
                } else {
                    typedOK = false
                }
            }
            TestRunner.assertTrue(typedOK, "sanity: every character of the phrase has a ru fixture mapping")
            TestRunner.assertEqual(
                h.screen, phrase, "spaces preserved, words not glued, no false-positive correction mid-phrase"
            )
            TestRunner.assertEqual(h.replacer.invocationCount, 0, "no correction ever fired on correctly-typed text")
        }

        // --- FIX A (13.08.2026): Cmd+Shift+V must not leave a stale buffer --
        // `KeyboardMonitorHarness` never wires `hotkeyManager` (it exercises
        // `handleEvent`'s own analysis, not HotkeyManager's live TIS/AX
        // calls), so `started` is always false here — this exercises the
        // "paste never actually fired" arm of the fix, the one FIX A's own
        // comment calls out as easy to forget since the paste itself doesn't
        // live in it. Before the fix, `buffer`/`runKeystrokes` from typing
        // "ghbdtn" survived the Cmd+Shift+V branch untouched, and the space
        // right after fired a boundary correction on that stale buffer.
        TestRunner.section("Cmd+Option+Shift+V invalidates the stale word buffer (FIX A)")
        inputSources.switchTo(enLayout)
        do {
            let h = harness(autoSwitch: true)
            h.prefs.isInstantCorrectionEnabled = false // isolate the boundary-correction path
            if let ghbdtn = InstantCorrectionFixtures.keystrokes(for: "ghbdtn", reverse: enReverse) {
                h.type(ghbdtn)
                h.press(9, flags: [.maskCommand, .maskShift, .maskAlternate]) // Cmd+Option+Shift+V
                h.press(49) // space — word boundary
                TestRunner.assertEqual(
                    h.invocationCount, 0,
                    "a stale buffer from before Cmd+Option+Shift+V does not fire a correction after the paste"
                )
            } else {
                TestRunner.assertTrue(false, "'ghbdtn': en fixture can type every character")
            }
        }

        // --- NEW (15.08.2026): bare Cmd+Shift+V (no Option) must now pass --
        // through untouched — PasteNow (the owner's clipboard manager) opens
        // on the SAME shortcut (carbonKeyCode 9, modifiers 768) and our tap
        // was swallowing it, killing PasteNow. Paste-without-formatting moved
        // to Cmd+Option+Shift+V (macOS's own "Paste and Match Style" combo);
        // plain Cmd+Shift+V must not even enter the paste-no-format branch —
        // it falls straight through to the ordinary modifier-shortcut path
        // (any Cmd/Ctrl/Option combo invalidates context there already).
        //
        // `consumeSuppressCurrentEvent()`/`invocationCount` can't tell the two
        // branches apart here: neither ever sets the internal suppress flag
        // for this key (the REAL swallow happens in `handlesShortcut`, which
        // is `fileprivate` and only reachable from the real CGEventTap
        // callback — the structural check above already pins that), and
        // `hotkeyManager` is never wired in this harness, so a "started"
        // paste never reaches the replacer either way. The one thing that
        // DOES differ observably is whether `handleEvent`'s branch itself
        // ran at all — it logs unconditionally on every pass — so the debug
        // log is the actual falsifiable signal for "which branch executed".
        TestRunner.section("Cmd+Shift+V without Option never enters the paste-no-format branch")
        inputSources.switchTo(enLayout)
        do {
            let h = harness(autoSwitch: true)
            h.prefs.isInstantCorrectionEnabled = false // isolate the boundary-correction path
            if let ghbdtn = InstantCorrectionFixtures.keystrokes(for: "ghbdtn", reverse: enReverse) {
                h.type(ghbdtn)
                DebugLog.shared.waitForPendingWrites()
                let before = DebugLog.shared.currentContents
                h.press(9, flags: [.maskCommand, .maskShift]) // no .maskAlternate
                DebugLog.shared.waitForPendingWrites()
                let newLines = String(DebugLog.shared.currentContents.dropFirst(before.count))
                TestRunner.assertTrue(
                    !newLines.contains("pasteNoFormat:"),
                    "bare Cmd+Shift+V (no Option) never enters the paste-no-format branch at all"
                )
                TestRunner.assertEqual(
                    h.invocationCount, 0,
                    "bare Cmd+Shift+V never starts a paste-no-format replacement — Option is required now"
                )
                h.press(49) // space — would fire a boundary correction if the stale buffer had survived
                TestRunner.assertEqual(
                    h.invocationCount, 0,
                    "the modifier-shortcut path still invalidated the stale 'ghbdtn' buffer, so the space corrects nothing"
                )
            } else {
                TestRunner.assertTrue(false, "'ghbdtn': en fixture can type every character")
            }
        }

        // --- Guards: shell/code punctuation and correctly-typed words -------
        TestRunner.section("Guards — correctly-typed text and shell/code punctuation never trigger a correction")

        func assertNoCorrection(
            _ label: String, layout: KeyboardLayout, expectedScreen: String,
            _ typeIt: (KeyboardMonitorHarness) -> Void
        ) {
            inputSources.switchTo(layout)
            let h = harness(autoSwitch: true)
            typeIt(h)
            TestRunner.assertEqual(
                h.replacer.invocationCount, 0, "\(label): never triggers a backspace/retype transaction"
            )
            TestRunner.assertEqual(h.screen, expectedScreen, "\(label): on-screen text is exactly what was typed")
        }

        assertNoCorrection("#tag", layout: enLayout, expectedScreen: "#tag ") { h in
            h.press(20, flags: .maskShift) // "#"
            if let tag = InstantCorrectionFixtures.keystrokes(for: "tag", reverse: enReverse) { h.type(tag) }
            h.press(49)
        }
        assertNoCorrection("@name", layout: enLayout, expectedScreen: "@name ") { h in
            h.press(19, flags: .maskShift) // "@"
            if let name = InstantCorrectionFixtures.keystrokes(for: "name", reverse: enReverse) { h.type(name) }
            h.press(49)
        }
        assertNoCorrection("./script", layout: enLayout, expectedScreen: "./script ") { h in
            h.press(47) // "." — EN word boundary (punctuation), not a leading symbol; still safe
            h.press(44) // "/"
            if let script = InstantCorrectionFixtures.keystrokes(for: "script", reverse: enReverse) { h.type(script) }
            h.press(49)
        }
        assertNoCorrection("$PATH", layout: enLayout, expectedScreen: "$PATH ") { h in
            h.press(21, flags: .maskShift) // "$"
            if let path = InstantCorrectionFixtures.keystrokes(for: "path", reverse: enReverse) {
                for stroke in path { h.press(stroke.keycode, flags: .maskShift) } // PATH, all-caps
            }
            h.press(49)
        }
        assertNoCorrection("git commit -m", layout: enLayout, expectedScreen: "git commit -m") { h in
            if let git = InstantCorrectionFixtures.keystrokes(for: "git", reverse: enReverse) { h.type(git) }
            h.press(49)
            if let commit = InstantCorrectionFixtures.keystrokes(for: "commit", reverse: enReverse) { h.type(commit) }
            h.press(49)
            h.press(27) // "-"
            if let mKey = enReverse["m"] { h.press(mKey) }
        }
        assertNoCorrection("100$", layout: enLayout, expectedScreen: "100$") { h in
            h.press(18) // "1"
            h.press(29) // "0"
            h.press(29) // "0"
            h.press(21, flags: .maskShift) // "$"
        }
        assertNoCorrection("№1", layout: ruLayout, expectedScreen: "№1") { h in
            h.press(20, flags: .maskShift) // "№" under ru
            h.press(18) // "1"
        }
        assertNoCorrection("correctly-typed EN word", layout: enLayout, expectedScreen: "hello ") { h in
            if let hello = InstantCorrectionFixtures.keystrokes(for: "hello", reverse: enReverse) { h.type(hello) }
            h.press(49)
        }
        assertNoCorrection("correctly-typed RU word", layout: ruLayout, expectedScreen: "привет ") { h in
            if let privet = InstantCorrectionFixtures.keystrokes(for: "привет", reverse: ruReverse) { h.type(privet) }
            h.press(49)
        }

        // --- Plan 012 (23.09.2026): smart case judges the sentence end by
        // the symbol that lands ON SCREEN, not the source-layout one a
        // conversion re-renders — field report of the «привет, Как …» shape
        // (a RU "," typed via an EN "?" keystroke was fed to the tracker as
        // "?", arming a false capitalization on the next word).
        //
        // (a) Boundary path: instant correction is off so the trailing
        // trigger's conversion happens at `processCurrentWord`, exactly like
        // the "Trailing trigger converts with the word" fixture above — same
        // word, same trigger key, extended one more word to prove smart case
        // reads the re-rendered ',' and not the source '?'.
        TestRunner.section("Plan 012: smart case reads the on-screen trigger — boundary path")
        inputSources.switchTo(enLayout)
        do {
            let h = harness(autoSwitch: true)
            h.prefs.isInstantCorrectionEnabled = false
            h.prefs.isSmartCaseEnabled = true
            if let ghbdtn = InstantCorrectionFixtures.keystrokes(for: "ghbdtn", reverse: enReverse),
               let kak = InstantCorrectionFixtures.keystrokes(for: "как", reverse: ruReverse) {
                h.type(ghbdtn)
                h.press(44, flags: .maskShift) // '?' on QWERTY, ',' on ЙЦУКЕН — word converts, trailing re-renders
                TestRunner.assertEqual(h.screen, "привет,", "sanity: same conversion as the fixture above")
                // Past `finishReplacement`'s 0.2s post-replacement cooldown
                // (KeyboardMonitor.swift) — smart case is one of the three
                // features it gates, and this test needs it to actually fire
                // on "как", not be silently skipped by the cooldown.
                Thread.sleep(forTimeInterval: 0.25)
                h.press(49) // space — the gap after the (re-rendered) ','
                h.type(kak)
                h.press(49) // space — completes "как"
                TestRunner.assertEqual(
                    h.screen, "привет, как ",
                    "fix: smart case reads the on-screen ',' (not the source '?') — the next word stays"
                        + " lowercase (was \"привет, Как \")"
                )
            } else {
                TestRunner.assertTrue(false, "'ghbdtn'/'как': fixtures must type every character")
            }
        }

        // (b) Double Shift right after the trigger: the run still holds
        // [d, o, t, Shift+kc44], so Double Shift takes the WHOLE-RUN path
        // (`convertWholeRun`: a run with a non-letter converts key by key) —
        // the review of the first version found the fix only in the
        // history path, and this case stayed red. "dot" is a valid EN word, so the
        // boundary leaves it alone; Shift+kc44 still closes it (trailing
        // "?"), arming the manual-switch history exactly like the "на 300$"
        // fixture above. Double Shift is pressed right there — the SAME
        // history the punctuation boundary just armed, before anything else
        // can invalidate it (a further keystroke, even a bare Space, clears
        // it — see "Digits kill the history slot" above; that is what makes
        // the gap-arming Space below have to come AFTER Double Shift, not
        // before, even though the field trigger was press order kc44→Space→
        // DS — pressing Space first leaves DS nothing to convert).
        // Double Shift re-renders the SAME trigger keystroke for the target
        // layout ('?' → ',') and, with the fix, re-judges the sentence end
        // from it — same defect, the OTHER path that can re-render a
        // trigger.
        TestRunner.section("Plan 012: smart case reads the on-screen trigger — Double Shift on the whole run")
        inputSources.switchTo(enLayout)
        do {
            let h = harness(autoSwitch: true)
            h.prefs.isInstantCorrectionEnabled = false
            h.prefs.isSmartCaseEnabled = true
            if let dot = InstantCorrectionFixtures.keystrokes(for: "dot", reverse: enReverse),
               let kak = InstantCorrectionFixtures.keystrokes(for: "как", reverse: ruReverse) {
                h.type(dot)
                h.press(44, flags: .maskShift) // '?' on QWERTY, ',' on ЙЦУКЕН — closes "dot", untouched
                TestRunner.assertEqual(h.screen, "dot?", "sanity: boundary leaves the EN dictionary word alone")
                TestRunner.assertTrue(
                    h.monitor.swapLastWordInBuffer(), "Double Shift reports a conversion from history"
                )
                // Past `finishReplacement`'s 0.2s post-replacement cooldown —
                // see the same note in the boundary-path case above.
                Thread.sleep(forTimeInterval: 0.25)
                h.press(49) // space — the gap after the (re-rendered) trailing
                h.type(kak)
                h.press(49) // space — completes "как"
                TestRunner.assertTrue(
                    h.screen.hasSuffix(", как "),
                    "fix: smart case reads Double Shift's re-rendered trailing (not the source '?') — the"
                        + " next word stays lowercase (got \"\(h.screen)\")"
                )
            } else {
                TestRunner.assertTrue(false, "'dot'/'как': fixtures must type every character")
            }
        }
    }
}


// MARK: - Game mode (gamemode-spec-20260831.md, wave 2): heldKeys + sanity cap
// gates. Both are independent of GameModeState's own bundleID tracking — the
// gate itself lives on `wordAutorepeatCount`/keystroke count inside
// KeyboardMonitor, `gameMode.note(...)` is only a side effect these tests
// don't need to observe (the harness's default `.shared` no-ops it safely,
// same as every OTHER existing test using this harness — `activeAppBundleID`
// stays nil under `--test`, per `KeyboardMonitor.init`'s own doc comment).
enum HeldKeysGameModeGateTests {
    static func run() {
        TestRunner.section("Game mode — ≥3 autorepeat keystrokes in a word silence both correction paths")

        let inputSources = InputSourceManager()
        guard let enLayout = inputSources.supportedLayouts.first(where: { $0.isEnglish }),
              let ruLayout = inputSources.supportedLayouts.first(where: { $0.isRussian }) else {
            TestRunner.skip("EN + RU layouts are required for the held-keys gate fixtures")
            return
        }
        let dictionary = WordDictionary()
        dictionary.waitUntilPrefixIndexReady()
        let enReverse = InstantCorrectionFixtures.reverseMap(for: enLayout, inputSources: inputSources)

        let environment = KeyboardMonitorTestEnvironment(inputSources: inputSources)
        defer { environment.restore() }

        func harness() -> KeyboardMonitorHarness {
            // Each call must start every block in the same, known layout —
            // `inputSources` is shared across this suite's `do` blocks, and
            // an earlier block's correction leaves it switched (simulated
            // layout persists on the instance, see InputSourceManager).
            inputSources.switchTo(enLayout)
            let h = KeyboardMonitorHarness(dictionary: dictionary, inputSources: inputSources)
            h.prefs.isAutoSwitchEnabled = true
            h.prefs.isInstantCorrectionEnabled = true
            h.prefs.isYoficatorEnabled = false
            h.prefs.activeLayoutIDs = [enLayout.id, ruLayout.id]
            h.exceptions.appExceptions = []
            h.exceptions.wordExceptions = []
            h.exceptions.autoLearned = [:]
            return h
        }

        // "ghbdtn" (en keys) → привет — golden case, fires instantly by the
        // last keystroke (length 6) per InstantCorrectionAnalyzerTests above.
        inputSources.switchTo(enLayout)
        guard let ghbdtn = InstantCorrectionFixtures.keystrokes(for: "ghbdtn", reverse: enReverse) else {
            TestRunner.assertTrue(false, "'ghbdtn': EN fixture can type every character")
            return
        }

        do {
            let h = harness()
            for stroke in ghbdtn.prefix(3) { h.press(stroke.keycode, flags: stroke.flags, autorepeat: true) }
            for stroke in ghbdtn.dropFirst(3) { h.press(stroke.keycode, flags: stroke.flags) }
            TestRunner.assertEqual(
                h.invocationCount, 0,
                "instant correction never fires once 3 autorepeat keystrokes have landed in this word"
                    + " (golden case \"ghbdtn\" would otherwise fire mid-word)"
            )
        }

        // Control: only 2 autorepeats — below the ≥3 threshold — must not
        // block the ordinary golden-case fire.
        do {
            let h = harness()
            for stroke in ghbdtn.prefix(2) { h.press(stroke.keycode, flags: stroke.flags, autorepeat: true) }
            for stroke in ghbdtn.dropFirst(2) { h.press(stroke.keycode, flags: stroke.flags) }
            TestRunner.assertEqual(
                h.invocationCount, 1,
                "control: 2 autorepeat keystrokes (below the ≥3 threshold) do not block instant correction"
            )
        }

        // Boundary path: instant OFF, same ≥3-autorepeat word, then a space.
        do {
            let h = harness()
            h.prefs.isInstantCorrectionEnabled = false
            for stroke in ghbdtn.prefix(3) { h.press(stroke.keycode, flags: stroke.flags, autorepeat: true) }
            for stroke in ghbdtn.dropFirst(3) { h.press(stroke.keycode, flags: stroke.flags) }
            h.press(49) // space
            TestRunner.assertEqual(h.invocationCount, 0, "boundary correction also skips a word with ≥3 autorepeats")
            TestRunner.assertEqual(h.screen, "ghbdtn ", "the held-key word is left exactly as typed")
        }

        // Control: same word, boundary path, WITHOUT autorepeats — corrects normally.
        do {
            let h = harness()
            h.prefs.isInstantCorrectionEnabled = false
            h.type(ghbdtn)
            h.press(49) // space
            TestRunner.assertEqual(h.invocationCount, 1, "control: without autorepeats the boundary path still corrects")
            TestRunner.assertEqual(h.screen, "привет ", "control: corrected to the real word")
        }
    }
}


enum SanityCapBoundaryGuardTests {
    static func run() {
        TestRunner.section("Sanity cap — a run longer than 20 keystrokes never reaches the boundary detector either")

        let inputSources = InputSourceManager()
        guard let enLayout = inputSources.supportedLayouts.first(where: { $0.isEnglish }),
              let ruLayout = inputSources.supportedLayouts.first(where: { $0.isRussian }) else {
            TestRunner.skip("EN + RU layouts are required for the sanity-cap fixture")
            return
        }
        let dictionary = WordDictionary()
        dictionary.waitUntilPrefixIndexReady()
        let enReverse = InstantCorrectionFixtures.reverseMap(for: enLayout, inputSources: inputSources)

        let environment = KeyboardMonitorTestEnvironment(inputSources: inputSources)
        defer { environment.restore() }

        inputSources.switchTo(enLayout)
        let h = KeyboardMonitorHarness(dictionary: dictionary, inputSources: inputSources)
        h.prefs.isAutoSwitchEnabled = true
        h.prefs.isInstantCorrectionEnabled = false // isolate the boundary path
        h.prefs.activeLayoutIDs = [enLayout.id, ruLayout.id]

        let overLength = InstantCorrectionAnalyzer.maxLength + 1
        guard let over = InstantCorrectionFixtures.keystrokes(
            for: String(repeating: "a", count: overLength), reverse: enReverse
        ) else {
            TestRunner.assertTrue(false, "\(overLength)×'a': EN fixture can type every character")
            return
        }
        h.type(over)
        h.press(49) // space
        TestRunner.assertEqual(
            h.invocationCount, 0,
            "a \(overLength)-keystroke run never reaches the boundary detector — the cap returns first"
        )
    }
}


// MARK: - Bug fixes (bugfixes-diag-20260831.md, wave 2)

enum BackspaceResetsInstantGateTests {
    static func run() {
        TestRunner.section("Bug B fix — backspace resets instantCorrectionGate so the boundary path re-evaluates")

        let inputSources = InputSourceManager()
        guard let enLayout = inputSources.supportedLayouts.first(where: { $0.isEnglish }),
              let ruLayout = inputSources.supportedLayouts.first(where: { $0.isRussian }) else {
            TestRunner.skip("EN + RU layouts are required for the 'работа' fixture")
            return
        }
        let dictionary = WordDictionary()
        dictionary.waitUntilPrefixIndexReady()
        let ruReverse = InstantCorrectionFixtures.reverseMap(for: ruLayout, inputSources: inputSources)

        let environment = KeyboardMonitorTestEnvironment(inputSources: inputSources)
        defer { environment.restore() }

        func harness() -> KeyboardMonitorHarness {
            // Each call must start every block in the same, known layout —
            // `inputSources` is shared across this suite's `do` blocks, and
            // an earlier block's correction leaves it switched (simulated
            // layout persists on the instance, see InputSourceManager).
            inputSources.switchTo(enLayout)
            let h = KeyboardMonitorHarness(dictionary: dictionary, inputSources: inputSources)
            h.prefs.isAutoSwitchEnabled = true
            h.prefs.isInstantCorrectionEnabled = true
            h.prefs.isYoficatorEnabled = false
            h.prefs.activeLayoutIDs = [enLayout.id, ruLayout.id]
            h.exceptions.appExceptions = []
            h.exceptions.wordExceptions = []
            h.exceptions.autoLearned = [:]
            return h
        }

        inputSources.switchTo(enLayout)
        guard let rabota = InstantCorrectionFixtures.keystrokes(for: "работа", reverse: ruReverse) else {
            TestRunner.assertTrue(false, "'работа': ru fixture can type every character")
            return
        }

        // (a) instant fires mid-word ("hf,jn"), THEN a backspace, THEN a
        // couple more letters, THEN the word boundary — the fix must let the
        // boundary path actually run (not silently skip it).
        do {
            let h = harness()
            for stroke in rabota.dropLast() { h.press(stroke) } // "hf,jn" — fires instant
            TestRunner.assertEqual(h.invocationCount, 1, "setup: instant correction fired mid-word")

            h.press(51) // backspace (InputBuffer.isDeleteKey)
            DebugLog.shared.waitForPendingWrites()
            let before = DebugLog.shared.currentContents
            h.press(rabota.last!) // retype a letter after the backspace
            h.press(49) // space — word boundary
            DebugLog.shared.waitForPendingWrites()
            let newLines = String(DebugLog.shared.currentContents.dropFirst(before.count))
            TestRunner.assertTrue(
                !newLines.contains("skip boundary correction: already instant-corrected"),
                "the boundary path is NOT silently skipped after a mid-word backspace (Bug B)"
            )
        }

        // (b) control: WITHOUT a backspace, the boundary path still skips
        // the just-instant-corrected word — unchanged existing behavior.
        do {
            let h = harness()
            h.type(rabota) // fires instant, then the last letter types normally
            DebugLog.shared.waitForPendingWrites()
            let before = DebugLog.shared.currentContents
            h.press(49) // space — no backspace in between
            DebugLog.shared.waitForPendingWrites()
            let newLines = String(DebugLog.shared.currentContents.dropFirst(before.count))
            TestRunner.assertTrue(
                newLines.contains("skip boundary correction: already instant-corrected"),
                "control: without a backspace, the boundary path still skips the just-instant-corrected word"
            )
        }
    }
}


enum DoubleShiftInapplicableLogTests {
    static func run() {
        TestRunner.section("Bug A fix — 'learned: inapplicable' checks the OWN reading in sourceLang, not the target")

        let inputSources = InputSourceManager()
        guard let ruLayout = inputSources.supportedLayouts.first(where: { $0.isRussian }),
              inputSources.supportedLayouts.contains(where: { $0.isEnglish }) else {
            TestRunner.skip("EN + RU layouts are required")
            return
        }
        let dictionary = WordDictionary()
        dictionary.waitUntilPrefixIndexReady()
        let ruReverse = InstantCorrectionFixtures.reverseMap(for: ruLayout, inputSources: inputSources)

        let environment = KeyboardMonitorTestEnvironment(inputSources: inputSources)
        defer { environment.restore() }

        // Types `word` twice (fresh each time — never toggling the SAME
        // correction back, which `CorrectionFeedbackTracker` would classify
        // as `.toggleOfManualFix` instead of a second `.manualFix`) via
        // Double Shift on an isolated `LearnedWordsStore`, so the SECOND
        // occurrence is the promoting one, and reports whether
        // "learned: inapplicable" was logged by it.
        func promotedInapplicable(word: String) -> Bool? {
            let suite = AppIdentity.bundleIdentifier + ".tests.bugA." + UUID().uuidString
            guard let defaults = UserDefaults(suiteName: suite) else { return nil }
            defer { TestRunner.discardDefaultsSuite(suite) }
            let learnedWords = LearnedWordsStore(defaults: defaults)
            let h = KeyboardMonitorHarness(
                dictionary: dictionary, inputSources: inputSources, learnedWordsStore: learnedWords
            )
            h.prefs.isAutoSwitchEnabled = false // Double-Shift-only, same isolation as the "/exit" fixture
            inputSources.switchTo(ruLayout)
            guard let strokes = InstantCorrectionFixtures.keystrokes(for: word, reverse: ruReverse) else {
                return nil
            }

            h.type(strokes)
            guard h.monitor.swapLastWordInBuffer() else { return nil } // 1st DS: .recorded

            // The 1st Double Shift above switched the layout to its target
            // (EN, for a ru-typed word) — re-arm ru before the "fresh retype"
            // or these keystrokes render as if typed on the wrong layout.
            inputSources.switchTo(ruLayout)
            h.type(strokes) // fresh retype — same direction, not a toggle
            DebugLog.shared.waitForPendingWrites()
            let before = DebugLog.shared.currentContents
            guard h.monitor.swapLastWordInBuffer() else { return nil } // 2nd DS: .promoted
            DebugLog.shared.waitForPendingWrites()
            let newLines = String(DebugLog.shared.currentContents.dropFirst(before.count))
            return newLines.contains("learned: inapplicable")
        }

        // "сдуфк" — the flagship non-word own-reading (its EN conversion is
        // "clear", per learning_spec.md / docs/HISTORY.md "v0.8.0 (25.08.2026)"): NOT inapplicable.
        if let result = promotedInapplicable(word: "сдуфк") {
            TestRunner.assertTrue(!result, "внесловарная own-сторона ('сдуфк', ru) → 'learned: inapplicable' NOT logged")
        } else {
            TestRunner.assertTrue(false, "'сдуфк' setup: both Double Shift gestures must promote the entry")
        }

        // "дом" — a real ru dictionary word own-reading: inapplicable IS logged.
        if let result = promotedInapplicable(word: "дом") {
            TestRunner.assertTrue(result, "словарная own-сторона ('дом', ru) → 'learned: inapplicable' IS logged")
        } else {
            TestRunner.assertTrue(false, "'дом' setup: both Double Shift gestures must promote the entry")
        }
    }
}


enum ProviderSingleReadGuardTests {
    static func run() {
        TestRunner.section(
            "Bug C fix — learnedWordsProvider reads exceptionsService.autoLearned once per call, not once per candidate"
        )

        final class CountingUserDefaults: UserDefaults {
            var dictionaryReads = 0
            override func dictionary(forKey defaultName: String) -> [String: Any]? {
                if defaultName.hasSuffix("autoLearned") { dictionaryReads += 1 }
                return super.dictionary(forKey: defaultName)
            }
        }

        let suite = AppIdentity.bundleIdentifier + ".tests.bugC." + UUID().uuidString
        guard let counting = CountingUserDefaults(suiteName: suite) else {
            TestRunner.assertTrue(false, "isolated counting UserDefaults suite constructs")
            return
        }
        defer { TestRunner.discardDefaultsSuite(suite) }

        let prefs = PreferencesService(defaults: counting)
        let exceptions = ExceptionsService(defaults: counting)
        let learnedWords = LearnedWordsStore(defaults: counting)
        let personalFreq = PersonalFrequencyStore(defaults: counting)
        let inputSources = InputSourceManager()
        let dictionary = WordDictionary()
        dictionary.waitUntilPrefixIndexReady()
        let detector = LanguageDetector(dictionary: dictionary, inputSourceManager: inputSources, prefsService: prefs)
        let analyzer = InstantCorrectionAnalyzer(dictionary: dictionary)
        let replacer = FakeTextReplacer(inputSources: inputSources)

        // 3 promoted non-dictionary personal-frequency entries — without the
        // fix, the closure's `.filter` calls `isAutoLearned` (→ `.autoLearned`,
        // one UserDefaults read) once PER candidate word.
        for word in ["alfa", "bravo", "charlie"] {
            for i in 0..<5 { // promotionThreshold == 5, uniform regardless of isDictionaryWord
                _ = personalFreq.bump(
                    word: word, lang: "en", isDictionaryWord: false, at: Date(timeIntervalSinceNow: TimeInterval(i))
                )
            }
        }
        TestRunner.assertEqual(
            personalFreq.promotedNonDictionaryKeys(lang: "en").count, 3,
            "setup: 3 non-dictionary personal-frequency entries are promoted"
        )

        let monitor = KeyboardMonitor(
            languageDetector: detector, textReplacer: replacer,
            statsService: StatisticsService(), prefsService: prefs,
            exceptionsService: exceptions, yoficatorService: YoficatorService(),
            switchUndoManager: SwitchUndoManager(),
            perAppLayoutService: PerAppLayoutService(inputSourceManager: inputSources, prefsService: prefs),
            instantCorrectionAnalyzer: analyzer,
            secureInputDetector: SecureInputDetector(secureCheck: { false }, axProbe: { false }),
            learnedWordsStore: learnedWords, personalFrequencyStore: personalFreq
        )
        _ = monitor // keeps `learnedWordsProvider` wired for the call below

        counting.dictionaryReads = 0 // isolate the ONE call below from construction-time reads
        _ = detector.learnedWordsProvider("en")
        TestRunner.assertEqual(
            counting.dictionaryReads, 1,
            "exceptionsService.autoLearned is read exactly once per learnedWordsProvider call, not once per candidate word"
        )
    }
}


// MARK: - Avalanche circuit breaker ("avalanche" incident, see CorrectionAvalancheGuard: a single
// mistyped Russian word cascaded into ~10 layout switches and 4 Double Shift
// firings inside one second, visible on screen as a mangled `завершftm`).

enum CorrectionAvalancheGuardTests {
    static func run() {
        TestRunner.section("CorrectionAvalancheGuard — pure threshold logic")
        var breaker = CorrectionAvalancheGuard(limit: 3)
        TestRunner.assertTrue(breaker.canFire, "starts able to fire")
        breaker.recordFired()
        TestRunner.assertTrue(breaker.canFire, "1 consecutive fire is still under the limit")
        breaker.recordFired()
        TestRunner.assertTrue(breaker.canFire, "2 consecutive fires are still under the limit")
        breaker.recordFired()
        TestRunner.assertTrue(!breaker.canFire, "3 consecutive fires with no physical input trips the guard")
        breaker.registerPhysicalEvent()
        TestRunner.assertTrue(breaker.canFire, "a genuine physical event resets the fuse")
    }
}


enum QueueReplacementActiveTests {
    static func run() {
        TestRunner.section("KeyboardMonitor.queueIfReplacementActive — flagsChanged is never queued for replay")

        let inputSources = InputSourceManager()
        let dictionary = WordDictionary()
        dictionary.waitUntilPrefixIndexReady()
        let h = KeyboardMonitorHarness(dictionary: dictionary, inputSources: inputSources)

        h.monitor.isPaused = true
        defer { h.monitor.isPaused = false }

        // Root fix for the avalanche: a real Shift transition captured
        // during an active replacement must NOT be queued for a later,
        // squashed-timing replay — that replay is exactly what fed
        // HotkeyManager's Shift-tap gesture detector a false double-tap.
        TestRunner.assertTrue(
            !h.monitor.queueIfReplacementActive(KeyEventSnapshot(type: .flagsChanged, keycode: 56)),
            "a Shift transition during an active pause is NOT queued — avalanche fix"
        )

        // Real letters typed during the pause must still be queued and
        // replayed later (pre-existing, unrelated behavior — must survive).
        TestRunner.assertTrue(
            h.monitor.queueIfReplacementActive(KeyEventSnapshot(type: .keyDown, keycode: 0)),
            "a letter keydown during an active pause is still queued for later replay"
        )
    }
}


// MARK: - Plan 004: replay-burst correctness + failed-replacement trigger handling
//
// Two defects verified by reading the code (see plans/004-replay-correctness.md):
// 1. A replayed key burst (queued while a replacement was in flight) is
//    handed back to `handle(_:)` unanalyzed for suppression only — nothing
//    stops one of THOSE replayed keys from itself completing a word boundary
//    and launching a SECOND, fully automatic replacement (smart case /
//    Yoficator / a snippet) in the middle of the burst.
// 2. A failed replacement (`.layoutSwitchFailed` / `.cancelled`) replays its
//    own suppressed trigger keystroke by re-entering `handle(_:)` exactly
//    like a genuinely queued key — re-analyzing it a second time instead of
//    just rendering it, which double-counts a letter trigger into `buffer`
//    or wipes out the boundary path's own `lastCompletedWord` restore.
enum ReplayBurstAndFailureTests {
    static func run() {
        TestRunner.section("Replay burst & failed-replacement trigger handling (plan 004)")

        let inputSources = InputSourceManager()
        guard let enLayout = inputSources.supportedLayouts.first(where: { $0.isEnglish }),
              let ruLayout = inputSources.supportedLayouts.first(where: { $0.isRussian }) else {
            TestRunner.skip("EN + RU layouts are required for the replay-burst/failure fixtures")
            return
        }
        let dictionary = WordDictionary()
        dictionary.waitUntilPrefixIndexReady()
        let enReverse = InstantCorrectionFixtures.reverseMap(for: enLayout, inputSources: inputSources)
        let ruReverse = InstantCorrectionFixtures.reverseMap(for: ruLayout, inputSources: inputSources)

        let environment = KeyboardMonitorTestEnvironment(inputSources: inputSources)
        defer { environment.restore() }

        func harness() -> KeyboardMonitorHarness {
            // Each call must start every block in the same, known layout —
            // `inputSources` is shared across this suite's `do` blocks, and
            // an earlier block's correction leaves it switched (simulated
            // layout persists on the instance, see InputSourceManager).
            inputSources.switchTo(enLayout)
            let h = KeyboardMonitorHarness(dictionary: dictionary, inputSources: inputSources)
            h.prefs.isAutoSwitchEnabled = true
            h.prefs.isInstantCorrectionEnabled = true
            h.prefs.isYoficatorEnabled = true
            h.prefs.isSmartCaseEnabled = true
            h.prefs.activeLayoutIDs = [enLayout.id, ruLayout.id]
            h.exceptions.appExceptions = []
            h.exceptions.wordExceptions = []
            h.exceptions.autoLearned = [:]
            return h
        }

        // "ghbdtn" (en keys) → привет — golden case, fires instant correction
        // on the LAST keystroke (see HeldKeysGameModeGateTests above).
        guard let ghbdtn = InstantCorrectionFixtures.keystrokes(for: "ghbdtn", reverse: enReverse) else {
            TestRunner.assertTrue(false, "'ghbdtn': EN fixture can type every character")
            return
        }
        guard let eshche = InstantCorrectionFixtures.keystrokes(for: "еще", reverse: ruReverse) else {
            TestRunner.assertTrue(false, "'еще': ru fixture can type every character")
            return
        }

        // --- Defect 1: mid-burst replacement --------------------------------
        // Hold "ghbdtn"→привет in flight (.deferred; the exact keystroke
        // instant fires on is an implementation detail of the scorer, not
        // hardcoded here — loop until it does, matching
        // AvalancheGuardWiringTests' own precedent above), then type " еще "
        // WHILE paused — all 5 keystrokes are queued (not analyzed, not
        // rendered yet). Releasing the pending replacement replays them.
        // Without the fix, «еще»'s own trailing space still reaches
        // Yoficator (well inside the 0.2s settling window) and starts a
        // SECOND replacement that this harness never resolves.
        do {
            let h = harness()
            h.replacer.mode = .deferred
            var fired = false
            for stroke in ghbdtn {
                h.press(stroke)
                if h.invocationCount >= 1 { fired = true; break }
            }
            TestRunner.assertTrue(fired, "setup: instant correction fires somewhere in \"ghbdtn\"")

            h.press(49) // space
            for stroke in eshche { h.press(stroke) }
            h.press(49) // space

            // Resolve the held replacement. The queued burst drains inside the
            // completion's own `finishReplacement()` (production drain, plan 013
            // step A — the harness no longer has a separate hand-cranked drain),
            // so the corrected word is whatever precedes the burst on screen,
            // not assumed from a hardcoded "привет".
            h.completePendingReplacement()
            let burst = " еще "
            TestRunner.assertTrue(
                h.screen.hasSuffix(burst),
                "the queued burst renders exactly as typed — Yoficator does not rewrite «еще» mid-burst"
                    + " (accepted trade-off of the fix) (got \"\(h.screen)\")"
            )
            let correctedWord = String(h.screen.dropLast(burst.count))
            TestRunner.assertTrue(
                !correctedWord.isEmpty && correctedWord.allSatisfy { !$0.isWhitespace },
                "setup: the instant correction produced one corrected word in front of the burst"
                    + " (got \"\(correctedWord)\")"
            )
            TestRunner.assertEqual(
                h.invocationCount, 1,
                "no second replacement was started by the replayed burst (defect 1)"
            )
        }

        // --- Defect 2, boundary path: a failed replacement replays its
        // trigger untouched --------------------------------------------------
        // `.deferred` (not `.immediate`) is used deliberately here: the
        // completion must run AFTER `handleWordBoundary`'s own
        // "lastCompletedWord = nil" tail (which runs as soon as
        // `processCurrentWord` returns `true`, i.e. the instant the
        // replacement STARTS) — exactly like production, where
        // `TextReplacer.replaceCurrentWord` returns immediately and
        // completes asynchronously. An `.immediate(.layoutSwitchFailed)`
        // here would complete INSIDE that same synchronous call and get
        // overwritten by that same tail regardless of the fix.
        do {
            let h = harness()
            h.prefs.isInstantCorrectionEnabled = false // isolate the boundary path
            h.replacer.mode = .deferred
            h.type(ghbdtn)
            h.press(49) // space — boundary correction starts, held in flight
            TestRunner.assertEqual(h.invocationCount, 1, "setup: boundary correction attempted")

            h.completePendingReplacement(with: .layoutSwitchFailed)
            TestRunner.assertEqual(
                h.screen, "ghbdtn ",
                "setup: a failed layout switch leaves the word on screen exactly as typed"
            )

            h.replacer.mode = .immediate(.success)
            TestRunner.assertTrue(
                h.monitor.swapLastWordInBuffer(),
                "Double Shift finds the failed word via the restored lastCompletedWord history"
            )
            TestRunner.assertEqual(
                h.screen, "привет ",
                "Double Shift erases exactly the failed word + trailing space and retypes the real"
                    + " correction — a re-analyzed trigger would have wiped lastCompletedWord instead"
                    + " (defect 2, boundary path)"
            )
        }

        // --- Defect 2, instant path: buffer-length-dependent behaviour -----
        // A cancelled instant correction must not double-count its trigger
        // letter into `buffer`, or a subsequent Double Shift (which reads
        // the LIVE buffer here, not history) scores a corrupted run.
        do {
            let h = harness()
            h.replacer.mode = .immediate(.cancelled)
            h.type(ghbdtn) // instant fires on the last letter, then cancels
            TestRunner.assertEqual(h.invocationCount, 1, "setup: instant correction attempted")
            TestRunner.assertEqual(h.screen, "ghbdtn", "setup: the cancelled word is left on screen exactly as typed")

            h.replacer.mode = .immediate(.success)
            TestRunner.assertTrue(
                h.monitor.swapLastWordInBuffer(),
                "Double Shift finds the live buffer after a cancelled instant correction"
            )
            TestRunner.assertEqual(
                h.screen, "привет",
                "Double Shift converts exactly the 6 typed keystrokes — a double-counted trigger"
                    + " would corrupt the run (defect 2, instant path)"
            )
        }

        // --- Defect 2, instant path: the instant gate is reset on .cancelled
        // ---------------------------------------------------------------
        // Checked via the debug log, not via whether the boundary correction
        // actually FIRES: `finishReplacement()` sets the 0.2s post-
        // replacement cooldown unconditionally (every replacement path funnels
        // through it, including a cancelled one), so a boundary correction
        // attempted immediately afterward is legitimately blocked by the
        // cooldown regardless of this fix. `instantCorrectionGate` is
        // checked BEFORE the cooldown (`processCurrentWord`'s very first
        // lines), so the log line it produces isolates the gate specifically
        // — same technique as BackspaceResetsInstantGateTests above.
        do {
            let h = harness()
            h.replacer.mode = .immediate(.cancelled)
            h.type(ghbdtn) // instant fires on the last letter, then cancels
            TestRunner.assertEqual(h.invocationCount, 1, "setup: instant correction attempted")

            DebugLog.shared.waitForPendingWrites()
            let before = DebugLog.shared.currentContents
            h.press(49) // space — boundary path re-evaluates the same word
            DebugLog.shared.waitForPendingWrites()
            let newLines = String(DebugLog.shared.currentContents.dropFirst(before.count))
            TestRunner.assertTrue(
                !newLines.contains("skip boundary correction: already instant-corrected"),
                "a cancelled instant correction resets instantCorrectionGate — the boundary path is not"
                    + " silently blocked by a correction that never actually happened (defect 2)"
            )
        }

        // --- Plan 013 step A: a replayed key is ANALYZED, not just delivered
        // ---------------------------------------------------------------
        // Field evidence (verbose log, 24 h): a letter typed while a boundary
        // correction was in flight reached the screen but never the buffer —
        // the next word logged `run=1 buf=0` without its first letter, because
        // production posts the replay downstream of our tap and nothing
        // re-analysed it. A later Double Shift on that word then erased one
        // character too few and left a stray old-layout letter in front.
        // Synthetic shape: "ghbdtn" + space (boundary correction held in
        // flight), the first letter of the next word typed during the pause,
        // the rest typed live after the pause ends.
        guard let rnj = InstantCorrectionFixtures.keystrokes(for: "rnj", reverse: enReverse), rnj.count == 3 else {
            TestRunner.assertTrue(false, "'rnj': EN fixture can type every character")
            return
        }
        do {
            let h = harness()
            h.prefs.isInstantCorrectionEnabled = false // isolate the boundary path
            h.replacer.mode = .deferred
            h.type(ghbdtn)
            h.press(49) // space — boundary correction starts, held in flight
            TestRunner.assertEqual(h.invocationCount, 1, "setup: boundary correction attempted")

            h.press(rnj[0]) // first letter of the next word, typed mid-pause → queued
            h.completePendingReplacement()
            TestRunner.assertEqual(
                h.screen, "привет к",
                "setup: the queued letter is delivered after the correction, in the new layout"
            )

            h.press(rnj[1])
            h.press(rnj[2])
            h.replacer.mode = .immediate(.success)
            TestRunner.assertTrue(
                h.monitor.swapLastWordInBuffer(),
                "Double Shift finds the word whose first letter was replayed from the queue"
            )
            TestRunner.assertEqual(
                h.screen, "привет rnj",
                "a replayed letter is analyzed (buffer/run), so Double Shift erases all 3 letters —"
                    + " an unanalyzed replay leaves a stray «к» in front (plan 013 A)"
            )
        }

        // --- Rule 1 of the drain: a replayed key that itself starts a
        // replacement re-queues the rest ------------------------------------
        // Cmd+Option+Z (undo) is queued mid-pause, then a letter. The drain
        // analyzes the shortcut, which starts the undo replacement (held in
        // flight) — the letter behind it must stay queued, NOT be analyzed
        // while paused (undo's success path clears the buffer, which would
        // swallow it), and drain at the undo's own finishReplacement.
        do {
            let h = harness()
            h.prefs.isInstantCorrectionEnabled = false
            h.replacer.mode = .deferred
            h.type(ghbdtn)
            h.press(49) // space — boundary correction held in flight
            TestRunner.assertEqual(h.invocationCount, 1, "setup: boundary correction attempted")

            h.press(6, flags: [.maskCommand, .maskAlternate]) // undo shortcut → queued
            h.press(rnj[0]) // → queued behind it
            h.completePendingReplacement() // correction done → drain starts the undo
            TestRunner.assertEqual(h.invocationCount, 2, "the replayed undo shortcut started its replacement")
            TestRunner.assertTrue(h.monitor.isPaused, "the undo is in flight")
            TestRunner.assertEqual(
                h.screen, "привет ",
                "the shortcut is consumed (not delivered) and the letter behind it waits for the undo"
            )

            h.completePendingReplacement() // undo done → the re-queued letter drains
            TestRunner.assertTrue(!h.monitor.isPaused, "setup: undo finished")
            TestRunner.assertEqual(
                h.screen, "ghbdtn r",
                "after the undo the re-queued letter is delivered once, in the restored layout"
            )

            h.press(rnj[1])
            h.press(rnj[2])
            h.replacer.mode = .immediate(.success)
            TestRunner.assertTrue(h.monitor.swapLastWordInBuffer(), "Double Shift finds the re-queued letter's word")
            TestRunner.assertEqual(
                h.screen, "ghbdtn кто",
                "the re-queued letter was analyzed AFTER the undo cleared the buffer, so it is in the buffer"
            )
        }

        // --- Review: the island restore must still see the queued backlog ---------------------
        // Two clean EN context words, an instant EN→RU correction held in flight, then Space and
        // "rnj" (meant as «кто» in RU) typed during the pause. The replayed Space reaches the
        // boundary while "rnj" is still queued: the island restore (back to EN) must be skipped
        // (`queueNonEmpty`), or the remaining letters are delivered as Latin "rnj".
        do {
            guard let hello = InstantCorrectionFixtures.keystrokes(for: "hello", reverse: enReverse),
                  let world = InstantCorrectionFixtures.keystrokes(for: "world", reverse: enReverse),
                  let rnjKeys = InstantCorrectionFixtures.keystrokes(for: "rnj", reverse: enReverse) else {
                TestRunner.assertTrue(false, "island-backlog fixtures must type every character")
                return
            }
            let h = harness()
            h.prefs.isSmartCaseEnabled = false
            h.type(hello)
            h.press(49)
            h.type(world)
            h.press(49)
            h.replacer.mode = .deferred
            h.type(ghbdtn) // the instant EN→RU correction fires on the last letter, held in flight
            TestRunner.assertTrue(h.monitor.isPaused, "island: setup — the instant correction is in flight")
            h.press(49)
            h.type(rnjKeys) // queued behind the Space
            h.replacer.mode = .immediate(.success)
            h.completePendingReplacement()
            TestRunner.assertEqual(
                inputSources.currentLayout?.id, ruLayout.id,
                "island: the restore back to EN was skipped while letters were still queued"
            )
            TestRunner.assertTrue(
                h.screen.hasSuffix("привет кто"),
                "island: the queued letters reach the screen in RU (got \"\(h.screen)\")"
            )
        }
    }
}


// MARK: - Plan 013 step B: chorded comma ("." typed a hair before Shift becomes ",")
//
// Field log: on Russian – PC kc44 unshifted is ".", Shift+kc44 is ",". In 20 of 206 commas the
// keyboard delivered the kc44 keyDown BEFORE Shift (2–105 ms), and Shift was then released with
// no key in between. The switcher repairs that bare-tap shape; every other order stays untouched.
enum ChordCommaRepairTests {
    static func run() {
        TestRunner.section("Chorded comma — kc44 a hair before a bare Shift tap is repaired to \",\" (plan 013 B)")

        let inputSources = InputSourceManager()
        guard let enLayout = inputSources.supportedLayouts.first(where: { $0.isEnglish }),
              let ruLayout = inputSources.supportedLayouts.first(where: { $0.isRussian }) else {
            TestRunner.skip("EN + RU layouts are required for the chorded-comma fixtures")
            return
        }
        let dictionary = WordDictionary()
        dictionary.waitUntilPrefixIndexReady()
        let enReverse = InstantCorrectionFixtures.reverseMap(for: enLayout, inputSources: inputSources)
        let ruReverse = InstantCorrectionFixtures.reverseMap(for: ruLayout, inputSources: inputSources)
        TestRunner.assertEqual(
            inputSources.characterForKeycode(44, layout: ruLayout, flags: []), ".",
            "sanity: the simulated RU layout maps kc44 to \".\" unshifted"
        )
        TestRunner.assertEqual(
            inputSources.characterForKeycode(44, layout: ruLayout, flags: .maskShift), ",",
            "sanity: ...and to \",\" with Shift"
        )

        let environment = KeyboardMonitorTestEnvironment(inputSources: inputSources)
        defer { environment.restore() }

        func harness(layout: KeyboardLayout) -> KeyboardMonitorHarness {
            inputSources.switchTo(layout)
            let h = KeyboardMonitorHarness(dictionary: dictionary, inputSources: inputSources)
            h.prefs.isAutoSwitchEnabled = true
            h.prefs.isInstantCorrectionEnabled = true
            h.prefs.isYoficatorEnabled = false
            h.prefs.isSmartCaseEnabled = true
            h.prefs.activeLayoutIDs = [enLayout.id, ruLayout.id]
            h.exceptions.appExceptions = []
            h.exceptions.wordExceptions = []
            h.exceptions.autoLearned = [:]
            return h
        }

        // Synthetic words of the same shape as the field ones.
        guard let privet = InstantCorrectionFixtures.keystrokes(for: "привет", reverse: ruReverse),
              let kak = InstantCorrectionFixtures.keystrokes(for: "как", reverse: ruReverse),
              let ak = InstantCorrectionFixtures.keystrokes(for: "ак", reverse: ruReverse),
              let hello = InstantCorrectionFixtures.keystrokes(for: "hello", reverse: enReverse) else {
            TestRunner.assertTrue(false, "chorded-comma fixtures must type every character")
            return
        }
        // Past `finishReplacement`'s 0.2 s post-replacement cooldown (smart case is gated by it).
        let pastCooldown: () -> Void = { Thread.sleep(forTimeInterval: 0.25) }

        // 1. kc44, Shift down +8 ms, Shift up → "," on screen; the next word is NOT capitalised.
        do {
            let h = harness(layout: ruLayout)
            h.type(privet)
            h.press(44)
            Thread.sleep(forTimeInterval: 0.008)
            h.shiftDown()
            h.shiftUp()
            TestRunner.assertEqual(h.screen, "привет,", "1: the late-Shift \".\" is repaired to \",\" on screen")
            TestRunner.assertEqual(h.invocationCount, 1, "1: exactly one replacement (the repair)")
            pastCooldown()
            h.press(49)
            h.type(kak)
            h.press(49)
            TestRunner.assertEqual(
                h.screen, "привет, как ",
                "1: smart case sees \",\" — the next word stays lowercase (was \"привет. Как \")"
            )
        }

        // 2. Shift down FIRST, then kc44 — an ordinary comma, untouched.
        do {
            let h = harness(layout: ruLayout)
            h.type(privet)
            h.shiftDown()
            Thread.sleep(forTimeInterval: 0.008)
            h.press(44, flags: .maskShift)
            h.shiftUp()
            TestRunner.assertEqual(h.screen, "привет,", "2: a normal Shift-first comma stays as typed")
            TestRunner.assertEqual(h.invocationCount, 0, "2: no replacement for a normal comma")
        }

        // 3. kc44, Space, Shift+letter — a real period then a capital: stays ".", capitalised as today.
        do {
            let h = harness(layout: ruLayout)
            h.type(privet)
            h.press(44)
            h.press(49)
            h.shiftDown()
            h.press(kak[0].keycode, flags: .maskShift)
            h.shiftUp()
            h.type(ak)
            h.press(49)
            TestRunner.assertEqual(h.screen, "привет. Как ", "3: period + Space + Shift-letter stays \".\" with the capital")
            TestRunner.assertEqual(h.invocationCount, 0, "3: nothing replaced")
        }

        // 4. kc44, Shift down, a letter while held, Shift up — "." then a capital letter.
        do {
            let h = harness(layout: ruLayout)
            h.type(privet)
            h.press(44)
            Thread.sleep(forTimeInterval: 0.008)
            h.shiftDown()
            h.press(kak[0].keycode, flags: .maskShift)
            h.shiftUp()
            TestRunner.assertEqual(h.screen, "привет.К", "4: a key typed while Shift is held cancels the repair")
            TestRunner.assertEqual(h.invocationCount, 0, "4: no replacement")
        }

        // 5. kc44, Shift down 200 ms later — outside the window.
        do {
            let h = harness(layout: ruLayout)
            h.type(privet)
            h.press(44)
            Thread.sleep(forTimeInterval: 0.2)
            h.shiftDown()
            h.shiftUp()
            TestRunner.assertEqual(h.screen, "привет.", "5: a Shift 200 ms after the key is not a chord")
            TestRunner.assertEqual(h.invocationCount, 0, "5: no replacement")
        }

        // 5b. kc44, Shift down in the window but held 450 ms — a deliberate Shift, not a slip.
        do {
            let h = harness(layout: ruLayout)
            h.type(privet)
            h.press(44)
            h.shiftDown()
            Thread.sleep(forTimeInterval: 0.45)
            h.shiftUp()
            TestRunner.assertEqual(h.screen, "привет.", "5b: a Shift held longer than the chord cap keeps the period")
            TestRunner.assertEqual(h.invocationCount, 0, "5b: no replacement")
        }

        // 6. EN layout: kc44 is "/" — a late bare Shift is just a Shift tap.
        do {
            let h = harness(layout: enLayout)
            h.type(hello)
            h.press(44)
            Thread.sleep(forTimeInterval: 0.008)
            h.shiftDown()
            h.shiftUp()
            TestRunner.assertEqual(h.screen, "hello/", "6: EN \"/\" followed by a bare Shift is untouched")
            TestRunner.assertEqual(h.invocationCount, 0, "6: no replacement")
        }

        // 7. The repaired Shift must not count as a bare tap: one more bare tap right after
        //    must not complete a Double Shift.
        do {
            let h = harness(layout: ruLayout)
            let suite = AppIdentity.bundleIdentifier + ".tests.chordComma." + UUID().uuidString
            let defaults = UserDefaults(suiteName: suite)!
            defer { TestRunner.discardDefaultsSuite(suite) }
            let wasDouble = h.prefs.isDoubleShiftEnabled
            h.prefs.isDoubleShiftEnabled = true
            defer { h.prefs.isDoubleShiftEnabled = wasDouble }
            var actions: [String] = []
            let manager = HotkeyManager(
                inputSourceManager: inputSources,
                languageDetector: LanguageDetector(
                    dictionary: dictionary, inputSourceManager: inputSources, prefsService: h.prefs
                ),
                textReplacer: TextReplacer(inputSourceManager: inputSources),
                statsService: StatisticsService(), prefsService: h.prefs,
                exceptionsService: h.exceptions, gameMode: GameModeState(defaults: defaults),
                actionScheduler: { branch, _ in actions.append(branch) }
            )
            h.monitor.hotkeyManager = manager
            h.type(privet)
            h.press(44)
            Thread.sleep(forTimeInterval: 0.008)
            h.shiftDown()
            h.shiftUp()
            TestRunner.assertEqual(h.screen, "привет,", "7: setup — the chorded comma was repaired")
            h.shiftDown()
            h.shiftUp()
            TestRunner.assertTrue(
                !actions.contains("doubleShift"),
                "7: the repaired Shift does not count as a tap — no Double Shift (got \(actions))"
            )
            h.monitor.hotkeyManager = nil
        }

        // 8. The late Shift must not kill a following L+R Shift gesture: kc44, left Shift down
        //    (+8 ms), right Shift down, release both → the split-shift toggle fires, "." stays.
        do {
            let h = harness(layout: ruLayout)
            let suite = AppIdentity.bundleIdentifier + ".tests.chordComma." + UUID().uuidString
            let defaults = UserDefaults(suiteName: suite)!
            defer { TestRunner.discardDefaultsSuite(suite) }
            let wasSplit = h.prefs.isSplitShiftEnabled
            h.prefs.isSplitShiftEnabled = true
            defer { h.prefs.isSplitShiftEnabled = wasSplit }
            var actions: [String] = []
            let manager = HotkeyManager(
                inputSourceManager: inputSources,
                languageDetector: LanguageDetector(
                    dictionary: dictionary, inputSourceManager: inputSources, prefsService: h.prefs
                ),
                textReplacer: TextReplacer(inputSourceManager: inputSources),
                statsService: StatisticsService(), prefsService: h.prefs,
                exceptionsService: h.exceptions, gameMode: GameModeState(defaults: defaults),
                actionScheduler: { branch, _ in actions.append(branch) }
            )
            h.monitor.hotkeyManager = manager
            h.type(privet)
            h.press(44)
            Thread.sleep(forTimeInterval: 0.008)
            h.shiftDown(keycode: 56)
            h.shiftDown(keycode: 60)
            h.shiftUp(keycode: 56, otherShiftStillHeld: true)
            h.shiftUp(keycode: 60)
            TestRunner.assertTrue(
                actions.contains("toggleAutoSwitch"),
                "8: the late Shift of a chorded comma does not disqualify the L+R combo (got \(actions))"
            )
            TestRunner.assertEqual(h.screen, "привет.", "8: a two-Shift gesture is not a bare tap — the \".\" stays")
            TestRunner.assertEqual(h.invocationCount, 0, "8: no replacement")
            h.monitor.hotkeyManager = nil
        }
    }
}


// MARK: - Plan 013 step C: letters typed just before macOS switched the layout
//
// Field log: with macOS per-document input sources, entering a field flips the layout 25-32 ms
// AFTER the first key. That first letter lands in the OLD layout; the external-change handler
// used to just wipe the buffer, leaving one stray letter of the wrong alphabet. A one-or-two
// letter burst that is the very last thing the tap saw is retyped in the NEW layout instead.
enum FirstBurstRetypeTests {
    static func run() {
        TestRunner.section("First-burst retype — letters typed just before an external layout change (plan 013 C)")

        let inputSources = InputSourceManager()
        guard let enLayout = inputSources.supportedLayouts.first(where: { $0.isEnglish }),
              let ruLayout = inputSources.supportedLayouts.first(where: { $0.isRussian }) else {
            TestRunner.skip("EN + RU layouts are required for the first-burst retype fixtures")
            return
        }
        let dictionary = WordDictionary()
        dictionary.waitUntilPrefixIndexReady()
        let ruReverse = InstantCorrectionFixtures.reverseMap(for: ruLayout, inputSources: inputSources)

        let environment = KeyboardMonitorTestEnvironment(inputSources: inputSources)
        defer { environment.restore() }

        /// `provider`: what the focused field's AX reader returns. Default = the fake screen with
        /// the caret at its end (a readable field showing exactly what we typed). Set on THIS
        /// harness's monitor only — every harness builds a fresh monitor whose provider starts as
        /// `{ nil }`, so nothing leaks into other suites.
        func harness(provider: ((KeyboardMonitorHarness) -> (text: String, caret: Int)?)? = nil,
                     activate: Bool = true) -> KeyboardMonitorHarness {
            inputSources.switchTo(enLayout)
            let h = KeyboardMonitorHarness(dictionary: dictionary, inputSources: inputSources)
            let read = provider ?? { ($0.screen, $0.screen.utf16.count) }
            h.monitor.focusedTextProvider = { [unowned h] in read(h) }
            h.prefs.isAutoSwitchEnabled = true
            h.prefs.isInstantCorrectionEnabled = false // isolate the layout-change path
            h.prefs.isYoficatorEnabled = false
            h.prefs.isSmartCaseEnabled = false
            h.prefs.activeLayoutIDs = [enLayout.id, ruLayout.id]
            h.exceptions.appExceptions = []
            h.exceptions.wordExceptions = []
            h.exceptions.autoLearned = [:]
            // The retype is only for the first keys after an app activation (see
            // `firstBurstActivationWindow`): every scenario starts with one.
            if activate { h.activateApp() }
            return h
        }

        // Synthetic Russian word typed on the Russian keys: its first key(s) reach the app while
        // the layout is still EN ("g" for «п»), the rest after macOS flipped it.
        guard let privet = InstantCorrectionFixtures.keystrokes(for: "привет", reverse: ruReverse),
              privet.count == 6 else {
            TestRunner.assertTrue(false, "first-burst fixture must type every character")
            return
        }

        // 1. One letter in EN, external change to RU inside the window → one replacement with
        //    the RU letter, buffer kept; the word is then judged as RU.
        do {
            let h = harness()
            h.press(privet[0])
            TestRunner.assertEqual(h.screen, "g", "1: setup — the first key landed in the old layout")
            h.externalLayoutChange(to: ruLayout)
            TestRunner.assertEqual(h.invocationCount, 1, "1: exactly one retype")
            TestRunner.assertEqual(h.screen, "п", "1: the letter is retyped in the new layout")
            h.type(Array(privet[1...]))
            TestRunner.assertEqual(h.screen, "привет", "1: typing continues in RU")
            TestRunner.assertEqual(h.invocationCount, 1, "1: nothing else was replaced")
            // The buffer survived: Double Shift sees all six letters, so no stray «п»/"g" is left.
            TestRunner.assertTrue(h.monitor.swapLastWordInBuffer(), "1: the kept buffer is a convertible word")
            TestRunner.assertEqual(
                h.screen, "ghbdtn",
                "1: the word is judged as RU typed in full — erase count covers the retyped first letter"
            )
        }
        do {
            // Boundary view of the same scenario: a correct RU word is left alone.
            let h = harness()
            h.press(privet[0])
            h.externalLayoutChange(to: ruLayout)
            h.type(Array(privet[1...]))
            h.press(49)
            TestRunner.assertEqual(h.screen, "привет ", "1b: the RU word with its space stays as typed")
            TestRunner.assertEqual(h.invocationCount, 1, "1b: boundary logic did not correct a RU word")
        }

        // 2. The change arrives 150 ms later → wiped as today.
        do {
            let h = harness()
            h.press(privet[0])
            Thread.sleep(forTimeInterval: 0.15)
            h.externalLayoutChange(to: ruLayout)
            TestRunner.assertEqual(h.invocationCount, 0, "2: a late change is not a first-burst retype")
            TestRunner.assertEqual(h.screen, "g", "2: screen untouched")
            TestRunner.assertTrue(!h.monitor.swapLastWordInBuffer(), "2: the buffer was wiped as today")
        }

        // 3. Three letters → wiped as today.
        do {
            let h = harness()
            h.type(Array(privet[0..<3]))
            h.externalLayoutChange(to: ruLayout)
            TestRunner.assertEqual(h.invocationCount, 0, "3: three letters are not a first burst")
            TestRunner.assertEqual(h.screen, "ghb", "3: screen untouched")
            TestRunner.assertTrue(!h.monitor.swapLastWordInBuffer(), "3: the buffer was wiped as today")
        }

        // 4. A flagsChanged between the letter and the change → wiped as today.
        do {
            let h = harness()
            h.press(privet[0])
            h.shiftDown()
            h.shiftUp()
            h.externalLayoutChange(to: ruLayout)
            TestRunner.assertEqual(h.invocationCount, 0, "4: a Shift event after the letter disqualifies the retype")
            TestRunner.assertTrue(!h.monitor.swapLastWordInBuffer(), "4: the buffer was wiped as today")
        }

        // 5. Duplicate notification → exactly one retype, buffer not wiped by the duplicate.
        do {
            let h = harness()
            h.press(privet[0])
            h.externalLayoutChange(to: ruLayout)
            h.externalLayoutChange(to: ruLayout)
            TestRunner.assertEqual(h.invocationCount, 1, "5: the duplicate notification does not retype again")
            TestRunner.assertEqual(h.screen, "п", "5: screen holds the single retyped letter")
            h.type(Array(privet[1...]))
            TestRunner.assertTrue(h.monitor.swapLastWordInBuffer(), "5: the duplicate did not wipe the retyped buffer")
            TestRunner.assertEqual(h.screen, "ghbdtn", "5: the word is still whole after the duplicate")
        }

        // 6. Self-initiated change → untouched as today (buffer kept, nothing retyped).
        do {
            let h = harness()
            h.press(privet[0])
            h.externalLayoutChange(to: ruLayout, selfInitiated: true)
            TestRunner.assertEqual(h.invocationCount, 0, "6: our own switch triggers no retype")
            TestRunner.assertEqual(h.screen, "g", "6: screen untouched")
            h.type(Array(privet[1...]))
            TestRunner.assertTrue(h.monitor.swapLastWordInBuffer(), "6: the buffer survived the self-initiated change")
            TestRunner.assertEqual(h.screen, "ghbdtn", "6: erase count covers the whole word as today")
        }

        // 11. Activation gate (a): the letter comes after the activation window → wiped as today.
        //     The window is shortened for this case only (production: 30 s, field 19.10).
        do {
            let h = harness()
            h.monitor.firstBurstActivationWindow = 1.0
            Thread.sleep(forTimeInterval: 1.2)
            h.press(privet[0])
            h.externalLayoutChange(to: ruLayout)
            TestRunner.assertEqual(h.invocationCount, 0, "11a: a letter long after the activation is not retyped")
            TestRunner.assertEqual(h.screen, "g", "11a: screen untouched")
            TestRunner.assertTrue(!h.monitor.swapLastWordInBuffer(), "11a: the buffer was wiped as today")
        }
        // (b): one earlier word was typed after the activation → focus may have moved mid-typing → wiped.
        do {
            guard let hello = InstantCorrectionFixtures.keystrokes(
                for: "hello", reverse: InstantCorrectionFixtures.reverseMap(for: enLayout, inputSources: inputSources)
            ) else {
                TestRunner.assertTrue(false, "11b fixture must type every character")
                return
            }
            let h = harness()
            h.type(hello)
            h.press(49)
            h.press(privet[0])
            h.externalLayoutChange(to: ruLayout)
            TestRunner.assertEqual(h.invocationCount, 0, "11b: keys typed before the letter since the activation → no retype")
            TestRunner.assertEqual(h.screen, "hello g", "11b: screen untouched")
            TestRunner.assertTrue(!h.monitor.swapLastWordInBuffer(), "11b: the buffer was wiped as today")
        }

        // 9. Ownership: the focused field is not AX-readable → no retype, wiped as today.
        do {
            let h = harness(provider: { _ in nil })
            h.press(privet[0])
            h.externalLayoutChange(to: ruLayout)
            TestRunner.assertEqual(h.invocationCount, 0, "9: an unreadable field is never retyped")
            TestRunner.assertEqual(h.screen, "g", "9: screen untouched")
            TestRunner.assertTrue(!h.monitor.swapLastWordInBuffer(), "9: the buffer was wiped as today")
        }

        // 10. Ownership: the focused field's text before the caret does not end with the letter
        //     (focus moved to another populated field) → no retype, wiped as today.
        do {
            let h = harness(provider: { _ in ("other field", 11) })
            h.press(privet[0])
            h.externalLayoutChange(to: ruLayout)
            TestRunner.assertEqual(h.invocationCount, 0, "10: another field's text is never erased")
            TestRunner.assertEqual(h.screen, "g", "10: screen untouched")
            TestRunner.assertTrue(!h.monitor.swapLastWordInBuffer(), "10: the buffer was wiped as today")
        }
        // 10b. The caret sits before the typed letter even though the text ends with it → no retype.
        do {
            let h = harness(provider: { _ in ("ab g", 1) })
            h.press(privet[0])
            h.externalLayoutChange(to: ruLayout)
            TestRunner.assertEqual(h.invocationCount, 0, "10b: only the text BEFORE the caret counts")
        }

        // 7. A key typed while the retype is in flight is queued, then analysed by the drain:
        //    the buffer ends up holding the whole word.
        do {
            let h = harness()
            h.replacer.mode = .deferred
            h.press(privet[0])
            h.externalLayoutChange(to: ruLayout)
            TestRunner.assertTrue(h.monitor.isPaused, "7: setup — the retype is in flight")
            h.press(privet[1]) // queued
            h.completePendingReplacement()
            TestRunner.assertEqual(h.screen, "пр", "7: the queued key is delivered after the retype, in the new layout")
            h.replacer.mode = .immediate(.success)
            h.type(Array(privet[2...]))
            TestRunner.assertTrue(h.monitor.swapLastWordInBuffer(), "7: the buffer holds the word")
            TestRunner.assertEqual(
                h.screen, "ghbdtn",
                "7: the replayed key was analysed — erase count covers the retyped letter and the queued one"
            )
        }

        // 8. The retype fails (layout verification) → the buffer is wiped as today, the queued key
        //    starts a fresh one.
        do {
            let h = harness()
            h.replacer.mode = .deferred
            h.press(privet[0])
            h.externalLayoutChange(to: ruLayout)
            h.press(privet[1]) // queued
            h.completePendingReplacement(with: .layoutSwitchFailed)
            TestRunner.assertEqual(h.screen, "gр", "8: nothing was retyped; the queued key still reaches the app")
            h.replacer.mode = .immediate(.success)
            TestRunner.assertTrue(h.monitor.swapLastWordInBuffer(), "8: the queued key alone is in the buffer")
            TestRunner.assertEqual(
                h.screen, "gh",
                "8: the failed retype wiped the first letter; only the queued key was converted"
            )
        }
    }
}


enum AvalancheGuardWiringTests {
    static func run() {
        TestRunner.section("KeyboardMonitor — avalanche guard is wired into the real correction path")

        let inputSources = InputSourceManager()
        guard let enLayout = inputSources.supportedLayouts.first(where: { $0.isEnglish }),
              let ruLayout = inputSources.supportedLayouts.first(where: { $0.isRussian }) else {
            TestRunner.skip("EN + RU layouts required for the avalanche guard wiring test")
            return
        }
        let dictionary = WordDictionary()
        dictionary.waitUntilPrefixIndexReady()
        let enReverse = InstantCorrectionFixtures.reverseMap(for: enLayout, inputSources: inputSources)

        let h = KeyboardMonitorHarness(dictionary: dictionary, inputSources: inputSources)
        h.prefs.isAutoSwitchEnabled = true
        h.prefs.isInstantCorrectionEnabled = true
        h.prefs.activeLayoutIDs = [enLayout.id, ruLayout.id]
        inputSources.switchTo(enLayout)

        TestRunner.assertEqual(
            h.monitor.avalancheGuard.consecutiveWithoutPhysicalInput, 0, "guard starts clean"
        )

        guard let strokes = InstantCorrectionFixtures.keystrokes(for: "ghbdtn", reverse: enReverse) else {
            TestRunner.assertTrue(false, "'ghbdtn': EN fixture can type every character")
            return
        }

        var fired = false
        for stroke in strokes {
            h.press(stroke.keycode, flags: stroke.flags)
            if h.replacer.invocationCount >= 1 { fired = true; break }
        }
        TestRunner.assertTrue(fired, "sanity: instant correction actually fired somewhere in the word")
        TestRunner.assertEqual(
            h.monitor.avalancheGuard.consecutiveWithoutPhysicalInput, 1,
            "firing a correction records exactly one avalanche-guard hit (checked immediately after it fires,"
                + " before any later keystroke can reset it)"
        )

        // A genuine next physical letter is proof of life — normal typing
        // never trips the breaker.
        if let aKey = enReverse["a"] { h.press(aKey) }
        TestRunner.assertEqual(
            h.monitor.avalancheGuard.consecutiveWithoutPhysicalInput, 0,
            "a real physical keystroke after the correction resets the avalanche guard"
        )
    }
}


enum HotPathStructuralGuardTests {
    static func run() {
        TestRunner.section(
            "Hot path structural guard — handleEvent for an ordinary letter never runs AX/replacement work"
        )

        let inputSources = InputSourceManager()
        guard let enLayout = inputSources.supportedLayouts.first(where: { $0.isEnglish }) else {
            TestRunner.skip("EN layout required for the hot-path structural guard")
            return
        }
        let dictionary = WordDictionary()
        dictionary.waitUntilPrefixIndexReady()

        // A fake gated on a semaphore, exactly like `SecureInputAXTierTests`
        // below — if this were ever reached SYNCHRONOUSLY from the hot path,
        // `h.press` itself would block on it (bounded to 2s, never a true
        // hang, but the elapsed-time assertion fails unmistakably). A plain
        // "call counter checked right after" would be a race, not a proof:
        // `.async` dispatches to a REAL OS thread that can run concurrently
        // and finish before the calling thread even reaches the assertion.
        let axGate = DispatchSemaphore(value: 0)
        let spySecureDetector = SecureInputDetector(
            secureCheck: { false },
            axProbe: {
                _ = axGate.wait(timeout: .now() + 2.0)
                return false
            }
        )

        let h = KeyboardMonitorHarness(
            dictionary: dictionary, inputSources: inputSources, secureInputDetector: spySecureDetector
        )
        h.prefs.isAutoSwitchEnabled = true
        h.prefs.isInstantCorrectionEnabled = true
        inputSources.switchTo(enLayout)

        // A single, ordinary, correctly-typed letter — the overwhelmingly
        // common case: every keystroke of normal typing before a word gets
        // anywhere near a correction decision.
        let start = CFAbsoluteTimeGetCurrent()
        h.press(0) // "a"
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        axGate.signal() // release the background probe so it doesn't leak into later tests

        TestRunner.assertTrue(
            elapsed < 0.05,
            "the secure-input AX probe is never invoked synchronously from the hot path"
                + " (took \(Int(elapsed * 1000))ms; would be ~2000ms if blocked on the gated fake)"
        )
        TestRunner.assertEqual(
            h.replacer.invocationCount, 0,
            "an ordinary letter never starts a text-replacement transaction"
                + " (AX writes / clipboard / sound only ever run from inside a replacement's completion)"
        )
    }
}


enum TapTimeoutCounterTests {
    static func run() {
        TestRunner.section("KeyboardMonitor — tapDisabledByTimeout increments an observable counter")
        let inputSources = InputSourceManager()
        let dictionary = WordDictionary()
        dictionary.waitUntilPrefixIndexReady()
        let h = KeyboardMonitorHarness(dictionary: dictionary, inputSources: inputSources)

        TestRunner.assertEqual(h.monitor.tapTimeoutDisableCount, 0, "counter starts at 0")
        h.monitor.handleTapDisabled(.tapDisabledByTimeout)
        TestRunner.assertEqual(h.monitor.tapTimeoutDisableCount, 1, "one timeout-disable event increments the counter")
        h.monitor.handleTapDisabled(.tapDisabledByTimeout)
        TestRunner.assertEqual(h.monitor.tapTimeoutDisableCount, 2, "counter accumulates across repeated events")
    }
}


enum CallbackDurationThresholdTests {
    static func run() {
        TestRunner.section("KeyboardMonitor.shouldWarnSlowCallback — pure threshold")
        TestRunner.assertTrue(
            !KeyboardMonitor.shouldWarnSlowCallback(0.005, threshold: 0.015),
            "a 5ms callback is well under the 15ms budget"
        )
        TestRunner.assertTrue(
            KeyboardMonitor.shouldWarnSlowCallback(0.020, threshold: 0.015),
            "a 20ms callback exceeds the 15ms budget and should log a warning"
        )
        TestRunner.assertTrue(
            !KeyboardMonitor.shouldWarnSlowCallback(0.015, threshold: 0.015),
            "exactly at the threshold does not warn (strictly greater-than)"
        )
    }
}


enum TapAgeInterpretationTests {
    static func run() {
        TestRunner.section("KeyboardMonitor.chooseTimestampInterpretation — pure decision (Plan 006 Step 5)")
        TestRunner.assertEqual(
            KeyboardMonitor.chooseTimestampInterpretation(
                probesA: [0.5, 1, 2, 3, 4], probesB: [50_000, 60_000, 70_000, 80_000, 90_000]
            ),
            .a,
            "all 5 A-probes plausible (0…1000ms) → A, even though B is implausible"
        )
        TestRunner.assertEqual(
            KeyboardMonitor.chooseTimestampInterpretation(
                probesA: [50_000, 60_000, 70_000, 80_000, 90_000], probesB: [0.5, 1, 2, 3, 4]
            ),
            .b,
            "A implausible, all 5 B-probes plausible → B"
        )
        TestRunner.assertEqual(
            KeyboardMonitor.chooseTimestampInterpretation(
                probesA: [50_000, 60_000, 70_000, 80_000, 90_000],
                probesB: [50_000, 60_000, 70_000, 80_000, 90_000]
            ),
            .none,
            "neither interpretation is plausible on all 5 probes → none, check disabled"
        )
        TestRunner.assertEqual(
            KeyboardMonitor.chooseTimestampInterpretation(
                probesA: [0.5, 1, 2, 3, 90_000], probesB: [0.5, 1, 2, 3, 4]
            ),
            .b,
            "one A-probe out of range fails A entirely, even with 4 of 5 plausible — B wins on merit"
        )
        TestRunner.assertEqual(
            KeyboardMonitor.chooseTimestampInterpretation(probesA: [], probesB: []),
            .none,
            "no probes yet is never plausible"
        )
        TestRunner.assertEqual(
            KeyboardMonitor.chooseTimestampInterpretation(probesA: [0, 1, 2, 3, 1000], probesB: [50_000]),
            .a,
            "0 and 1000ms are inclusive boundaries of the plausible window"
        )
    }
}

/// Source-contract guard (`#filePath`, same precedent as the other structural
/// guards): the delivery-age probe in `eventTapCallback` fires for PHYSICAL
/// keyDowns only. `.ours` / `.replayedUser` events keep their original
/// `CGEvent.timestamp`, so probing them would measure our own queue.
enum TapAgeProbeRouteGuardTests {
    static func run() {
        TestRunner.section("eventTapCallback — delivery-age probe only for physical keys")
        guard let text = SourceContract.requireKeyboardMonitorSources("eventTapCallback age-probe guard") else { return }
        let needle = "noteTapDeliveryAge(eventTimestamp:"
        let lines = text.components(separatedBy: "\n")
        let callIdx = lines.indices.filter {
            lines[$0].contains(needle) && !lines[$0].contains("func noteTapDeliveryAge")
        }
        TestRunner.assertEqual(callIdx.count, 1, "exactly one call site of noteTapDeliveryAge(eventTimestamp:)")
        guard let call = callIdx.first else { return }
        // The `if` guarding the call is the nearest preceding `if` line.
        let guardLine = lines[..<call].last { $0.trimmingCharacters(in: .whitespaces).hasPrefix("if ") }
        TestRunner.assertTrue(
            guardLine?.contains("route == .physical") ?? false,
            "the `if` guarding the probe call requires route == .physical"
        )
        TestRunner.assertTrue(
            guardLine?.contains("type == .keyDown") ?? false,
            "the `if` guarding the probe call still requires type == .keyDown"
        )
    }
}


// MARK: - Plan 004b: the island ring holds one slot per word, true to the screen
//
// Synthetic words only. "Context" words are Russian typed on the RU layout; the "foreign" word is
// the English "hello"/"world" typed on the RU layout (screen text «руддщ»/«цщкдв»).
enum IslandRingIntegrationTests {
    static func run() {
        TestRunner.section("Island ring — one slot per word, captured context, queue gates (plan 004b)")

        let inputSources = InputSourceManager()
        guard let enLayout = inputSources.supportedLayouts.first(where: { $0.isEnglish }),
              let ruLayout = inputSources.supportedLayouts.first(where: { $0.isRussian }) else {
            TestRunner.skip("EN + RU layouts are required for the island-ring integration suite")
            return
        }
        let dictionary = WordDictionary()
        dictionary.waitUntilPrefixIndexReady()
        let enReverse = InstantCorrectionFixtures.reverseMap(for: enLayout, inputSources: inputSources)
        let ruReverse = InstantCorrectionFixtures.reverseMap(for: ruLayout, inputSources: inputSources)
        let environment = KeyboardMonitorTestEnvironment(inputSources: inputSources)
        defer { environment.restore() }

        guard let privet = InstantCorrectionFixtures.keystrokes(for: "привет", reverse: ruReverse),
              let druzya = InstantCorrectionFixtures.keystrokes(for: "друзья", reverse: ruReverse),
              let hello = InstantCorrectionFixtures.keystrokes(for: "hello", reverse: enReverse),
              let world = InstantCorrectionFixtures.keystrokes(for: "world", reverse: enReverse) else {
            TestRunner.assertTrue(false, "island-ring fixtures must type every character")
            return
        }
        let space: UInt16 = 49

        func harness(instant: Bool) -> KeyboardMonitorHarness {
            let h = KeyboardMonitorHarness(dictionary: dictionary, inputSources: inputSources)
            h.prefs.isAutoSwitchEnabled = true
            h.prefs.isInstantCorrectionEnabled = instant
            h.prefs.isYoficatorEnabled = false
            h.prefs.isSmartCaseEnabled = false
            h.prefs.activeLayoutIDs = [enLayout.id, ruLayout.id]
            h.exceptions.appExceptions = []
            h.exceptions.wordExceptions = []
            h.exceptions.autoLearned = [:]
            return h
        }
        func describe(_ slots: [LanguageDetector.ContextSlot]) -> String {
            slots.map { "\($0.lang)\($0.corrected ? "*" : "")" }.joined(separator: ",")
        }
        /// Two clean Russian context words, typed on the RU layout, each closed by Space.
        func typeRuContext(_ h: KeyboardMonitorHarness) {
            h.type(privet); h.press(space)
            h.type(druzya); h.press(space)
        }
        func currentLang() -> String { inputSources.currentLayout?.languageCode ?? "?" }

        // (a) DS converts a word still in the buffer → the ring records where it landed.
        inputSources.switchTo(ruLayout)
        do {
            let h = harness(instant: false)
            h.type(privet)
            let before = h.detector.contextSlots
            TestRunner.assertTrue(h.monitor.swapLastWordInBuffer(), "(a) setup: Double Shift converts the buffered word")
            let after = h.detector.contextSlots
            TestRunner.assertEqual(after.count, before.count + 1, "(a) the ring grew by exactly one slot (\(describe(before)) → \(describe(after)))")
            TestRunner.assertTrue(
                after.last?.lang == "en" && after.last?.corrected == true,
                "(a) the last slot is (en, corrected) — the word landed in en via a correction (got \(describe(after)))"
            )
        }

        // (b) DS on a finished word replaces ITS slot, it does not add a second one.
        inputSources.switchTo(ruLayout)
        do {
            let h = harness(instant: false)
            h.type(privet); h.press(space)
            let before = h.detector.contextSlots
            TestRunner.assertEqual(before.count, 1, "(b) setup: the boundary pushed exactly one slot")
            TestRunner.assertTrue(h.monitor.swapLastWordInBuffer(), "(b) setup: Double Shift via history converts the word")
            let after = h.detector.contextSlots
            TestRunner.assertEqual(after.count, before.count, "(b) ring length unchanged (\(describe(before)) → \(describe(after)))")
            TestRunner.assertTrue(
                after.last?.lang == "en" && after.last?.corrected == true,
                "(b) the replaced slot is (en, corrected) (got \(describe(after)))"
            )
        }

        // (c) A vetoed boundary correction leaves the word as typed → its slot is (own, clean).
        inputSources.switchTo(ruLayout)
        do {
            let h = harness(instant: false)
            h.exceptions.wordExceptions = ["hello"]
            h.type(hello); h.press(space)
            TestRunner.assertEqual(h.invocationCount, 0, "(c) setup: the exception vetoed the correction (no replacement)")
            TestRunner.assertEqual(h.detector.contextSlots.count, 1, "(c) setup: one slot for the word")
            TestRunner.assertTrue(
                h.detector.contextSlots.last?.lang == "ru" && h.detector.contextSlots.last?.corrected == false,
                "(c) the vetoed word's slot is (ru, clean) — it stayed in ru (got \(describe(h.detector.contextSlots)))"
            )
        }

        // (d) Island after a Double Shift via history: two clean ru words, then a foreign word
        // left as typed (vetoed), then DS on it → the layout goes back to ru.
        inputSources.switchTo(ruLayout)
        do {
            let h = harness(instant: false)
            h.exceptions.wordExceptions = ["hello"]
            typeRuContext(h)
            h.type(hello); h.press(space)
            TestRunner.assertEqual(h.invocationCount, 0, "(d) setup: the foreign word was left as typed")
            TestRunner.assertTrue(h.monitor.swapLastWordInBuffer(), "(d) setup: Double Shift via history converts it")
            TestRunner.assertEqual(currentLang(), "ru", "(d) two clean ru words before the DS-converted foreign word → layout restored to ru")
        }

        // (e) Run guard: a second DS-converted foreign word right after a first one → no restore.
        inputSources.switchTo(ruLayout)
        do {
            let h = harness(instant: false)
            typeRuContext(h)
            h.type(hello)
            TestRunner.assertTrue(h.monitor.swapLastWordInBuffer(), "(e) setup: first foreign word converted by Double Shift")
            h.press(space) // the first prose boundary since → deferred island decision
            let afterFirst = currentLang()
            inputSources.switchTo(ruLayout)
            h.type(world)
            TestRunner.assertTrue(h.monitor.swapLastWordInBuffer(), "(e) setup: second foreign word converted by Double Shift")
            h.press(space)
            // Record-only observation in the report: (e) may pass or fail before the fix.
            TestRunner.assertEqual(currentLang(), "en", "(e) no restore after the SECOND converted word (first restore gave \(afterFirst))")
        }

        // (f) Queued keyDown during a DS-via-history replacement → no restore at completion.
        // Three clean ru words; DS converts the third from history while a key is queued.
        inputSources.switchTo(ruLayout)
        do {
            let h = harness(instant: false)
            typeRuContext(h)
            h.type(privet); h.press(space)
            h.replacer.mode = .deferred
            TestRunner.assertTrue(h.monitor.swapLastWordInBuffer(), "(f) setup: Double Shift via history started")
            TestRunner.assertTrue(h.monitor.isPaused, "(f) setup: the replacement is in flight")
            h.press(hello[0].keycode) // a keyDown reaches the tap mid-replacement → queued
            h.completePendingReplacement()
            TestRunner.assertEqual(currentLang(), "en", "(f) the island restore is skipped while a keyDown is queued (queueNonEmpty path=ds)")
        }

        // (f2) Same gate with the veto-shaped context of (d).
        inputSources.switchTo(ruLayout)
        do {
            let h = harness(instant: false)
            h.exceptions.wordExceptions = ["hello"]
            typeRuContext(h)
            h.type(hello); h.press(space)
            h.replacer.mode = .deferred
            TestRunner.assertTrue(h.monitor.swapLastWordInBuffer(), "(f2) setup: Double Shift via history started")
            h.press(world[0].keycode)
            h.completePendingReplacement()
            TestRunner.assertEqual(currentLang(), "en", "(f2) queued keyDown → no restore at completion")
        }

        // (g) A1: instant-corrected foreign words are ring slots too — the second one in a row
        // is a run, not an island. Mirror direction (instant fires for ru words typed on EN):
        // two clean en words, then ru words typed on the EN layout.
        inputSources.switchTo(enLayout)
        do {
            let h = harness(instant: true)
            h.type(hello); h.press(space)
            h.type(world); h.press(space)
            h.type(privet)
            TestRunner.assertEqual(h.invocationCount, 1, "(g) setup: the first foreign word instant-corrected")
            h.press(space)
            TestRunner.assertEqual(currentLang(), "en", "(g) first instant-corrected foreign word between two clean en words → restored to en")
            inputSources.switchTo(enLayout)
            Thread.sleep(forTimeInterval: 0.25) // past finishReplacement's 0.2 s post-replacement cooldown
            h.type(privet)
            TestRunner.assertEqual(h.invocationCount, 2, "(g) setup: the second foreign word instant-corrected")
            h.press(space)
            TestRunner.assertEqual(currentLang(), "ru", "(g) the SECOND instant-corrected word in a row → no restore (secondInRun)")
        }

        // (j) One slot per word on the instant path: a Backspace inside the instant-corrected word
        // resets the gate, so its boundary runs `detect` — that must not add a SECOND slot.
        // One context word only: the ring is capped at 3, so +1 vs +2 must stay distinguishable.
        inputSources.switchTo(enLayout)
        do {
            let h = harness(instant: true)
            h.type(hello); h.press(space)
            let before = h.detector.contextSlots.count
            h.type(privet)
            TestRunner.assertEqual(h.invocationCount, 1, "(j) setup: the foreign word instant-corrected")
            h.press(51) // Backspace inside the word
            h.press(privet[privet.count - 1].keycode) // retype that key
            h.press(space)
            let after = h.detector.contextSlots
            TestRunner.assertEqual(after.count, before + 1, "(j) the word added exactly ONE slot (\(before) → \(after.count): \(describe(after)))")
        }

        // (k) Double Shift via buffer on an instant-corrected word (reverting it) before Space:
        // one slot for the word, and it is where the gesture landed it.
        inputSources.switchTo(enLayout)
        do {
            let h = harness(instant: true)
            h.type(hello); h.press(space)
            let before = h.detector.contextSlots.count
            h.type(privet)
            TestRunner.assertEqual(h.invocationCount, 1, "(k) setup: the foreign word instant-corrected")
            TestRunner.assertTrue(h.monitor.swapLastWordInBuffer(), "(k) setup: Double Shift via buffer reverts it")
            h.press(space)
            let after = h.detector.contextSlots
            TestRunner.assertEqual(after.count, before + 1, "(k) the word added exactly ONE slot (\(before) → \(after.count): \(describe(after)))")
            TestRunner.assertTrue(
                after.last?.lang == "en" && after.last?.corrected == true,
                "(k) that slot is (DS target en, corrected) (got \(describe(after)))"
            )
        }

        // (h) A2: a boundary replacement that fails leaves the word as typed → (own, clean).
        inputSources.switchTo(ruLayout)
        do {
            let h = harness(instant: false)
            h.replacer.mode = .immediate(.layoutSwitchFailed)
            h.type(hello); h.press(space)
            TestRunner.assertEqual(h.invocationCount, 1, "(h) setup: the boundary correction was attempted")
            TestRunner.assertTrue(
                h.detector.contextSlots.last?.lang == "ru" && h.detector.contextSlots.last?.corrected == false,
                "(h) a failed correction's slot is (ru, clean) (got \(describe(h.detector.contextSlots)))"
            )
        }

        // (i) A5: only a keyUp queued during the boundary replacement → the island restores at once.
        inputSources.switchTo(ruLayout)
        do {
            let h = harness(instant: false)
            typeRuContext(h)
            h.replacer.mode = .deferred
            h.type(hello); h.press(space)
            TestRunner.assertTrue(h.monitor.isPaused, "(i) setup: the boundary correction is in flight")
            h.release(hello[4].keycode) // the letter's keyUp lands mid-replacement → queued, no keyDown
            h.completePendingReplacement()
            TestRunner.assertEqual(currentLang(), "ru", "(i) a queued keyUp alone does not defer the island — restored at once (path=boundary)")
        }
    }
}

// MARK: - Plan 005: typing-model fixes (smart case resets, Double Shift toggle-back, own layout switch)
enum ModelAndLearningFixesTests {
    private final class SecureFlag { var on = false }

    static func run() {
        TestRunner.section("Plan 005: smart case resets, Double Shift toggle-back, own layout switch")

        let inputSources = InputSourceManager()
        guard let enLayout = inputSources.supportedLayouts.first(where: { $0.isEnglish }),
              let ruLayout = inputSources.supportedLayouts.first(where: { $0.isRussian }) else {
            TestRunner.skip("EN + RU layouts are required for the plan 005 suite")
            return
        }
        let dictionary = WordDictionary()
        dictionary.waitUntilPrefixIndexReady()
        let enReverse = InstantCorrectionFixtures.reverseMap(for: enLayout, inputSources: inputSources)
        let ruReverse = InstantCorrectionFixtures.reverseMap(for: ruLayout, inputSources: inputSources)
        let environment = KeyboardMonitorTestEnvironment(inputSources: inputSources)
        defer { environment.restore() }

        guard let privet = InstantCorrectionFixtures.keystrokes(for: "привет", reverse: ruReverse),
              let mir = InstantCorrectionFixtures.keystrokes(for: "мир", reverse: ruReverse),
              let hello = InstantCorrectionFixtures.keystrokes(for: "hello", reverse: enReverse),
              let world = InstantCorrectionFixtures.keystrokes(for: "world", reverse: enReverse),
              let cd = InstantCorrectionFixtures.keystrokes(for: "cd", reverse: enReverse),
              let ls = InstantCorrectionFixtures.keystrokes(for: "ls", reverse: enReverse),
              let ghbdtn = InstantCorrectionFixtures.keystrokes(for: "ghbdtn", reverse: enReverse) else {
            TestRunner.assertTrue(false, "plan 005 fixtures must type every character")
            return
        }
        let space: UInt16 = 49
        let esc: UInt16 = 53
        let leftArrow: UInt16 = 123
        let periodEN: UInt16 = 47 // "." on QWERTY, "ю" on ЙЦУКЕН
        let periodRU: UInt16 = 44 // "." on ЙЦУКЕН
        // Smart case is gated by `finishReplacement`'s 0.2 s cooldown after any replacement.
        let pastCooldown: () -> Void = { Thread.sleep(forTimeInterval: 0.25) }

        func harness(secure: SecureFlag? = nil, autoSwitch: Bool = true, instant: Bool = false) -> KeyboardMonitorHarness {
            let detector = SecureInputDetector(secureCheck: { secure?.on ?? false }, axProbe: { false })
            let h = KeyboardMonitorHarness(dictionary: dictionary, inputSources: inputSources, secureInputDetector: detector)
            h.prefs.isAutoSwitchEnabled = autoSwitch
            h.prefs.isInstantCorrectionEnabled = instant
            h.prefs.isYoficatorEnabled = false
            h.prefs.isSmartCaseEnabled = true
            h.prefs.activeLayoutIDs = [enLayout.id, ruLayout.id]
            h.exceptions.appExceptions = []
            h.exceptions.wordExceptions = []
            h.exceptions.autoLearned = [:]
            return h
        }

        // Step 1 control: «привет.» + gap arms smart case (without it the tests below prove nothing).
        inputSources.switchTo(ruLayout)
        do {
            let h = harness()
            h.type(privet); h.press(periodRU); h.press(space)
            h.type(mir); h.press(space)
            TestRunner.assertEqual(h.screen, "привет. Мир ", "1-control: the period + gap capitalizes the next word")
        }

        // 1a. A caret move (arrow key) between the gap and the next word disarms smart case.
        inputSources.switchTo(ruLayout)
        do {
            let h = harness()
            h.type(privet); h.press(periodRU); h.press(space)
            h.press(leftArrow)
            h.type(mir); h.press(space)
            // The simulated arrow key renders a private-use glyph, so judge case, not the exact string.
            TestRunner.assertTrue(
                h.screen.hasSuffix("мир ") && !h.screen.contains("Мир"),
                "1a: arrow key disarms smart case — «мир» stays lowercase (got \"\(h.screen)\")"
            )
        }

        // 1b. Secure input between the gap and the next word disarms it too.
        inputSources.switchTo(ruLayout)
        do {
            let secure = SecureFlag()
            let h = harness(secure: secure)
            h.type(privet); h.press(periodRU); h.press(space)
            secure.on = true
            h.press(space) // a key typed in a secure field: the monitor only resets
            secure.on = false
            h.type(mir); h.press(space)
            TestRunner.assertTrue(h.screen.lowercased().hasSuffix("мир "), "1b: sanity — the word was typed (got \"\(h.screen)\")")
            TestRunner.assertTrue(!h.screen.contains("Мир"), "1b: secure input disarms smart case (got \"\(h.screen)\")")
        }

        // 1c. Esc after the period types nothing — it is not a gap.
        inputSources.switchTo(ruLayout)
        do {
            let h = harness()
            h.type(privet); h.press(periodRU)
            h.press(esc)
            h.type(mir); h.press(space)
            TestRunner.assertTrue(!h.screen.contains("Мир"), "1c: Esc is not a gap — «мир» stays lowercase (got \"\(h.screen)\")")
        }

        // 1d. English layout, ordinary app: an unshifted "." (kc47) + Space arms smart case.
        inputSources.switchTo(enLayout)
        do {
            let h = harness()
            h.type(hello); h.press(periodEN); h.press(space)
            h.type(world); h.press(space)
            TestRunner.assertEqual(h.screen, "hello. World ", "1d: EN \".\" + Space capitalizes the next word")
        }

        // 1e. English layout in a terminal: «cd ..» must not arm it.
        inputSources.switchTo(enLayout)
        do {
            let h = harness()
            h.monitor.setActiveAppBundleIDForTesting("com.apple.Terminal")
            h.type(cd); h.press(space)
            h.press(periodEN); h.press(periodEN); h.press(space)
            h.type(ls); h.press(space)
            h.monitor.setActiveAppBundleIDForTesting(nil)
            TestRunner.assertEqual(h.screen, "cd .. ls ", "1e: terminal \"..\" does not capitalize «ls»")
        }

        // 1f. English: a SHIFTED kc47 is "Ю"/">" — not a period, no arming.
        inputSources.switchTo(enLayout)
        do {
            let h = harness()
            h.type(hello); h.press(periodEN, flags: .maskShift); h.press(space)
            h.type(world); h.press(space)
            TestRunner.assertTrue(!h.screen.contains("World"), "1f: Shift+kc47 is not a period (got \"\(h.screen)\")")
        }

        // Step 2: Double Shift → Space → Double Shift toggles back.
        inputSources.switchTo(enLayout)
        do {
            let h = harness(autoSwitch: false)
            h.type(ghbdtn)
            TestRunner.assertTrue(h.monitor.swapLastWordInBuffer(), "2: first Double Shift converts the buffered word")
            TestRunner.assertEqual(h.screen, "привет", "2: setup — converted to «привет»")
            h.press(space)
            TestRunner.assertTrue(h.monitor.swapLastWordInBuffer(), "2: second Double Shift (after the Space) finds the history")
            TestRunner.assertEqual(h.screen, "ghbdtn ", "2: toggled back, the Space kept")
        }
        // 2b. Anything else typed after the Space still clears the history.
        inputSources.switchTo(enLayout)
        do {
            let h = harness(autoSwitch: false)
            h.type(ghbdtn)
            _ = h.monitor.swapLastWordInBuffer()
            h.press(space)
            h.press(space)
            TestRunner.assertTrue(!h.monitor.swapLastWordInBuffer(), "2b: a second Space clears the history as before")
        }

        // Step 3: the app's own Single Shift / CapsLock switch is a USER switch.
        do {
            if let text = SourceContract.require("Core/HotkeyManager.swift", "own-Shift switch guard") {
                let single = SourceContract.body(ofFunction: "private func handleSingleShift()", in: text)
                let success = SourceContract.body(ofFunction: "private func recordDoubleShiftSuccess(", in: text)
                TestRunner.assertTrue(
                    single?.contains("switchToAndVerify(target, selfInitiated: false)") == true,
                    "3: handleSingleShift's switch is not self-initiated (the half-typed word is wiped)"
                )
                TestRunner.assertTrue(
                    success != nil && success?.contains("selfInitiated: false") == false,
                    "3: the Double Shift success switch stays self-initiated"
                )
            }
            TestRunner.assertEqual(
                InputSourceManager.classifyChange(previousLayoutID: "a", newLayoutID: "b", pendingSelfSwitchID: nil),
                .changed(selfInitiated: false),
                "3: with no pending self-switch id the change is classified external"
            )
        }
        // 3b. Monitor side: Shift event + external change right after one letter → wiped, never retyped.
        inputSources.switchTo(enLayout)
        do {
            let h = harness()
            h.activateApp() // inside the first-burst window — a retype WOULD be eligible without the Shift event
            h.press(privet[0])
            h.shiftDown(); h.shiftUp()
            h.externalLayoutChange(to: ruLayout)
            TestRunner.assertEqual(h.invocationCount, 0, "3b: the own Shift switch never retypes the first burst")
            TestRunner.assertTrue(!h.monitor.swapLastWordInBuffer(), "3b: the stale half-typed word was wiped")
        }

        // Step 4: delete-and-retype teaches an exception for an INSTANT correction.
        // The word is typed on the EN layout, instant-corrects mid-word, then the user deletes the
        // corrected word + its space and retypes the same original keys on the EN layout.
        inputSources.switchTo(enLayout)
        do {
            let h = harness(instant: true)
            h.prefs.isSmartCaseEnabled = false
            h.type(privet); h.press(space)
            TestRunner.assertEqual(h.screen, "привет ", "4: setup — the word was instant-corrected")
            TestRunner.assertEqual(h.invocationCount, 1, "4: setup — exactly one replacement")
            for _ in 0..<7 { h.press(51) } // «привет» + the space
            h.replacer.deleteBackward(h.screen.count) // the simulated app does not model Backspace itself
            inputSources.switchTo(enLayout) // the user switches back to retype the original
            pastCooldown()
            h.type(privet); h.press(space)
            TestRunner.assertTrue(h.exceptions.isAutoLearned("ghbdtn"), "4: the retype taught the exception, keyed by the whole original word")
            TestRunner.assertEqual(h.screen, "ghbdtn ", "4: the retyped original stays (not instant-corrected again)")
            TestRunner.assertEqual(h.invocationCount, 1, "4: no second replacement during the retype")
        }
        // 4b. A DIFFERENT word typed after the deletion teaches nothing.
        inputSources.switchTo(enLayout)
        do {
            let h = harness(instant: true)
            h.prefs.isSmartCaseEnabled = false
            h.type(privet); h.press(space)
            for _ in 0..<7 { h.press(51) }
            h.replacer.deleteBackward(h.screen.count)
            inputSources.switchTo(enLayout)
            pastCooldown()
            h.type(Array(ghbdtn.dropLast(2))); h.press(space) // "ghbd" ≠ the original
            TestRunner.assertTrue(!h.exceptions.isAutoLearned("ghbdtn"), "4b: a different word is not a confirmed retype")
        }
    }
}

// MARK: - Plan 007: the context-reset policy (pure table)

enum ContextResetPolicyTests {
    private typealias Bit = ContextResetScope

    /// Every reason x every bit, pinned explicitly (plan 007 matrix) — NOT derived from the
    /// implementation. A new reason or bit must add its row/column here.
    static func run() {
        TestRunner.section("Plan 007: ContextResetPolicy — what each context-ending event clears")

        let allBits: [(name: String, bit: Bit)] = [
            ("wordModel", .wordModel), ("runAndLead", .runAndLead), ("history", .history),
            ("autoLearn", .autoLearn), ("undoRecord", .undoRecord), ("instantGate", .instantGate),
            ("sentence", .sentence), ("detectorContext", .detectorContext),
            ("feedback", .feedback), ("island", .island),
        ]
        // Expected sets, written out per reason from the plan's matrix.
        let table: [(label: String, reason: ContextResetReason, expected: Set<String>)] = [
            ("externalLayoutChange", .externalLayoutChange,
             ["wordModel", "runAndLead", "history", "instantGate", "sentence", "detectorContext",
              "feedback", "island"]),
            ("secureInput", .secureInput,
             ["wordModel", "runAndLead", "history", "autoLearn", "undoRecord", "sentence",
              "detectorContext", "feedback", "island"]),
            ("stale", .stale(seconds: 12),
             ["wordModel", "runAndLead", "feedback", "island"]),
            ("backspace", .backspace,
             ["runAndLead", "history", "undoRecord", "instantGate", "feedback", "island"]),
            ("navigationKey", .navigationKey(123),
             ["wordModel", "runAndLead", "history", "autoLearn", "undoRecord", "sentence",
              "detectorContext", "feedback", "island"]),
            ("editingInvalidated", .editingInvalidated("mouse-click"),
             ["wordModel", "runAndLead", "history", "autoLearn", "undoRecord", "instantGate",
              "sentence", "detectorContext", "feedback", "island"]),
            ("undo", .undo,
             ["detectorContext", "feedback", "island"]),
        ]
        for row in table {
            let scope = ContextResetPolicy.scope(for: row.reason)
            for (name, bit) in allBits {
                TestRunner.assertEqual(
                    scope.contains(bit), row.expected.contains(name),
                    "scope(\(row.label)).\(name) = \(row.expected.contains(name))"
                )
            }
        }
        // The stale seconds / key code / invalidate reason never change the scope.
        TestRunner.assertEqual(
            ContextResetPolicy.scope(for: .stale(seconds: 11)), ContextResetPolicy.scope(for: .stale(seconds: 999)),
            "scope(stale) does not depend on the seconds"
        )
        TestRunner.assertEqual(
            ContextResetPolicy.scope(for: .navigationKey(123)), ContextResetPolicy.scope(for: .navigationKey(126)),
            "scope(navigationKey) does not depend on the key code"
        )
        TestRunner.assertEqual(
            ContextResetPolicy.scope(for: .editingInvalidated("app-activated")),
            ContextResetPolicy.scope(for: .editingInvalidated("modifier-shortcut")),
            "scope(editingInvalidated) does not depend on the reason text"
        )

        // Field-log format: labels are byte-identical to the pre-007 `logContextWipe` strings.
        TestRunner.assertEqual(ContextResetReason.externalLayoutChange.logLabel, "layout-changed-externally", "label: external layout")
        TestRunner.assertEqual(ContextResetReason.stale(seconds: 12).logLabel, "stale-12s", "label: stale")
        TestRunner.assertEqual(ContextResetReason.backspace.logLabel, "backspace", "label: backspace")
        TestRunner.assertEqual(ContextResetReason.navigationKey(123).logLabel, "navigation-key-123", "label: navigation key")
        TestRunner.assertEqual(ContextResetReason.editingInvalidated("paste-no-format").logLabel, "paste-no-format", "label: invalidate reason passes through")
        TestRunner.assertEqual(ContextResetReason.secureInput.logLabel, "secure-input", "label: secure input")
        TestRunner.assertEqual(ContextResetReason.undo.logLabel, "undo", "label: undo")

        // Which events log a wipe line (secure/undo log none; backspace keeps its own narrower condition).
        let logs: [(String, ContextResetReason, Bool)] = [
            ("externalLayoutChange", .externalLayoutChange, true),
            ("secureInput", .secureInput, false),
            ("stale", .stale(seconds: 12), true),
            ("backspace", .backspace, false),
            ("navigationKey", .navigationKey(123), true),
            ("editingInvalidated", .editingInvalidated("mouse-click"), true),
            ("undo", .undo, false),
        ]
        for (name, reason, expected) in logs {
            TestRunner.assertEqual(reason.logsWipe, expected, "logsWipe(\(name)) = \(expected)")
        }

        resetStatementsLiveOnlyInTheExecutor()
    }

    /// Structural guard (`#filePath`, same precedent as `IslandStructuralGuardTests`): the two
    /// statements that every context reset must carry occur ONLY inside the functions listed
    /// here. A hand-written reset list at a new site fails this test. A missing file FAILS.
    private static func resetStatementsLiveOnlyInTheExecutor() {
        guard let text = SourceContract.requireKeyboardMonitorSources("plan 007 guard") else { return }
        // statement -> function name -> why it may carry it
        let allowed: [(statement: String, functions: [String: String])] = [
            ("feedbackTracker.reset()", [
                "resetTypingContext": "the executor (.feedback bit)",
            ]),
            ("pendingIslandContext = nil", [
                "resetTypingContext": "the executor (.island bit)",
                "restoreIsland": "outcome: the armed island is consumed by the restore, not a context loss",
                "cancelStalePendingIsland": "outcome: a deferred island is dropped because a LATER word started, not a context loss",
            ]),
        ]
        var occurrences: [String: [String: Int]] = [:]
        var currentFunc = "<top level>"
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("//") { continue }
            if let range = trimmed.range(of: #"\bfunc\s+(\w+)"#, options: .regularExpression) {
                currentFunc = String(trimmed[range]).replacingOccurrences(of: "func", with: "")
                    .trimmingCharacters(in: .whitespaces)
            }
            for entry in allowed where trimmed.contains(entry.statement) {
                occurrences[entry.statement, default: [:]][currentFunc, default: 0] += 1
            }
        }
        for entry in allowed {
            let found = occurrences[entry.statement] ?? [:]
            TestRunner.assertTrue(
                found["resetTypingContext"] == 1,
                "`\(entry.statement)` occurs exactly once in resetTypingContext (found \(found["resetTypingContext"] ?? 0))"
            )
            let unlisted = found.keys.filter { entry.functions[$0] == nil }.sorted()
            TestRunner.assertTrue(
                unlisted.isEmpty,
                "`\(entry.statement)` occurs only in listed functions (unlisted: \(unlisted.joined(separator: ", ")))"
            )
        }
    }
}

// MARK: - Release review fixes (round 1): deferred island owner, ring ownership of Double Shift history
enum ReleaseReviewFixesTests {
    static func run() {
        TestRunner.section("Release review fixes — deferred island is tied to its owning word; DS history owns its slot")

        let inputSources = InputSourceManager()
        guard let enLayout = inputSources.supportedLayouts.first(where: { $0.isEnglish }),
              let ruLayout = inputSources.supportedLayouts.first(where: { $0.isRussian }) else {
            TestRunner.skip("EN + RU layouts are required for the release-review suite")
            return
        }
        let dictionary = WordDictionary()
        dictionary.waitUntilPrefixIndexReady()
        let enReverse = InstantCorrectionFixtures.reverseMap(for: enLayout, inputSources: inputSources)
        let ruReverse = InstantCorrectionFixtures.reverseMap(for: ruLayout, inputSources: inputSources)
        let environment = KeyboardMonitorTestEnvironment(inputSources: inputSources)
        defer { environment.restore() }

        guard let privet = InstantCorrectionFixtures.keystrokes(for: "привет", reverse: ruReverse),
              let druzya = InstantCorrectionFixtures.keystrokes(for: "друзья", reverse: ruReverse),
              let hello = InstantCorrectionFixtures.keystrokes(for: "hello", reverse: enReverse),
              let world = InstantCorrectionFixtures.keystrokes(for: "world", reverse: enReverse),
              let longWord = InstantCorrectionFixtures.keystrokes(for: "internationalizations", reverse: enReverse) else {
            TestRunner.assertTrue(false, "release-review fixtures must type every character")
            return
        }
        let space: UInt16 = 49
        let enter: UInt16 = 36

        func harness(instant: Bool) -> KeyboardMonitorHarness {
            let h = KeyboardMonitorHarness(dictionary: dictionary, inputSources: inputSources)
            h.prefs.isAutoSwitchEnabled = true
            h.prefs.isInstantCorrectionEnabled = instant
            h.prefs.isYoficatorEnabled = false
            h.prefs.isSmartCaseEnabled = false
            h.prefs.activeLayoutIDs = [enLayout.id, ruLayout.id]
            h.exceptions.appExceptions = []
            h.exceptions.wordExceptions = []
            h.exceptions.autoLearned = [:]
            return h
        }
        func describe(_ slots: [LanguageDetector.ContextSlot]) -> String {
            slots.map { "\($0.lang)\($0.corrected ? "*" : "")" }.joined(separator: ",")
        }
        func typeRuContext(_ h: KeyboardMonitorHarness) {
            h.type(privet); h.press(space)
            h.type(druzya); h.press(space)
        }
        func currentLang() -> String { inputSources.currentLayout?.languageCode ?? "?" }

        // (1a) The reviewer's sequence: the boundary correction of `hello` is in flight, `w` is
        // queued (island deferred with the frozen [ru, ru] context), the owner goes on with
        // `orld` + Space. The deferred restore must NOT fire for the later word.
        inputSources.switchTo(ruLayout)
        do {
            let h = harness(instant: false)
            typeRuContext(h)
            h.replacer.mode = .deferred
            h.type(hello); h.press(space)
            TestRunner.assertTrue(h.monitor.isPaused, "(1a) setup: the boundary correction is in flight")
            h.press(world[0].keycode) // queued → the island restore is deferred
            h.replacer.mode = .immediate(.success)
            h.completePendingReplacement()
            TestRunner.assertEqual(currentLang(), "en", "(1a) setup: hello was corrected into en and the island is still waiting")
            h.type(Array(world.dropFirst())); h.press(space)
            TestRunner.assertEqual(currentLang(), "en", "(1a) the second English word's boundary does not run the frozen restore")
            h.press(hello[0].keycode)
            TestRunner.assertTrue(h.screen.hasSuffix("hello world h"), "(1a) the next English word keeps coming out in Latin (screen tail: \(h.screen.suffix(20)))")
        }

        // (1b) Guard: instant path, the foreign word is followed by punctuation (kc44, "." on the
        // ru layout) and then Space — no new word started in between, so the deferred restore
        // still fires at that Space.
        inputSources.switchTo(enLayout)
        do {
            let h = harness(instant: true)
            h.type(hello); h.press(space)
            h.type(world); h.press(space)
            h.type(privet)
            TestRunner.assertEqual(h.invocationCount, 1, "(1b) setup: the foreign word instant-corrected")
            TestRunner.assertEqual(currentLang(), "ru", "(1b) setup: now in ru")
            h.press(44) // punctuation boundary: the restore waits
            TestRunner.assertEqual(currentLang(), "ru", "(1b) setup: punctuation does not restore")
            h.press(space)
            TestRunner.assertEqual(currentLang(), "en", "(1b) the same word's Space after the punctuation still runs the deferred restore")
        }

        // (1c) Guard: an Enter (no letter) queued during the boundary correction → the restore
        // fires when the drained Enter's boundary is processed.
        inputSources.switchTo(ruLayout)
        do {
            let h = harness(instant: false)
            typeRuContext(h)
            h.replacer.mode = .deferred
            h.type(hello); h.press(space)
            TestRunner.assertTrue(h.monitor.isPaused, "(1c) setup: the boundary correction is in flight")
            h.press(enter) // queued
            h.replacer.mode = .immediate(.success)
            h.completePendingReplacement()
            TestRunner.assertEqual(currentLang(), "ru", "(1c) the drained Enter closes the owner's run → island restored to ru")
        }

        // (B1) Layout-dependent punctuation after the owner's word must not cancel the pending
        // island: "!" closes the instant-corrected word (punctuation boundary), then "..." — kc47 is
        // a LETTER key but renders "." on the active (en) layout — and Space still restores ru.
        inputSources.switchTo(ruLayout)
        do {
            let h = harness(instant: true)
            typeRuContext(h)
            h.type(world)
            TestRunner.assertEqual(h.invocationCount, 1, "(B1) setup: the foreign word instant-corrected")
            TestRunner.assertEqual(currentLang(), "en", "(B1) setup: now in en")
            h.press(18, flags: .maskShift) // "!" — punctuation boundary, the restore waits
            TestRunner.assertTrue(h.monitor.pendingIslandRestore, "(B1) setup: the island is still pending after the punctuation")
            for _ in 0..<3 { h.press(47) }
            TestRunner.assertTrue(h.monitor.pendingIslandRestore, "(B1) a '.' typed on the en layout does not cancel the pending island")
            h.press(space)
            TestRunner.assertEqual(currentLang(), "ru", "(B1) the Space after the punctuation still restores ru")
        }

        // (B2) Guard: a pending island of a finished word + ".hello" → cancelled on the first REAL letter.
        inputSources.switchTo(ruLayout)
        do {
            let h = harness(instant: true)
            typeRuContext(h)
            h.type(world)
            TestRunner.assertEqual(h.invocationCount, 1, "(B2) setup: the foreign word instant-corrected")
            h.press(18, flags: .maskShift)
            h.press(47)
            TestRunner.assertTrue(h.monitor.pendingIslandRestore, "(B2) setup: the '.' alone keeps the island pending")
            h.press(hello[0].keycode)
            TestRunner.assertTrue(!h.monitor.pendingIslandRestore, "(B2) the first real letter of the next word cancels the island")
        }

        // (3) Double Shift via history after a word the boundary never wrote a slot for
        // (21 letters > the 20-keystroke cap): the previous word's slot must stay intact.
        inputSources.switchTo(ruLayout)
        do {
            let h = harness(instant: false)
            typeRuContext(h)
            let before = h.detector.contextSlots
            TestRunner.assertEqual(describe(before), "ru,ru", "(3) setup: two clean ru slots")
            h.type(longWord); h.press(space)
            TestRunner.assertEqual(h.invocationCount, 0, "(3) setup: the over-long word was not auto-corrected")
            TestRunner.assertEqual(describe(h.detector.contextSlots), "ru,ru", "(3) setup: the boundary wrote no slot for it")
            TestRunner.assertTrue(h.monitor.swapLastWordInBuffer(), "(3) setup: Double Shift via history converts it")
            TestRunner.assertEqual(
                describe(h.detector.contextSlots), "ru,ru,en*",
                "(3) the two ru slots are intact and the word's own (en, corrected) slot was appended"
            )
            TestRunner.assertEqual(currentLang(), "ru", "(3) the island restores ru after the converted word")
        }
    }
}



/// The main window's keyboard types a word and rewrites it. Every scenario is
/// typed here through the real `KeyboardMonitor`, key by key, so the picture
/// cannot promise a correction the app does not make.
enum KeyboardDemoTests {
    static func run() {
        TestRunner.section("KeyboardDemo — the window's demo matches what the app really does")

        let inputSources = InputSourceManager()
        guard let enLayout = inputSources.supportedLayouts.first(where: { $0.isEnglish }),
              let ruLayout = inputSources.supportedLayouts.first(where: { $0.isRussian }) else {
            TestRunner.skip("EN + RU layouts are required for the demo check")
            return
        }
        let dictionary = WordDictionary()
        dictionary.waitUntilPrefixIndexReady()
        let enReverse = InstantCorrectionFixtures.reverseMap(for: enLayout, inputSources: inputSources)
        let environment = KeyboardMonitorTestEnvironment(inputSources: inputSources)
        defer { environment.restore() }

        for demo in KeyboardDemo.all {
            guard let strokes = InstantCorrectionFixtures.keystrokes(for: demo.keys, reverse: enReverse) else {
                TestRunner.assertTrue(false, "'\(demo.keys)': EN fixture can type every character")
                continue
            }
            for instant in [true, false] {
                inputSources.switchTo(demo.startsInRussian ? ruLayout : enLayout)
                let h = KeyboardMonitorHarness(dictionary: dictionary, inputSources: inputSources)
                h.prefs.isAutoSwitchEnabled = true
                h.prefs.isInstantCorrectionEnabled = instant
                h.prefs.isYoficatorEnabled = false
                h.prefs.activeLayoutIDs = [enLayout.id, ruLayout.id]
                h.exceptions.appExceptions = []
                h.exceptions.wordExceptions = []
                h.exceptions.autoLearned = [:]

                // What the window shows once each key has settled.
                let frames = demo.frames(instant ? .instant : .atSpace)
                var real: [String] = []
                for stroke in strokes {
                    h.press(stroke)
                    real.append(h.screen)
                }
                var shown: [String] = []
                for count in 1...demo.keys.count {
                    shown.append(frames.last { $0.text.count == count }?.text ?? "")
                }
                if !instant { // the last frame is already the rewritten word
                    shown[shown.count - 1] = demo.typed
                    h.press(49)
                    TestRunner.assertEqual(h.screen, demo.result + " ", "'\(demo.typed)': rewritten at the space")
                    TestRunner.assertEqual(frames.last?.text ?? "", demo.result, "'\(demo.typed)': the demo ends the same way")
                }
                TestRunner.assertEqual(
                    real, shown, "'\(demo.typed)' (\(instant ? "instant" : "at space")): every key shows the real text"
                )
            }
            TestRunner.assertEqual(demo.restingFrame(.never).text, demo.typed, "'\(demo.typed)': stays wrong while paused")
        }
    }
}
#endif
