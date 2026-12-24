import SwiftUI

// MARK: - The demo script (pure, testable)
//
// The main screen shows the product instead of describing it: a word is typed
// on a drawn keyboard in the wrong layout and gets rewritten. The script below
// is data, and `KeyboardDemoTests` types every scenario through the real
// `KeyboardMonitor` — so the picture can't promise a correction the app does
// not make.

struct KeyboardDemo: Equatable {
    /// Physical keys, by the Latin character printed on them.
    let keys: String
    /// What those keys give in the layout the user forgot to change.
    let typed: String
    /// What they meant.
    let result: String
    let startsInRussian: Bool

    static let all: [KeyboardDemo] = [
        KeyboardDemo(keys: "ghbdtn", typed: "ghbdtn", result: "привет", startsInRussian: false),
        KeyboardDemo(keys: "google", typed: "пщщпду", result: "google", startsInRussian: true),
        KeyboardDemo(keys: "hf,jnf", typed: "hf,jnf", result: "работа", startsInRussian: false),
    ]

    struct Frame: Equatable {
        var text: String
        var isRussian: Bool
        /// Key currently held down, nil between presses. " " = space bar.
        var pressed: Character?
        /// Keys already used for this word; they stay warm.
        var trail: Set<Character>
        /// True for the moment right after the rewrite.
        var justFixed = false
        var milliseconds: Int
    }

    /// When the rewrite happens, as the app is configured right now.
    enum Correction { case instant, atSpace, never }

    /// Instant correction speaks from the 4th letter (`InstantCorrectionAnalyzer`).
    static let instantLetter = 4

    func frames(_ correction: Correction) -> [Frame] {
        let keyList = Array(keys), wrong = Array(typed), right = Array(result)
        var frames = [Frame(text: "", isRussian: startsInRussian, pressed: nil, trail: [], milliseconds: 260)]
        var trail: Set<Character> = []
        var fixed = false
        func screen(_ count: Int) -> String { String((fixed ? right : wrong).prefix(count)) }

        for (index, key) in keyList.enumerated() {
            trail.insert(key)
            let count = index + 1
            frames.append(Frame(text: screen(count), isRussian: startsInRussian != fixed,
                                pressed: key, trail: trail, milliseconds: 95))
            frames.append(Frame(text: screen(count), isRussian: startsInRussian != fixed,
                                pressed: nil, trail: trail, milliseconds: 55))
            if correction == .instant, count == Self.instantLetter {
                fixed = true
                frames.append(Frame(text: screen(count), isRussian: !startsInRussian,
                                    pressed: nil, trail: trail, justFixed: true, milliseconds: 420))
            }
        }
        if correction == .atSpace {
            frames.append(Frame(text: screen(keyList.count), isRussian: startsInRussian,
                                pressed: " ", trail: trail, milliseconds: 130))
            fixed = true
            frames.append(Frame(text: screen(keyList.count), isRussian: !startsInRussian,
                                pressed: nil, trail: trail, justFixed: true, milliseconds: 420))
        }
        frames.append(Frame(text: screen(keyList.count), isRussian: startsInRussian != fixed,
                            pressed: nil, trail: trail, milliseconds: 0))
        return frames
    }

    func restingFrame(_ correction: Correction) -> Frame {
        frames(correction).last ?? Frame(text: result, isRussian: true, pressed: nil, trail: [], milliseconds: 0)
    }
}

// MARK: - Hero

/// The keyboard plate on the main screen. Dark in both themes on purpose: it is
/// an object lying in the window, not a card of the window.
struct KeyboardHero<Trailing: View>: View {
    let title: String
    let subtitle: String
    let lamp: Color
    /// False while paused or blocked: the keys go dark and the word stays wrong.
    let isWorking: Bool
    let correction: KeyboardDemo.Correction
    @ViewBuilder let trailing: () -> Trailing

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var demoIndex = 0
    @State private var run = 0
    @State private var frame: KeyboardDemo.Frame?

    private var demo: KeyboardDemo { KeyboardDemo.all[demoIndex % KeyboardDemo.all.count] }
    private var current: KeyboardDemo.Frame { frame ?? demo.restingFrame(correction) }

    private struct RunID: Equatable { let run: Int; let correction: KeyboardDemo.Correction }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: Space.md) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 9) {
                        Circle()
                            .fill(lamp)
                            .frame(width: 9, height: 9)
                            .shadow(color: lamp.opacity(isWorking ? 0.9 : 0), radius: 5)
                        Text(title)
                            .font(.appText(22, weight: .semibold))
                            .foregroundStyle(Plate.ink)
                    }
                    Text(subtitle)
                        .font(.appText(12))
                        .foregroundStyle(Plate.inkSoft)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: Space.md)
                trailing()
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)

            typedLine
                .padding(.horizontal, 20)
                .padding(.top, 16)
                .padding(.bottom, 14)

            PlateKeyboard(frame: current, isLit: isWorking)
        }
        .background(
            LinearGradient(colors: [Plate.top, Plate.bottom], startPoint: .top, endPoint: .bottom)
        )
        .clipShape(RoundedRectangle(cornerRadius: Radius.plate, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Radius.plate, style: .continuous)
                .strokeBorder(Color.white.opacity(0.09), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.22), radius: 14, y: 6)
        .task(id: RunID(run: run, correction: correction)) { await play() }
    }

    private var typedLine: some View {
        HStack(spacing: 10) {
            HStack(spacing: 2) {
                Text(current.text)
                    .font(.system(size: 32, weight: .semibold, design: .rounded))
                    .foregroundStyle(current.justFixed ? Plate.amber : Plate.ink)
                RoundedRectangle(cornerRadius: 1)
                    .fill(Plate.amber)
                    .frame(width: 2.5, height: 30)
            }
            .frame(height: 38)
            Spacer()
            Button {
                demoIndex += 1
                run += 1
            } label: {
                Label("Ещё пример", systemImage: "arrow.clockwise")
                    .font(.appText(11, weight: .medium))
                    .foregroundStyle(Plate.inkSoft)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(Color.white.opacity(0.07)))
                    .contentShape(Capsule())
            }
            .buttonStyle(KeyPressStyle())
            PlateBadge(text: current.isRussian ? "RU" : "EN")
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Пример: \(demo.typed) превращается в \(demo.result)")
    }

    @MainActor private func play() async {
        guard !reduceMotion, correction != .never else {
            frame = demo.restingFrame(correction)
            return
        }
        for next in demo.frames(correction) {
            // The keyboard is the finger here: presses land at once, only the
            // change of layout is eased.
            withAnimation(.easeOut(duration: next.justFixed ? 0.22 : 0.07)) { frame = next }
            guard next.milliseconds > 0 else { return }
            do { try await Task.sleep(nanoseconds: UInt64(next.milliseconds) * 1_000_000) } catch { return }
        }
    }
}

/// Which layout is active, as a small lit key.
private struct PlateBadge: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 12, weight: .bold, design: .rounded))
            .foregroundStyle(Plate.amberInk)
            .frame(width: 34, height: 26)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Plate.amber))
    }
}

// MARK: - Keyboard

/// Fifteen key units wide like a real ANSI board, drawn a little larger than
/// the plate, so the edges run out of the frame the way a photo would crop it.
private struct PlateKeyboard: View {
    let frame: KeyboardDemo.Frame
    let isLit: Bool

    private let unit: CGFloat = 41
    private let gap: CGFloat = 5

    private static let rows: [(en: String, ru: String, left: (String, CGFloat), right: (String, CGFloat))] = [
        ("qwertyuiop[]", "йцукенгшщзхъ", ("⇥", 1.5), ("\\", 1.5)),
        ("asdfghjkl;'", "фывапролджэ", ("⇪", 1.75), ("⏎", 2.25)),
        ("zxcvbnm,./", "ячсмитьбю.", ("⇧", 2.25), ("⇧", 2.75)),
    ]

    var body: some View {
        // An overlay, so the oversized board never widens the plate; its last
        // row is cut by the plate's lower edge.
        Color.clear
            .frame(maxWidth: .infinity)
            .frame(height: unit * 3.55)
            .overlay(alignment: .top) { board }
            .clipped()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private var board: some View {
        VStack(spacing: gap) {
            ForEach(0..<Self.rows.count, id: \.self) { index in
                let row = Self.rows[index]
                HStack(spacing: gap) {
                    modifierKey(row.left.0, units: row.left.1)
                    ForEach(Array(zip(row.en, row.ru)), id: \.0) { en, ru in
                        PlateKey(
                            latin: String(en).uppercased(), cyrillic: String(ru).uppercased(),
                            showsRussian: frame.isRussian,
                            isPressed: frame.pressed == en,
                            isWarm: isLit && frame.trail.contains(en),
                            isLit: isLit
                        )
                        .frame(width: unit - gap, height: unit - gap)
                    }
                    modifierKey(row.right.0, units: row.right.1)
                }
            }
            HStack(spacing: gap) {
                modifierKey("⌥", units: 1.25)
                modifierKey("⌘", units: 1.5)
                PlateKey(latin: "", cyrillic: "", showsRussian: false,
                         isPressed: frame.pressed == " ", isWarm: false, isLit: isLit)
                    .frame(width: unit * 6 - gap, height: unit - gap)
                modifierKey("⌘", units: 1.5)
                modifierKey("⌥", units: 1.25)
            }
        }
        .fixedSize()
    }

    private func modifierKey(_ glyph: String, units: CGFloat) -> some View {
        PlateKey(latin: glyph, cyrillic: "", showsRussian: false, isPressed: false, isWarm: false,
                 isLit: isLit, isModifier: true)
            .frame(width: unit * units - gap, height: unit - gap)
    }
}

private struct PlateKey: View {
    let latin: String
    let cyrillic: String
    let showsRussian: Bool
    let isPressed: Bool
    let isWarm: Bool
    let isLit: Bool
    var isModifier = false

    private let travel: CGFloat = 2

    var body: some View {
        ZStack(alignment: .top) {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isPressed ? Plate.amberDeep : Plate.keyBase)
            face
                .padding(.bottom, travel + 1)
                .offset(y: isPressed ? travel : 0)
        }
        .shadow(color: Plate.amber.opacity(isPressed ? 0.55 : 0), radius: 9)
    }

    private var face: some View {
        RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(LinearGradient(
                colors: isPressed ? [Plate.amber, Plate.amberDeep]
                    : isWarm ? [Plate.warmTop, Plate.warmBottom] : [Plate.keyTop, Plate.keyBottom],
                startPoint: .top, endPoint: .bottom
            ))
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(isWarm ? Plate.amber.opacity(0.45) : Color.white.opacity(0.07), lineWidth: 1)
            )
            .overlay { legends }
    }

    @ViewBuilder private var legends: some View {
        if isModifier {
            Text(latin)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Plate.ink.opacity(isLit ? 0.34 : 0.18))
        } else if !latin.isEmpty {
            Text(latin)
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .foregroundStyle(ink.opacity(opacity(active: !showsRussian)))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.leading, 7)
                .padding(.top, 4)
            Text(cyrillic)
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .foregroundStyle(ink.opacity(opacity(active: showsRussian)))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                .padding(.trailing, 7)
                .padding(.bottom, 3)
        }
    }

    private var ink: Color { isPressed ? Plate.amberInk : isWarm ? Plate.amber : Plate.ink }

    private func opacity(active: Bool) -> Double {
        if !isLit { return active ? 0.42 : 0.16 }
        return active ? 0.96 : 0.30
    }
}

/// Dips under the pointer like a key.
struct KeyPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.965 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
    }
}
