#!/bin/zsh
# Build Better Notch into a .app bundle.
#   ./build.sh            debug build -> build/Better Notch.app
#   ./build.sh --release  release build
#   ./build.sh --run      build, then (re)launch
set -euo pipefail
cd "$(dirname "$0")"

CONFIG=debug
RUN=0
for a in "$@"; do
  case $a in
    --release) CONFIG=release ;;
    --run) RUN=1 ;;
  esac
done

swift build -c $CONFIG 2>&1 | { grep -vE '^\[[0-9]+/[0-9]+\] (Compiling|Emitting)' || true; }
BIN=$(swift build -c $CONFIG --show-bin-path)/BetterNotch
[[ -f $BIN ]] || { echo "build failed"; exit 1; }

APP="build/Better Notch.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/BetterNotch"
cp Resources/Info.plist "$APP/Contents/Info.plist"
[[ -f Resources/AppIcon.icns ]] && cp Resources/AppIcon.icns "$APP/Contents/Resources/"
# Sign with a stable identity when one exists, so macOS privacy permissions (Accessibility,
# Screen Recording…) survive rebuilds. Ad-hoc signatures change every build and break them.
# Override with BN_SIGN_ID; create a local one with Tools/make-signing-cert.sh.
SIGN_ID=${BN_SIGN_ID:-$(security find-identity -p codesigning 2>/dev/null | awk -F'"' '/Better Notch Local Signing|Apple Development|Developer ID Application/ {print $2; exit}')}
SIGN_ID=${SIGN_ID:--}
codesign --force --sign "$SIGN_ID" --identifier app.betternotch.BetterNotch --entitlements Resources/BetterNotch.entitlements "$APP" >/dev/null
[[ $SIGN_ID == - ]] && echo "note: ad-hoc signed; permissions reset on every rebuild (run Tools/make-signing-cert.sh)"
codesign --verify --strict "$APP"
echo "built: $APP"

if [[ $RUN == 1 ]]; then
  pkill -x BetterNotch 2>/dev/null || true
  sleep 0.3
  open "$APP"
fi
