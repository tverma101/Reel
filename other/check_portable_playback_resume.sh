#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/reel-portable-resume.XXXXXX")"
BINARY="$TEMP_DIR/check-portable-playback-resume"
trap 'unlink "$BINARY"; rmdir "$TEMP_DIR"' EXIT

xcrun swiftc "$ROOT/iina/PortablePlaybackResume.swift" \
  "$ROOT/other/test_portable_playback_resume.swift" \
  -o "$BINARY"
"$BINARY"
