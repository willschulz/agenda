#!/usr/bin/env bash
# build-meeting-helper.sh — build agenda-meeting-helper, which transcribes
# meetings recorded on the Mac (speech recognition + speaker separation).
#
# It lives in apple/AgendaMeetingPipeline, apart from the app's own package,
# so the app never links FluidAudio and keeps its macOS 13 minimum (the
# helper needs macOS 14). assemble-app.sh copies the result into
# Contents/Resources/bin/AgendaMeetingHelper.
set -euo pipefail
PKG_DIR="$(cd "$(dirname "$0")/.." && pwd)"   # mac/Agenda
PIPELINE_DIR="$(cd "$PKG_DIR/../../apple/AgendaMeetingPipeline" && pwd)"
echo "==> Building meeting helper…"
(cd "$PIPELINE_DIR" && swift build -c release --product agenda-meeting-helper)
