#!/bin/bash
# Qwerty Switcher release packaging: universal DMG + signed update-feed zip +
# appcast.json, copied into the shulgin.is-a.dev store checkout. Never pushes
# or publishes anything itself — the git/gh commands for that are PRINTED at
# the end for the owner to run by hand.
#
# Usage:
#   ./Scripts/release.sh                  # sign with k1 (default)
#   ./Scripts/release.sh k2                # sign with k2
#   ./Scripts/release.sh k1 "release notes text"
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
STORE_DIR="${QSW_STORE_DIR:-$HOME/Projects/web/store}"
DOWNLOADS_DIR="$STORE_DIR/downloads"
FEED_DIR="$DOWNLOADS_DIR/qwertyswitcher"

# --allow-dirty may appear anywhere in the arguments; strip it out first so
# the positional k1|k2 + release-notes parsing below is unaffected by where
# it was passed.
ALLOW_DIRTY=false
ARGS=()
for arg in "$@"; do
    if [ "$arg" = "--allow-dirty" ]; then
        ALLOW_DIRTY=true
    else
        ARGS+=("$arg")
    fi
done
set -- ${ARGS[@]+"${ARGS[@]}"}

KEY_ID="${1:-k1}"
case "$KEY_ID" in
    k1|k2) ;;
    *) echo "Usage: $0 [k1|k2] [release notes] [--allow-dirty]"; exit 2 ;;
esac
NOTES_ARG="${2:-}"
KEY_PATH="$HOME/.claude/secrets/qsw_update_ed25519_${KEY_ID}.key"

echo "=== Qwerty Switcher release (signing key: $KEY_ID) ==="

# ── 0. Git cleanliness — refuses to package a dirty tree unless --allow-dirty ──
cd "$PROJECT_DIR"
COMMIT_SHA=$(git rev-parse HEAD 2>/dev/null || echo unknown)
if [ -n "$(git status --porcelain 2>/dev/null || true)" ]; then
    if [ "$ALLOW_DIRTY" = true ]; then
        echo "⚠ working tree is not clean — packaging from it anyway (warning, not a block)"
    else
        echo "✗ working tree is not clean — refusing to package (pass --allow-dirty to override)"
        exit 4
    fi
fi

# ── 0.2. The build number must be above the published one: the app refuses to
# go back (anti-rollback), so a forgotten bump would reach nobody, silently. ──
NEW_BUILD=$(/usr/libexec/PlistBuddy -c "Print CFBundleVersion" "$PROJECT_DIR/Resources/Info.plist")
if [ -f "$FEED_DIR/appcast.json" ]; then
    LIVE_BUILD=$(python3 -c 'import base64, json, sys
print(json.loads(base64.b64decode(json.load(open(sys.argv[1]))["manifestBase64"]))["build"])' "$FEED_DIR/appcast.json")
    if [ "$NEW_BUILD" -le "$LIVE_BUILD" ]; then
        echo "✗ build $NEW_BUILD is not above the published build $LIVE_BUILD — bump CFBundleVersion first"
        exit 6
    fi
fi

# ── 0.5. Tests must pass before a release is packaged ──
echo "[0.5/8] Running test suite..."
if ! ./Scripts/test.sh; then
    echo "✗ test suite failed — refusing to package"
    exit 5
fi

# ── 1. Universal build + DMG (make-dmg.sh already signs + secret-scans) ──
echo "[1/8] Building universal .app and DMG..."
./Scripts/make-dmg.sh

VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$PROJECT_DIR/Resources/Info.plist")
BUILD=$(/usr/libexec/PlistBuddy -c "Print CFBundleVersion" "$PROJECT_DIR/Resources/Info.plist")
APP_BUNDLE="$PROJECT_DIR/build/Qwerty Switcher.app"
DMG_PATH="$PROJECT_DIR/build/QwertySwitcher-$VERSION.dmg"
ZIP_PATH="$PROJECT_DIR/build/QwertySwitcher-$VERSION.zip"

[ -d "$APP_BUNDLE" ] || { echo "✗ $APP_BUNDLE not found after make-dmg.sh"; exit 3; }
[ -f "$DMG_PATH" ]   || { echo "✗ $DMG_PATH not found after make-dmg.sh"; exit 3; }

# ── 2. Update-feed archive ──
echo "[2/8] Packaging update archive..."
rm -f "$ZIP_PATH"
(cd "$PROJECT_DIR/build" && ditto -c -k --keepParent "Qwerty Switcher.app" "$(basename "$ZIP_PATH")")

SIZE=$(stat -f %z "$ZIP_PATH")
SHA256=$(shasum -a 256 "$ZIP_PATH" | awk '{print $1}')
echo "  zip: $ZIP_PATH ($SIZE bytes, sha256 $SHA256)"

# ── 3. Manifest ──
echo "[3/8] Building manifest..."
PUBLISHED_AT=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
VALID_UNTIL=$(date -u -v+180d +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null \
    || date -u -d "+180 days" +"%Y-%m-%dT%H:%M:%SZ")

if [ -n "$NOTES_ARG" ]; then
    NOTES="$NOTES_ARG"
elif [ -f "$PROJECT_DIR/RELEASE_NOTES.md" ]; then
    NOTES="$(cat "$PROJECT_DIR/RELEASE_NOTES.md")"
else
    NOTES="Qwerty Switcher $VERSION"
fi

ARCHIVE_URL="https://shulgin.is-a.dev/store/downloads/qwertyswitcher/QwertySwitcher-$VERSION.zip"
MANIFEST_PATH="$PROJECT_DIR/build/manifest-$VERSION.json"

python3 - "$MANIFEST_PATH" "$VERSION" "$BUILD" "$ARCHIVE_URL" "$SIZE" "$SHA256" "$PUBLISHED_AT" "$VALID_UNTIL" "$NOTES" <<'PY'
import json, sys
path, version, build, archive_url, size, sha256, published_at, valid_until, notes = sys.argv[1:10]
manifest = {
    "version": version,
    "build": int(build),
    "minSystemVersion": "13.0",
    "archiveURL": archive_url,
    "size": int(size),
    "sha256": sha256,
    "publishedAt": published_at,
    "validUntil": valid_until,
    "notes": notes,
}
with open(path, "w") as f:
    json.dump(manifest, f, sort_keys=True, separators=(",", ":"))
PY

echo "  manifest: $MANIFEST_PATH"

# ── 4. Sign ──
echo "[4/8] Signing with $KEY_ID..."
[ -f "$KEY_PATH" ] || { echo "✗ private key not found: $KEY_PATH"; exit 4; }
APPCAST_PATH="$PROJECT_DIR/build/appcast.json"
swift "$PROJECT_DIR/Scripts/sign-update.swift" sign \
    --key "$KEY_PATH" --key-id "$KEY_ID" --manifest "$MANIFEST_PATH" --out "$APPCAST_PATH"

# ── 4.5. Verify against the key ACTUALLY EMBEDDED in the app (MAJOR fix,
#    security review: signing with the wrong key — e.g. k1/k2 swapped by
#    mistake — used to only be caught by a real client's badSignature much
#    later). The public key is extracted straight from UpdateKeyRing.swift
#    with grep, not duplicated as a separate literal here, so this can never
#    drift out of sync with what the app itself trusts. ──
echo "[4.5/8] Verifying appcast against UpdateKeyRing.swift's embedded $KEY_ID..."
KEYRING_SOURCE="$PROJECT_DIR/Sources/QwertySwitcher/Services/Updates/UpdateKeyRing.swift"
[ -f "$KEYRING_SOURCE" ] || { echo "✗ $KEYRING_SOURCE not found"; exit 5; }
EMBEDDED_PUBLIC_KEY=$(grep -o "\"$KEY_ID\": *\"[A-Za-z0-9+/=]*\"" "$KEYRING_SOURCE" \
    | head -1 | sed -E 's/.*"([A-Za-z0-9+\/=]+)"$/\1/')
[ -n "$EMBEDDED_PUBLIC_KEY" ] || { echo "✗ could not find a public key for $KEY_ID in UpdateKeyRing.swift"; exit 5; }
swift "$PROJECT_DIR/Scripts/sign-update.swift" verify --public "$EMBEDDED_PUBLIC_KEY" --appcast "$APPCAST_PATH" \
    || { echo "✗ appcast does not verify against the $KEY_ID key embedded in the app — aborting release"; exit 5; }

# ── 5. Secret scan (bundle, source tree, and the downloads folder before publish) ──
echo "[5/8] Secret scan..."
bash "$PROJECT_DIR/Scripts/release-secret-scan.sh" "$APP_BUNDLE"
bash "$PROJECT_DIR/Scripts/release-secret-scan.sh" "$PROJECT_DIR/Sources"
if [ -d "$DOWNLOADS_DIR" ]; then
    bash "$PROJECT_DIR/Scripts/release-secret-scan.sh" "$DOWNLOADS_DIR"
fi

# ── 6. Publish into the store checkout ──
echo "[6/8] Copying to $DOWNLOADS_DIR ..."
if [ -d "$STORE_DIR" ]; then
    mkdir -p "$FEED_DIR"
    # Preserve existing releases and pinned download links. Artifact
    # retirement is a separate, explicitly authorized maintenance operation.
    cp "$DMG_PATH" "$DOWNLOADS_DIR/"
    cp "$ZIP_PATH" "$FEED_DIR/"
    cp "$APPCAST_PATH" "$FEED_DIR/appcast.json"

    # Every store page that names the version: DMG links, JSON-LD
    # softwareVersion, the «v0.11.9 ·» card badge, llms.txt and the dated
    # «Версия … от …» / «Version …, …» line. 10.12.2026: only the card DMG
    # link was bumped, 0.11.12 shipped with 0.11.9 on the Qwerty page.
    # Any leftover mention of the old version fails the release (exit 8).
    python3 - "$STORE_DIR" "$VERSION" <<'PYSTORE' || exit 8
import datetime, re, sys
from pathlib import Path
store, new = Path(sys.argv[1]), sys.argv[2]
pages = [store / f for f in ("index.html", "en/index.html", "qwerty/index.html",
                             "en/qwerty/index.html", "llms.txt")]
pages = [p for p in pages if p.is_file()]
olds = set()
for p in pages:
    olds.update(re.findall(r"QwertySwitcher-([0-9][0-9.]*[0-9])\.dmg", p.read_text()))
olds.discard(new)
today = datetime.date.today()
ru_months = ["января", "февраля", "марта", "апреля", "мая", "июня", "июля",
             "августа", "сентября", "октября", "ноября", "декабря"]
ru_date = f"{today.day} {ru_months[today.month - 1]} {today.year}"
en_date = f"{today.day} {today:%B} {today.year}"
leftover = []
for p in pages:
    s = p.read_text()
    t = s
    for old in olds:
        o = re.escape(old)
        t = re.sub(rf"QwertySwitcher-{o}\.dmg", f"QwertySwitcher-{new}.dmg", t)
        t = re.sub(rf'("softwareVersion":\s*"){o}"', rf'\g<1>{new}"', t)
        t = re.sub(rf"\bv{o}(?=[\s·])", f"v{new}", t)
    v = r"[0-9][0-9.]*[0-9]"
    t = re.sub(rf"Версия {v} от \d{{1,2}} \S+ \d{{4}},", f"Версия {new} от {ru_date},", t)
    t = re.sub(rf"Version {v}, \d{{1,2}} [A-Z][a-z]+ \d{{4}},", f"Version {new}, {en_date},", t)
    if t != s:
        p.write_text(t)
        print(f"  updated version in {p}")
    for old in olds:
        if re.search(rf"(?<![0-9.]){re.escape(old)}(?![0-9])", t):
            leftover.append(f"{p}: {old}")
if leftover:
    print("ERROR: old version still on store pages:\n  " + "\n  ".join(leftover), file=sys.stderr)
    sys.exit(1)
PYSTORE
else
    echo "  note: $STORE_DIR not found — skipping publish step"
fi

# ── 7. Owner commands — PRINTED, never run from here ──
echo "[8/8] Done. Nothing was pushed or released — run these yourself:"
echo ""
echo "  cd \"$STORE_DIR\" && git add -A && git commit -m \"Qwerty Switcher $VERSION\" && git push"
echo "  cd \"$PROJECT_DIR\" && git add -A && git commit -m \"Release $VERSION (build $BUILD)\" && git push"
echo "  gh release create v$VERSION \"$DMG_PATH\" \"$ZIP_PATH\" \"$APPCAST_PATH\" --title \"Qwerty Switcher $VERSION\" --notes \"$NOTES\" --target $COMMIT_SHA"
echo ""
echo "✓ appcast: $APPCAST_PATH"
echo "✓ dmg:     $DMG_PATH"
echo "✓ zip:     $ZIP_PATH"
