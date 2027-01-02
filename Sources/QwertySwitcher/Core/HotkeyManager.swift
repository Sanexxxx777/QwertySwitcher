import Foundation
import CoreGraphics
import AppKit
import ApplicationServices

final class HotkeyManager {
    private let inputSourceManager: InputSourceManager
    private let languageDetector: LanguageDetector
    private let textReplacer: TextReplacer
    private let statsService: StatisticsService
    private let prefsService: PreferencesService
    private let exceptionsService: ExceptionsService
    /// `.shared` singleton by default — same DI seam as
    /// `KeyboardMonitor.gameMode` (gamemode-spec-20260831.md, wave 2).
    private let gameMode: GameModeState
    weak var keyboardMonitor: KeyboardMonitor?
    var switchUndoManager: SwitchUndoManager?

    // Shift state
    private var shiftState = ShiftStateTracker()
    private var shiftTapResolver = ShiftTapResolver()
    private var shiftDownTime: CFAbsoluteTime = 0
    private var anyKeyBetweenShifts = false
    private var anyModifierWithShift = false
    /// This Shift cycle's release must not register as a Single/Double Shift tap (plan 013 B:
    /// the late Shift of a chorded comma). Set by `suppressBareTapForCurrentShiftCycle`, cleared
    /// when a fresh Shift cycle starts and when this cycle's release has been seen. Unlike
    /// `anyKeyBetweenShifts` it leaves the L+R combo path alone.
    private var suppressTapThisShiftCycle = false
    // Commit a bare L+R gesture only after both keys are released. Typing
    // can arrive after the second Shift-down (field log 18.09.2026).
    private var pendingSplitShift = false
    private let actionScheduler: ((String, @escaping () -> Void) -> Void)?

    // L+R Shift combo — 21.08.2026 field incident: the combo fired on a
    // lone Shift press hours after the last real one, silently disabling
    // auto-switch for up to 2.5h (debug.log 15:31→18:03). `ShiftStateTracker`
    // has no ground truth for which physical key is down — it only flips a
    // flag per keycode transition, so ONE missed keyUp (secure input, a
    // Cmd+Tab/Space switch swallowing the release) latches it forever, and
    // the next solo Shift reads as "both held". `firstComboShiftTime` is
    // tracked separately from `shiftDownTime` (which the `.down` branch below
    // overwrites before this check runs, so by the time `bothDown` is true it
    // already holds the SECOND shift's time, not the first's).
    private var firstComboShiftTime: CFAbsoluteTime = 0
    private let comboWindow: CFAbsoluteTime = 0.5 // 500ms — real two-hand taps land well under this; a stuck model doesn't.
    /// Diagnostic-only: ms since the previous shift-down, logged on every
    /// transition so a stuck model is visible in the field log (`shift:` /
    /// `combo rejected:`) instead of only inferred from `auto-switch →` gaps.
    private var lastShiftDownLogTime: CFAbsoluteTime = 0

    // Double-tap detection
    private var pendingSingleShift: DispatchWorkItem?
    // 600ms (was 450): field 08–10.09.2026 — 15 lone Shift taps landed at
    // 450–600ms and 7 of them were immediately repeated as a successful
    // Double Shift, i.e. the gesture was meant and missed. Two bare taps with
    // no key in between is all the window gates, so the wider window costs
    // nothing on ordinary typing.
    private let doubleTapWindow: CFAbsoluteTime = 0.6
    private let maxShiftHoldForTap: CFAbsoluteTime = 0.4 // 400ms — users often hold slightly longer

    private var lastCapsLockEventTime: CFAbsoluteTime = 0
    /// The 0.4 s clipboard restore of the last Double Shift paste, while it is
    /// still due. A new Double Shift waits for it (`doubleShiftAfterRestore`),
    /// paste-no-format runs it first — so neither snapshots our temporary
    /// text as "the user's clipboard".
    private var pendingPasteRestore: (() -> Void)?
    private var pasteRestoreGeneration = 0
    private var doubleShiftAfterRestore = false
    private let actionWarnThreshold: CFAbsoluteTime = 0.05 // 50ms

    init(inputSourceManager: InputSourceManager, languageDetector: LanguageDetector,
         textReplacer: TextReplacer, statsService: StatisticsService,
         prefsService: PreferencesService,
         exceptionsService: ExceptionsService = ExceptionsService(),
         gameMode: GameModeState = .shared,
         actionScheduler: ((String, @escaping () -> Void) -> Void)? = nil) {
        self.inputSourceManager = inputSourceManager
        self.languageDetector = languageDetector
        self.textReplacer = textReplacer
        self.statsService = statsService
        self.prefsService = prefsService
        self.exceptionsService = exceptionsService
        self.gameMode = gameMode
        self.actionScheduler = actionScheduler
    }

    /// The ONE direct call to the per-app-profile check in this file (the
    /// wrapper's own body) — `hotkeysBlocked()` below and `handleDoubleShift`
    /// both route through THIS, never through `exceptionsService` directly.
    /// Structural guard: `GameModeSourceGuardTests`.
    private func profileBlocksHotkeys() -> Bool {
        exceptionsService.areHotkeysBlockedForCurrentApp()
    }

    /// Single Shift / L+R Shift combo choke point: per-app profile block OR
    /// the frontmost app being in Game Mode (gamemode-spec-20260831.md §2).
    /// Double Shift does NOT use this — it needs to tell the two reasons
    /// apart (a profile block stays silent, a Game Mode block gets a
    /// release-hatch and a log line — see `handleDoubleShift`), so it calls
    /// `profileBlocksHotkeys()` and `gameMode.isActiveForFrontmost()`
    /// separately instead.
    private func hotkeysBlocked() -> Bool {
        profileBlocksHotkeys() || gameMode.isActiveForFrontmost()
    }

    /// Whether a modifier present on THIS flagsChanged event disqualifies the
    /// shift press it's part of from ever resolving to a clean Shift-tap.
    /// Used both mid-hold (line ~56) and to seed a FRESH Shift-down (line
    /// ~81) — the seeded case is what closes the ghost-tap gap: Cmd already
    /// held when Shift goes down (e.g. Cmd+Shift+V) used to unconditionally
    /// reset `anyModifierWithShift = false` on that very down-transition,
    /// because `hadShiftHeld` is false on a fresh press and the mid-hold
    /// check at line ~56 never got a chance to run.
    static func modifierDisqualifiesShiftTap(_ flags: CGEventFlags) -> Bool {
        flags.contains(.maskCommand) || flags.contains(.maskControl) || flags.contains(.maskAlternate)
    }

    func handleFlagsChanged(_ event: CGEvent) {
        handleFlagsChanged(
            keycode: UInt16(event.getIntegerValueField(.keyboardEventKeycode)),
            flags: event.flags
        )
    }

    // Scalar event seam lets tests replay physical-event order without
    // creating synthetic CGEvents or changing the user's input source.
    func handleFlagsChanged(keycode: UInt16, flags: CGEventFlags,
                            now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) {
        let shiftPressed = flags.contains(.maskShift)

        let hadShiftHeld = shiftState.anyDown
        let shiftTransition = shiftState.transition(
            keycode: keycode, aggregateShiftPressed: shiftPressed
        )
        logShiftTransition(keycode: keycode, transition: shiftTransition, flags: flags)
        let otherModifierEvent = keycode != 56 && keycode != 60
        if otherModifierEvent || Self.modifierDisqualifiesShiftTap(flags) {
            pendingSplitShift = false
        }
        if shiftTransition == .suppressedRelease {
            if !shiftPressed {
                let shouldToggle = pendingSplitShift
                pendingSplitShift = false
                if shouldToggle && prefsService.isSplitShiftEnabled && !hotkeysBlocked() {
                    scheduleAction(branch: "toggleAutoSwitch") { [weak self] in
                        self?.handleLeftRightShift()
                    }
                }
            }
            return
        }

        // Only track "modifier appeared WHILE a shift is held" — otherwise a
        // stray Option-down 10 seconds earlier would permanently poison the
        // next shift-tap detection until a second shift happens to reset it.
        if hadShiftHeld
            && (otherModifierEvent || Self.modifierDisqualifiesShiftTap(flags)) {
            anyModifierWithShift = true
        }

        // CapsLock as layout switcher (keycode 57)
        let isCapsLock = keycode == 57
        if isCapsLock {
            if prefsService.isCapsLockSwitchEnabled,
               !hotkeysBlocked(),
               now - lastCapsLockEventTime > 0.15 {
                lastCapsLockEventTime = now
                scheduleAction(branch: "capsLock") { [weak self] in
                    self?.handleSingleShift()
                }
            }
            return
        }

        // Track Shift down/up
        if shiftTransition == .down {
            let wasAlreadyHeld = hadShiftHeld
            shiftDownTime = now
            // Clean slate for this shift-cycle. Without this, a stray Option/Cmd
            // press that happened before the shift (not concurrent) would have
            // left these flags set and poisoned the tap detection.
            if !wasAlreadyHeld {
                suppressTapThisShiftCycle = false
                anyKeyBetweenShifts = false
                anyModifierWithShift = Self.modifierDisqualifiesShiftTap(flags)
                // First half of a potential combo — see `firstComboShiftTime`
                // doc above. `shiftDownTime` isn't reusable here: it gets
                // overwritten by the SECOND shift's own `.down` a few lines up
                // by the time the combo check below runs.
                firstComboShiftTime = shiftDownTime
            }
        }

        // Left+Right Shift combo — toggle auto-switch
        if shiftState.bothDown && prefsService.isSplitShiftEnabled
            && !hotkeysBlocked() {
            let comboLatency = now - firstComboShiftTime
            guard comboLatency <= comboWindow else {
                // Rejected chord releases must not become a Double Shift.
                pendingSplitShift = false
                pendingSingleShift?.cancel()
                pendingSingleShift = nil
                shiftTapResolver.cancel()
                shiftDownTime = 0
                // The model thinks both keys are held, but the first one went
                // down too long ago to be a real two-hand tap — almost
                // certainly a stuck flag from an earlier missed keyUp (field
                // incident 21.08, see doc above). Skip the toggle; leave
                // `shiftState` untouched so it self-corrects on the next real
                // up/down for either key instead of risking a second wrong
                // guess (e.g. `suppressComboReleases()` would misattribute a
                // future genuine press of the stuck key as its own release).
                DebugLog.shared.log(
                    "HK",
                    "combo rejected: dt=\(Int((comboLatency * 1000).rounded()))ms"
                        + " > \(Int(comboWindow * 1000))ms",
                    level: .verbose
                )
                return
            }
            pendingSingleShift?.cancel()
            pendingSingleShift = nil
            shiftTapResolver.cancel()
            pendingSplitShift = !anyKeyBetweenShifts && !anyModifierWithShift
            DebugLog.shared.log("HK", "combo: waiting for release clean=\(pendingSplitShift)", level: .verbose)
            shiftState.suppressComboReleases()
            anyKeyBetweenShifts = false
            anyModifierWithShift = false
            // Wipe the tap timer so the following shift-release events don't
            // qualify as taps (holdDuration would look ~0 otherwise and fire a
            // ghost singleShift ~450ms later that flips the layout).
            shiftDownTime = 0
            firstComboShiftTime = 0
            return
        }

        // Shift released
        if shiftTransition == .up {
            let holdDuration = now - shiftDownTime
            let wasTap = holdDuration < maxShiftHoldForTap
                && !anyKeyBetweenShifts
                && !anyModifierWithShift
                && !suppressTapThisShiftCycle

            if wasTap {
                switch shiftTapResolver.registerTap(
                    doubleShiftEnabled: prefsService.isDoubleShiftEnabled
                ) {
                case .performDoubleNow:
                    pendingSingleShift?.cancel()
                    pendingSingleShift = nil
                    scheduleAction(branch: "doubleShift") { [weak self] in self?.handleDoubleShift() }

                case .waitForSecondTap:
                    pendingSingleShift?.cancel()
                    let work = DispatchWorkItem { [weak self] in
                        guard let self else { return }
                        if self.shiftTapResolver.expireFirstTap(),
                           self.prefsService.isSingleShiftEnabled {
                            self.scheduleAction(branch: "singleShift") { [weak self] in self?.handleSingleShift() }
                        }
                        self.pendingSingleShift = nil
                    }
                    pendingSingleShift = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + doubleTapWindow, execute: work)

                case .performSingleNow:
                    pendingSingleShift?.cancel()
                    pendingSingleShift = nil
                    if prefsService.isSingleShiftEnabled {
                        scheduleAction(branch: "singleShift") { [weak self] in self?.handleSingleShift() }
                    }
                }
            }

            anyKeyBetweenShifts = false
            anyModifierWithShift = false
            suppressTapThisShiftCycle = false
        }
    }

    /// The Shift currently held is not a tap gesture: its release must not feed Single/Double
    /// Shift. Narrower than `markKeyPressed()`, which also sets `anyKeyBetweenShifts` and so
    /// would disqualify a following L+R Shift combo. Cancelling an OLDER pending tap is the
    /// caller's job (a keyDown already did, via `markKeyPressed`).
    func suppressBareTapForCurrentShiftCycle() {
        suppressTapThisShiftCycle = true
    }

    func markKeyPressed() {
        pendingSplitShift = false
        anyKeyBetweenShifts = true
        // If a key was pressed, the pending single shift was a real Shift usage, cancel it
        pendingSingleShift?.cancel()
        pendingSingleShift = nil
        shiftTapResolver.cancel()
    }

    /// Defers a hotkey action (Single/Double Shift) so it NEVER runs nested
    /// inside the CGEventTap callback's own call stack — the callback that
    /// recognized "a shift-tap gesture just completed" always returns
    /// immediately (task: "Double Shift... разрешено выполнить асинхронно").
    /// AX/clipboard/TIS work inside `action` still eventually runs on the
    /// same main run loop (Apple's AXUIElement API has no async/cancellable
    /// variant, so full background execution isn't safe here without a
    /// wider thread-safety audit of `InputSourceManager`/`LanguageDetector` —
    /// out of scope for this pass), so this alone doesn't bound worst-case
    /// latency. Logging when it runs slow at least makes a regression
    /// observable instead of silently reproducing the original bug
    /// (task: "защита от повторения").
    private func scheduleAction(branch: String, _ action: @escaping () -> Void) {
        if let actionScheduler {
            actionScheduler(branch, action)
            return
        }
        DispatchQueue.main.async { [actionWarnThreshold] in
            let start = CFAbsoluteTimeGetCurrent()
            action()
            let elapsed = CFAbsoluteTimeGetCurrent() - start
            guard elapsed > actionWarnThreshold else { return }
            DebugLog.shared.log(
                "HK",
                "WARNING: slow \(branch) action \(Int((elapsed * 1000).rounded()))ms"
                    + " — likely blocked on AX/clipboard IPC to the focused app"
            )
        }
    }

    /// Field diagnostic for the 21.08 stuck-combo incident: `ShiftStateTracker`
    /// had no visibility at all before this — every conclusion about it came
    /// from inference, not a log line. `model` is `shiftState.leftDown/rightDown`
    /// AFTER this transition applied; `bits` are the raw device-dependent
    /// flag bits (NX_DEVICE{L,R}SHIFTKEYMASK-ish) straight off the event —
    /// logged so a future fix can check they actually reflect physical state
    /// on this macOS before anything depends on them. Only real shift-key
    /// events reach here: `transition()` returns `.none` immediately for any
    /// other keycode, so this can't double the per-keystroke log volume.
    private func logShiftTransition(keycode: UInt16, transition: ShiftStateTracker.Transition, flags: CGEventFlags) {
        guard transition != .none else { return }
        let model = (shiftState.leftDown ? "L" : "-") + (shiftState.rightDown ? "R" : "-")
        let bits = String(format: "0x%02x", flags.rawValue & 0xff)
        let t: String
        switch transition {
        case .down: t = "down"
        case .up: t = "up"
        case .suppressedRelease: t = "suppressed"
        case .none: t = "none"
        }
        var dtSuffix = ""
        if transition == .down {
            if lastShiftDownLogTime > 0 {
                let dt = CFAbsoluteTimeGetCurrent() - lastShiftDownLogTime
                dtSuffix = " dt=\(Int((dt * 1000).rounded()))ms"
            }
            lastShiftDownLogTime = CFAbsoluteTimeGetCurrent()
        }
        DebugLog.shared.log("HK", "shift: kc=\(keycode) t=\(t) model=\(model) bits=\(bits)\(dtSuffix)", level: .verbose)
    }

    // MARK: - Single Shift: switch layout

    private func handleSingleShift() {
        // Same guard `handleDoubleShift` already has: a correction elsewhere
        // may be mid-flight (backspacing/retyping) — switching the active
        // layout out from under it would corrupt that transaction.
        guard keyboardMonitor?.isPaused != true else { return }
        guard !hotkeysBlocked() else { return }
        let layouts = languageDetector.activeLayouts
        guard layouts.count >= 2, let current = inputSourceManager.currentLayout else { return }

        // Prefer jumping to a layout with a DIFFERENT language.
        // This avoids bouncing between e.g. ABC and U.S. (both "en").
        let target: KeyboardLayout
        if let nextDifferentLang = layouts.first(where: { $0.languageCode != current.languageCode }) {
            target = nextDifferentLang
        } else {
            let currentIndex = layouts.firstIndex(where: { $0.id == current.id }) ?? 0
            target = layouts[(currentIndex + 1) % layouts.count]
        }
        guard inputSourceManager.switchToAndVerify(target, selfInitiated: false) else {
            DebugLog.shared.log("HK", "singleShift aborted: layout switch verification failed")
            return
        }

        DebugLog.shared.log("HK", "singleShift: \(current.languageCode)→\(target.languageCode)")
        statsService.recordShiftSwitch()
        SoundService.shared.playSwitch(targetLanguageCode: target.languageCode, prefsService: prefsService)
        NotificationCenter.default.post(name: .statsUpdated, object: nil)
    }

    // MARK: - Double Shift: convert selection / last word / word before caret

    /// Priority chain:
    ///  1. Selected text via the Accessibility API (no side effect). In
    ///     `SelectionPasteApps` (Telegram) it is pasted over with Cmd+V
    ///     instead of written through AX — see `pasteOverAXSelection`.
    ///  2. Internal buffer + last-word history — BEFORE the clipboard probe:
    ///     the probe's synthetic Cmd+C reaches kitty-protocol terminals as a
    ///     CSI sequence in the input stream (see handleDoubleShift).
    ///  3. Clipboard probe for selections the AX tree doesn't expose
    ///     (Electron, some terminals — see v0.2.0 hotfix notes).
    ///  4. Word immediately before the caret, via Accessibility (no keyboard
    ///     hack — NEVER Shift+Option+Left, that is exactly what broke this
    ///     feature in the v0.2.0 hotfix).
    ///  5. Undo the last correction (existing fallback, ungated).
    private func handleDoubleShift() {
        DebugLog.shared.log("HK", "doubleShift triggered")
        // The previous paste's restore is still due (≤0.4 s): running now would
        // snapshot our temporary text, and restoring early could pull the
        // clipboard from under an app that has not read the paste yet. Re-run
        // right after the restore — before any guard, so game mode notes the
        // press once.
        if pendingPasteRestore != nil {
            doubleShiftAfterRestore = true
            DebugLog.shared.log("HK", "doubleShift deferred until the previous paste's clipboard restore")
            return
        }
        guard keyboardMonitor?.isPaused != true else { return }
        guard keyboardMonitor?.isSecureInputActive != true else {
            DebugLog.shared.log("HK", "doubleShift blocked: secure input")
            return
        }
        guard !profileBlocksHotkeys() else { return }          // per-app profile: silent, user configured it
        if gameMode.isActiveForFrontmost() {
            guard gameMode.noteDoubleShiftWhileActive() else {
                DebugLog.shared.log("HK", "doubleShift blocked: game mode — press again within 8s to release")
                return
            }
            DebugLog.shared.log("HK", "doubleShift released game mode (second press within 8s)")
        }

        switch convertAXSelection() {
        case .converted, .ended:
            return
        case .selectionUnwritable:
            // A selection EXISTS, we just can't write it through AX. The
            // buffer/history step below must be skipped entirely: after a
            // mouse selection the history slot still holds an unrelated older
            // word (log: "buffer wiped: reason=mouse-click … history=1"), and
            // converting that instead of what the user highlighted is worse
            // than doing nothing. The clipboard probe is the only path that
            // can still reach the actual selection — including in
            // kitty-protocol terminals, where its Cmd+C costs a stray CSI
            // sequence in the input stream. That price is worth paying only
            // here, where the alternative is the feature not working at all.
            probeClipboardSelection()
            return
        case .noSelection:
            break
        case .caretOnly:
            // A plain caret in a Telegram-class app: freshly typed keys first,
            // then the caret word in this same main-thread pass — no Cmd+C (it
            // can copy nothing), so no key can land in between and change
            // which word it is.
            if keyboardMonitor?.swapLastWordInBuffer() == true { return }
            continueAfterSelectionPaths(retypeAllowed: true)
            return
        }
        // Freshly typed keys convert with no side effect and are the dominant
        // live case — they must run BEFORE the clipboard probe. The probe
        // posts a synthetic Cmd+C, and kitty-protocol terminals deliver that
        // into the app's INPUT stream as `CSI 99;9u`/`CSI 1089;9u` (byte log
        // 09.08.2026: one before every replacement burst) — Claude Code's
        // parser stumbled over it and ate an adjacent backspace, which is
        // exactly what the accumulating dots ("...../exit") were made of.
        // A selection can't coexist with a live run: both mouse clicks and
        // caret-moving keys wipe it, so nothing is lost by reordering.
        if keyboardMonitor?.swapLastWordInBuffer() == true { return }
        // A correction nothing has touched since (a click, an arrow key or a shortcut drops the
        // record, so there is no selection either): take it back before asking the clipboard.
        // VS Code-class editors answer Cmd+C over an empty selection with the whole LINE, and the
        // probe pasted a converted copy of it instead of undoing (audit 02.01.2027).
        if keyboardMonitor?.switchUndoManager.canUndo == true, keyboardMonitor?.undoLastCorrection() == true { return }
        probeClipboardSelection()
    }

    /// Outcome of the AX-selection step — `selectionUnwritable` is what keeps
    /// the caller from handing a live selection to the buffer/history path.
    enum AXSelectionOutcome {
        case converted
        /// A selection existed and the gesture stops here unconverted: every
        /// later path (buffer/history, clipboard, caret word, undo) would hit
        /// something other than what the user selected.
        case ended
        case selectionUnwritable
        case noSelection
        /// `SelectionPasteApps` only: AX shows a plain caret (range readable,
        /// length 0). Cmd+C can copy nothing there (Telegram then clears the
        /// clipboard), so the probe is skipped.
        case caretOnly
    }

    private func convertAXSelection() -> AXSelectionOutcome {
        guard let element = AXTextSelectionService.focusedElement() else { return .noSelection }
        // Telegram-class apps: the AX write itself destroys the selection (see
        // `SelectionPasteApps`), so it is never attempted there, and their
        // gesture never leaves the selection step while a selection exists.
        let owner = AXTextSelectionService.bundleIdentifier(of: element)
        let pasteRoute = SelectionPasteApps.usesPasteRoute(bundleID: owner)
        guard let selected = AXTextSelectionService.selectedText(element) else {
            guard pasteRoute, let range = AXTextSelectionService.selectionRange(element) else { return .noSelection }
            // A positive range whose text can't be read is still a live
            // selection: buffer/history would convert an unrelated word.
            if range.length > 0 {
                DebugLog.shared.log("HK", "doubleShift: selection text unreadable — gesture ended app=\(owner ?? "?")")
                return .ended
            }
            return .caretOnly
        }
        if pasteRoute {
            return pasteOverAXSelection(selected, in: element, app: owner ?? "?")
        }
        // From here on a selection demonstrably exists, so every failure below
        // is `selectionUnwritable`, never `noSelection`.
        guard let target = convertedReplacement(for: selected), target.text != selected else {
            return .selectionUnwritable
        }
        if case .failed(let step, let error) = AXTextSelectionService.replaceSelectedText(target.text, in: element) {
            DebugLog.shared.log(
                "HK", "doubleShift: AX selection write failed: \(step.rawValue) err=\(error.rawValue) app=\(owner ?? "?")"
            )
            return .selectionUnwritable
        }
        // `.success` from AXUIElementSetAttributeValue means "the app accepted
        // the message", NOT "the text changed" — Electron/Chromium fields and
        // terminals routinely answer success and leave the selection exactly
        // as it was. Owner, 13.08.2026: three Double Shifts in a row on the
        // same selection, each logged "via AX selection: len=6 target=ru" with
        // the target never flipping to en — i.e. nothing was ever replaced,
        // while the reported success stopped the chain before the clipboard
        // probe that WOULD have worked. So the write is verified by reading
        // back: unchanged selection = failure, fall through.
        if let after = AXTextSelectionService.selectedText(element), after == selected {
            let app = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?"
            DebugLog.shared.log(
                "HK",
                "doubleShift: AX selection write reported success but the text is unchanged"
                    + " — falling through to the clipboard probe (app=\(app))"
            )
            return .selectionUnwritable
        }
        recordDoubleShiftSuccess(via: "AX selection", length: selected.count, targetLayout: target.layout)
        // Mechanism B classify-hook (learning_spec.md) — call only, no
        // conversion logic touched. `selected` never reaches
        // `LearnedWordsStore` (that gate lives in `KeyboardMonitor`); this
        // exists so a revert/toggle via selection is still recognized
        // instead of leaving stale tracker state armed for a later gesture.
        if let sourceLang = LanguageDetector.dominantScriptLanguageCode(selected) {
            keyboardMonitor?.classifyDoubleShiftGesture(
                word: selected, sourceLang: sourceLang, targetLang: target.layout.languageCode, via: "selection"
            )
        }
        return .converted
    }

    /// `SelectionPasteApps` route: the selection's text is already known from
    /// AX, so no Cmd+C is needed — the converted text is pasted over the live
    /// selection with Cmd+V, which goes through the app's own input model.
    /// The selection (range + text) is captured BEFORE any work and re-checked
    /// after the pasteboard is staged, right before Cmd+V; any mismatch, and an
    /// unconvertible selection, ENDS the gesture: the buffer/history, clipboard,
    /// caret-word and undo paths would all hit a different word. No re-read
    /// after the paste counts as proof — the app applies it asynchronously.
    private func pasteOverAXSelection(_ selected: String, in element: AXUIElement, app: String) -> AXSelectionOutcome {
        guard let range = AXTextSelectionService.selectionRange(element), range.length > 0 else {
            DebugLog.shared.log("HK", "doubleShift: selection range unreadable — gesture ended app=\(app)")
            return .ended
        }
        let captured = AXSelectionCapture(location: range.location, length: range.length, text: selected)
        guard let target = convertedReplacement(for: selected), target.text != selected else {
            DebugLog.shared.log("HK", "doubleShift: selection not convertible — gesture ended app=\(app)")
            return .ended
        }

        // The generation read BEFORE the snapshot: a copy landing while it is
        // taken makes pasteConverted skip instead of clobbering that copy.
        let baseline = NSPasteboard.general.changeCount
        guard let snapshot = PasteboardSnapshot.capture(NSPasteboard.general) else {
            DebugLog.shared.log("HK", "doubleShift: clipboard unreadable — gesture ended app=\(app)")
            return .ended
        }
        let pasted = pasteConverted(
            target.text, restoring: snapshot,
            toPid: AXTextSelectionService.overlayTargetPid(element), expectingChangeCount: baseline,
            verifyBeforePosting: {
                let current = AXTextSelectionService.focusedElement()
                let currentCapture = current.flatMap { focused -> AXSelectionCapture? in
                    guard let range = AXTextSelectionService.selectionRange(focused),
                          let text = AXTextSelectionService.selectedText(focused) else { return nil }
                    return AXSelectionCapture(location: range.location, length: range.length, text: text)
                }
                let sameElement = current.map { CFEqual($0, element) } ?? false
                guard SelectionPasteVerification.stillValid(
                    captured: captured, sameElement: sameElement, current: currentCapture
                ) else {
                    DebugLog.shared.log("HK", "doubleShift: selection changed before paste (sameElement=\(sameElement))")
                    return false
                }
                return true
            }
        )
        guard pasted else {
            DebugLog.shared.log("HK", "doubleShift: paste route — gesture ended app=\(app)")
            return .ended
        }
        recordDoubleShiftSuccess(via: "AX selection+paste", length: selected.count, targetLayout: target.layout)
        // Mechanism B classify-hook — see `convertAXSelection`'s.
        if let sourceLang = LanguageDetector.dominantScriptLanguageCode(selected) {
            keyboardMonitor?.classifyDoubleShiftGesture(
                word: selected, sourceLang: sourceLang, targetLang: target.layout.languageCode, via: "selection"
            )
        }
        return .converted
    }

    private func probeClipboardSelection() {
        // Overlay panels (Spotlight): the probe's Cmd+C posted to the session
        // tap lands in the frontmost app behind the panel — with a Cyrillic
        // layout active Ghostty doesn't match Cmd+кириллица as Copy and
        // PRINTS "с" instead (09.08 field report). Deliver to the field's
        // own process in that case.
        let overlayPid = AXTextSelectionService.focusedElement()
            .flatMap { AXTextSelectionService.overlayTargetPid($0) }
        if let overlayPid {
            DebugLog.shared.log("HK", "clipboard probe: overlay delivery to pid=\(overlayPid)")
        }
        let sent = ClipboardSelectionProbe.probe(toPid: overlayPid) { [weak self] result, snapshot in
            guard let self else { return }
            var restoreChangeCount: Int?
            switch ClipboardProbePolicy.followUp(for: result) {
            case .convert(let copied, let changeCount):
                if let target = self.convertedReplacement(for: copied) {
                    // false = a newer copy landed, or the pasteboard write
                    // failed; pasteConverted already left the clipboard right.
                    guard self.pasteConverted(
                        target.text, restoring: snapshot, toPid: overlayPid, expectingChangeCount: changeCount,
                        verifyBeforePosting: { true }
                    ) else { return }
                    self.recordDoubleShiftSuccess(via: "clipboard selection", length: copied.count, targetLayout: target.layout)
                    // Mechanism B classify-hook — see `convertAXSelection`'s.
                    if let sourceLang = LanguageDetector.dominantScriptLanguageCode(copied) {
                        self.keyboardMonitor?.classifyDoubleShiftGesture(
                            word: copied, sourceLang: sourceLang, targetLang: target.layout.languageCode, via: "clipboard"
                        )
                    }
                    return
                }
                // A real selection we can't/shouldn't convert (URL-like text,
                // already correct): restore what our Cmd+C clobbered.
                restoreChangeCount = changeCount
            case .restoreThenContinue(let changeCount):
                // The app wrote the pasteboard without usable text — Telegram
                // clears it on Cmd+C over an empty selection. Not restoring
                // here is what left the user's clipboard empty (27.11.2026).
                restoreChangeCount = changeCount
            case .continueUntouched:
                break
            }
            if let restoreChangeCount {
                let restored = snapshot.restoreIfUnchanged(since: restoreChangeCount, on: NSPasteboard.general)
                DebugLog.shared.log("HK", "clipboard probe: nothing to convert, restore=\(restored ? "done" : "skipped")")
            }
            // After the probe's wait a key may have changed the word: never retype
            // a caret word chosen after the gesture.
            self.continueAfterSelectionPaths(retypeAllowed: false)
        }
        if !sent {
            // Clipboard unreadable or changing under us: no Cmd+C, and the
            // gesture ends — caret word / undo could hit something other than
            // a selection the probe never got to see.
            DebugLog.shared.log("HK", "clipboard probe: clipboard unreadable — not sent, gesture ended")
        }
    }

    /// `retypeAllowed`: only the synchronous `.caretOnly` pass may erase and
    /// retype a caret word in a listed app (`convertWordBeforeCaret`).
    private func continueAfterSelectionPaths(retypeAllowed: Bool) {
        if convertWordBeforeCaret(retypeAllowed: retypeAllowed) { return }
        if keyboardMonitor?.undoLastCorrection() == true { return }
        // Bundle ID logged here (nowhere else in the Double Shift chain) so a
        // recurring "nothing found" pattern for one specific app is
        // diagnosable from the log alone — AX often can't see into web
        // content (Electron/Chromium apps don't build a full accessibility
        // tree unless an assistive technology like VoiceOver is active).
        let app = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?"
        DebugLog.shared.log("HK", "doubleShift: no selection/buffer/history/caret word — skip app=\(app)")
    }

    private func convertWordBeforeCaret(retypeAllowed: Bool) -> Bool {
        guard let element = AXTextSelectionService.focusedElement(),
              let (text, caret) = AXTextSelectionService.valueAndCaret(element),
              let extracted = CaretWordExtractor.wordBeforeCaret(text: text, caretUTF16Offset: caret) else { return false }
        guard let target = convertedReplacement(for: extracted.word) else { return false }
        // Telegram-class apps refuse the AX text write here too (field 27.11:
        // `text set err=-25200`): erase + retype instead. Started or not, the
        // gesture ends — undo would hit an older correction.
        if SelectionPasteApps.usesPasteRoute(bundleID: AXTextSelectionService.bundleIdentifier(of: element)) {
            guard retypeAllowed else {
                DebugLog.shared.log("HK", "doubleShift: caret word after the clipboard probe — gesture ended")
                return true
            }
            let word = extracted.word
            let caretEnd = extracted.utf16Range.location + extracted.utf16Range.length
            // Right before the first backspace: same element, same caret, same word.
            let stillThere: () -> Bool = {
                guard let now = AXTextSelectionService.focusedElement(), CFEqual(now, element),
                      let (text, caret) = AXTextSelectionService.valueAndCaret(now), caret == caretEnd else { return false }
                return CaretWordExtractor.wordBeforeCaret(text: text, caretUTF16Offset: caret)?.word == word
            }
            let started = keyboardMonitor?.retypeWordBeforeCaret(
                word, as: target.text, targetLayout: target.layout, stillThere: stillThere
            ) { [weak self] result in
                guard let self, result == .success else { return }
                // The replacer already switched and verified the layout; switching
                // again here could undo a change the user made during the retype.
                self.recordDoubleShiftSuccess(
                    via: "caret word retype", length: word.count, targetLayout: target.layout, switchLayout: false
                )
                // Mechanism B classify-hook — see `convertAXSelection`'s.
                if let sourceLang = LanguageDetector.dominantScriptLanguageCode(word) {
                    self.keyboardMonitor?.classifyDoubleShiftGesture(
                        word: word, sourceLang: sourceLang, targetLang: target.layout.languageCode, via: "caret"
                    )
                }
            } ?? false
            if !started {
                DebugLog.shared.log("HK", "doubleShift: caret word not retyped — gesture ended")
            }
            return true
        }
        if case .failed(let step, let error) = AXTextSelectionService.replaceRange(
            extracted.utf16Range, with: target.text, in: element
        ) {
            let app = AXTextSelectionService.bundleIdentifier(of: element) ?? "?"
            DebugLog.shared.log(
                "HK", "doubleShift: AX caret-word write failed: \(step.rawValue) err=\(error.rawValue) app=\(app)"
            )
            return false
        }
        recordDoubleShiftSuccess(via: "AX caret word", length: extracted.word.count, targetLayout: target.layout)
        // Mechanism B classify-hook — see `convertAXSelection`'s.
        if let sourceLang = LanguageDetector.dominantScriptLanguageCode(extracted.word) {
            keyboardMonitor?.classifyDoubleShiftGesture(
                word: extracted.word, sourceLang: sourceLang, targetLang: target.layout.languageCode, via: "caret"
            )
        }
        return true
    }

    /// Picks the target layout + converted text for text we only have as a
    /// rendered string (no original keystrokes: AX selection, clipboard, word
    /// before caret). The source layout is determined from the text's OWN
    /// script (Cyrillic vs Latin, `LanguageDetector.dominantScriptLanguageCode`)
    /// — NEVER from the currently active layout, which may have nothing to do
    /// with what produced this text (see `MarzheDoubleShiftRegressionTests`: the active
    /// layout can drift between typing and pressing Double Shift). Prefers
    /// the scored `LanguageDetector.detect` path — same calibration as every
    /// other correction — by reconstructing the keystrokes that would have
    /// typed `text` on the detected source layout; falls back to a blind swap
    /// to "the other" active layout when that reconstruction isn't possible
    /// (mixed content) or the detector sees no reason to switch. Returns nil
    /// (logged) when the text has no letters at all — nothing to guess from.
    private func convertedReplacement(for text: String) -> (text: String, layout: KeyboardLayout)? {
        let layouts = languageDetector.activeLayouts
        guard layouts.count >= 2 else { return nil }
        guard let scriptLanguageCode = LanguageDetector.dominantScriptLanguageCode(text) else {
            DebugLog.shared.log("HK", "doubleShift: text has no letters — can't tell source layout, skip")
            return nil
        }
        guard let sourceLayout = layouts.first(where: { $0.languageCode == scriptLanguageCode }) else { return nil }

        if let keystrokes = LayoutTextConverter.keystrokes(
            for: text, typedOn: sourceLayout, inputSourceManager: inputSourceManager
        ), case .switchTo(let layout, let word) = languageDetector.detectWithoutRecording(keystrokes: keystrokes, typedLayout: sourceLayout) {
            return (word, layout)
        }

        guard let other = layouts.first(where: { $0.id != sourceLayout.id }) else { return nil }
        let converted = LayoutTextConverter.convert(
            text, from: sourceLayout, to: other, inputSourceManager: inputSourceManager
        )
        guard !converted.isEmpty, converted != text else { return nil }
        return (converted, other)
    }

    private func recordDoubleShiftSuccess(via source: String, length: Int, targetLayout: KeyboardLayout,
                                          switchLayout: Bool = true) {
        // Text is already converted at this point — a failed verification
        // here just means the input source stays on the old layout while the
        // (already-correct) text remains fixed; not worth aborting over.
        if switchLayout { _ = inputSourceManager.switchToAndVerify(targetLayout) }
        statsService.recordOptionSwitch()
        SoundService.shared.playSwitch(targetLanguageCode: targetLayout.languageCode, prefsService: prefsService)
        NotificationCenter.default.post(name: .statsUpdated, object: nil)
        DebugLog.shared.log("HK", "doubleShift via \(source): len=\(length) target=\(targetLayout.languageCode)")
    }

    /// Pastes `text` with Cmd+V and puts `snapshot` back 0.4 s later. Returns
    /// false when nothing was posted:
    /// - `expected` is no longer on the pasteboard — a newer copy landed
    ///   meanwhile; it is left alone;
    /// - the pasteboard write failed, or `verifyBeforePosting` said no — the
    ///   user's clipboard goes back at once;
    /// - the pasteboard changed after staging — someone else's copy, no paste.
    /// `verifyBeforePosting` runs after staging so the check sits as close to
    /// Cmd+V as possible (snapshot and staging are pasteboard IPC).
    private func pasteConverted(_ text: String, restoring snapshot: PasteboardSnapshot,
                                toPid pid: pid_t? = nil, expectingChangeCount expected: Int? = nil,
                                verifyBeforePosting: () -> Bool) -> Bool {
        let pasteboard = NSPasteboard.general
        let src = CGEventSource(stateID: .hidSystemState)
        guard let kd = CGEvent(keyboardEventSource: src, virtualKey: 9, keyDown: true),
              let ku = CGEvent(keyboardEventSource: src, virtualKey: 9, keyDown: false) else {
            DebugLog.shared.log("HK", "doubleShift paste: Cmd+V events unavailable — skipped")
            return false
        }
        for event in [kd, ku] {
            event.flags = .maskCommand
            SyntheticEventMarker.mark(event)
        }
        if let expected, !ClipboardProbePolicy.isUnchanged(currentChangeCount: pasteboard.changeCount,
                                                           since: expected) {
            DebugLog.shared.log("HK", "doubleShift paste: pasteboard changed meanwhile — skipped")
            return false
        }
        // The count clearContents returns marks the generation as ours; a copy
        // landing after it gets a new count (and makes setString fail).
        let temporaryChangeCount = pasteboard.clearContents()
        guard pasteboard.setString(text, forType: .string) else {
            let restored = snapshot.restoreIfUnchanged(since: temporaryChangeCount, on: pasteboard)
            DebugLog.shared.log("HK", "doubleShift paste: pasteboard write failed, restore=\(restored ? "done" : "skipped")")
            return false
        }
        guard verifyBeforePosting() else {
            let restored = snapshot.restoreIfUnchanged(since: temporaryChangeCount, on: pasteboard)
            DebugLog.shared.log("HK", "doubleShift paste: not posted, restore=\(restored ? "done" : "skipped")")
            return false
        }
        guard ClipboardProbePolicy.isUnchanged(currentChangeCount: pasteboard.changeCount, since: temporaryChangeCount) else {
            DebugLog.shared.log("HK", "doubleShift paste: pasteboard changed before Cmd+V — not posted")
            return false
        }
        for event in [kd, ku] {
            if let pid { event.postToPid(pid) } else { event.post(tap: .cgAnnotatedSessionEventTap) }
        }
        // Same 0.4 s budget and changeCount guard as handlePasteNoFormat below:
        // a slow app must read our text before it goes, and a copy the user
        // makes meanwhile must survive (the old 0.15 s restore was unconditional).
        // A new Double Shift inside the 0.4 s runs it early (`flushPendingPasteRestore`).
        pasteRestoreGeneration += 1
        let generation = pasteRestoreGeneration
        pendingPasteRestore = {
            let restored = snapshot.restoreIfUnchanged(since: temporaryChangeCount, on: pasteboard)
            DebugLog.shared.log("HK", "doubleShift paste: restore=\(restored ? "done" : "skipped")")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, self.pasteRestoreGeneration == generation else { return }
            self.flushPendingPasteRestore()
            if self.doubleShiftAfterRestore {
                self.doubleShiftAfterRestore = false
                self.handleDoubleShift()
            }
        }
        return true
    }

    /// Runs the still-due restore of the last Double Shift paste now — the
    /// 0.4 s timer, and paste-no-format (a three-modifier chord: the app has
    /// read the paste by then).
    private func flushPendingPasteRestore() {
        guard let restore = pendingPasteRestore else { return }
        pendingPasteRestore = nil
        restore()
    }

    // MARK: - Left+Right Shift: toggle auto-switch

    private func handleLeftRightShift() {
        prefsService.isAutoSwitchEnabled.toggle()
        let enabled = prefsService.isAutoSwitchEnabled
        SoundService.shared.playToggle(enabled: enabled, prefsService: prefsService)
        NotificationCenter.default.post(name: .autoSwitchToggled, object: nil)

        if enabled {
            StatusIndicatorController.shared.showEnabled()
        } else {
            StatusIndicatorController.shared.showDisabled()
        }

        // No NSLog here: it is a synchronous IPC hop to logd and it duplicated
        // the DebugLog line below (DebugLog writes asynchronously).
        DebugLog.shared.log("HK", "auto-switch → \(enabled ? "ON" : "OFF") (combo)")
    }

    // MARK: - Cmd+Shift+V

    @discardableResult
    func handlePasteNoFormat(completion: @escaping () -> Void) -> Bool {
        flushPendingPasteRestore()
        let pasteboard = NSPasteboard.general
        guard let str = pasteboard.string(forType: .string) else { return false }

        // Only strip formatting if there's formatting to strip. A pasteboard
        // that already carries nothing but plain text needs no
        // clear/set/restore cycle at all — a plain Cmd+V already pastes
        // exactly what "no format" is asking for, and skipping the
        // substitution avoids a pointless clipboard flicker for what is the
        // common case (copy from a terminal, another plain-text field, etc).
        let flavors = pasteboard.pasteboardItems?.reduce(into: Set<NSPasteboard.PasteboardType>()) {
            $0.formUnion($1.types)
        } ?? []
        let onlyPlainText = flavors.subtracting([.string]).isEmpty

        var restoreSnapshot: PasteboardSnapshot?
        var temporaryChangeCount = pasteboard.changeCount
        if !onlyPlainText {
            let snapshot = PasteboardSnapshot(pasteboard: pasteboard)
            pasteboard.clearContents()
            pasteboard.setString(str, forType: .string)
            temporaryChangeCount = pasteboard.changeCount
            restoreSnapshot = snapshot
        }
        DebugLog.shared.log(
            "HK",
            "paste-no-format: len=\(str.count) flavors=\(flavors.count) substituted=\(onlyPlainText ? "N" : "Y")"
        )

        let src = CGEventSource(stateID: .hidSystemState)
        let kd = CGEvent(keyboardEventSource: src, virtualKey: 9, keyDown: true)
        kd?.flags = .maskCommand
        if let kd { SyntheticEventMarker.mark(kd) }
        kd?.post(tap: .cgAnnotatedSessionEventTap)
        let ku = CGEvent(keyboardEventSource: src, virtualKey: 9, keyDown: false)
        ku?.flags = .maskCommand // symmetric flags — some Electron apps rely on it
        if let ku { SyntheticEventMarker.mark(ku) }
        ku?.post(tap: .cgAnnotatedSessionEventTap)

        // Widened 0.15s → 0.4s: some apps (Electron/webviews especially)
        // process a paste slower than the old fixed budget, and restoring
        // the original clipboard mid-paste raced the app's own read of it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            // Do not overwrite a clipboard change made by the user or target app
            // while the paste was in flight.
            var didRestore = false
            if let restoreSnapshot, pasteboard.changeCount == temporaryChangeCount {
                restoreSnapshot.restore(to: pasteboard)
                didRestore = true
            }
            DebugLog.shared.log("HK", "restore=\(didRestore ? "done" : "skipped")")
            completion()
        }
        return true
    }
}

/// Clipboard-based selection fallback for apps whose AX tree doesn't expose
/// `kAXSelectedTextAttribute` (Electron/some terminals). Sends Cmd+C, polls
/// `NSPasteboard.changeCount` instead of a blind sleep, and never sends
/// Shift+Option+Left or any other caret-moving combo — see the v0.2.0 hotfix
/// notes in docs/HISTORY.md "v0.2.0 hotfix (2026-04-23)" for why that ban stands.
private enum ClipboardSelectionProbe {
    private static let pollInterval: TimeInterval = 0.02
    private static let timeout: TimeInterval = 0.12

    /// `.unchanged` = nothing changed within the timeout (no selection, or the
    /// app ignored Cmd+C): nothing to restore. `.changed` = the app wrote the
    /// pasteboard, WITH OR WITHOUT a string — the caller must restore unless it
    /// uses the copy. `snapshot` is the state captured BEFORE sending Cmd+C.
    /// Returns false (nothing sent, completion never called) when the
    /// clipboard can't be snapshotted or changes while it is being read.
    static func probe(toPid pid: pid_t? = nil,
                      completion: @escaping (ClipboardProbeResult, PasteboardSnapshot) -> Void) -> Bool {
        let pasteboard = NSPasteboard.general
        let before = pasteboard.changeCount
        guard let snapshot = PasteboardSnapshot.capture(pasteboard), pasteboard.changeCount == before else {
            return false
        }

        let src = CGEventSource(stateID: .hidSystemState)
        if let kd = CGEvent(keyboardEventSource: src, virtualKey: 8, keyDown: true) { // 'C'
            kd.flags = .maskCommand
            SyntheticEventMarker.mark(kd)
            if let pid { kd.postToPid(pid) } else { kd.post(tap: .cgAnnotatedSessionEventTap) }
        }
        if let ku = CGEvent(keyboardEventSource: src, virtualKey: 8, keyDown: false) {
            ku.flags = .maskCommand
            SyntheticEventMarker.mark(ku)
            if let pid { ku.postToPid(pid) } else { ku.post(tap: .cgAnnotatedSessionEventTap) }
        }

        poll(
            pasteboard: pasteboard, before: before, settling: nil, snapshot: snapshot,
            deadline: Date().addingTimeInterval(timeout), completion: completion
        )
        return true
    }

    private static func poll(
        pasteboard: NSPasteboard, before: Int, settling: Int?, snapshot: PasteboardSnapshot,
        deadline: Date, completion: @escaping (ClipboardProbeResult, PasteboardSnapshot) -> Void
    ) {
        var settling = settling
        switch ClipboardProbePolicy.poll(
            before: before, current: pasteboard.changeCount, settling: settling, timedOut: Date() >= deadline,
            readString: { pasteboard.string(forType: .string) }
        ) {
        case .finished(let result):
            completion(result, snapshot)
            return
        case .settle(let changeCount):
            settling = changeCount
        case .keepPolling:
            break
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + pollInterval) {
            poll(pasteboard: pasteboard, before: before, settling: settling, snapshot: snapshot,
                 deadline: deadline, completion: completion)
        }
    }
}

private struct PasteboardSnapshot {
    private let items: [[NSPasteboard.PasteboardType: Data]]

    init(pasteboard: NSPasteboard) {
        self.init(items: pasteboard.pasteboardItems ?? [])
    }

    private init(items pasteboardItems: [NSPasteboardItem]) {
        items = pasteboardItems.map { item in
            Dictionary(uniqueKeysWithValues: item.types.compactMap { type in
                item.data(forType: type).map { (type, $0) }
            })
        }
    }

    /// nil when AppKit could not list the items (`pasteboardItems` == nil is
    /// its error signal; an empty pasteboard gives []): restoring such a
    /// snapshot would wipe the clipboard. Formats whose data can't be read are
    /// still dropped, as before.
    static func capture(_ pasteboard: NSPasteboard) -> PasteboardSnapshot? {
        guard let pasteboardItems = pasteboard.pasteboardItems else { return nil }
        return PasteboardSnapshot(items: pasteboardItems)
    }

    /// Restores only while the pasteboard still holds generation `changeCount`
    /// (ours, or the app's answer to our Cmd+C). A newer copy is never clobbered.
    /// Items are built BEFORE the check, so the check sits right before the
    /// clear. Returns true only when the restore was written.
    @discardableResult
    func restoreIfUnchanged(since changeCount: Int, on pasteboard: NSPasteboard) -> Bool {
        let restoredItems = makeItems()
        guard ClipboardProbePolicy.isUnchanged(currentChangeCount: pasteboard.changeCount, since: changeCount) else {
            return false
        }
        pasteboard.clearContents()
        return restoredItems.isEmpty || pasteboard.writeObjects(restoredItems)
    }

    private func makeItems() -> [NSPasteboardItem] {
        items.map { fields in
            let item = NSPasteboardItem()
            for (type, data) in fields {
                item.setData(data, forType: type)
            }
            return item
        }
    }

    func restore(to pasteboard: NSPasteboard) {
        let restoredItems = makeItems()
        pasteboard.clearContents()
        if !restoredItems.isEmpty {
            pasteboard.writeObjects(restoredItems)
        }
    }
}

extension Notification.Name {
    static let autoSwitchToggled = Notification.Name(AppIdentity.keyPrefix + "autoSwitchToggled")
    static let statsUpdated = Notification.Name(AppIdentity.keyPrefix + "statsUpdated")
}
