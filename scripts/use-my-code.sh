#!/bin/bash
# Run your installed Agenda on your own copy of its code ("run my own code").
#
#   scripts/use-my-code.sh on [folder]   # use this checkout (or [folder])
#   scripts/use-my-code.sh reload        # restart Agenda to pick up edits
#   scripts/use-my-code.sh status        # which code is running now
#   scripts/use-my-code.sh off           # back to the app's built-in code
#
# The official, signed Agenda keeps its signature and iCloud sync: only the
# Python server and the board (main.py, db.py, static/, ...) come from your
# copy. Before it uses a copy, the app checks that its sync code matches the
# app's own (own_code_check.py); if it doesn't, or the copy fails to start,
# the app runs its built-in code and shows an orange "Built-in code" marker
# in the board's bottom-left corner. While your copy runs, the marker reads
# "Your own code".
#
# Changes to the native Mac app (mac/Agenda/Sources: windows, menus, sync)
# can't run this way; they arrive with a release.
#
# "on" and "reload" quit and reopen Agenda, which stops a meeting recording
# in progress on this Mac. Check with the user first if they might be in one.
set -euo pipefail

HERE="$(cd "$(dirname "$0")/.." && pwd)"
KEY=AgendaOwnCodePath
if [ "${AGENDA_SANDBOX:-0}" = 1 ]; then
  # Try the whole flow on the separate Agenda Sandbox app
  # (mac/Agenda/scripts/try-first-run.sh), never the real one.
  BUNDLE_ID=com.willschulz.Agenda.Sandbox
  PORT=8562
  APP="$HERE/mac/Agenda/dist/sandbox/Agenda Sandbox.app"
  SUPPORT="$HOME/Library/Application Support/Agenda Sandbox"
else
  BUNDLE_ID=com.willschulz.Agenda
  PORT=8552
  APP="$HOME/Applications/Agenda.app"
  [ -d "$APP" ] || APP=/Applications/Agenda.app
  SUPPORT="$HOME/Library/Application Support/Agenda"
fi
DB="$SUPPORT/agenda.db"

die() { echo "use-my-code: $*" >&2; exit 1; }

[ -d "$APP" ] || die "Agenda isn't installed (looked for $APP). Install the official release first."
SERVER="$APP/Contents/Resources/server"
PY="$APP/Contents/Resources/python/bin/python3"
[ -f "$SERVER/own_code_check.py" ] || die "this Agenda is too old to run your own code; update it (Agenda > Check for Updates...)."

running_dir() {
  # The folder the server on $PORT runs from.
  local pid
  pid=$(/usr/sbin/lsof -nP -tiTCP:$PORT -sTCP:LISTEN 2>/dev/null | head -1) || true
  [ -n "$pid" ] || { echo ""; return; }
  /usr/sbin/lsof -a -p "$pid" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p' | head -1
}

restart_app() {
  osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null 2>&1 || true
  # Wait for the app and its server to be gone; reopening an app that is
  # still quitting fails (LaunchServices error -600).
  for _ in $(seq 1 60); do
    if ! pgrep -f "$APP/Contents/MacOS/" >/dev/null \
       && ! /usr/sbin/lsof -nP -tiTCP:$PORT -sTCP:LISTEN >/dev/null 2>&1; then
      break
    fi
    sleep 0.25
  done
  local opened=0
  for _ in 1 2 3 4 5; do
    if open "$APP" 2>/dev/null; then opened=1; break; fi
    sleep 1
  done
  [ "$opened" = 1 ] || die "couldn't reopen $APP; open it by hand."
  for _ in $(seq 1 80); do
    if curl -s --max-time 1 -o /dev/null -w '%{http_code}' http://127.0.0.1:$PORT/api/projects | grep -q 200; then
      return 0
    fi
    sleep 0.5
  done
  die "Agenda didn't come back on port $PORT within 40 s. Open it and look at the window."
}

report() {
  local dir want
  dir="$(running_dir)"
  want="$(defaults read "$BUNDLE_ID" "$KEY" 2>/dev/null || true)"
  if [ -z "$want" ]; then
    echo "Agenda is running its built-in code."
  elif [ -n "$dir" ] && [ "$(cd "$dir" && pwd -P)" = "$(cd "$want" 2>/dev/null && pwd -P)" ]; then
    echo "Agenda is running your own code from $want."
  else
    echo "Your own code is set ($want) but Agenda is running its built-in code."
    local why
    if why=$("$PY" -I "$SERVER/own_code_check.py" "$SERVER" "$want" 2>&1); then
      echo "Your copy passed the sync check but didn't start. Its error, from loading it against a throwaway database:"
      local tmpdb
      tmpdb="$(mktemp -d)/check.db"
      (cd "$want" && AGENDA_DB_PATH="$tmpdb" AGENDA_MEETINGS_DIR="$(dirname "$tmpdb")" PYTHONDONTWRITEBYTECODE=1 \
        /usr/bin/perl -e 'alarm 30; exec @ARGV' "$PY" -c "import main" 2>&1 | tail -15) || true
      rm -rf "$(dirname "$tmpdb")"
      echo "Fix it, then: scripts/use-my-code.sh reload"
    else
      echo "Why: $why"
    fi
    return 1
  fi
}

backup() {
  [ -f "$DB" ] || return 0
  mkdir -p "$SUPPORT/backups"
  local dest="$SUPPORT/backups/before-own-code-$(date +%Y%m%d-%H%M%S).db"
  /usr/bin/sqlite3 "$DB" ".backup '$dest'" && echo "Backed up your board to $dest"
}

case "${1:-status}" in
  on)
    COPY="$(cd "${2:-$HERE}" && pwd -P)"
    if ! WHY=$("$PY" -I "$SERVER/own_code_check.py" "$SERVER" "$COPY" 2>&1); then
      die "Agenda can't run $COPY: $WHY"
    fi
    backup
    defaults write "$BUNDLE_ID" "$KEY" "$COPY"
    restart_app
    report
    ;;
  reload)
    [ -n "$(defaults read "$BUNDLE_ID" "$KEY" 2>/dev/null || true)" ] || die "your own code isn't on; run: scripts/use-my-code.sh on"
    restart_app
    report
    ;;
  off)
    defaults delete "$BUNDLE_ID" "$KEY" 2>/dev/null || true
    restart_app
    report
    ;;
  status)
    report
    ;;
  *)
    sed -n '2,8p' "$0"; exit 2
    ;;
esac
