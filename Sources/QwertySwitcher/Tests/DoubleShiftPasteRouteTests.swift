#if DEBUG
import Foundation

/// Bug A (field 27.11.2026): the clipboard probe left the user's clipboard
/// empty when the app answered Cmd+C by clearing the pasteboard. Pins the pure
/// decisions; the wiring into `HotkeyManager` is pinned by
/// `ClipboardProbeWiringGuardTests` below.
enum ClipboardProbePolicyTests {
    static func run() {
        TestRunner.section("Clipboard probe — explicit result, restore whenever the pasteboard changed")

        TestRunner.assertEqual(
            ClipboardProbePolicy.poll(before: 7, current: 7, settling: nil, timedOut: false, readString: { "x" }),
            .keepPolling,
            "no change, time left: keep polling"
        )
        TestRunner.assertEqual(
            ClipboardProbePolicy.poll(before: 7, current: 7, settling: nil, timedOut: true, readString: { "x" }),
            .finished(.unchanged),
            "timeout with no change: the pasteboard is untouched"
        )
        TestRunner.assertEqual(
            ClipboardProbePolicy.poll(before: 7, current: 8, settling: nil, timedOut: false, readString: { nil }),
            .settle(changeCount: 8),
            "changed with no string yet, time left: wait on THIS generation (the app may be mid-write)"
        )
        TestRunner.assertEqual(
            ClipboardProbePolicy.poll(before: 7, current: 8, settling: 8, timedOut: false, readString: { "ghbdtn" }),
            .finished(.changed(text: "ghbdtn", changeCount: 8)),
            "the settling generation got its string: convert it"
        )
        TestRunner.assertEqual(
            ClipboardProbePolicy.poll(before: 7, current: 8, settling: 8, timedOut: true, readString: { nil }),
            .finished(.changed(text: nil, changeCount: 8)),
            "changed WITHOUT a string at the timeout (app cleared it) is still a change, never 'untouched'"
        )
        TestRunner.assertEqual(
            ClipboardProbePolicy.poll(before: 7, current: 9, settling: 8, timedOut: false, readString: { "other" }),
            .finished(.changed(text: nil, changeCount: 8)),
            "a second writer while settling: its text is never converted, and the restore guard (8 ≠ 9) keeps it"
        )
        TestRunner.assertEqual(
            ClipboardProbePolicy.poll(before: 7, current: 8, settling: nil, timedOut: false, readString: { "" }),
            .finished(.changed(text: "", changeCount: 8)),
            "changed to an empty string is a change"
        )
        TestRunner.assertEqual(
            ClipboardProbePolicy.poll(before: 7, current: 8, settling: nil, timedOut: true, readString: { "ghbdtn" }),
            .finished(.changed(text: "ghbdtn", changeCount: 8)),
            "a change seen at the timeout tick wins over the timeout"
        )

        TestRunner.assertEqual(
            ClipboardProbePolicy.followUp(for: .unchanged), .continueUntouched,
            "timeout: nothing to restore"
        )
        TestRunner.assertEqual(
            ClipboardProbePolicy.followUp(for: .changed(text: nil, changeCount: 8)),
            .restoreThenContinue(changeCount: 8),
            "changed without a string: the user's clipboard is restored (was left empty)"
        )
        TestRunner.assertEqual(
            ClipboardProbePolicy.followUp(for: .changed(text: "", changeCount: 8)),
            .restoreThenContinue(changeCount: 8),
            "changed to an empty string: restored"
        )
        TestRunner.assertEqual(
            ClipboardProbePolicy.followUp(for: .changed(text: "ghbdtn", changeCount: 8)),
            .convert(text: "ghbdtn", changeCount: 8),
            "real copied text goes to conversion"
        )

        TestRunner.assertTrue(
            ClipboardProbePolicy.isUnchanged(currentChangeCount: 8, since: 8),
            "pasteboard still holds our temporary content: restore"
        )
        TestRunner.assertTrue(
            !ClipboardProbePolicy.isUnchanged(currentChangeCount: 9, since: 8),
            "a newer copy landed before the restore: it is kept, never clobbered"
        )
    }
}

/// Bug B (field 27.11.2026, Telegram): the selection is pasted over, never
/// written through AX. Pure parts only.
enum SelectionPasteRouteTests {
    static func run() {
        TestRunner.section("Double Shift paste route — app list and re-verification before Cmd+V")

        TestRunner.assertTrue(
            SelectionPasteApps.usesPasteRoute(bundleID: "ru.keepcoder.Telegram"),
            "Telegram for macOS uses the paste route"
        )
        TestRunner.assertTrue(
            !SelectionPasteApps.usesPasteRoute(bundleID: "com.mitchellh.ghostty")
                && !SelectionPasteApps.usesPasteRoute(bundleID: "com.apple.TextEdit"),
            "other apps keep the AX write chain"
        )
        TestRunner.assertTrue(
            !SelectionPasteApps.usesPasteRoute(bundleID: nil),
            "unknown owner of the focused element: no paste route"
        )

        let captured = AXSelectionCapture(location: 4, length: 6, text: "ghbdtn")
        TestRunner.assertTrue(
            SelectionPasteVerification.stillValid(captured: captured, sameElement: true, current: captured),
            "same element, range and text: paste"
        )
        TestRunner.assertTrue(
            !SelectionPasteVerification.stillValid(captured: captured, sameElement: false, current: captured),
            "focus moved to another element: end the gesture"
        )
        TestRunner.assertTrue(
            !SelectionPasteVerification.stillValid(
                captured: captured, sameElement: true,
                current: AXSelectionCapture(location: 5, length: 6, text: "ghbdtn")
            ),
            "same text at another range (a second copy of the word): end the gesture"
        )
        TestRunner.assertTrue(
            !SelectionPasteVerification.stillValid(
                captured: captured, sameElement: true,
                current: AXSelectionCapture(location: 4, length: 6, text: "ghbdtm")
            ),
            "text changed under the selection: end the gesture"
        )
        TestRunner.assertTrue(
            !SelectionPasteVerification.stillValid(
                captured: captured, sameElement: true,
                current: AXSelectionCapture(location: 10, length: 0, text: "")
            ),
            "selection collapsed to a caret: end the gesture"
        )
        TestRunner.assertTrue(
            !SelectionPasteVerification.stillValid(captured: captured, sameElement: true, current: nil),
            "selection unreadable on the re-check: end the gesture"
        )
    }
}

/// Caret word in `SelectionPasteApps` (field 27.11.2026, Telegram on 0.11.10:
/// `AX caret-word write failed: text set err=-25200` — range set accepted, text
/// set refused). The word is erased with backspaces and retyped through the
/// text replacer, only while the screen still shows it right before the caret.
enum CaretWordRetypeTests {
    static func run() {
        TestRunner.section("Double Shift caret word in Telegram — backspace + retype, verified against the screen")

        TestRunner.assertTrue(KeyboardMonitor.isSafeToEraseByBackspaces("ghbdtn"), "plain letters: one backspace each")
        TestRunner.assertTrue(KeyboardMonitor.isSafeToEraseByBackspaces("ghbdtn?"), "letters + punctuation: one backspace each")
        TestRunner.assertTrue(!KeyboardMonitor.isSafeToEraseByBackspaces(""), "nothing to erase")
        TestRunner.assertTrue(!KeyboardMonitor.isSafeToEraseByBackspaces("ghb\u{1F600}"), "an emoji: backspace count is not the character count")
        TestRunner.assertTrue(!KeyboardMonitor.isSafeToEraseByBackspaces("и\u{0306}"), "a combining mark: not one backspace per character")
        TestRunner.assertTrue(!KeyboardMonitor.isSafeToEraseByBackspaces("ghb\u{FFFC}"), "an attachment (custom emoji) is never retyped as its placeholder")

        let inputSources = InputSourceManager()
        guard let enLayout = inputSources.supportedLayouts.first(where: { $0.isEnglish }),
              let ruLayout = inputSources.supportedLayouts.first(where: { $0.isRussian }) else {
            TestRunner.skip("EN + RU layouts are required for the caret-word retype fixtures")
            return
        }
        let originalLayout = inputSources.currentLayout
        defer { if let originalLayout { inputSources.switchTo(originalLayout) } }
        let dictionary = WordDictionary()
        dictionary.waitUntilPrefixIndexReady()

        /// `caretAt` is a UTF-16 offset; the fake's caret is set to match it.
        func harness(screen: String, caretAt caret: Int? = nil) -> KeyboardMonitorHarness {
            inputSources.switchTo(enLayout)
            let h = KeyboardMonitorHarness(dictionary: dictionary, inputSources: inputSources)
            h.replacer.appendPhysicalChar(screen)
            let length = (screen as NSString).length
            let caretOffset = caret ?? length
            h.replacer.caretFromEnd = (screen as NSString).substring(from: caretOffset).count
            h.monitor.focusedTextProvider = { (screen, caretOffset) }
            return h
        }
        func armUndo(_ h: KeyboardMonitorHarness) {
            h.monitor.switchUndoManager.record(
                originalKeycodes: [5], originalWord: "g", correctedWord: "п", trailing: nil,
                originalLayoutID: enLayout.id, targetLayoutID: ruLayout.id
            )
        }

        do {
            let h = harness(screen: "ok ghbdtn")
            armUndo(h)
            var result: TextReplacer.Result?
            let started = h.monitor.retypeWordBeforeCaret(
                "ghbdtn", as: "привет", targetLayout: ruLayout, stillThere: { true }
            ) { result = $0 }
            TestRunner.assertTrue(started, "the word right before the caret is retyped")
            TestRunner.assertEqual(h.screen, "ok привет", "exactly the word is erased and the target typed — the text before it survives")
            TestRunner.assertEqual(result, .success, "completion reports the replacer's result")
            TestRunner.assertTrue(!h.monitor.isPaused, "the replacement transaction is closed (finishReplacement ran)")
            TestRunner.assertTrue(h.monitor.switchUndoManager.lastCorrection == nil,
                                  "success drops the older undo record (its text may just have changed)")
        }
        do {
            let h = harness(screen: "ok ghbdtn more", caretAt: 9)
            let started = h.monitor.retypeWordBeforeCaret(
                "ghbdtn", as: "привет", targetLayout: ruLayout, stillThere: { true }
            ) { _ in }
            TestRunner.assertTrue(started, "caret mid-field after a whole word: retyped")
            TestRunner.assertEqual(h.screen, "ok привет more", "the text AFTER the caret survives too")
        }
        do {
            let h = harness(screen: "ok ghbdtn")
            armUndo(h)
            var result: TextReplacer.Result?
            let started = h.monitor.retypeWordBeforeCaret(
                "ghbdtn", as: "привет", targetLayout: ruLayout, stillThere: { false }
            ) { result = $0 }
            TestRunner.assertTrue(started, "the first screen check passed, so the replacement was started")
            TestRunner.assertEqual(h.screen, "ok ghbdtn", "the pre-erase re-check failed: nothing is erased")
            TestRunner.assertEqual(result, .cancelled, "and the attempt reports cancelled")
            TestRunner.assertTrue(!h.monitor.isPaused, "the transaction is closed after a refused erase too")
            TestRunner.assertTrue(h.monitor.switchUndoManager.lastCorrection != nil, "a refused retype keeps the undo record")
        }
        do {
            // The caret moves while the retype is in flight: the check at erase time sees it.
            let h = harness(screen: "ok ghbdtn")
            armUndo(h)
            h.replacer.mode = .deferred
            var caretMoved = false
            var result: TextReplacer.Result?
            let started = h.monitor.retypeWordBeforeCaret(
                "ghbdtn", as: "привет", targetLayout: ruLayout, stillThere: { !caretMoved }
            ) { result = $0 }
            caretMoved = true
            h.replacer.completePending(with: .success)
            TestRunner.assertTrue(started, "deferred: the retype started while the caret was in place")
            TestRunner.assertEqual(h.screen, "ok ghbdtn", "deferred: the caret moved before the erase — nothing is erased")
            TestRunner.assertEqual(result, .cancelled, "deferred: the attempt reports cancelled")
            TestRunner.assertTrue(h.monitor.switchUndoManager.lastCorrection != nil, "deferred: the undo record is kept")
            TestRunner.assertTrue(!h.monitor.isPaused, "deferred: the transaction is closed")
        }
        do {
            let h = harness(screen: "ok ghbdtn more", caretAt: 6)
            let started = h.monitor.retypeWordBeforeCaret(
                "ghbdtn", as: "привет", targetLayout: ruLayout, stillThere: { true }
            ) { _ in }
            TestRunner.assertTrue(!started && h.invocationCount == 0,
                                  "the screen's word before the caret is not the expected one: nothing is erased")
        }
        do {
            let h = harness(screen: "ok ghbdtn ")
            let started = h.monitor.retypeWordBeforeCaret(
                "ghbdtn", as: "привет", targetLayout: ruLayout, stillThere: { true }
            ) { _ in }
            TestRunner.assertTrue(!started && h.invocationCount == 0, "caret after a space: nothing is erased")
        }
        do {
            let h = harness(screen: "ok ghbdtn")
            h.monitor.focusedTextProvider = { nil }
            let started = h.monitor.retypeWordBeforeCaret(
                "ghbdtn", as: "привет", targetLayout: ruLayout, stillThere: { true }
            ) { _ in }
            TestRunner.assertTrue(!started && h.invocationCount == 0, "screen unreadable: nothing is erased")
        }
        do {
            let h = harness(screen: "ok ghb\u{1F600}")
            let started = h.monitor.retypeWordBeforeCaret(
                "ghb\u{1F600}", as: "при\u{1F600}", targetLayout: ruLayout, stillThere: { true }
            ) { _ in }
            TestRunner.assertTrue(!started && h.invocationCount == 0, "a word with an emoji is never erased by count")
        }
        do {
            let h = harness(screen: "ok ghbdtn")
            h.monitor.isPaused = true
            let started = h.monitor.retypeWordBeforeCaret(
                "ghbdtn", as: "привет", targetLayout: ruLayout, stillThere: { true }
            ) { _ in }
            TestRunner.assertTrue(!started && h.invocationCount == 0, "another replacement in flight: no second one")
            h.monitor.isPaused = false
        }

        // TextReplacer runs the hook right before its first backspace, after the layout switch.
        if let trText = SourceContract.require("Core/TextReplacer.swift", "Caret-word retype wiring"),
           let replaceBody = SourceContract.body(ofFunction: "verifyBeforeErase: (() -> Bool)? = nil,", in: trText),
           let layoutSwitch = replaceBody.range(of: "switchToAndVerify(targetLayout)"),
           let hook = replaceBody.range(of: "stillThere = verifyBeforeErase()"),
           let firstErase = replaceBody.range(of: "let eraseSucceeded: Bool"),
           let refusal = SourceContract.block(startingAt: "guard stillThere else {", in: replaceBody) {
            TestRunner.assertTrue(
                layoutSwitch.lowerBound < hook.lowerBound && hook.lowerBound < firstErase.lowerBound,
                "TextReplacer: layout switch, then the caller's pre-erase check, then the first backspace"
            )
            TestRunner.assertTrue(
                refusal.contains("self.complete(.cancelled") && refusal.contains("return"),
                "TextReplacer: a refused check completes .cancelled and returns before any erase"
            )
        } else {
            TestRunner.assertTrue(false, "TextReplacer.replaceCurrentWord: pre-erase hook not found — test needs updating")
        }

        // Wiring: HotkeyManager sends listed apps to the retype and ends the gesture either way.
        guard let text = SourceContract.require("Core/HotkeyManager.swift", "Caret-word retype wiring"),
              let caretBody = SourceContract.body(ofFunction: "private func convertWordBeforeCaret(retypeAllowed: Bool)", in: text),
              let gate = caretBody.range(of: "SelectionPasteApps.usesPasteRoute("),
              let write = caretBody.range(of: "AXTextSelectionService.replaceRange(") else {
            TestRunner.assertTrue(false, "convertWordBeforeCaret: paste-app gate or AX write not found — test needs updating")
            return
        }
        TestRunner.assertTrue(gate.lowerBound < write.lowerBound, "listed apps are routed BEFORE the AX caret-word write")
        if let gateBlock = SourceContract.block(startingAt: "if SelectionPasteApps.usesPasteRoute(", in: caretBody) {
            TestRunner.assertTrue(gateBlock.contains("retypeWordBeforeCaret("), "listed apps retype the caret word")
            TestRunner.assertTrue(!gateBlock.contains("replaceRange"), "listed apps never write the caret word through AX")
            if let notAllowed = SourceContract.block(startingAt: "guard retypeAllowed else {", in: gateBlock) {
                TestRunner.assertTrue(
                    notAllowed.contains("return true") && !notAllowed.contains("retypeWordBeforeCaret"),
                    "after the clipboard probe a listed app's caret word is never retyped — the gesture ends"
                )
            } else {
                TestRunner.assertTrue(false, "convertWordBeforeCaret: retypeAllowed guard not found — test needs updating")
            }
            TestRunner.assertTrue(
                gateBlock.contains("return true")
                    && SourceContract.occurrences(of: "return false", in: gateBlock) == 1,
                "the gesture ends after the attempt, started or not (the one `return false` is the"
                    + " pre-erase check's own; none leaves the branch toward undo)"
            )
            TestRunner.assertTrue(
                gateBlock.contains("CFEqual(now, element)") && gateBlock.contains("caret == caretEnd")
                    && gateBlock.contains("stillThere: stillThere"),
                "the pre-erase check pins the same element and the same caret"
            )
            TestRunner.assertTrue(
                gateBlock.contains("via: \"caret word retype\"") && gateBlock.contains("switchLayout: false"),
                "the retype logs its own source and does not switch the layout a second time"
            )
        } else {
            TestRunner.assertTrue(false, "convertWordBeforeCaret: paste-app gate block not found — test needs updating")
        }

        // A plain caret in a listed app skips the Cmd+C probe (it can copy nothing; typing during
        // its 120 ms wait could change which word gets converted).
        if let axBody = SourceContract.body(ofFunction: "private func convertAXSelection()", in: text),
           let caretOnlyAt = axBody.range(of: "return .caretOnly"),
           let routeGuard = axBody.range(of: "guard pasteRoute, let range = AXTextSelectionService.selectionRange(element) else { return .noSelection }") {
            TestRunner.assertTrue(routeGuard.lowerBound < caretOnlyAt.lowerBound,
                                  "only listed apps with a readable caret report .caretOnly")
        } else {
            TestRunner.assertTrue(false, "convertAXSelection: .caretOnly branch not found — test needs updating")
        }
        if let dsBody = SourceContract.body(ofFunction: "private func handleDoubleShift()", in: text),
           let caretCase = dsBody.range(of: "case .caretOnly:"),
           let caseEnd = dsBody[caretCase.upperBound...].range(of: "return\n") {
            let caseBody = String(dsBody[caretCase.upperBound..<caseEnd.upperBound])
            if let swap = caseBody.range(of: "swapLastWordInBuffer()"),
               let caret = caseBody.range(of: "continueAfterSelectionPaths(retypeAllowed: true)") {
                TestRunner.assertTrue(swap.lowerBound < caret.lowerBound,
                                      "freshly typed words still convert through the buffer first")
            } else {
                TestRunner.assertTrue(false, "handleDoubleShift .caretOnly: buffer swap / caret word not found")
            }
            TestRunner.assertTrue(
                !caseBody.contains("probeClipboardSelection"),
                "a plain caret in a listed app goes straight to the caret word, no Cmd+C"
            )
            TestRunner.assertEqual(
                SourceContract.occurrences(of: "continueAfterSelectionPaths(retypeAllowed: true)", in: text), 1,
                "only the synchronous .caretOnly pass may retype (the probe callback passes false)"
            )
        } else {
            TestRunner.assertTrue(false, "handleDoubleShift: .caretOnly branch not found — test needs updating")
        }
    }
}

/// Wiring of both fixes into `HotkeyManager`, read as source (driving it live
/// would post real Cmd+C/Cmd+V into the owner's input).
enum ClipboardProbeWiringGuardTests {
    static func run() {
        TestRunner.section("Double Shift clipboard/paste wiring — guarded restores, Telegram never written through AX")

        guard let text = SourceContract.require("Core/HotkeyManager.swift", "Clipboard probe wiring") else { return }

        // --- Bug A -----------------------------------------------------------
        if let pollBody = SourceContract.body(ofFunction: "private static func poll(", in: text) {
            TestRunner.assertTrue(
                pollBody.contains("ClipboardProbePolicy.poll("),
                "the probe's poll decides through ClipboardProbePolicy.poll (explicit result)"
            )
        } else {
            TestRunner.assertTrue(false, "ClipboardSelectionProbe.poll not found — test needs updating")
        }
        if let probeBody = SourceContract.body(ofFunction: "private func probeClipboardSelection()", in: text) {
            TestRunner.assertTrue(
                probeBody.contains("ClipboardProbePolicy.followUp("),
                "probeClipboardSelection decides restore/convert through ClipboardProbePolicy.followUp"
            )
            TestRunner.assertTrue(
                !probeBody.contains("if copied != nil"),
                "the old 'nil means untouched' gate is gone"
            )
            TestRunner.assertTrue(
                probeBody.contains("snapshot.restoreIfUnchanged(since: restoreChangeCount"),
                "the restore after an unusable copy is guarded by changeCount"
            )
            TestRunner.assertTrue(
                probeBody.contains("expectingChangeCount: changeCount"),
                "a converted probe copy is pasted only if no newer copy landed during conversion"
            )
        } else {
            TestRunner.assertTrue(false, "probeClipboardSelection not found — test needs updating")
        }
        // Every snapshot restore in the file goes through the changeCount guard: the only bare
        // `restore(to:` calls are the guard's own and handlePasteNoFormat's (guarded inline there).
        TestRunner.assertEqual(
            SourceContract.occurrences(of: ".restore(to: pasteboard)", in: text), 1,
            "the only unguarded restore call is handlePasteNoFormat's (guarded inline there)"
                + " — every Double Shift restore goes through restoreIfUnchanged"
        )
        if let guardBody = SourceContract.body(ofFunction: "func restoreIfUnchanged(since", in: text),
           let build = guardBody.range(of: "makeItems()"),
           let check = guardBody.range(of:
               "guard ClipboardProbePolicy.isUnchanged(currentChangeCount: pasteboard.changeCount, since: changeCount) else {"),
           let clear = guardBody.range(of: "pasteboard.clearContents()"),
           let bail = SourceContract.block(startingAt: "guard ClipboardProbePolicy.isUnchanged(", in: guardBody) {
            TestRunner.assertTrue(
                build.lowerBound < check.lowerBound && check.lowerBound < clear.lowerBound,
                "restoreIfUnchanged builds the items, THEN checks the changeCount, THEN clears"
            )
            TestRunner.assertTrue(
                bail.contains("return false") && !bail.contains("clearContents"),
                "a newer copy makes restoreIfUnchanged bail out without touching the pasteboard"
            )
            TestRunner.assertTrue(
                guardBody.contains("pasteboard.writeObjects(restoredItems)") && guardBody.contains("return restoredItems.isEmpty ||"),
                "restoreIfUnchanged reports the write's own result"
            )
        } else {
            TestRunner.assertTrue(false, "restoreIfUnchanged not found — test needs updating")
        }
        if let pasteBody = SourceContract.body(ofFunction: "private func pasteConverted(", in: text) {
            TestRunner.assertTrue(
                pasteBody.contains("let temporaryChangeCount = pasteboard.clearContents()"),
                "our generation is the count clearContents returned (a copy right after can't pass as ours)"
            )
            TestRunner.assertTrue(
                pasteBody.contains("guard pasteboard.setString("),
                "a failed pasteboard write posts no Cmd+V"
            )
            TestRunner.assertEqual(
                SourceContract.occurrences(of: "snapshot.restoreIfUnchanged(since: temporaryChangeCount", in: pasteBody), 3,
                "write failure, failed re-check and the delayed restore all use the guarded restore"
            )
            if let verifyBlock = SourceContract.block(startingAt: "guard verifyBeforePosting() else {", in: pasteBody),
               let verifyAt = pasteBody.range(of: "guard verifyBeforePosting() else {"),
               let lastCheck = pasteBody.range(of: "guard ClipboardProbePolicy.isUnchanged(currentChangeCount: pasteboard.changeCount, since: temporaryChangeCount)"),
               let post = pasteBody.range(of: "event.post(tap:") {
                TestRunner.assertTrue(
                    verifyAt.lowerBound < lastCheck.lowerBound && lastCheck.lowerBound < post.lowerBound,
                    "re-check, then 'still our generation', then Cmd+V — a newer copy is never pasted"
                )
                TestRunner.assertTrue(
                    verifyBlock.contains("return false") && !verifyBlock.contains("post("),
                    "a failed re-check returns without posting"
                )
            } else {
                TestRunner.assertTrue(false, "pasteConverted: verifyBeforePosting guard not found — test needs updating")
            }
            TestRunner.assertTrue(
                pasteBody.contains("+ 0.4") && !pasteBody.contains("+ 0.15")
                    && pasteBody.contains("pendingPasteRestore = {"),
                "the restore after a converted paste waits 0.4 s, like paste-no-format"
            )
            TestRunner.assertTrue(
                pasteBody.contains("restore="),
                "the restore outcome (done/skipped) is logged"
            )
        } else {
            TestRunner.assertTrue(false, "pasteConverted not found — test needs updating")
        }

        if let dsBody = SourceContract.body(ofFunction: "private func handleDoubleShift()", in: text),
           let deferBlock = SourceContract.block(startingAt: "if pendingPasteRestore != nil {", in: dsBody),
           let deferAt = dsBody.range(of: "if pendingPasteRestore != nil {"),
           let gameNote = dsBody.range(of: "noteDoubleShiftWhileActive()"),
           let chain = dsBody.range(of: "switch convertAXSelection()") {
            TestRunner.assertTrue(
                deferAt.lowerBound < gameNote.lowerBound && deferAt.lowerBound < chain.lowerBound,
                "a Double Shift during a due restore is deferred before game mode notes it and before the chain"
            )
            TestRunner.assertTrue(
                deferBlock.contains("doubleShiftAfterRestore = true") && deferBlock.contains("return"),
                "the deferred press is remembered, not run"
            )
            TestRunner.assertTrue(
                !dsBody.contains("flushPendingPasteRestore()"),
                "Double Shift never restores early (the app may not have read the paste yet)"
            )
        } else {
            TestRunner.assertTrue(false, "handleDoubleShift: deferral before the chain not found — test needs updating")
        }
        if let pasteBody = SourceContract.body(ofFunction: "private func pasteConverted(", in: text),
           let timer = SourceContract.block(startingAt: "DispatchQueue.main.asyncAfter(deadline: .now() + 0.4)", in: pasteBody),
           let flush = timer.range(of: "flushPendingPasteRestore()"),
           let rerun = timer.range(of: "handleDoubleShift()") {
            TestRunner.assertTrue(
                flush.lowerBound < rerun.lowerBound && timer.contains("doubleShiftAfterRestore = false"),
                "the restore timer restores first, then runs the deferred Double Shift once"
            )
        } else {
            TestRunner.assertTrue(false, "pasteConverted: restore timer / deferred re-run not found — test needs updating")
        }
        if let probeBody = SourceContract.body(ofFunction: "private func probeClipboardSelection()", in: text),
           let notSent = SourceContract.block(startingAt: "if !sent {", in: probeBody) {
            TestRunner.assertTrue(
                !notSent.contains("continueAfterSelectionPaths"),
                "a probe that could not run ends the gesture (no caret word / undo on an unseen selection)"
            )
        } else {
            TestRunner.assertTrue(false, "probeClipboardSelection: `if !sent` not found — test needs updating")
        }

        // --- Bug B -----------------------------------------------------------
        TestRunner.assertEqual(
            SourceContract.occurrences(of: "AXTextSelectionService.replaceSelectedText", in: text), 1,
            "exactly one AX selection write site (in convertAXSelection, after the paste-route gate)"
        )
        guard let axBody = SourceContract.body(ofFunction: "private func convertAXSelection()", in: text),
              let gate = axBody.range(of: "let pasteRoute = SelectionPasteApps.usesPasteRoute("),
              let write = axBody.range(of: "AXTextSelectionService.replaceSelectedText") else {
            TestRunner.assertTrue(false, "convertAXSelection: paste-route gate or AX write not found — test needs updating")
            return
        }
        TestRunner.assertTrue(
            gate.lowerBound < write.lowerBound,
            "the paste-route gate comes BEFORE the AX selection write"
        )
        if let convert = axBody.range(of: "convertedReplacement(for: selected)") {
            TestRunner.assertTrue(
                gate.lowerBound < convert.lowerBound,
                "the paste-route gate comes before conversion (an unconvertible selection must not reach Cmd+C)"
            )
        }
        if let gateBlock = SourceContract.block(startingAt: "if pasteRoute {", in: axBody) {
            TestRunner.assertTrue(
                gateBlock.contains("return pasteOverAXSelection("),
                "listed apps return through the paste route"
            )
            TestRunner.assertTrue(
                !gateBlock.contains("replaceSelectedText"),
                "listed apps never reach replaceSelectedText"
            )
        } else {
            TestRunner.assertTrue(false, "paste-route gate block not found — test needs updating")
        }

        guard let routeBody = SourceContract.body(ofFunction: "private func pasteOverAXSelection(", in: text) else {
            TestRunner.assertTrue(false, "pasteOverAXSelection not found — test needs updating")
            return
        }
        for forbidden in ["replaceSelectedText", "replaceRange", "swapLastWordInBuffer", "probeClipboardSelection",
                          "continueAfterSelectionPaths", "convertWordBeforeCaret", "undoLastCorrection"] {
            TestRunner.assertTrue(
                !routeBody.contains(forbidden),
                "the paste route never calls \(forbidden) (no AX write, no fallback to another word)"
            )
        }
        if let capture = routeBody.range(of: "let captured = AXSelectionCapture("),
           let convert = routeBody.range(of: "convertedReplacement(for: selected)") {
            TestRunner.assertTrue(
                capture.lowerBound < convert.lowerBound,
                "the selection range is captured before conversion"
            )
        } else {
            TestRunner.assertTrue(false, "paste route: capture or conversion not found — test needs updating")
        }
        TestRunner.assertTrue(
            routeBody.contains("expectingChangeCount: baseline"),
            "the paste route skips if the clipboard changed while it was snapshotted"
        )
        TestRunner.assertTrue(
            routeBody.contains("verifyBeforePosting: {"),
            "the re-check is handed to pasteConverted, which runs it after staging, before Cmd+V"
        )
        if let mismatch = SourceContract.block(startingAt: "guard SelectionPasteVerification.stillValid(", in: routeBody) {
            TestRunner.assertTrue(
                mismatch.contains("return false"),
                "a failed re-check vetoes the paste"
            )
        } else {
            TestRunner.assertTrue(false, "paste route: re-check guard not found — test needs updating")
        }
        if let notPasted = SourceContract.block(startingAt: "guard pasted else {", in: routeBody) {
            TestRunner.assertTrue(
                notPasted.contains("return .ended"),
                "no paste ends the gesture (never another path)"
            )
        } else {
            TestRunner.assertTrue(false, "paste route: `guard pasted` not found — test needs updating")
        }
        if let unconvertible = SourceContract.block(startingAt: "guard let target = convertedReplacement(for: selected)", in: routeBody) {
            TestRunner.assertTrue(
                unconvertible.contains("return .ended"),
                "an unconvertible selection in a listed app ends the gesture (no Cmd+C, no undo)"
            )
        } else {
            TestRunner.assertTrue(false, "paste route: conversion guard not found — test needs updating")
        }
        TestRunner.assertTrue(
            routeBody.contains("via: \"AX selection+paste\""),
            "the paste route logs its own success source"
        )

        if let dsBody = SourceContract.body(ofFunction: "private func handleDoubleShift()", in: text) {
            TestRunner.assertTrue(
                dsBody.contains("case .converted, .ended:"),
                "an ended gesture stops the Double Shift chain exactly like a conversion"
            )
        } else {
            TestRunner.assertTrue(false, "handleDoubleShift not found — test needs updating")
        }
    }
}
#endif
