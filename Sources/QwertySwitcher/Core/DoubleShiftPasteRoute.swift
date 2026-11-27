import Foundation

/// Apps where Double Shift must NEVER write text through AX
/// (`kAXSelectedTextAttribute`) — neither a selection nor the caret word. Field 27.11.2026, Telegram for macOS 13.1.0:
/// the app applies the write to its text view for one frame, then reverts it
/// from its own input model and collapses the selection — so every later step
/// of the old chain (Cmd+C probe, caret word) saw an empty selection, and the
/// probe's Cmd+C on that empty selection left the user's clipboard empty.
/// There Double Shift pastes the converted selection with Cmd+V instead
/// (`HotkeyManager.pasteOverAXSelection`): a paste goes through the app's own
/// input model. The caret word (no selection; field 27.11 on 0.11.10:
/// `text set err=-25200`) is erased with backspaces and retyped
/// (`KeyboardMonitor.retypeWordBeforeCaret`). Bundle ids only, no heuristics; add an app here only with a
/// field log showing the same "write failed / reverted" shape.
enum SelectionPasteApps {
    static let bundleIDs: Set<String> = [
        "ru.keepcoder.Telegram",
    ]

    static func usesPasteRoute(bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        return bundleIDs.contains(bundleID)
    }
}

/// What the Cmd+C selection probe saw. Explicit on purpose: the old callback
/// passed `String?` and read nil as "pasteboard untouched", but an app that
/// answers Cmd+C on an empty selection by CLEARING the pasteboard also gives
/// nil — and the snapshot was never restored (field 27.11.2026: «Вставить»
/// greyed out after a Double Shift in Telegram).
enum ClipboardProbeResult: Equatable {
    /// `changeCount` never moved within the timeout: the pasteboard is untouched.
    case unchanged
    /// The app wrote the pasteboard. `text` is its plain string, nil when it
    /// wrote no string at all (cleared, or an image). `changeCount` is the count
    /// right after that write — the restore guard compares against it.
    case changed(text: String?, changeCount: Int)
}

/// Pure decisions of the clipboard probe and of the paste that follows it —
/// no `NSPasteboard`, so every branch is unit-testable.
enum ClipboardProbePolicy {
    enum Poll: Equatable {
        case keepPolling
        /// The pasteboard changed to generation `changeCount` with no string
        /// yet: keep polling, but only this generation may still finish it.
        case settle(changeCount: Int)
        case finished(ClipboardProbeResult)
    }

    /// One poll tick. A change wins over a timeout seen at the same tick. A
    /// change with no string yet may be an app between its clear and its write,
    /// so that FIRST changed generation (`settling`) gets until the timeout
    /// before it counts as "no text". A later generation is another writer:
    /// the probe finishes on the settling one, whose restore guard then fails,
    /// so the newer copy is neither converted nor clobbered.
    static func poll(before: Int, current: Int, settling: Int?, timedOut: Bool,
                     readString: () -> String?) -> Poll {
        guard current != before else { return timedOut ? .finished(.unchanged) : .keepPolling }
        if let settling, current != settling {
            return .finished(.changed(text: nil, changeCount: settling))
        }
        let text = readString()
        if text == nil, !timedOut { return .settle(changeCount: current) }
        return .finished(.changed(text: text, changeCount: current))
    }

    enum FollowUp: Equatable {
        /// Non-empty copied text: try to convert it. `changeCount` guards the
        /// restore if it turns out unconvertible.
        case convert(text: String, changeCount: Int)
        /// The pasteboard changed but holds nothing usable: put the user's
        /// clipboard back (guarded by `changeCount`), then the next path.
        case restoreThenContinue(changeCount: Int)
        /// Nothing changed, nothing to restore: next path.
        case continueUntouched
    }

    static func followUp(for result: ClipboardProbeResult) -> FollowUp {
        switch result {
        case .unchanged:
            return .continueUntouched
        case .changed(let text, let changeCount):
            if let text, !text.isEmpty { return .convert(text: text, changeCount: changeCount) }
            return .restoreThenContinue(changeCount: changeCount)
        }
    }

    /// The pasteboard still holds generation `since` — what we (or the app,
    /// answering our Cmd+C) put there. A newer copy by the user or by any app
    /// wins: restoring or pasting over it would destroy it. Ceiling: an
    /// unrelated copy landing inside the probe's own 120 ms window looks like
    /// the app's answer.
    static func isUnchanged(currentChangeCount: Int, since changeCount: Int) -> Bool {
        currentChangeCount == changeCount
    }
}

/// A selection as AX reported it: UTF-16 range + text.
struct AXSelectionCapture: Equatable {
    let location: Int
    let length: Int
    let text: String
}

enum SelectionPasteVerification {
    /// Re-check right before Cmd+V: same focused element, same range, same
    /// text. Anything else (the user clicked, the app moved the caret, the
    /// selection collapsed) means the paste would land on something the user
    /// did not select — the gesture ends instead.
    static func stillValid(captured: AXSelectionCapture, sameElement: Bool,
                           current: AXSelectionCapture?) -> Bool {
        guard sameElement, let current, current.length > 0 else { return false }
        return current == captured
    }
}
