import Foundation

/// How surprising a word's LETTER ORDER is for one language: a letter-trigram
/// table (one byte per cell, ru + en = 59 KB) trained on our own bundled word
/// lists. It answers the one question the dictionary cannot: which of the two
/// readings of an UNKNOWN run looks like a word ("рилс" vs "hbkc").
///
/// Pure value type: no prefs, no layouts, no I/O. The only caller that decides
/// anything is `LanguageDetector.letterModelVerdict`. Off by default
/// (`PreferencesService.isLetterModelEnabled`); built lazily, so a user who
/// never turns it on pays nothing (`WordDictionary.letterModel(language:)`).
///
/// Python mirror and corpus numbers: Scripts/research/letter_model_sim.py —
/// `smoothing`, `unitsPerNat` and `decisionMargin` change TOGETHER with it
/// (`LetterModelPortParityTests`).
struct LetterModel {
    /// Pseudo-count that pulls a rare trigram towards its bigram, and a rare
    /// bigram towards the plain letter frequency.
    static let smoothing = 20.0
    /// Table resolution: 1/16 nat per step, ceiling 255 (~15.9 nats).
    static let unitsPerNat = 16.0
    /// The other reading must be this much less surprising per letter (nats)
    /// before a word is rewritten. Three independent samples picked 1.2–1.6
    /// under a rule fixed beforehand; measured, not a matter of taste.
    static let decisionMargin = 1.5

    private let language: String
    private let letterCount: Int
    /// `[a][b][next]`, side = letters + 1; the extra index is the word edge
    /// (start for `a`/`b`, end for `next`).
    private let table: [UInt8]

    var sizeInBytes: Int { table.count }

    /// Nil for a language we ship no alphabet for.
    init?(words: [String], language: String) {
        guard let letters = Self.letterCount(language) else { return nil }
        let side = letters + 1
        let edge = letters
        var tri = [Int32](repeating: 0, count: side * side * side)
        var bi = [Int32](repeating: 0, count: side * side)
        var uni = [Int32](repeating: 0, count: side)
        var triContext = [Int32](repeating: 0, count: side * side)
        var biContext = [Int32](repeating: 0, count: side)
        var indices: [Int] = []

        for word in words {
            indices.removeAll(keepingCapacity: true)
            var known = true
            for scalar in word.unicodeScalars {
                guard let index = Self.index(of: scalar, language: language) else { known = false; break }
                indices.append(index)
            }
            guard known, indices.count >= 3 else { continue }
            var a = edge, b = edge
            for step in 0...indices.count {
                let next = step < indices.count ? indices[step] : edge
                tri[(a * side + b) * side + next] += 1
                triContext[a * side + b] += 1
                bi[b * side + next] += 1
                biContext[b] += 1
                uni[next] += 1
                a = b
                b = next
            }
        }

        let total = Double(uni.reduce(0) { $0 + Int($1) })
        var cells = [UInt8](repeating: 255, count: side * side * side)
        for a in 0..<side {
            for b in 0..<side {
                for next in 0..<side {
                    let p1 = (Double(uni[next]) + 1) / (total + Double(side))
                    let p2 = (Double(bi[b * side + next]) + Self.smoothing * p1)
                        / (Double(biContext[b]) + Self.smoothing)
                    let cell = (a * side + b) * side + next
                    let p3 = (Double(tri[cell]) + Self.smoothing * p2)
                        / (Double(triContext[a * side + b]) + Self.smoothing)
                    cells[cell] = UInt8(min(255, (-log(p3) * Self.unitsPerNat).rounded()))
                }
            }
        }
        self.language = language
        self.letterCount = letters
        self.table = cells
    }

    /// Average surprise per letter in nats, word end included: lower = more
    /// word-like. A character outside the alphabet costs the maximum.
    func cost(_ word: String) -> Double {
        let side = letterCount + 1
        var a = letterCount, b = letterCount
        var sum = 0, steps = 0
        func add(_ next: Int?) {
            steps += 1
            if let next, a >= 0, b >= 0 {
                sum += Int(table[(a * side + b) * side + next])
            } else {
                sum += 255
            }
            a = b
            b = next ?? -1
        }
        for scalar in word.lowercased().unicodeScalars {
            add(Self.index(of: scalar, language: language))
        }
        add(letterCount)
        return Double(sum) / Double(steps) / Self.unitsPerNat
    }

    private static func letterCount(_ language: String) -> Int? {
        switch language {
        case "ru": return 33
        case "en": return 26
        default: return nil
        }
    }

    private static func index(of scalar: Unicode.Scalar, language: String) -> Int? {
        switch (language, scalar.value) {
        case ("en", 0x61...0x7A): return Int(scalar.value - 0x61)
        case ("ru", 0x430...0x44F): return Int(scalar.value - 0x430)
        case ("ru", 0x451): return 32
        default: return nil
        }
    }
}
