#if DEBUG
import Foundation
import CoreGraphics

/// GitHub issues 2 and 4, and a defect found while checking them (audit 02.01.2027):
///
/// - Issue 2: a word from the exceptions list was still corrected. Only the RESULT was compared
///   with the list, and only as a whole word, while instant correction fires on the 4th letter.
/// - Issue 4: `jue`, Space, Backspace, `pjr`, Double Shift gave «jueзок»: the Backspace that took
///   the Space back also threw the word away.
/// - «ё» of the standard "Russian" layout is kc42. It was treated as a navigation key and wiped
///   the word in the middle; the owner's "Russian – PC" has «ё» elsewhere, so it never showed.
enum Issues0102Tests {
    private static let space: UInt16 = 49
    private static let backspace: UInt16 = 51

    static func run() {
        TestRunner.section("Issues 2 and 4, «ё» of the standard Russian layout")

        let inputSources = InputSourceManager()
        guard let enLayout = inputSources.supportedLayouts.first(where: { $0.isEnglish }),
              let ruLayout = inputSources.supportedLayouts.first(where: { $0.isRussian }) else {
            TestRunner.skip("EN + RU layouts are required for the issue 2/4 fixtures")
            return
        }
        let dictionary = WordDictionary()
        dictionary.waitUntilPrefixIndexReady()
        let originalLayout = inputSources.currentLayout
        defer { if let originalLayout { inputSources.switchTo(originalLayout) } }

        func harness(
            on layout: KeyboardLayout, russian: KeyboardLayout? = nil,
            auto: Bool = true, smartCase: Bool = false, exceptions: Set<String> = []
        ) -> KeyboardMonitorHarness {
            inputSources.switchTo(layout)
            let h = KeyboardMonitorHarness(dictionary: dictionary, inputSources: inputSources)
            h.prefs.isAutoSwitchEnabled = auto
            h.prefs.isInstantCorrectionEnabled = true
            h.prefs.isSmartCaseEnabled = smartCase
            h.prefs.isYoficatorEnabled = false
            h.prefs.activeLayoutIDs = [enLayout.id, (russian ?? ruLayout).id]
            h.exceptions.appExceptions = []
            h.exceptions.wordExceptions = exceptions
            h.exceptions.autoLearned = [:]
            return h
        }
        /// `text` = the characters the keys carry on `layout`, which need not be the active one.
        func type(_ h: KeyboardMonitorHarness, _ text: String, on layout: KeyboardLayout? = nil) {
            let source = layout ?? enLayout
            for character in text {
                let code = (UInt16(0)...UInt16(50)).first {
                    inputSources.characterForKeycode($0, layout: source) == String(character)
                }
                guard let code else {
                    TestRunner.assertTrue(false, "fixture key for '\(character)' exists")
                    return
                }
                h.press(code)
            }
        }
        /// A Backspace as the app sees it: the harness analyses the key, the screen loses a character.
        func erase(_ h: KeyboardMonitorHarness, _ count: Int = 1) {
            for _ in 0..<count {
                let before = h.screen.count
                h.press(backspace)
                h.replacer.deleteBackward(h.screen.count - before + 1)
            }
        }

        exceptionCases(harness: { harness(on: enLayout, smartCase: $0, exceptions: $1) }, type: { type($0, $1) })

        // --- Issue 4 -------------------------------------------------------------
        do {
            let h = harness(on: enLayout, auto: false)
            type(h, "jue"); h.press(space); erase(h); type(h, "pjr")
            TestRunner.assertEqual(h.screen, "juepjr", "the Space is taken back, the word goes on")
            TestRunner.assertTrue(h.monitor.swapLastWordInBuffer(), "Double Shift converts the joined word")
            TestRunner.assertEqual(h.screen, "огузок", "issue 4: both halves are converted, not only the second")
        }
        do {
            let h = harness(on: enLayout)
            type(h, "ghb"); h.press(space); erase(h); type(h, "dtn"); h.press(space)
            TestRunner.assertEqual(h.screen, "привет ", "auto-correction sees the joined word too")
        }
        do {
            let h = harness(on: enLayout, auto: false)
            type(h, "ghbdtn"); h.press(space); erase(h, 2); type(h, "n")
            TestRunner.assertTrue(h.monitor.swapLastWordInBuffer(), "Double Shift after Space, two Backspaces, one letter")
            TestRunner.assertEqual(h.screen, "привет", "the last letter was retyped, the rest is kept")
        }
        do {
            let h = harness(on: enLayout, auto: false)
            type(h, "hello"); h.press(space); type(h, "ghbdtn"); h.press(space); erase(h, 8); type(h, "b")
            _ = h.monitor.swapLastWordInBuffer()
            TestRunner.assertEqual(h.screen, "helloи", "past the reopened word the older text is not touched")
        }
        do {
            let h = harness(on: enLayout, auto: false)
            type(h, "jue"); h.press(space); h.press(space); erase(h); type(h, "pjr")
            _ = h.monitor.swapLastWordInBuffer()
            TestRunner.assertEqual(h.screen, "jue зок", "two Spaces, one taken back: still two words")
        }
        do {
            let h = harness(on: enLayout, auto: false)
            type(h, "jue"); h.press(space); h.activateApp(); erase(h); type(h, "pjr")
            _ = h.monitor.swapLastWordInBuffer()
            TestRunner.assertEqual(h.screen, "jueзок", "after an app switch the old word is unknown and left alone")
        }
        do {
            let h = harness(on: enLayout)
            let slots = h.detector.contextSlots.count
            type(h, "hello"); h.press(space)
            let closed = h.detector.contextSlots.count
            erase(h); h.press(space)
            TestRunner.assertEqual(h.detector.contextSlots.count, closed, "a word closed twice counts once in the context")
            TestRunner.assertEqual(closed, slots + 1, "one word, one slot")
        }

        detectorCases(
            harness: { harness(on: $0 ? ruLayout : enLayout) }, type: { type($0, $1, on: $2 ? ruLayout : enLayout) }
        )
        doubleShiftCases(
            harness: { harness(on: $0 ? ruLayout : enLayout, auto: $1) },
            type: { type($0, $1, on: $2 ? ruLayout : enLayout) }, erase: { erase($0) }
        )
        wiringContracts()
        standardRussianCases(
            inputSources: inputSources,
            harness: { harness(on: $0 ?? enLayout, russian: $1, auto: $2) }, type: { type($0, $1, on: $2) }
        )
    }

    // MARK: Issue 2

    private static func exceptionCases(
        harness: (_ smartCase: Bool, _ exceptions: Set<String>) -> KeyboardMonitorHarness,
        type: (KeyboardMonitorHarness, String) -> Void
    ) {
        do {
            let h = harness(false, [])
            type(h, "ghbdtn"); h.press(space)
            TestRunner.assertEqual(h.screen, "привет ", "control: with an empty list the word is corrected")
        }
        for listed in ["ghbdtn", "привет"] {
            let h = harness(false, [listed])
            type(h, "ghbdtn"); h.press(space)
            TestRunner.assertEqual(h.screen, "ghbdtn ", "issue 2: «\(listed)» in the list keeps the typed word")
            TestRunner.assertEqual(h.invocationCount, 0, "issue 2: «\(listed)»: nothing was rewritten on the way")
        }
        do {
            let h = harness(false, ["ghbdtn77"])
            type(h, "ghbdtn77"); h.press(space)
            TestRunner.assertEqual(h.screen, "ghbdtn77 ", "a token with digits is held as a whole")
        }
        do {
            let h = harness(false, ["ghbdtn/vbh"])
            type(h, "ghbdtn/vbh"); h.press(space)
            TestRunner.assertEqual(h.screen, "ghbdtn/vbh ", "a token with a slash is held as a whole")
        }
        do {
            let h = harness(false, ["ghbdtnbr"])
            type(h, "ghbdtn"); h.press(space)
            TestRunner.assertEqual(h.screen, "привет ", "a shorter word is only held until its Space")
        }
        do {
            let h = harness(false, ["ghbdtn"])
            type(h, "ghjdthrf"); h.press(space)
            TestRunner.assertEqual(h.screen, "проверка ", "another word with a similar start is still corrected")
        }
        do {
            let h = harness(false, ["ghbdtn"])
            type(h, "ghbdtn"); h.press(space); type(h, "ghjdthrf"); h.press(space)
            TestRunner.assertEqual(h.screen, "ghbdtn проверка ", "the word after a listed one is not held")
        }
    }

    // MARK: Words the detector took for English

    private static func detectorCases(
        harness: (_ russian: Bool) -> KeyboardMonitorHarness,
        type: (KeyboardMonitorHarness, String, _ russian: Bool) -> Void
    ) {
        for text in ["ещё", "шт", "руб"] {
            let h = harness(true)
            type(h, text, true); h.press(space)
            TestRunner.assertEqual(h.screen, text + " ", "«\(text)» as the first word stays Russian")
        }
        for word in ["шт.", "ку", "гы", "уч."] {
            let h = harness(true)
            type(h, "купил", true); h.press(space); type(h, "10", true); h.press(space)
            type(h, word, true); h.press(space)
            TestRunner.assertEqual(h.screen, "купил 10 \(word) ", "«\(word)» inside Russian text stays")
        }
        do {
            let h = harness(true)
            type(h, "купил", true); h.press(space); type(h, "if", false); h.press(space)
            TestRunner.assertEqual(h.screen, "купил if ", "«ша» is still read as \"if\"")
        }
        for token in ["b12", "e-mail", "b2b", "z-index"] {
            let h = harness(false)
            type(h, token, false); h.press(space)
            TestRunner.assertEqual(h.screen, token + " ", "a letter closed by a digit or a dash is a token: \(token)")
        }
        do {
            let h = harness(false)
            type(h, "b", false); h.press(space)
            TestRunner.assertEqual(h.screen, "и ", "a lone letter closed by a Space is still corrected")
        }
    }

    // MARK: Double Shift in the middle of a word

    private static func doubleShiftCases(
        harness: (_ russian: Bool, _ auto: Bool) -> KeyboardMonitorHarness,
        type: (KeyboardMonitorHarness, String, _ russian: Bool) -> Void,
        erase: (KeyboardMonitorHarness) -> Void
    ) {
        do {
            let h = harness(false, false)
            type(h, "ghb", false)
            TestRunner.assertTrue(h.monitor.swapLastWordInBuffer(), "first Double Shift, mid-word")
            type(h, "вет", true)
            TestRunner.assertEqual(h.screen, "привет", "the word is finished on the new layout")
            TestRunner.assertTrue(h.monitor.swapLastWordInBuffer(), "second Double Shift, same word")
            TestRunner.assertEqual(h.screen, "ghbdtn", "the whole word turns back, not only its tail")
        }
        do {
            let h = harness(true, true)
            type(h, "ku", false)
            TestRunner.assertTrue(h.monitor.swapLastWordInBuffer(), "Double Shift on a command prefix")
            type(h, "bectl", false); h.press(space)
            TestRunner.assertEqual(h.screen, "kubectl ", "a word decided by hand is not corrected again")
        }
        do {
            let h = harness(false, false)
            type(h, "ghb", false)
            _ = h.monitor.swapLastWordInBuffer()
            _ = h.monitor.swapLastWordInBuffer()
            TestRunner.assertEqual(h.screen, "ghb", "two Double Shifts in a row still toggle")
        }
        do {
            let h = harness(false, false)
            type(h, "ghb", false)
            _ = h.monitor.swapLastWordInBuffer()
            h.press(space); type(h, "вет", true)
            _ = h.monitor.swapLastWordInBuffer()
            TestRunner.assertEqual(h.screen, "при dtn", "after a Space it is the next word")
        }
        do {
            let h = harness(false, false)
            type(h, "hg", false); erase(h); type(h, "f,jnf", false)
            TestRunner.assertEqual(h.screen, "hf,jnf", "a Backspace inside the word")
            TestRunner.assertTrue(h.monitor.swapLastWordInBuffer(), "Double Shift after that Backspace")
            TestRunner.assertEqual(h.screen, "работа", "the head typed before the Backspace converts too")
        }
    }

    // MARK: Paths that need a real app on screen

    private static func wiringContracts() {
        if let text = SourceContract.require("Core/HotkeyManager.swift", "undo before the clipboard probe"),
           let body = SourceContract.body(ofFunction: "private func handleDoubleShift()", in: text),
           let undo = body.range(of: "switchUndoManager.canUndo == true"),
           let probe = body.range(of: "probeClipboardSelection()", options: .backwards) {
            TestRunner.assertTrue(undo.lowerBound < probe.lowerBound, "an untouched correction is undone before Cmd+C is sent")
        } else {
            TestRunner.assertTrue(false, "handleDoubleShift: undo before the probe not found — test needs updating")
        }
        if let text = SourceContract.require("Core/KeyboardMonitor.swift", "replay into an overlay"),
           let sink = SourceContract.block(startingAt: "lazy var replaySink", in: text) {
            TestRunner.assertTrue(
                sink.contains("textReplacer.overlayPid") && sink.contains("event.postToPid(pid)"),
                "keys queued while Spotlight was being corrected go to Spotlight"
            )
        } else {
            TestRunner.assertTrue(false, "replaySink not found — test needs updating")
        }
        if let text = SourceContract.require("AppDelegate.swift", "data wipe"),
           let body = SourceContract.body(ofFunction: "func applicationWillTerminate", in: text),
           let wiped = body.range(of: "guard !PrivacyService.isWiped else { return }"),
           let flush = body.range(of: "flushLearning()") {
            TestRunner.assertTrue(wiped.lowerBound < flush.lowerBound, "after «Удалить данные» nothing is written back")
        } else {
            TestRunner.assertTrue(false, "applicationWillTerminate: wipe guard not found — test needs updating")
        }
    }

    // MARK: «ё» on kc42

    private static func standardRussianCases(
        inputSources: InputSourceManager,
        harness: (_ on: KeyboardLayout?, _ russian: KeyboardLayout, _ auto: Bool) -> KeyboardMonitorHarness,
        type: (KeyboardMonitorHarness, String, KeyboardLayout?) -> Void
    ) {
        guard let russian = inputSources.addInstalledLayout(id: "com.apple.keylayout.Russian") else {
            TestRunner.skip("the standard Russian layout is not installed")
            return
        }
        TestRunner.assertEqual(
            inputSources.characterForKeycode(42, layout: russian), "ё", "fixture: «ё» is kc42 on this layout"
        )
        do {
            let h = harness(nil, russian, true)
            type(h, "приём", russian); h.press(space)
            TestRunner.assertEqual(h.screen, "приём ", "«приём» typed on the English layout is corrected")
        }
        do {
            let h = harness(nil, russian, false)
            type(h, "самолёт", russian)
            TestRunner.assertTrue(h.monitor.swapLastWordInBuffer(), "Double Shift sees the whole word")
            TestRunner.assertEqual(h.screen, "самолёт", "Double Shift converts a word with «ё» whole")
        }
        do {
            let h = harness(russian, russian, true)
            type(h, "всё", russian); h.press(space); type(h, "ещё", russian); h.press(space)
            TestRunner.assertEqual(h.screen, "всё ещё ", "correct Russian text with «ё» is left alone")
            TestRunner.assertEqual(h.invocationCount, 0, "nothing was rewritten")
        }
        do {
            let h = harness(nil, russian, true)
            type(h, "foo\\bar", nil); h.press(space)
            TestRunner.assertEqual(h.screen, "foo\\bar ", "a path with a backslash stays English")
        }
        TestRunner.assertEqual(
            LayoutTextConverter.convert(
                "самолёт", from: russian, to: inputSources.supportedLayouts.first { $0.isEnglish }!,
                inputSourceManager: inputSources
            ),
            "cfvjk\\n", "a selection with «ё» is converted whole"
        )
    }
}
#endif
