#!/usr/bin/env bash
# dev.sh — run Agenda's server and web UI from this checkout, safely.
#
# This is the everyday development loop. It never touches your installed
# Agenda app or its database:
#   - data lives in ./data/dev.db (gitignored), seeded with the starter board
#     the first time;
#   - the server listens on 127.0.0.1:8551 (your installed Agenda uses 8552);
#   - Python comes from the same pinned runtime the app bundles
#     (mac/Agenda/vendor/python), downloaded on first use. No Xcode needed.
#
# Python changes reload automatically. For changes to static/index.html,
# reload the browser page.
#
# Usage:
#   scripts/dev.sh            # start (seed ./data/dev.db if it doesn't exist)
#   scripts/dev.sh --fresh    # delete ./data/dev.db first, then start
#   scripts/dev.sh --no-open  # don't open the browser (never opened without a terminal)
#   scripts/dev.sh --my-board # a copy of YOUR board, from Agenda's latest backup,
#                             # in ./data/my-board.db (meetings left out); add
#                             # --fresh to recopy. Your real board is never opened.
#   AGENDA_DEV_PORT=8553 scripts/dev.sh   # use another port (never 8552)
#   AGENDA_DEV_DB=/tmp/x.db scripts/dev.sh --fresh   # another throwaway board
#                                    # (tests/browser/tutorial_walkthrough.mjs)

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

PORT="${AGENDA_DEV_PORT:-8551}"
DB="${AGENDA_DEV_DB:-$ROOT/data/dev.db}"
# Open a browser only for a person at a terminal. An agent or script runs
# this without one, and a browser window popping up then just gets in the way.
if [[ -t 0 && -t 1 ]]; then open_browser=1; else open_browser=0; fi
fresh=0
my_board=0

for arg in "$@"; do
    case "$arg" in
        --fresh) fresh=1 ;;
        --no-open) open_browser=0 ;;
        --my-board) my_board=1 ;;
        -h|--help) sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "Unknown option: $arg (try --help)" >&2; exit 2 ;;
    esac
done

if [[ "$my_board" == 1 ]]; then
    DB="$ROOT/data/my-board.db"
fi

case "$DB" in
    *"/Application Support/Agenda"*)
        echo "ERROR: $DB is inside an installed Agenda's data folder; dev.sh only uses throwaway boards." >&2
        exit 1 ;;
esac

if [[ "$PORT" == "8552" || "$PORT" == "8562" ]]; then
    echo "ERROR: port $PORT belongs to the installed Agenda (8552) or Agenda Sandbox (8562)." >&2
    echo "       Pick another port, e.g. AGENDA_DEV_PORT=8553." >&2
    exit 1
fi

PY="$ROOT/mac/Agenda/vendor/python/bin/python3"
STAMP="$ROOT/mac/Agenda/vendor/.requirements.sha256"
want="$(shasum -a 256 requirements.txt | awk '{print $1}')"
if [[ ! -x "$PY" ]] || [[ "$(cat "$STAMP" 2>/dev/null)" != "$want" ]]; then
    echo "==> Setting up Agenda's pinned Python (one-time download, about a minute)…"
    "$ROOT/mac/Agenda/scripts/vendor-python.sh"
    echo "$want" > "$STAMP"
fi

if lsof -nP -iTCP:"$PORT" -sTCP:LISTEN >/dev/null 2>&1; then
    echo "ERROR: something is already listening on port $PORT." >&2
    echo "       Another dev server? Stop it, or use AGENDA_DEV_PORT=<port>." >&2
    exit 1
fi

mkdir -p "$ROOT/data"
if [[ "$fresh" == 1 ]]; then
    rm -f "$DB" "$DB-wal" "$DB-shm"
fi
export AGENDA_DB_PATH="$DB"
if [[ "$my_board" == 1 ]]; then
    # Keep the copy away from your real meeting folders and coding-tool logs.
    export AGENDA_MEETINGS_DIR="$ROOT/data/my-board-meetings"
    export CLAUDE_CONFIG_DIR="$ROOT/data/my-board-no-claude"
    mkdir -p "$AGENDA_MEETINGS_DIR" "$CLAUDE_CONFIG_DIR"
    if [[ ! -f "$DB" ]]; then
        PYTHONDONTWRITEBYTECODE=1 "$PY" "$ROOT/scripts/copy_my_board.py" "$DB"
    fi
fi
if [[ ! -f "$DB" ]]; then
    echo "==> Creating a development board at ${DB#$ROOT/}"
    PYTHONDONTWRITEBYTECODE=1 "$PY" seed.py
fi

URL="http://127.0.0.1:$PORT/"
echo "==> Agenda dev server: $URL  (data: ${DB#$ROOT/}; Ctrl-C to stop)"
if [[ "$open_browser" == 1 ]]; then
    # ?tutorial=none: a half-finished chapter this browser kept for the
    # address (from an earlier dev board) shouldn't take over this one.
    ( sleep 2; open "${URL}?tutorial=none" ) &
fi
# exec: this script's PID is uvicorn's reload supervisor, so `kill <pid>` stops
# the whole server. main.py ends open board streams on shutdown; the graceful
# timeout is a backstop so a reload or stop never waits on an open request.
PYTHONDONTWRITEBYTECODE=1 exec "$PY" -m uvicorn main:app --reload \
    --timeout-graceful-shutdown 3 --no-proxy-headers \
    --host 127.0.0.1 --port "$PORT"
