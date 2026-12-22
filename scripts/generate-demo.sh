#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TMP_BIN="$(mktemp "${TMPDIR:-/tmp}/filmwm-demo-gen.XXXXXX")"
trap 'rm -f "$TMP_BIN"' EXIT

swiftc -O -parse-as-library \
  "$ROOT_DIR"/Sources/FilmWMCore/*.swift \
  "$ROOT_DIR"/scripts/generate-demo.swift \
  -o "$TMP_BIN"

exec "$TMP_BIN" "$@"
