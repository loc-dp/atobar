#!/usr/bin/env bash
# Builds dist/AtoBar.app (release, ad-hoc signed).
#
#   ./Scripts/build-app.sh            build dist/AtoBar.app
#   ./Scripts/build-app.sh --install  build, copy to /Applications and relaunch
#   ./Scripts/build-app.sh --dmg      build and also make dist/AtoBar.dmg to share
#                                     and dist/SHA256SUMS.txt for it
#   ./Scripts/build-app.sh --shortcuts  build with the AtoBar actions listed in Shortcuts. Off by
#                                     default: macOS runs them only for an app with a team identifier
#
# Options can be combined. No Developer ID is used: the app is signed ad-hoc,
# so on another Mac, open it once, then System Settings > Privacy & Security > Open Anyway.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

INSTALL=0
DMG=0
SHORTCUTS=0
for arg in "$@"; do
    case "$arg" in
        --install) INSTALL=1 ;;
        --dmg) DMG=1 ;;
        --shortcuts) SHORTCUTS=1 ;;
        -h|--help) sed -n '2,13p' "$0"; exit 0 ;;
        *) echo "Unknown option: $arg" >&2; exit 64 ;;
    esac
done

APP_NAME="AtoBar"
PLIST_SRC="$ROOT_DIR/Bundle/Info.plist"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PLIST_SRC")"
BUILD_NUMBER="$(git rev-list --count HEAD 2>/dev/null || echo 1)"

echo "==> Building $APP_NAME $VERSION ($BUILD_NUMBER)"
BIN_DIR="$(swift build -c release --show-bin-path)"
# The helper first: it is signed here, and its hash is linked into the app, which installs no
# other helper as root. The hash is in the file name so that a new one always relinks the app.
swift build -c release --product atobar-fanctl
FANCTL="$ROOT_DIR/.build/fanctl/atobar-fanctl"
rm -rf "$ROOT_DIR/.build/fanctl"
mkdir -p "$ROOT_DIR/.build/fanctl"
install -m 755 "$BIN_DIR/atobar-fanctl" "$FANCTL"
codesign --force --sign - "$FANCTL"
FANCTL_SHA="$(shasum -a 256 "$FANCTL" | cut -d' ' -f1)"
FANCTL_SHA_FILE="$ROOT_DIR/.build/fanctl/$FANCTL_SHA.sha256"
printf '%s' "$FANCTL_SHA" > "$FANCTL_SHA_FILE"
APP_SWIFT_FLAGS=()
if [[ $SHORTCUTS -eq 1 ]]; then
# Shortcuts finds the AtoBar actions in Contents/Resources/Metadata.appintents. Xcode makes that from the
# compiler's "const values" for the types that conform to App Intents protocols, so the same is done here: the
# compiler writes them next to the objects (one file for the module) while the release build runs.
APPINTENTS_DIR="$ROOT_DIR/.build/appintents"
rm -rf "$APPINTENTS_DIR"
mkdir -p "$APPINTENTS_DIR"
cat > "$APPINTENTS_DIR/protocols.json" <<'JSON'
["AppIntent", "EntityQuery", "AppEntity", "TransientEntity", "AppEnum", "AppShortcutProviding",
 "AppShortcutsProvider", "AnyResolverProviding", "AppIntentsPackage", "DynamicOptionsProvider"]
JSON
# A file from an earlier build would pass the check below even if the compiler stopped writing it, and
# would describe sources that have since changed. It is deleted with the objects, so that the build compiles
# the module again and writes it even when no source changed since the last run.
CONST_VALUES="$BIN_DIR/$APP_NAME.build/$APP_NAME.swiftconstvalues"
rm -f "$CONST_VALUES" "$BIN_DIR/$APP_NAME.build/"*.o
APP_SWIFT_FLAGS=(
    -Xswiftc -emit-const-values
    -Xswiftc -Xfrontend -Xswiftc -const-gather-protocols-file
    -Xswiftc -Xfrontend -Xswiftc "$APPINTENTS_DIR/protocols.json"
)
fi
# The expansion is guarded: bash 3.2 treats an empty array as unset under set -u.
swift build -c release --product "$APP_NAME" \
    -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __fanctl_sha -Xlinker "$FANCTL_SHA_FILE" \
    ${APP_SWIFT_FLAGS[@]+"${APP_SWIFT_FLAGS[@]}"}

APP_DIR="$ROOT_DIR/dist/$APP_NAME.app"
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Helpers" "$APP_DIR/Contents/Resources"

cp "$BIN_DIR/$APP_NAME" "$APP_DIR/Contents/MacOS/$APP_NAME"
install -m 755 "$FANCTL" "$APP_DIR/Contents/Helpers/atobar-fanctl"
cp "$PLIST_SRC" "$APP_DIR/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$APP_DIR/Contents/Info.plist"

if [[ ! -f "$ROOT_DIR/Bundle/AppIcon.icns" ]]; then
    echo "==> Generating app icon"
    swift "$ROOT_DIR/Scripts/make-icon.swift"
fi
cp "$ROOT_DIR/Bundle/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"
# English and Vietnamese strings, plus the brand heading font.
cp -R "$ROOT_DIR"/Bundle/Localization/*.lproj "$APP_DIR/Contents/Resources/"
if compgen -G "$ROOT_DIR/Bundle/Fonts/*.ttf" >/dev/null; then
    mkdir -p "$APP_DIR/Contents/Resources/Fonts"
    cp "$ROOT_DIR"/Bundle/Fonts/*.ttf "$APP_DIR/Contents/Resources/Fonts/"
fi
printf 'APPL????' > "$APP_DIR/Contents/PkgInfo"

if [[ $SHORTCUTS -eq 1 ]]; then
# The metadata goes in before signing, which seals the Resources folder. The tool writes a folder called
# Metadata.appintents inside --output, so the output is Resources itself.
if [[ ! -f "$CONST_VALUES" ]]; then
    echo "The compiler wrote no const values for $APP_NAME: $CONST_VALUES" >&2
    exit 1
fi
MIN_MACOS="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$PLIST_SRC")"
find "$ROOT_DIR/Sources/$APP_NAME" -name '*.swift' | sort > "$APPINTENTS_DIR/sources.txt"
echo "$CONST_VALUES" > "$APPINTENTS_DIR/const-values.txt"
echo "==> Writing the Shortcuts metadata"
APPINTENTS_TOOL="$(xcrun --find appintentsmetadataprocessor)"
# In a variable first, so that a failing xcodebuild stops the script instead of passing an empty version.
XCODE_BUILD="$(xcodebuild -version | awk '/Build version/ { print $3 }')"
if [[ -z "$XCODE_BUILD" ]]; then
    echo "Could not read the Xcode build version from xcodebuild." >&2
    exit 1
fi
"$APPINTENTS_TOOL" \
    --output "$APP_DIR/Contents/Resources" \
    --toolchain-dir "$(dirname "$(dirname "$(dirname "$APPINTENTS_TOOL")")")" \
    --module-name "$APP_NAME" \
    --sdk-root "$(xcrun --show-sdk-path)" \
    --xcode-version "$XCODE_BUILD" \
    --platform-family macOS \
    --deployment-target "$MIN_MACOS" \
    --target-triple "$(uname -m)-apple-macosx$MIN_MACOS" \
    --source-file-list "$APPINTENTS_DIR/sources.txt" \
    --swift-const-vals-list "$APPINTENTS_DIR/const-values.txt"
if [[ ! -s "$APP_DIR/Contents/Resources/Metadata.appintents/extract.actionsdata" ]]; then
    echo "No Shortcuts metadata was written for $APP_NAME." >&2
    exit 1
fi
fi

# Not --deep: that would sign the helper again and change its hash.
codesign --force --sign - "$APP_DIR"
codesign --verify --deep --strict "$APP_DIR"
if [[ "$(shasum -a 256 "$APP_DIR/Contents/Helpers/atobar-fanctl" | cut -d' ' -f1)" != "$FANCTL_SHA" ]] ||
    ! LC_ALL=C grep -aq "$FANCTL_SHA" "$APP_DIR/Contents/MacOS/$APP_NAME"; then
    echo "The app does not carry the hash of its own AtoBar helper." >&2
    exit 1
fi
echo "==> Built $APP_DIR"

if [[ $DMG -eq 1 ]]; then
    DMG_PATH="$ROOT_DIR/dist/$APP_NAME.dmg"
    STAGING="$(mktemp -d)"
    cp -R "$APP_DIR" "$STAGING/"
    ln -s /Applications "$STAGING/Applications"
    rm -f "$DMG_PATH"
    hdiutil create -quiet -volname "$APP_NAME $VERSION" -srcfolder "$STAGING" -ov -format UDZO "$DMG_PATH"
    rm -rf "$STAGING"
    (cd "$ROOT_DIR/dist" && shasum -a 256 "$(basename "$DMG_PATH")" > SHA256SUMS.txt)
    echo "==> Disk image: $DMG_PATH"
    echo "==> Checksum:   $ROOT_DIR/dist/SHA256SUMS.txt"
fi

if [[ $INSTALL -eq 1 ]]; then
    TARGET="/Applications/$APP_NAME.app"
    echo "==> Installing to $TARGET"
    osascript -e "tell application id \"app.atolab.bar\" to quit" >/dev/null 2>&1 || true
    sleep 1
    pkill -x "$APP_NAME" >/dev/null 2>&1 || true
    rm -rf "$TARGET"
    # The app used to be called StatBar: quit and remove that copy so only one runs.
    LEGACY="/Applications/StatBar.app"
    if [[ -d "$LEGACY" ]]; then
        osascript -e "tell application id \"com.statbar.app\" to quit" >/dev/null 2>&1 || true
        sleep 1
        pkill -x StatBar >/dev/null 2>&1 || true
        rm -rf "$LEGACY"
        echo "==> Removed old $LEGACY"
    fi
    ditto "$APP_DIR" "$TARGET"
    open "$TARGET"
    echo "==> Installed and launched $TARGET"
fi
