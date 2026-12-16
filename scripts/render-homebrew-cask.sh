#!/usr/bin/env bash
set -euo pipefail

VERSION=""
TAG=""
REPO="xhugoliu/filmwm"
ARTIFACT=""
SHA256=""
NOTARIZED="false"
OUTPUT_PATH=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version)   VERSION="$2"; shift 2 ;;
    --tag)       TAG="$2"; shift 2 ;;
    --repo)      REPO="$2"; shift 2 ;;
    --artifact)  ARTIFACT="$2"; shift 2 ;;
    --sha256)    SHA256="$2"; shift 2 ;;
    --notarized) NOTARIZED="$2"; shift 2 ;;
    --output)    OUTPUT_PATH="$2"; shift 2 ;;
    -h|--help)
      echo "Usage: $0 --version <X.Y.Z> --artifact <filename.dmg> --sha256 <hex> [--tag vX.Y.Z] [--repo owner/repo] [--notarized true|false] [--output path]"
      exit 0
      ;;
    *)
      echo "Error: unknown argument: $1" >&2
      exit 1
      ;;
  esac
done

VERSION="${VERSION#v}"
if [[ -z "$VERSION" || -z "$ARTIFACT" || -z "$SHA256" ]]; then
  echo "Error: --version, --artifact, and --sha256 are required" >&2
  exit 1
fi

if [[ -z "$TAG" ]]; then
  TAG="v${VERSION}"
fi

# Replace literal version with Homebrew Cask #{version} interpolation for idiomatic style.
VER_INTERP='#{version}'
TAG_TEMPLATE="${TAG//$VERSION/$VER_INTERP}"
ARTIFACT_TEMPLATE="${ARTIFACT//$VERSION/$VER_INTERP}"
OWNER="${REPO%%/*}"

if [[ "$NOTARIZED" == "true" ]]; then
  QUARANTINE_NOTE=""
else
  QUARANTINE_NOTE="

    This release is ad-hoc signed (not Apple-notarized). If macOS Gatekeeper blocks launch:
      xattr -dr com.apple.quarantine /Applications/FilmWM.app
    Or install with:
      brew install --cask --no-quarantine ${OWNER}/tap/filmwm"
fi

CASK_CONTENT="$(cat <<EOF
cask "filmwm" do
  version "${VERSION}"
  sha256 "${SHA256}"

  url "https://github.com/${REPO}/releases/download/${TAG_TEMPLATE}/${ARTIFACT_TEMPLATE}"
  name "FilmWM"
  desc "Keyboard-first horizontal filmstrip scrolling window manager"
  homepage "https://github.com/${REPO}"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on arch: :arm64
  depends_on macos: :sonoma

  app "FilmWM.app"
  binary "#{appdir}/FilmWM.app/Contents/MacOS/filmwmctl"

  zap trash: [
    "~/.config/filmwm",
    "~/Library/Application Support/filmwm",
    "~/Library/Caches/filmwm",
  ]

  caveats <<~EOS
    Grant Accessibility permission in:
      System Settings -> Privacy & Security -> Accessibility -> FilmWM${QUARANTINE_NOTE}
  EOS
end
EOF
)"

if [[ -n "$OUTPUT_PATH" ]]; then
  mkdir -p "$(dirname "$OUTPUT_PATH")"
  printf '%s\n' "$CASK_CONTENT" > "$OUTPUT_PATH"
else
  printf '%s\n' "$CASK_CONTENT"
fi
