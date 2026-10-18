import Foundation

/// Undo last auto-switch (like Punto Switcher Ctrl+Z)
/// Stores the last correction so it can be reversed
final class SwitchUndoManager {
    struct Correction {
        let originalKeycodes: [UInt16]
        let originalWord: String
        let correctedWord: String
        /// On screen right after `correctedWord`: the trigger as re-rendered on the TARGET layout,
        /// plus the Space `extendAcrossSpace` may have added.
        let trailing: String?
        /// What undo types back after `originalWord`: the trigger as the owner typed it, on the
        /// ORIGINAL layout (Shift+kc44 is "," on ЙЦУКЕН but "?" on QWERTY).
        let originalTrailing: String?
        let originalLayoutID: String
        let targetLayoutID: String
        var extendedAcrossSpace = false
    }

    private(set) var lastCorrection: Correction?

    func record(originalKeycodes: [UInt16], originalWord: String, correctedWord: String,
                trailing: String?, originalTrailing: String? = nil,
                originalLayoutID: String, targetLayoutID: String) {
        lastCorrection = Correction(
            originalKeycodes: originalKeycodes,
            originalWord: originalWord,
            correctedWord: correctedWord,
            trailing: trailing,
            originalTrailing: originalTrailing ?? trailing,
            originalLayoutID: originalLayoutID,
            targetLayoutID: targetLayoutID
        )
    }

    /// The one plain Space typed right after the corrected word keeps the record: «correction,
    /// Space, Double Shift» is the everyday rhythm, and the empty boundary used to drop it (field
    /// 19.10: three Double Shifts after «he? » found nothing to undo). Only once — a second gap
    /// means the owner moved on. False when there is no record left to extend.
    func extendAcrossSpace() -> Bool {
        guard let c = lastCorrection, !c.extendedAcrossSpace else { return false }
        lastCorrection = Correction(
            originalKeycodes: c.originalKeycodes,
            originalWord: c.originalWord,
            correctedWord: c.correctedWord,
            trailing: (c.trailing ?? "") + " ",
            originalTrailing: (c.originalTrailing ?? "") + " ",
            originalLayoutID: c.originalLayoutID,
            targetLayoutID: c.targetLayoutID,
            extendedAcrossSpace: true
        )
        return true
    }

    /// The boundary that closed an instant-corrected word: instant records with no trailing
    /// (it fires mid-word), and if it fired on the LAST letter the trigger now follows the word.
    func appendTrailing(_ trigger: String) {
        guard let c = lastCorrection else { return }
        lastCorrection = Correction(
            originalKeycodes: c.originalKeycodes,
            originalWord: c.originalWord,
            correctedWord: c.correctedWord,
            trailing: (c.trailing ?? "") + trigger,
            originalTrailing: (c.originalTrailing ?? "") + trigger,
            originalLayoutID: c.originalLayoutID,
            targetLayoutID: c.targetLayoutID,
            extendedAcrossSpace: c.extendedAcrossSpace
        )
    }

    /// Puts a consumed record back (the undo's layout switch failed, nothing changed on screen).
    func restore(_ correction: Correction) {
        lastCorrection = correction
    }

    var canUndo: Bool {
        lastCorrection != nil
    }

    func consume() -> Correction? {
        let c = lastCorrection
        lastCorrection = nil
        return c
    }

    func invalidate() {
        lastCorrection = nil
    }
}
