#if DEBUG
import Foundation
import CoreGraphics

/// Owner field log 18–19.10.2026 (0.11.8, verbose on), three defects:
///
/// 1. Late Shift on the English layout: «Что» typed as Shift held over the
///    first TWO keys reads "XNj". `shouldSkip`'s camelCase pattern matched it
///    as an identifier, so neither instant nor boundary correction ever looked
///    at the word; SmartCase then fixed the case and left "Xnj" on screen. The
///    wrong context it left behind also cost «мы» and made the island flip
///    the layout back after «можем» (log 06:45:04–07). On the Russian layout
///    the same typo is harmless (SmartCase), 4 of the 5 late Shifts that day.
/// 2. «ру» (as in «профи ру») inside Russian text was corrected to "he": the
///    closed two-letter list knew "he" but not «ру» (log 18:31:27).
/// 3. Double Shift right after a boundary correction must undo it.
enum FieldLog1019Tests {
    static func run() {
        TestRunner.section("Field log 19.10 — late Shift, «ру», undo after a boundary correction")

        TestRunner.assertTrue(!LanguageDetector.shouldSkip("XNj"), "late-Shift «Что» on EN is not an identifier")
        TestRunner.assertTrue(!LanguageDetector.shouldSkip("GHjdthm"), "late-Shift «Проверь» on EN is not an identifier")
        TestRunner.assertTrue(LanguageDetector.shouldSkip("camelCase"), "camelCase is still skipped")
        TestRunner.assertTrue(LanguageDetector.shouldSkip("PascalCase"), "PascalCase is still skipped")
        TestRunner.assertTrue(LanguageDetector.shouldSkip("NASA"), "an all-caps acronym is still skipped")
        TestRunner.assertTrue(LanguageDetector.shouldSkip("XN"), "two capitals alone are still an acronym")
        TestRunner.assertEqual(SmartCaseNormalizer.lateShiftNormalized("ЧТо"), "Что", "late Shift → one capital")
        TestRunner.assertEqual(SmartCaseNormalizer.lateShiftNormalized("Что"), nil, "a normal capital is left alone")
        TestRunner.assertEqual(SmartCaseNormalizer.lateShiftNormalized("ЧТ"), nil, "two letters are an acronym")

        let inputSources = InputSourceManager()
        guard let enLayout = inputSources.supportedLayouts.first(where: { $0.isEnglish }),
              let ruLayout = inputSources.supportedLayouts.first(where: { $0.isRussian }) else {
            TestRunner.skip("EN + RU layouts are required for the field-log 19.10 fixtures")
            return
        }
        let dictionary = WordDictionary()
        dictionary.waitUntilPrefixIndexReady()
        let enReverse = InstantCorrectionFixtures.reverseMap(for: enLayout, inputSources: inputSources)
        let originalLayout = inputSources.currentLayout
        defer { if let originalLayout { inputSources.switchTo(originalLayout) } }

        func harness(on layout: KeyboardLayout, instant: Bool = true, smartCase: Bool = false) -> KeyboardMonitorHarness {
            inputSources.switchTo(layout)
            let h = KeyboardMonitorHarness(dictionary: dictionary, inputSources: inputSources)
            h.prefs.isAutoSwitchEnabled = true
            h.prefs.isInstantCorrectionEnabled = instant
            h.prefs.isSmartCaseEnabled = smartCase
            h.prefs.isYoficatorEnabled = false
            h.prefs.activeLayoutIDs = [enLayout.id, ruLayout.id]
            h.exceptions.appExceptions = []
            h.exceptions.wordExceptions = []
            h.exceptions.autoLearned = [:]
            return h
        }
        /// Types `text` (EN-layout characters); the first `capitals` keys carry Shift.
        func type(_ h: KeyboardMonitorHarness, _ text: String, capitals: Int = 0) -> Bool {
            guard let strokes = InstantCorrectionFixtures.keystrokes(for: text, reverse: enReverse) else { return false }
            for (i, s) in strokes.enumerated() { h.press(s.keycode, flags: i < capitals ? .maskShift : []) }
            return true
        }

        // --- 1: «Что» with a late Shift, first word in the field ----------------
        // The case fix follows the owner's SmartCase setting (review 19.10: always-on normalisation
        // turned typed tokens like «ЩФгер» into "Oauth").
        do {
            let h = harness(on: enLayout, smartCase: true)
            guard type(h, "xnj", capitals: 2) else { return TestRunner.assertTrue(false, "EN fixture types 'xnj'") }
            h.press(49)
            TestRunner.assertEqual(h.screen, "Что ", "late-Shift \"XNj\" becomes «Что» with one capital")
        }
        do {
            let h = harness(on: enLayout, smartCase: false)
            guard type(h, "xnj", capitals: 2) else { return TestRunner.assertTrue(false, "EN fixture types 'xnj'") }
            h.press(49)
            TestRunner.assertEqual(h.screen, "ЧТо ", "SmartCase off: the layout is fixed, the typed case is kept")
        }
        do {
            let h = harness(on: enLayout)
            h.prefs.isAutoSwitchEnabled = false
            guard type(h, "xnj", capitals: 2) else { return TestRunner.assertTrue(false, "EN fixture types 'xnj'") }
            TestRunner.assertTrue(h.monitor.swapLastWordInBuffer(), "Double Shift converts")
            TestRunner.assertEqual(h.screen, "ЧТо", "Double Shift stays literal: it keeps the typed case")
        }
        // --- 1b: a long word, fixed mid-word by instant correction ------------
        do {
            let h = harness(on: enLayout, smartCase: true)
            guard type(h, "ghjdthm", capitals: 2) else { return TestRunner.assertTrue(false, "EN fixture types 'ghjdthm'") }
            h.press(49)
            TestRunner.assertEqual(h.screen, "Проверь ", "late-Shift \"GHjdthm\" becomes «Проверь»")
        }

        // --- 2: «ру» inside Russian text stays Russian; "he" on EN stays "he" --
        do {
            let h = harness(on: ruLayout, instant: false)
            guard type(h, "ghjab") else { return TestRunner.assertTrue(false, "fixture types «профи»") }
            h.press(49)
            guard type(h, "he") else { return TestRunner.assertTrue(false, "fixture types «ру»") }
            h.press(44, flags: .maskShift)
            TestRunner.assertEqual(h.screen, "профи ру,", "«профи ру,» survives the boundary (was «профи he?»)")
        }
        do {
            let h = harness(on: enLayout, instant: false)
            guard type(h, "hello") else { return TestRunner.assertTrue(false, "fixture types 'hello'") }
            h.press(49)
            guard type(h, "he") else { return TestRunner.assertTrue(false, "fixture types 'he'") }
            h.press(49)
            TestRunner.assertEqual(h.screen, "hello he ", "English \"he\" on the EN layout is left alone")
        }

        // --- 4: Telegram first letter («nы» for «ты», 21:11) ---------------------
        // The flip came 6.6 s after the activation, past the old 5 s window.
        do {
            let h = harness(on: enLayout, instant: false)
            TestRunner.assertTrue(h.monitor.firstBurstActivationWindow >= 25, "the activation window covers a slow first key (6.6 s in the field)")
            h.monitor.focusedTextProvider = { [unowned h] in (h.screen, h.screen.utf16.count) }
            h.activateApp()
            guard type(h, "n") else { return TestRunner.assertTrue(false, "fixture types 'n'") }
            h.externalLayoutChange(to: ruLayout)
            guard type(h, "s") else { return TestRunner.assertTrue(false, "fixture types 's'") }
            TestRunner.assertEqual(h.screen, "ты", "the first letter follows the flip: «ты», not «nы»")
        }
        // The flip goes the other way (05:33: Telegram restored EN while the owner typed Russian).
        // The retype keeps the whole word in ONE layout and one buffer: a real word heals at its
        // boundary, a short one stays consistent for one Double Shift — never mixed «кfr».
        do {
            let h = harness(on: ruLayout, instant: false)
            h.monitor.focusedTextProvider = { [unowned h] in (h.screen, h.screen.utf16.count) }
            h.activateApp()
            guard type(h, "g") else { return TestRunner.assertTrue(false, "fixture types «п»") }
            h.externalLayoutChange(to: enLayout)
            Thread.sleep(forTimeInterval: 0.25) // a human types the rest after the 0.2 s cooldown
            guard type(h, "hbdtn") else { return TestRunner.assertTrue(false, "fixture types 'hbdtn'") }
            h.press(49)
            TestRunner.assertEqual(h.screen, "привет ", "«п» + flip to EN + \"hbdtn\" heals to «привет»")
        }
        do {
            let h = harness(on: ruLayout, instant: false)
            h.monitor.focusedTextProvider = { [unowned h] in (h.screen, h.screen.utf16.count) }
            h.activateApp()
            guard type(h, "r") else { return TestRunner.assertTrue(false, "fixture types «к»") }
            h.externalLayoutChange(to: enLayout)
            guard type(h, "fr") else { return TestRunner.assertTrue(false, "fixture types 'fr'") }
            TestRunner.assertTrue(!LanguageDetector.isMixedScript(h.screen), "a short word stays in one alphabet (\(h.screen)), not «кfr»")
            TestRunner.assertTrue(h.monitor.swapLastWordInBuffer(), "one Double Shift converts the whole word")
            TestRunner.assertEqual(h.screen, "как", "…to «как»")
        }

        // --- 5: undo of an INSTANT correction fired on the last letter ----------
        // Review 19.10: the word's own Space never reached the record, so after a second Space
        // undo erased one character short and ate the word. The word is picked so that instant
        // fires exactly on its last letter (a later letter would end the undo transaction).
        let analyzer = InstantCorrectionAnalyzer(dictionary: dictionary)
        let lastLetterWord = ["yflj", "ntrcn", "lfdfq", "ckjdj", "vtyz", "ndjq", "ghbdtn", "cgfcb,j"].first { w in
            guard let s = InstantCorrectionFixtures.keystrokes(for: w, reverse: enReverse) else { return false }
            return InstantCorrectionFixtures.firedAt(
                strokes: s, wrongLayout: enLayout, otherLayouts: [ruLayout], analyzer: analyzer, inputSources: inputSources
            ) == s.count
        }
        if let w = lastLetterWord, let strokes = InstantCorrectionFixtures.keystrokes(for: w, reverse: enReverse) {
            let ru = inputSources.convertKeystrokes(strokes, toLayout: ruLayout)
            do {
                let h = harness(on: enLayout)
                _ = type(h, w)
                h.press(49)
                TestRunner.assertEqual(h.screen, ru + " ", "sanity: instant correction of \(w)")
                TestRunner.assertTrue(h.monitor.undoLastCorrection(), "instant correction + Space is undoable")
                TestRunner.assertEqual(h.screen, w + " ", "undo covers the word's own Space")
            }
            do {
                let h = harness(on: enLayout)
                _ = type(h, w)
                h.press(49)
                h.press(49)
                if h.monitor.undoLastCorrection() {
                    TestRunner.assertEqual(h.screen, w + "  ", "two Spaces: undo erases exactly the word and both gaps")
                } else {
                    TestRunner.assertEqual(h.screen, ru + "  ", "or refuses, leaving the text intact")
                }
            }
            do {
                // Enter after it (in a chat: message sent) — undo must not erase anything.
                let h = harness(on: enLayout)
                _ = type(h, w)
                h.press(36)
                TestRunner.assertTrue(!h.monitor.undoLastCorrection(), "Enter after the corrected word ends the undo transaction")
            }
        } else {
            TestRunner.assertTrue(false, "a word whose instant correction fires on its last letter exists in the candidate list")
        }

        // --- 3: «correction, Space, Double Shift» undoes the correction -----------
        // The field shape (18:31:27): Russian context, an English reading wins at a Shift+comma
        // boundary, the island flips the layout straight back, the owner types Space, then
        // Double Shift (its chain ends in `undoLastCorrection` once buffer/history are empty).
        func correctedAtComma() -> KeyboardMonitorHarness? {
            let h = harness(on: ruLayout, instant: false)
            guard type(h, "ghbdtn") else { return nil }
            h.press(49)
            guard type(h, "vbh") else { return nil }
            h.press(49)
            guard type(h, "what") else { return nil }
            h.shiftDown()
            h.press(44, flags: .maskShift)
            h.shiftUp()
            return h
        }
        if let h = correctedAtComma() {
            TestRunner.assertEqual(h.screen, "привет мир what?", "sanity: boundary correction on Shift+comma")
            h.press(49)
            h.shiftDown(); h.shiftUp()
            h.shiftDown(); h.shiftUp()
            TestRunner.assertTrue(h.monitor.undoLastCorrection(), "one Space after the correction keeps it undoable")
            TestRunner.assertEqual(h.screen, "привет мир црфе, ", "undo restores the word, the comma AS TYPED and the Space")
        } else {
            TestRunner.assertTrue(false, "fixtures type «привет мир what»")
        }
        if let h = correctedAtComma() {
            h.prefs.isSmartCaseEnabled = true
            h.press(49)
            _ = h.monitor.undoLastCorrection()
            Thread.sleep(forTimeInterval: 0.25) // past the 0.2 s post-replacement cooldown, like a human
            guard type(h, "lfktt") else { return TestRunner.assertTrue(false, "fixture types «далее»") }
            h.press(49)
            TestRunner.assertEqual(h.screen, "привет мир црфе, далее ", "after undo the comma ends no sentence — no capital")
        }
        if let h = correctedAtComma() {
            TestRunner.assertTrue(h.monitor.undoLastCorrection(), "no Space: undo works as before")
            TestRunner.assertEqual(h.screen, "привет мир црфе,", "undo restores the comma as typed, not \"?\"")
        }
        if let h = correctedAtComma() {
            h.press(49)
            h.press(49)
            TestRunner.assertTrue(!h.monitor.undoLastCorrection(), "a second Space means the owner moved on — no undo")
        }
        if let h = correctedAtComma() {
            h.press(49)
            guard type(h, "b") else { return }
            TestRunner.assertTrue(!h.monitor.undoLastCorrection(), "a new letter ends the undo transaction as before")
        }
    }
}
#endif
