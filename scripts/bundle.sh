#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="FilmWM"
BUNDLE_ID="io.github.filmwm.app"
OUT_DIR="$ROOT_DIR/build"
APP_BUNDLE="$OUT_DIR/$APP_NAME.app"
ICON_FILE="$ROOT_DIR/Assets/AppIcon.icns"

cd "$ROOT_DIR"

DEFAULT_VERSION="$(sed -nE 's/^[[:space:]]*public static let appVersion = "([^"]+)"/\1/p' "$ROOT_DIR/Sources/FilmWMCore/Config.swift" | head -n 1)"
if [[ -z "$DEFAULT_VERSION" ]]; then
  echo "Error: failed to read appVersion from Sources/FilmWMCore/Config.swift" >&2
  exit 1
fi

VERSION="${FILMWM_VERSION:-$DEFAULT_VERSION}"
VERSION="${VERSION#v}"
BUILD_NUMBER="${FILMWM_BUILD_NUMBER:-1}"
BUILD_ARCHS="${BUILD_ARCHS:-arm64}"

BUILD_CMD=(swift build -c release)
BIN_PATH_CMD=(swift build -c release)
read -r -a ARCH_ARRAY <<< "$BUILD_ARCHS"
for arch in "${ARCH_ARRAY[@]}"; do
  if [[ -n "$arch" ]]; then
    BUILD_CMD+=(--arch "$arch")
    BIN_PATH_CMD+=(--arch "$arch")
  fi
done
BIN_PATH_CMD+=(--show-bin-path)

if [[ "${SWIFT_WARNINGS_AS_ERRORS:-0}" == "1" ]]; then
  BUILD_CMD+=(-Xswiftc -warnings-as-errors)
fi

if [[ ! -f "$ICON_FILE" ]]; then
  echo "==> Generating macOS AppIcon.icns..."
  "$ROOT_DIR/scripts/generate-icon.swift" "$ROOT_DIR"
fi

echo "==> Building release binaries (version=${VERSION}, build=${BUILD_NUMBER}, archs=${BUILD_ARCHS})..."
"${BUILD_CMD[@]}"

BIN_DIR="$("${BIN_PATH_CMD[@]}")"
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
    <string>${BUILD_NUMBER}</string>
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

ENABLE_HARDENED_RUNTIME="${CODESIGN_HARDENED_RUNTIME:-0}"
if [[ "$SIGN_IDENTITY" == "Developer ID Application:"* ]]; then
  ENABLE_HARDENED_RUNTIME="1"
fi

sign_target() {
  local target="$1"
  local args=(--force --sign "$SIGN_IDENTITY")
  if [[ -n "${CODESIGN_KEYCHAIN:-}" ]]; then
    args+=(--keychain "$CODESIGN_KEYCHAIN")
  fi
  if [[ "$ENABLE_HARDENED_RUNTIME" == "1" ]]; then
    args+=(--options runtime --timestamp)
  fi
  codesign "${args[@]}" "$target"
}

if [[ "$SIGN_IDENTITY" == "-" ]]; then
  echo "==> Ad-hoc code signing inside-out (tip: run ./scripts/setup-signing.sh once to keep Accessibility trust across rebuilds)..."
else
  echo "==> Code signing inside-out with \"$SIGN_IDENTITY\" (hardened_runtime=${ENABLE_HARDENED_RUNTIME})..."
fi

# Sign nested CLI binary first, then sign the outer .app bundle (avoids deprecated --deep).
sign_target "$APP_BUNDLE/Contents/MacOS/filmwmctl"
sign_target "$APP_BUNDLE"

echo "==> Verifying code signature..."
codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"

echo "==> Bundle ready:"
du -sh "$APP_BUNDLE" "$APP_BUNDLE/Contents/MacOS/FilmWM" "$APP_BUNDLE/Contents/MacOS/filmwmctl"
lipo -info "$APP_BUNDLE/Contents/MacOS/FilmWM" "$APP_BUNDLE/Contents/MacOS/filmwmctl"
echo ""
echo "To install locally:"
echo "  cp -R \"$APP_BUNDLE\" /Applications/FilmWM.app"
echo "  ln -sf /Applications/FilmWM.app/Contents/MacOS/filmwmctl /opt/homebrew/bin/filmwmctl"
