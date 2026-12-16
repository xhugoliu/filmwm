#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_BUNDLE="${APP_BUNDLE:-$ROOT_DIR/build/FilmWM.app}"
OUT_DIR="${OUT_DIR:-$ROOT_DIR/build/release}"

if [[ ! -d "$APP_BUNDLE" ]]; then
  echo "Error: app bundle not found at $APP_BUNDLE (run ./scripts/bundle.sh first)" >&2
  exit 1
fi

VERSION="${FILMWM_VERSION:-$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP_BUNDLE/Contents/Info.plist")}"
VERSION="${VERSION#v}"
TAG="${RELEASE_TAG:-v${VERSION}}"

if [[ -n "${ARCH_LABEL:-}" ]]; then
  RESOLVED_ARCH="$ARCH_LABEL"
else
  ARCHS_RAW="$(lipo -archs "$APP_BUNDLE/Contents/MacOS/FilmWM")"
  if [[ "$ARCHS_RAW" == *"arm64"* && "$ARCHS_RAW" == *"x86_64"* ]]; then
    RESOLVED_ARCH="universal"
  else
    RESOLVED_ARCH="$(echo "$ARCHS_RAW" | tr ' ' '-')"
  fi
fi

ZIP_NAME="FilmWM-${TAG}-${RESOLVED_ARCH}.zip"
DMG_NAME="FilmWM-${TAG}-${RESOLVED_ARCH}.dmg"
ZIP_PATH="$OUT_DIR/$ZIP_NAME"
DMG_PATH="$OUT_DIR/$DMG_NAME"
CHECKSUM_PATH="$OUT_DIR/SHA256SUMS.txt"

mkdir -p "$OUT_DIR"
rm -f "$ZIP_PATH" "$DMG_PATH" "$CHECKSUM_PATH"

echo "==> Creating ZIP archive ($ZIP_NAME)..."
ditto -c -k --keepParent "$APP_BUNDLE" "$ZIP_PATH"

echo "==> Creating DMG image ($DMG_NAME)..."
STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/filmwm-dmg.XXXXXX")"
trap 'rm -rf "$STAGE_DIR"' EXIT

ditto "$APP_BUNDLE" "$STAGE_DIR/FilmWM.app"
ln -s /Applications "$STAGE_DIR/Applications"

hdiutil create \
  -volname "FilmWM ${VERSION}" \
  -srcfolder "$STAGE_DIR" \
  -ov \
  -format UDZO \
  -imagekey zlib-level=9 \
  "$DMG_PATH"

# Optional Developer ID signing + Apple notarization for the DMG when configured.
if [[ -n "${CODESIGN_IDENTITY:-}" && "$CODESIGN_IDENTITY" == "Developer ID Application:"* ]]; then
  echo "==> Signing DMG with \"$CODESIGN_IDENTITY\"..."
  DMG_SIGN_ARGS=(--force --sign "$CODESIGN_IDENTITY" --timestamp)
  if [[ -n "${CODESIGN_KEYCHAIN:-}" ]]; then
    DMG_SIGN_ARGS+=(--keychain "$CODESIGN_KEYCHAIN")
  fi
  codesign "${DMG_SIGN_ARGS[@]}" "$DMG_PATH"

  if [[ -n "${NOTARY_KEYCHAIN_PROFILE:-}" ]]; then
    echo "==> Notarizing DMG via notarytool profile \"$NOTARY_KEYCHAIN_PROFILE\"..."
    NOTARY_ARGS=(submit "$DMG_PATH" --keychain-profile "$NOTARY_KEYCHAIN_PROFILE" --wait)
    if [[ -n "${CODESIGN_KEYCHAIN:-}" ]]; then
      NOTARY_ARGS+=(--keychain "$CODESIGN_KEYCHAIN")
    fi
    xcrun notarytool "${NOTARY_ARGS[@]}"
    xcrun stapler staple "$DMG_PATH"
    xcrun stapler validate "$DMG_PATH"
  fi
fi

echo "==> Writing SHA256SUMS.txt..."
(
  cd "$OUT_DIR"
  shasum -a 256 "$ZIP_NAME" "$DMG_NAME" > SHA256SUMS.txt
)

ZIP_SHA256="$(shasum -a 256 "$ZIP_PATH" | awk '{print $1}')"
DMG_SHA256="$(shasum -a 256 "$DMG_PATH" | awk '{print $1}')"

if [[ "${WRITE_GITHUB_OUTPUT:-0}" == "1" && -n "${GITHUB_OUTPUT:-}" ]]; then
  {
    echo "version=$VERSION"
    echo "tag=$TAG"
    echo "arch_label=$RESOLVED_ARCH"
    echo "zip_name=$ZIP_NAME"
    echo "zip_path=$ZIP_PATH"
    echo "zip_sha256=$ZIP_SHA256"
    echo "dmg_name=$DMG_NAME"
    echo "dmg_path=$DMG_PATH"
    echo "dmg_sha256=$DMG_SHA256"
    echo "checksum_path=$CHECKSUM_PATH"
  } >> "$GITHUB_OUTPUT"
fi

echo "==> Release artifacts ready in $OUT_DIR:"
ls -lh "$ZIP_PATH" "$DMG_PATH" "$CHECKSUM_PATH"
cat "$CHECKSUM_PATH"
