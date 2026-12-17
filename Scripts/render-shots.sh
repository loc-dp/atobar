#!/usr/bin/env bash
# Renders the website's screenshots from demo data into site/src/assets/shots/.
#
#   ./Scripts/render-shots.sh           render and replace site/src/assets/shots/
#   ./Scripts/render-shots.sh --check   render into a temp dir and compare SHA-256 of every file
#                                       with the committed set; exit 1 on any difference
#
# Builds AtoBarPreview (release), wraps it in a throwaway AtoBarPreview.app (bundle id
# app.atolab.bar.preview) so the app's localized strings and fonts load from Bundle.main, then
# renders every shot once per language (-AppleLanguages '(en)' and '(vi)') with --demo, and
# converts each PNG to lossless WebP, twice: the @2x render as it is, and a half-size copy for
# 1x screens (cwebp's area-averaging downscale, alpha premultiplied, still lossless: no chroma
# subsampling to smear the icons and text). Output:
#   site/src/assets/shots/<en|vi>/<light|dark>/<name>.webp      the @2x render
#   site/src/assets/shots/<en|vi>/<light|dark>/<name>@1x.webp   half size, for 1x screens
#   site/src/assets/shots/manifest.json   {"langs": [...], "shots": [{name, width, height, kind}, ...]}
#                                         (sizes are the @2x pixels)
#
# The whole run shows battery control in one demo scene (BATTERY_SCENE, --battery <scene>): the Power
# popover gets its Charging card and the run adds settings-battery (the Battery pane),
# popover-power-24h (the day's chart with the charge limit's dashed line) and popover-power-devices
# (the popover scrolled to its last cards, which the Charging card pushes off the first screen).
# The scene is a battery held at its limit on the charger, which also sets what the menu bar and
# the Power cards read.
#
# Popovers, menu bar strips and the fan curve editor are rendered on a transparent background:
# the site draws the macOS material (translucent, rounded, shadowed) behind them.
#
# Each run also pins its region with -AppleLocale: en_GB for English, vi_VN for Vietnamese. The
# region sets how dates and locale-formatted times look (day-first dates and 24-hour times in
# both), whatever this Mac's region is. en_GB rather than en_US: en_US formats times as 12-hour,
# and macOS ignores -AppleICUForce24HourTime passed this way. The calendar's Monday-first week
# and the menu bar clock's 24-hour format come from the app's own settings, not the region.
#
# Needs Screen Recording permission for the terminal: the Settings and setup windows are
# captured with `screencapture`.
#
# --check is only meaningful against renders made on the same Mac: window shots follow this
# Mac's accent colour (blue is kept on purpose), screen scale and macOS version, so another Mac
# can produce different bytes from identical code.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

CHECK=0
for arg in "$@"; do
    case "$arg" in
        --check) CHECK=1 ;;
        -h|--help) sed -n '2,39p' "$0"; exit 0 ;;
        *) echo "Unknown option: $arg" >&2; exit 64 ;;
    esac
done

LANGS=(en vi)
THEMES=(light dark)
DEST="$ROOT_DIR/site/src/assets/shots"
PLIST_SRC="$ROOT_DIR/Bundle/Info.plist"
CWEBP="$(command -v cwebp || true)"
if [[ -z "$CWEBP" ]]; then
    echo "render-shots: cwebp not found (brew install webp)" >&2
    exit 1
fi

# The renderer's own defaults domain. Never the app's (app.atolab.bar).
PREVIEW_ID="app.atolab.bar.preview"

# The battery-control scene of the whole run (see Sources/AtoDemo/DemoBatteryControl.swift).
BATTERY_SCENE="holding"

TMP_ROOT="${TMPDIR:-/tmp}"
WORK="$(mktemp -d "${TMP_ROOT%/}/atobar-shots.XXXXXX")"
STAGE=""
cleanup() {
    rm -rf "$WORK"
    if [[ -n "$STAGE" ]]; then rm -rf "$STAGE"; fi
    # Never the app's own domain, whatever PREVIEW_ID is changed to.
    if [[ -n "$PREVIEW_ID" && "$PREVIEW_ID" != "app.atolab.bar" ]]; then
        defaults delete "$PREVIEW_ID" >/dev/null 2>&1 || true
        rm -f "$HOME/Library/Preferences/$PREVIEW_ID.plist"
    fi
}
trap cleanup EXIT

echo "==> Building AtoBarPreview (release)"
swift build -c release --product AtoBarPreview
BIN_DIR="$(swift build -c release --show-bin-path)"

# The bundle: the binary, an Info.plist, the app icon, both .lproj folders and the fonts.
APP="$WORK/AtoBarPreview.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/Fonts"
cp "$BIN_DIR/AtoBarPreview" "$APP/Contents/MacOS/AtoBarPreview"
cp "$ROOT_DIR/Bundle/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
cp -R "$ROOT_DIR"/Bundle/Localization/*.lproj "$APP/Contents/Resources/"
cp "$ROOT_DIR"/Bundle/Fonts/*.ttf "$APP/Contents/Resources/Fonts/"

PLIST="$APP/Contents/Info.plist"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PLIST_SRC")"
BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$PLIST_SRC")"
pb() { /usr/libexec/PlistBuddy -c "$1" "$PLIST" >/dev/null; }
pb "Add :CFBundleIdentifier string $PREVIEW_ID"
pb "Add :CFBundleExecutable string AtoBarPreview"
pb "Add :CFBundleName string AtoBar"
pb "Add :CFBundlePackageType string APPL"
pb "Add :CFBundleInfoDictionaryVersion string 6.0"
pb "Add :CFBundleShortVersionString string $VERSION"
pb "Add :CFBundleVersion string $BUILD"
pb "Add :CFBundleIconFile string AppIcon"
pb "Add :CFBundleDevelopmentRegion string en"
pb "Add :CFBundleLocalizations array"
pb "Add :CFBundleLocalizations:0 string en"
pb "Add :CFBundleLocalizations:1 string vi"
pb "Add :LSUIElement bool true"
codesign --force --sign - "$APP"
echo "==> Assembled $APP ($VERSION, $BUILD)"

# The region each language renders in.
locale_for() {
    case "$1" in
        en) echo en_GB ;;
        vi) echo vi_VN ;;
        *) echo "render-shots: no locale for language $1" >&2; exit 1 ;;
    esac
}

# One render per language. The renderer clears only its own defaults domain
# (app.atolab.bar.preview), so the language has to come from the argument domain.
for lang in "${LANGS[@]}"; do
    locale="$(locale_for "$lang")"
    echo "==> Rendering $lang ($locale)"
    log="$WORK/render-$lang.log"
    status=0
    "$APP/Contents/MacOS/AtoBarPreview" -AppleLanguages "($lang)" -AppleLocale "$locale" --demo --battery "$BATTERY_SCENE" --out "$WORK/png/$lang" >"$log" 2>&1 || status=$?
    if [[ $status -ne 0 ]]; then
        cat "$log" >&2
        if grep -q "screencapture failed" "$log"; then
            echo "render-shots: a window capture came back empty. Give the terminal Screen Recording permission" >&2
            echo "  (System Settings > Privacy & Security > Screen & System Audio Recording) and run again." >&2
        fi
        echo "render-shots: AtoBarPreview failed for $lang (exit $status)" >&2
        exit 1
    fi
    tail -n 1 "$log"
done

# Every language must produce the same shots at the same sizes: the site lays them out once.
for lang in "${LANGS[@]:1}"; do
    if ! cmp -s "$WORK/png/${LANGS[0]}/manifest.json" "$WORK/png/$lang/manifest.json"; then
        echo "render-shots: the $lang manifest differs from ${LANGS[0]} (shot names or pixel sizes):" >&2
        diff "$WORK/png/${LANGS[0]}/manifest.json" "$WORK/png/$lang/manifest.json" >&2 || true
        exit 1
    fi
done

echo "==> Converting to WebP (@2x as rendered, @1x at half size)"
OUT="$WORK/shots"
# "name width height" per shot, in @2x pixels; every shot is drawn at 2x, so both are even.
python3 - "$WORK/png/${LANGS[0]}/manifest.json" >"$WORK/sizes.txt" <<'PY'
import json, sys
for s in json.load(open(sys.argv[1])):
    if s["width"] % 2 or s["height"] % 2:
        sys.exit(f"render-shots: {s['name']} is {s['width']}x{s['height']}, not an even @2x size")
    print(s["name"], s["width"], s["height"])
PY
for lang in "${LANGS[@]}"; do
    for theme in "${THEMES[@]}"; do
        mkdir -p "$OUT/$lang/$theme"
        while read -r name width height; do
            png="$WORK/png/$lang/$theme/$name.png"
            if [[ ! -s "$png" ]]; then
                echo "render-shots: empty capture $png. Does the terminal have Screen Recording permission?" >&2
                exit 1
            fi
            "$CWEBP" -quiet -lossless -z 9 -metadata none "$png" -o "$OUT/$lang/$theme/$name.webp"
            "$CWEBP" -quiet -lossless -z 9 -metadata none -resize $((width / 2)) $((height / 2)) \
                "$png" -o "$OUT/$lang/$theme/$name@1x.webp"
        done <"$WORK/sizes.txt"
    done
done

python3 - "$WORK/png/${LANGS[0]}/manifest.json" "$OUT/manifest.json" "${LANGS[@]}" <<'PY'
import json, sys
src, dst, langs = sys.argv[1], sys.argv[2], sys.argv[3:]
with open(src) as f:
    shots = json.load(f)
with open(dst, "w") as f:
    json.dump({"langs": langs, "shots": shots}, f, indent=2, sort_keys=True, ensure_ascii=False)
    f.write("\n")
PY

count="$(find "$OUT" -name '*.webp' | wc -l | tr -d ' ')"
shots="$(python3 -c 'import json, sys; print(len(json.load(open(sys.argv[1]))["shots"]))' "$OUT/manifest.json")"
expected=$(( ${#LANGS[@]} * ${#THEMES[@]} * shots * 2 ))
if [[ "$count" -ne "$expected" ]]; then
    echo "render-shots: $count WebP files, expected $expected (${#LANGS[@]} languages x ${#THEMES[@]} themes x $shots shots x @2x and @1x)" >&2
    exit 1
fi
echo "==> $count WebP files"

# SHA-256 of every file under a tree, by relative path.
hashes() { (cd "$1" && find . -type f ! -name .DS_Store | LC_ALL=C sort | xargs shasum -a 256); }

if [[ $CHECK -eq 1 ]]; then
    if [[ ! -d "$DEST" ]]; then
        echo "render-shots: nothing committed at $DEST to check against" >&2
        exit 1
    fi
    if ! hashes "$DEST" >"$WORK/committed.sha256" || ! hashes "$OUT" >"$WORK/rendered.sha256"; then
        echo "render-shots: could not hash the shot trees" >&2
        exit 1
    fi
    if diff "$WORK/committed.sha256" "$WORK/rendered.sha256" >"$WORK/check.diff"; then
        echo "==> --check: all files match $DEST"
        exit 0
    fi
    echo "render-shots: renders differ from $DEST (< committed, > new):" >&2
    cat "$WORK/check.diff" >&2
    exit 1
fi

# Replace the committed set in one rename: stage next to it (same volume), then swap.
mkdir -p "$(dirname "$DEST")"
STAGE="$(mktemp -d "$(dirname "$DEST")/.shots-new.XXXXXX")"
cp -R "$OUT/." "$STAGE/"
chmod 755 "$STAGE"
OLD="$STAGE.old"
if [[ -d "$DEST" ]]; then mv "$DEST" "$OLD"; fi
if ! mv "$STAGE" "$DEST"; then
    # Put the committed set back rather than leave no shots at all.
    if [[ -d "$OLD" ]] && ! mv "$OLD" "$DEST"; then
        echo "render-shots: could not restore the previous shots either; they are at $OLD" >&2
        exit 1
    fi
    echo "render-shots: could not move the new shots into $DEST; the previous set is kept" >&2
    exit 1
fi
STAGE="$OLD"
echo "==> Wrote $DEST"
