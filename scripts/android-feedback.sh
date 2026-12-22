#!/usr/bin/env bash
# android-feedback.sh — read feedback a paired Android phone sent to this Mac.
#
#   scripts/android-feedback.sh list            # newest first: id, time, screen, note
#   scripts/android-feedback.sh show <id>       # everything, with the screenshot's path
#   scripts/android-feedback.sh where           # the feedback folder
#   add --json for JSON; --dir <folder> to read another folder
#
# Read only. Feedback lives in a `feedback` folder next to the board
# (~/Library/Application Support/Agenda/feedback for the installed app; set
# AGENDA_DB_PATH or AGENDA_FEEDBACK_DIR for a dev server's). It reads files,
# so Agenda needn't be running. An agent can open the screenshot path `show`
# prints. See docs/ANDROID.md, "Feedback".
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PY="$ROOT/mac/Agenda/vendor/python/bin/python3"
[[ -x "$PY" ]] || PY="$(command -v python3)"
if [[ $# -eq 0 ]]; then set -- list; fi
exec "$PY" -I "$ROOT/android_feedback.py" "$@"
