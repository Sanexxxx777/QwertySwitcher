import SwiftUI
import AppKit

// MARK: - Qwerty Switcher design system
//
// A quiet, native-feeling system utility (Bartender / CleanShot / Raycast register),
// not a branded dashboard skin. Base surfaces and text below are AppKit *semantic*
// colors (`NSColor.labelColor`, `.controlAccentColor`, `.separatorColor`, ...; see
// Apple HIG "Color" → macOS platform table) rather than hand-picked hex — they resolve
// dynamically against the window's current appearance, so they're automatically correct
// in both themes, in Increase Contrast, and — for `accent` specifically — follow the
// user's own System Settings › Appearance › Accent color instead of a color we baked
// in. Hardcoded hex stays reserved for the app's own decorative layer (the status/stats
// motifs further down), never for base surfaces or text. SF Pro throughout. Colors/fonts
// are never hardcoded in view bodies — every view reads `@Environment(\.appTheme)` and
// the concrete palette flips live between `.dark`/`.light` (or follows the OS) via the
// root modifier below, applied once at the point where each window's NSHostingView is
// created — NOT in `body`, otherwise `@Environment` inside the view tree sees a stale
// value and the light theme breaks.

enum ThemePreference: String, CaseIterable {
    case system, light, dark

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    var label: String {
        switch self {
        case .system: return "Система"
        case .light: return "Светлая"
        case .dark: return "Тёмная"
        }
    }
}

extension Notification.Name {
    static let themePreferenceChanged = Notification.Name(AppIdentity.keyPrefix + "themePreferenceChanged")
}

struct AppTheme {
    let isDark: Bool

    let bgPrimary: Color
    let bgCard: Color
    let bgCardHover: Color
    let bgInput: Color

    let textPrimary: Color
    let textSecondary: Color
    let textMuted: Color

    let accent: Color
    let accentDeep: Color
    /// Accent for small text: `accent` itself is only 3:1 on light surfaces.
    let accentText: Color
    let accentLight: Color

    let accentGreen: Color
    let accentAmber: Color
    let accentRed: Color

    let border: Color
    /// Card outline. Denser than `border`, which stays for hairlines inside a
    /// card — the contrast between the two is what groups rows.
    let borderCard: Color
    let borderActive: Color

    /// Recessed well behind the selected-tab "keycap". Selection reads by
    /// elevation instead of a tinted rectangle: the thumb uses `bgCard`, this
    /// sits under it, and the two only separate if this tone is distinct from
    /// BOTH the window background and the card — hence the blend below rather
    /// than reusing an existing color.
    let trackFill: Color

    /// OFF track of a toggle. Neutral: an amber-tinted track next to an amber
    /// ON track read as "a bit on" (redesign 24.12.2026).
    let toggleOffTint: Color

    /// Small keys in the window (`KeySurface`).
    let keyTop: Color
    let keyBottom: Color
    let keyBase: Color

    static func resolve(_ scheme: ColorScheme) -> AppTheme {
        scheme == .light ? .light : .dark
    }

    // MARK: AppKit semantic colors
    //
    // `Color(nsColor:)` wraps a *dynamic* NSColor — SwiftUI resolves it against the
    // window's current effective appearance at draw time, not at struct-init time. That
    // means the very same definitions below are correct for both `.light` and `.dark`
    // (the actual switch happens for free through `ThemedRootModifier`'s
    // `.preferredColorScheme`, the same mechanism already relied on elsewhere in this
    // file) — no separate light/dark RGB pairs to keep in sync by hand anymore.
    //
    // Cross-checked against the values these replaced: the old hardcoded status hexes
    // (`0x30d158`/`0x34c759`, `0xff9f0a`/`0xff9500`, `0xff453a`/`0xff3b30`) are exactly
    // Apple's own `systemGreen`/`systemOrange`/`systemRed` dark/light pair, and the old
    // accent (`0x0a84ff`/`0x007aff`) is exactly the default `controlAccentColor` — so for
    // anyone who hasn't customized System Settings › Appearance › Accent color, this is a
    // no-op visually. For anyone who *has* picked purple/pink/red/graphite/etc., the app
    // now follows that choice instead of silently overriding it with our own blue.
    private static let sysLabel = Color(nsColor: .labelColor)
    private static let sysSecondaryLabel = Color(nsColor: .secondaryLabelColor)
    private static let sysTertiaryLabel = Color(nsColor: .tertiaryLabelColor)
    private static let sysSeparator = Color(nsColor: .separatorColor)
    /// The OUTER edge of a card, deliberately denser than the hairlines INSIDE
    /// it. Raising every line together (the literal reading of "borders
    /// brighter") turns the window into a grid of boxes — what actually reads
    /// as sloppy is that a card's edge and the divider between two of its rows
    /// currently carry the same weight, so nothing says where a group starts.
    private static let sysBorderCard = Color(nsColor: .tertiaryLabelColor)
    private static let sysBorderActive = Color(nsColor:
        NSColor.separatorColor.blended(withFraction: 0.4, of: .labelColor) ?? .separatorColor)
    private static let sysWindowBackground = Color(nsColor: .windowBackgroundColor)
    private static let sysControlBackground = Color(nsColor: .controlBackgroundColor)
    private static let sysTextBackground = Color(nsColor: .textBackgroundColor)
    // Brand accent, not `controlAccentColor` (owner's call 19.08): the app
    // icon is the warm amber "Й→Q" key (#F2A24B→#E88F32) and the owner named
    // the disconnect himself — the icon's colors were nowhere inside the
    // window. The system-accent-following behavior this replaces was
    // reasonable for an anonymous utility; a branded product should look like
    // its own icon. Dark keeps the icon's amber verbatim; light darkens it —
    // #C9761A measures ≥3:1 against both light surfaces, which is what the
    // 24pt-bold stat digits (large text) need. Status colors are unaffected
    // (StatusInk is a separate system).
    private static let brandAmberDark = NSColor(srgbRed: 0.949, green: 0.635, blue: 0.294, alpha: 1)  // #F2A24B
    private static let brandAmberLight = NSColor(srgbRed: 0.788, green: 0.463, blue: 0.102, alpha: 1) // #C9761A
    private static let brandAmber = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? brandAmberDark : brandAmberLight
    }
    /// `blended(withFraction:)` resolves a dynamic color ONCE, at call time —
    /// derived tones must re-blend inside their own dynamic provider or they
    /// freeze on whichever appearance was active at static init.
    private static func brandDerived(_ blend: @escaping (NSColor) -> NSColor?) -> NSColor {
        NSColor(name: nil) { appearance in
            let base = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? brandAmberDark : brandAmberLight
            return blend(base) ?? base
        }
    }
    private static let sysHover = Color(nsColor: brandDerived {
        NSColor.controlBackgroundColor.blended(withFraction: 0.08, of: $0)
    })
    private static let sysAccent = Color(nsColor: brandAmber)
    private static let sysAccentDeep = Color(nsColor: brandDerived {
        $0.blended(withFraction: 0.35, of: .black)
    })
    private static let sysAccentLight = Color(nsColor: brandDerived {
        $0.blended(withFraction: 0.35, of: .white)
    })
    private static let sysTrack = Color(nsColor:
        NSColor.windowBackgroundColor.blended(withFraction: 0.55, of: .separatorColor)
            ?? .windowBackgroundColor)
    // Status colors come from `StatusInk`, not straight from AppKit: plain
    // `.systemGreen` measures 2.22:1 against a light card — half the 4.5:1 the
    // text on it needs. `StatusInk` keeps the system value in dark appearance
    // and darkens it 30% in light, which is the smallest correction that
    // clears AA. See DesignTokens.swift for the measured ratios.
    private static let sysGreen = StatusInk.green
    private static let sysAmber = StatusInk.amber
    private static let sysRed = StatusInk.red

    static let dark = AppTheme(
        isDark: true,
        bgPrimary: sysWindowBackground,
        bgCard: sysControlBackground,
        bgCardHover: sysHover,
        bgInput: sysTextBackground,
        textPrimary: sysLabel,
        textSecondary: sysSecondaryLabel,
        textMuted: sysTertiaryLabel,
        accent: sysAccent,
        accentDeep: sysAccentDeep,
        accentText: Color(nsColor: StatusInk.accentTextNS),
        accentLight: sysAccentLight,
        accentGreen: sysGreen,
        accentAmber: sysAmber,
        accentRed: sysRed,
        border: sysSeparator,
        borderCard: sysBorderCard,
        borderActive: sysBorderActive,
        trackFill: sysTrack,
        toggleOffTint: Color.white.opacity(0.20),
        keyTop: Color(hex: 0x4A474F),
        keyBottom: Color(hex: 0x3B3840),
        keyBase: Color(hex: 0x141316)
    )

    static let light = AppTheme(
        isDark: false,
        bgPrimary: sysWindowBackground,
        bgCard: sysControlBackground,
        bgCardHover: sysHover,
        bgInput: sysTextBackground,
        textPrimary: sysLabel,
        textSecondary: sysSecondaryLabel,
        textMuted: sysTertiaryLabel,
        accent: sysAccent,
        accentDeep: sysAccentDeep,
        accentText: Color(nsColor: StatusInk.accentTextNS),
        accentLight: sysAccentLight,
        accentGreen: sysGreen,
        accentAmber: sysAmber,
        accentRed: sysRed,
        border: sysSeparator,
        borderCard: sysBorderCard,
        borderActive: sysBorderActive,
        trackFill: sysTrack,
        toggleOffTint: Color.black.opacity(0.22),
        keyTop: Color(hex: 0xFFFFFF),
        keyBottom: Color(hex: 0xF3F1EE),
        keyBase: Color(hex: 0xC4BFB8)
    )
}

private struct AppThemeKey: EnvironmentKey {
    static let defaultValue = AppTheme.dark
}

extension EnvironmentValues {
    var appTheme: AppTheme {
        get { self[AppThemeKey.self] }
        set { self[AppThemeKey.self] = newValue }
    }
}

/// Apply once at the root of every window. Reads the user's `ThemePreference` from
/// `PreferencesService` and reacts live to `.themePreferenceChanged` (posted whenever any
/// window changes the setting) — no restart, no per-window plumbing needed.
private struct ThemedRootModifier: ViewModifier {
    @Environment(\.colorScheme) private var systemScheme
    @State private var preference: ThemePreference = PreferencesService().themePreference

    func body(content: Content) -> some View {
        content
            .preferredColorScheme(preference.colorScheme)
            .environment(\.appTheme, AppTheme.resolve(preference.colorScheme ?? systemScheme))
            .onReceive(NotificationCenter.default.publisher(for: .themePreferenceChanged)) { _ in
                preference = PreferencesService().themePreference
            }
    }
}

extension View {
    // Name kept stable across the call sites in AppDelegate.swift/StatusBarController.swift —
    // only the internal implementation was redesigned.
    func gammaThemedRoot() -> some View { modifier(ThemedRootModifier()) }
}

extension Font {
    static func appText(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .default)
    }

    static func appMono(_ size: CGFloat, weight: Font.Weight = .medium) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }
}

/// Quiet window background: flat canvas plus ONE ambient glow pinned to the
/// top-trailing corner, in the accent hue at 3-5% — depth without texture.
/// The cap matters: at this alpha the glow reads as light in the room, not
/// as a graphic; anything stronger starts competing with the status cover,
/// which owns the window's only meaningful color.
struct AppBackground: View {
    @Environment(\.appTheme) private var theme

    var body: some View {
        theme.bgPrimary
            .overlay(alignment: .topTrailing) {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [theme.accent.opacity(theme.isDark ? 0.05 : 0.035), .clear],
                            center: .center, startRadius: 0, endRadius: 170
                        )
                    )
                    .frame(width: 340, height: 340)
                    .offset(x: 90, y: -110)
                    .allowsHitTesting(false)
            }
            .ignoresSafeArea()
    }
}

/// A grouped-list style card: system `.regularMaterial` + hairline border. HIG
/// ("Materials" → "Standard materials") recommends the `regular` thickness specifically
/// for rows with meaningful text, for contrast; using a real material here (instead of a
/// flat tinted fill) is what gives the grouped rows the same native depth as macOS
/// Settings itself, and it stays a neutral/monochrome surface — only the two decorative
/// motifs further down (status header, stats strip) carry color.
struct SettingsCardModifier: ViewModifier {
    @Environment(\.appTheme) private var theme
    var cornerRadius: CGFloat = Radius.card

    func body(content: Content) -> some View {
        content
            .background(.regularMaterial)
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(theme.borderCard, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

extension View {
    func settingsCard(cornerRadius: CGFloat = Radius.card) -> some View {
        modifier(SettingsCardModifier(cornerRadius: cornerRadius))
    }
}

/// Amber pill switch. The whole row is the button, not just the capsule, and
/// it is a real `Button`, so Tab + Space work.
struct PillToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            HStack(spacing: Space.sm) {
                configuration.label
                Spacer(minLength: Space.xs)
                PillSwitch(isOn: configuration.isOn)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }
        }
    }
}

struct PillSwitch: View {
    @Environment(\.appTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let isOn: Bool
    var height: CGFloat = 20
    var onColor: Color?
    var offColor: Color?

    var body: some View {
        Capsule()
            .fill(isOn ? (onColor ?? theme.accent) : (offColor ?? theme.toggleOffTint))
            .frame(width: height * 1.7, height: height)
            .overlay(
                Circle()
                    .fill(Color.white)
                    .padding(height * 0.13)
                    .offset(x: height * (isOn ? 0.35 : -0.35))
                    .shadow(color: .black.opacity(0.25), radius: 1, y: 0.5)
            )
            .animation(reduceMotion ? nil : .spring(response: 0.26, dampingFraction: 0.78), value: isOn)
    }
}

extension ToggleStyle where Self == PillToggleStyle {
    static var pill: PillToggleStyle { PillToggleStyle() }
}

extension Color {
    init(hex: UInt32) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255.0,
            green: Double((hex >> 8) & 0xFF) / 255.0,
            blue: Double(hex & 0xFF) / 255.0
        )
    }
}
