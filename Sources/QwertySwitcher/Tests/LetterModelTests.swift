#if DEBUG
import Foundation

/// Opt-in letter model (24.12.2026): decides between two readings when neither
/// is a dictionary word. Corpus numbers live in Scripts/research/letter_model_sim.py.
enum LetterModelTests {
    static func run() {
        LetterModelTableTests.run()
        LetterModelPortParityTests.run()
        LetterModelPreferenceTests.run()
        LetterModelDetectorTests.run()
    }
}

/// The table itself, on a word list small enough to check by hand.
enum LetterModelTableTests {
    static func run() {
        TestRunner.section("LetterModel — table built from a word list")

        guard let model = LetterModel(words: ["aaa"], language: "en") else {
            TestRunner.assertTrue(false, "an English model builds")
            return
        }
        // By hand, one word "aaa" → a, a, a, end; 27 symbols.
        // Single letters: p1(a) = (3+1)/(4+27) = 4/31, p1(end) = 2/31.
        // After "a" (seen 3 times: a, a, end): p2(a) = (2+20·4/31)/23, p2(end) = (1+20·2/31)/23.
        // After the word start (seen once: a): p2(a) = (1+20·4/31)/21.
        // Steps in 1/16 nat, -ln(p3)·16 rounded:
        //   start,start→a (1+20·p2)/21 → 25 · start,a→a (1+20·p2)/21 → 23
        //   a,a→a         (1+20·p2)/22 → 24 · a,a→end   (1+20·p2)/22 → 32
        TestRunner.assertEqual(model.cost("aaa"), Double(25 + 23 + 24 + 32) / 4 / 16, "cost matches a hand calculation")
        TestRunner.assertEqual(model.cost("AAA"), model.cost("aaa"), "case does not matter")
        TestRunner.assertTrue(model.cost("aaa") < model.cost("zzz"), "a never-seen word is more surprising")
        TestRunner.assertEqual(model.sizeInBytes, 27 * 27 * 27, "English table is one byte per trigram")
        TestRunner.assertTrue(model.cost("aéa") > model.cost("aza"), "a character outside the alphabet costs the maximum")
        TestRunner.assertTrue(model.cost("") > 0, "an empty word does not crash")
        TestRunner.assertTrue(LetterModel(words: ["abc"], language: "de") == nil, "no alphabet → no model")
        TestRunner.assertEqual(
            LetterModel(words: ["ёжик"], language: "ru")?.sizeInBytes, 34 * 34 * 34, "Russian table includes ё"
        )
    }
}

/// The constants the threshold was measured with are the constants that ship.
enum LetterModelPortParityTests {
    static func run() {
        TestRunner.section("LetterModel — constants match letter_model_sim.py")
        guard let py = SourceContract.require("../../Scripts/research/letter_model_sim.py", "LetterModel parity") else { return }
        for (line, name) in [
            ("LETTER_SMOOTHING = \(Int(LetterModel.smoothing))\n", "smoothing"),
            ("LETTER_UNITS_PER_NAT = \(Int(LetterModel.unitsPerNat))\n", "unitsPerNat"),
            ("LETTER_DECISION_MARGIN = \(LetterModel.decisionMargin)\n", "decisionMargin"),
        ] {
            TestRunner.assertTrue(py.contains(line), "\(name) (Swift) == Python")
        }
    }
}

enum LetterModelPreferenceTests {
    static func run() {
        TestRunner.section("LetterModel — setting is off by default and survives a backup")
        let suite = AppIdentity.bundleIdentifier + ".tests.lettermodel." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else {
            TestRunner.assertTrue(false, "isolated UserDefaults suite constructs")
            return
        }
        defer { TestRunner.discardDefaultsSuite(suite) }
        let prefs = PreferencesService(defaults: defaults)
        TestRunner.assertTrue(!prefs.isLetterModelEnabled, "off when never configured")

        let service = SettingsBackupService(
            prefsService: prefs, exceptionsService: ExceptionsService(defaults: defaults),
            perAppLayoutService: PerAppLayoutService(inputSourceManager: InputSourceManager(), prefsService: prefs),
            snippetService: SnippetService(defaults: defaults), learnedWordsStore: LearnedWordsStore(defaults: defaults)
        )
        prefs.activeLayoutIDs = ["layout.en", "layout.ru"]
        prefs.isLetterModelEnabled = true
        do {
            let data = try service.encodedBackup(now: Date(timeIntervalSince1970: 1_000))
            prefs.isLetterModelEnabled = false
            try service.importBackup(data)
            TestRunner.assertTrue(prefs.isLetterModelEnabled, "import restores the setting")

            // A backup written before the key existed: decodes, and leaves the setting alone.
            guard var root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  var old = root["preferences"] as? [String: Any] else {
                TestRunner.assertTrue(false, "backup is a JSON object")
                return
            }
            TestRunner.assertTrue(old.removeValue(forKey: "letterModelEnabled") != nil, "backup carries the key")
            root["preferences"] = old
            try service.importBackup(JSONSerialization.data(withJSONObject: root))
            TestRunner.assertTrue(prefs.isLetterModelEnabled, "an older backup leaves the setting unchanged")
        } catch {
            TestRunner.assertTrue(false, "backup round trip: \(error.localizedDescription)")
        }
    }
}

/// The real `LanguageDetector` with the bundled dictionaries.
enum LetterModelDetectorTests {
    private struct Vector: Codable {
        let typed: String
        let layout: String
        let context: String
        let expect: String
    }

    static func run() {
        TestRunner.section("LetterModel — decisions of the real detector")
        let inputSources = InputSourceManager()
        guard let en = inputSources.supportedLayouts.first(where: { $0.isEnglish }),
              let ru = inputSources.supportedLayouts.first(where: { $0.isRussian }) else {
            TestRunner.skip("EN + RU layouts are required for the letter-model fixtures")
            return
        }
        guard let data = try? Data(contentsOf: SourceContract.url("../../Scripts/research/letter_model_golden.json")),
              let vectors = try? JSONDecoder().decode([Vector].self, from: data), vectors.count >= 25 else {
            TestRunner.assertTrue(false, "letter_model_golden.json is readable")
            return
        }
        let suite = AppIdentity.bundleIdentifier + ".tests.lettermodel." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else {
            TestRunner.assertTrue(false, "isolated UserDefaults suite constructs")
            return
        }
        defer { TestRunner.discardDefaultsSuite(suite) }
        let prefs = PreferencesService(defaults: defaults)
        prefs.activeLayoutIDs = [en.id, ru.id]
        let dictionary = WordDictionary()
        dictionary.waitUntilPrefixIndexReady()
        let detector = LanguageDetector(dictionary: dictionary, inputSourceManager: inputSources, prefsService: prefs)

        // Physical keys by their EN character, punctuation keys included (б ю ж э х ъ live there).
        var keys: [Character: UInt16] = [:]
        for code in UInt16(0)...UInt16(50) {
            guard let text = inputSources.characterForKeycode(code, layout: en, flags: []),
                  text.count == 1, let ch = text.first, keys[ch] == nil else { continue }
            keys[ch] = code
        }
        func verdict(_ typed: String, on layout: KeyboardLayout, context: String?) -> String {
            let strokes = typed.compactMap { keys[$0].map { BufferedKeystroke(keycode: $0, flags: []) } }
            guard strokes.count == typed.count else { return "untypable" }
            detector.resetContext()
            if let context { detector.setContextLanguage(context) }
            switch detector.detect(keystrokes: strokes, typedLayout: layout) {
            case .noSwitch: return "noSwitch"
            case .switchTo(_, let word): return word
            }
        }

        // --- Off: never built, and a word only the model can fix stays put ---
        TestRunner.assertEqual(verdict("ljyfnbnm", on: en, context: nil), "noSwitch", "off: «донатить» on EN is left as before")
        TestRunner.assertTrue(!dictionary.isLetterModelRequested, "off: the tables are never built")

        // --- Just switched on, tables not built yet: the old rule still answers ---
        prefs.isLetterModelEnabled = true
        TestRunner.assertEqual(verdict("cjplfybtv", on: en, context: nil), "созданием", "junk-override covers the build window")
        TestRunner.assertTrue(dictionary.isLetterModelRequested, "on: the first unknown word requests the tables")
        dictionary.waitUntilLetterModelReady()
        TestRunner.assertTrue(
            dictionary.letterModel(language: "ru") != nil && dictionary.letterModel(language: "en") != nil,
            "both tables are ready"
        )

        for v in vectors {
            TestRunner.assertEqual(
                verdict(v.typed, on: v.layout == "ru" ? ru : en, context: v.context == "none" ? nil : v.context), v.expect,
                "letter model '\(v.typed)' [\(v.layout), ctx=\(v.context)] -> \(v.expect)"
            )
        }

        // --- An exact learned word of the own layout is never rewritten ---
        TestRunner.assertEqual(verdict("ljyfnbnm", on: en, context: nil), "донатить", "control: rewritten when not learned")
        detector.learnedWordsProvider = { $0 == "en" ? ["ljyfnbnm"] : [] }
        TestRunner.assertEqual(verdict("ljyfnbnm", on: en, context: nil), "noSwitch", "a learned own word is left alone")
        detector.learnedWordsProvider = { _ in [] }

        // --- Off again: back to the old rule at once ---
        prefs.isLetterModelEnabled = false
        TestRunner.assertEqual(verdict("ljyfnbnm", on: en, context: nil), "noSwitch", "switching off takes effect on the next word")

        runEndToEnd(dictionary: dictionary, inputSources: inputSources, en: en, ru: ru, keys: keys)
        runStructure()
    }

    /// Keystrokes → screen through the real `KeyboardMonitor`.
    private static func runEndToEnd(
        dictionary: WordDictionary, inputSources: InputSourceManager,
        en: KeyboardLayout, ru: KeyboardLayout, keys: [Character: UInt16]
    ) {
        let original = inputSources.currentLayout
        defer { if let original { inputSources.switchTo(original) } }
        for (enabled, expected) in [(false, "ljyfnbnm "), (true, "донатить ")] {
            inputSources.switchTo(en)
            let h = KeyboardMonitorHarness(dictionary: dictionary, inputSources: inputSources)
            h.prefs.isAutoSwitchEnabled = true
            h.prefs.isInstantCorrectionEnabled = false
            h.prefs.isYoficatorEnabled = false
            h.prefs.isLetterModelEnabled = enabled
            h.prefs.activeLayoutIDs = [en.id, ru.id]
            h.exceptions.appExceptions = []
            h.exceptions.wordExceptions = []
            h.exceptions.autoLearned = [:]
            for ch in "ljyfnbnm" { if let code = keys[ch] { h.press(code) } }
            h.press(49)
            TestRunner.assertEqual(h.screen, expected, "typed «донатить» + Space, model \(enabled ? "on" : "off")")
        }
    }

    /// The vetoes the tests above cannot reach (the frontmost app is nil in a test run).
    private static func runStructure() {
        guard let text = SourceContract.require("Core/LanguageDetector.swift", "LetterModel vetoes"),
              let body = SourceContract.body(ofFunction: "private func letterModelVerdict(", in: text) else {
            TestRunner.assertTrue(false, "letterModelVerdict found")
            return
        }
        guard let off = body.range(of: "guard prefsService.isLetterModelEnabled else { return nil }"),
              let table = body.range(of: "dictionary.letterModel("),
              let terminal = body.range(of: "guard !isJunkOverrideBlockedByTerminal(), context != ownLang else { return .noSwitch }"),
              let decision = body.range(of: "return .switchTo(") else {
            TestRunner.assertTrue(false, "setting, terminal and context gates are present")
            return
        }
        TestRunner.assertTrue(off.upperBound < table.lowerBound, "the setting is read before the tables are touched")
        TestRunner.assertTrue(terminal.upperBound < decision.lowerBound, "terminals are vetoed before any switch")
    }
}
#endif
