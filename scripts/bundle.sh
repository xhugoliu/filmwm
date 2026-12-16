#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="FilmWM"
BUNDLE_ID="io.github.filmwm.app"
VERSION="0.1.0"
OUT_DIR="$ROOT_DIR/build"
APP_BUNDLE="$OUT_DIR/$APP_NAME.app"
ICON_FILE="$ROOT_DIR/Assets/AppIcon.icns"

cd "$ROOT_DIR"

if [[ ! -f "$ICON_FILE" ]]; then
  echo "==> Generating macOS AppIcon.icns..."
  "$ROOT_DIR/scripts/generate-icon.swift" "$ROOT_DIR"
fi

echo "==> Building release binaries (swift build -c release)..."
swift build -c release

BIN_DIR="$(swift build -c release --show-bin-path)"
DAEMON_BIN="$BIN_DIR/filmwm"
CLI_BIN="$BIN_DIR/filmwmctl"

if [[ ! -x "$DAEMON_BIN" || ! -x "$CLI_BIN" ]]; then
  echo "Error: expected binaries not found in $BIN_DIR" >&2
  exit 1
fi

echo "==> Assembling $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"

cp "$DAEMON_BIN" "$APP_BUNDLE/Contents/MacOS/FilmWM"
cp "$CLI_BIN" "$APP_BUNDLE/Contents/MacOS/filmwmctl"
cp "$ICON_FILE" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
cp "$ROOT_DIR/LICENSE" "$APP_BUNDLE/Contents/Resources/LICENSE"
cp "$ROOT_DIR/config.example.toml" "$APP_BUNDLE/Contents/Resources/config.example.toml"

cat > "$APP_BUNDLE/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>FilmWM</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
EOF

SIGN_IDENTITY="${CODESIGN_IDENTITY:-}"
if [[ -z "$SIGN_IDENTITY" ]]; then
  DEFAULT_DEV_CERT="FilmWM Local Dev"
  if security find-identity -p codesigning "$HOME/Library/Keychains/login.keychain-db" 2>/dev/null | grep -Fq "\"$DEFAULT_DEV_CERT\""; then
    SIGN_IDENTITY="$DEFAULT_DEV_CERT"
  else
    SIGN_IDENTITY="-"
  fi
fi

if [[ "$SIGN_IDENTITY" == "-" ]]; then
  echo "==> Ad-hoc code signing (tip: run ./scripts/setup-signing.sh once to keep Accessibility trust across rebuilds)..."
  codesign --force --deep --sign - "$APP_BUNDLE"
else
  echo "==> Code signing with \"$SIGN_IDENTITY\"..."
  codesign --force --deep --sign "$SIGN_IDENTITY" "$APP_BUNDLE"
fi

echo "==> Bundle ready:"
du -sh "$APP_BUNDLE" "$APP_BUNDLE/Contents/MacOS/FilmWM" "$APP_BUNDLE/Contents/MacOS/filmwmctl"
echo ""
echo "To install locally:"
echo "  cp -R \"$APP_BUNDLE\" /Applications/FilmWM.app"
echo "  ln -sf /Applications/FilmWM.app/Contents/MacOS/filmwmctl /opt/homebrew/bin/filmwmctl"
