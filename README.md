# Qwerty Switcher

**[Download for macOS](https://github.com/Sanexxxx777/QwertySwitcher/releases/latest)**
(13 or later, Apple silicon and Intel) · [Website](https://shulgin.is-a.dev/store/en/qwerty/) ·
[По-русски](#по-русски)

Native macOS keyboard layout auto-switcher. If you type in two languages on the
same physical keyboard — most commonly Russian on a ЙЦУКЕН/QWERTY layout — you've
hit this: your fingers type the right word, but the OS is on the wrong layout,
so `привет` comes out as `ghbdtn`. Qwerty Switcher watches keystrokes system-wide,
figures out which language you actually meant, and retypes the word in the
correct layout automatically.

It's a from-scratch macOS analog of Punto Switcher / Caramba Switcher: menu-bar
only (no Dock icon). All typing analysis is 100% local — keystrokes never
leave the Mac. Network is used only if you enable update checks: once a day
the app fetches a single JSON from shulgin.is-a.dev and sends nothing about
you (see Privacy below). Free and offline since 0.10.0 — no license/trial.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/window-dark.png">
  <img src="docs/images/window-light.png" width="800" alt="Qwerty Switcher main window: a drawn keyboard retypes ghbdtn as привет">
</picture>

The keyboard in the window replays real corrections: every demo word is typed
through the production `KeyboardMonitor` in the test suite, key by key.

## First launch

The app is signed with my own certificate, not one from Apple, so macOS stops it
the first time. On macOS 15 and later: open the app once, dismiss the warning, then
System Settings → Privacy & Security → **Open Anyway**. On macOS 13 and 14:
right-click the app → Open. After that it starts normally, and updates do not ask
for the permissions again.

## По-русски

Qwerty Switcher исправляет слово, набранное не в той раскладке: `ghbdtn`
превращается в `привет` ещё до того, как вы его допечатали. Двойной Shift
переделывает последнее слово или выделенный текст вручную. Работает без интернета,
бесплатно, аккаунт не нужен.

1. [Скачайте DMG](https://github.com/Sanexxxx777/QwertySwitcher/releases/latest) и
   перетащите приложение в папку «Программы».
2. Откройте его один раз и закройте предупреждение macOS. Затем: Системные настройки →
   Конфиденциальность и безопасность → «Все равно открыть». На macOS 13 и 14 хватит
   правого клика → «Открыть».
3. Выдайте два разрешения, которые попросит приложение: «Универсальный доступ» и
   «Мониторинг ввода».

Нашли слово, которое исправляется неправильно?
[Напишите в Issues](https://github.com/Sanexxxx777/QwertySwitcher/issues): что набрали,
что получилось и в какой программе. [Страница приложения](https://shulgin.is-a.dev/store/qwerty/).

## How it works

- **`CGEventTap`** (`.defaultTap`, session tap with an HID-level fallback)
  intercepts every keydown / flags-changed event system-wide — the same
  low-level mechanism used by hotkey managers and accessibility tools.
- Each candidate word is scored against every installed keyboard layout by a
  **3-level detector**:
  1. Dictionary membership (≈697K-word combined EN+RU list): a Bloom filter
     (FNV-1a double hashing) answers first, and every hit is confirmed against
     the exact sorted word list once its background index is ready, so a Bloom
     false positive never counts as a word
  2. N-gram scoring (common/forbidden letter bigrams per language)
  3. Word-frequency bonus + a context bias toward the previous word's language
- **Unknown words** (opt-in): a 59 KB letter-trigram table, trained at launch on
  the bundled word lists, decides which reading of a word missing from the
  dictionary looks like a word. On ~82,000 fresh samples it cut false switches
  from 301 to 156 and raised fixes of unseen words from ~34 to 93 % (ru) and
  from ~55 to 96 % (en).
- On a confident match, the word is erased with synthetic backspace events and
  retyped through `TISSelectInputSource` + `UCKeyTranslate`, one character per
  `CGEvent` — batching more than that silently drops keystrokes in
  Electron-based apps (Slack, Discord, VS Code, Telegram).
- A ring buffer plus a short-lived "last completed word" slot let the Double
  Shift hotkey convert a word you already finished typing, even after
  auto-correct already fired on it.
- Per-app profiles independently disable auto-switching, instant correction,
  or hotkeys. Auto-switching can also be paused for 15, 60, or 120 minutes.
- Local text snippets expand after a word boundary, and optional smart case
  fixes accidental `ПРивет` capitalization and sentence starts.
- Settings, exceptions, app profiles, learned pairs, snippets, and per-app
  layouts can be exported to a validated, versioned JSON backup. Diagnostic
  logs are deliberately excluded.

Full pipeline, scoring formula and file layout: [`ARCHITECTURE.md`](ARCHITECTURE.md).

## Hotkeys

| Shortcut | Action |
|---|---|
| Single Shift (tap) | Switch to the next layout |
| Double Shift (tap × 2, < 600 ms) | Convert the last typed word |
| Left+Right Shift (bare chord, release both) | Toggle auto-switching on/off; typing cancels the gesture |
| CapsLock | Switch layout |
| Cmd+Option+Shift+V | Paste without formatting |
| Cmd+Option+Z | Undo last correction |

## Stack

- Swift Package Manager only (swift-tools-version 5.9, Swift 5 language
  mode; builds with the Swift 6.x compilers) — no Xcode project file,
  `swift build` is enough
- AppKit for the menu-bar item, SwiftUI for the windows
- `CGEventTap`, Carbon's Text Input Sources (`TIS…`), `UCKeyTranslate` — raw
  event-level key interception, not the Accessibility-API text-replacement
  route most "typing helper" apps use
- Custom Bloom filter with its own binary cache format (`.ssbf`) instead of
  pulling in a dependency for a lookup structure this small
- Standalone test runner (`QwertySwitcher --test`, debug builds only —
  release binaries carry no test code); `./Scripts/test.sh` builds it, runs
  the suite and the release-script contracts — no XCTest required

## Build & run

```bash
git clone https://github.com/Sanexxxx777/QwertySwitcher.git
cd QwertySwitcher
swift build                     # debug build
./Scripts/test.sh               # unit tests, no Xcode needed
./Scripts/build.sh              # release .app bundle
open "build/Qwerty Switcher.app"
```

The app asks for **Accessibility** and **Input Monitoring** permissions
(System Settings → Privacy & Security) — `CGEventTap` needs both to see and
replay keystrokes. Running `./Scripts/setup-signing.sh` once creates a
persistent self-signed code-signing identity so those permissions survive
rebuilds during development instead of resetting on every `swift build`.

Requires macOS 13+. Building a full macro-enabled SwiftUI build needs Xcode
(or its full toolchain) — plain Command Line Tools alone can't resolve the
`@State`/`@Observable` macro plugins.

Code signing, notarization and the App Store distribution path (blocked today
by `CGEventTap` being incompatible with the App Sandbox) are documented in
[`docs/SIGNING.md`](docs/SIGNING.md).

The voice-input decision and release gates are in
[`docs/VOICE_SPIKE.md`](docs/VOICE_SPIKE.md).

## Privacy

All typing analysis runs locally: no analytics, no keystroke logging.
Free and offline since 0.10.0 — there is no license/trial/subscription
network traffic anymore.

Network is used only if you enable update checks: once a day the app fetches
a single JSON manifest from shulgin.is-a.dev and sends nothing about you (no
identifier, no telemetry). The update itself is downloaded only when you click
«Установить» or turn on automatic installation, a separate toggle. See [`docs/SIGNING.md`](docs/SIGNING.md) for how that manifest
is signed and verified before anything is installed.

To stop correcting words you use on purpose, the app keeps a small personal
dictionary on your Mac: single words that are not in the built-in dictionary and
how often you typed them, never sentences. You can view it, delete any word, or
turn it off. «Удалить данные» in the settings erases everything the app has stored.

Diagnostic logs contain decision metadata. The verbose log (off by default)
also records key codes, so a wrong correction can be traced to the exact
word; «Собрать отчёт» strips those lines before anything is shared. Log
files are owner-only (0600 in a 0700 folder).

`PrivacyService` audits `UserDefaults` on launch for anything that looks like
it could be leaking typed text.

## About this repo

Most of my other public work is trading infrastructure and automation in
Python. This project is deliberately different: a systems-level macOS app —
raw event taps, keyboard layout APIs, a hand-rolled binary cache format for
the dictionary — with no framework doing the hard part for you.

— [Aleksandr Shulgin](https://github.com/Sanexxxx777) (@Aleksandr_NFA)

## License

MIT, see [`LICENSE`](LICENSE).
