#!/usr/bin/env python3
"""Fill a throwaway dev board with sample todos and record what the phone reads.

Run against a dev server started from this checkout on a fresh starter board
(never the installed Agenda on port 8552):

    AGENDA_DEV_PORT=8586 scripts/dev.sh --fresh --no-open &
    python3 android/tools/make_fixture_board.py --url http://127.0.0.1:8586 \
        --out android/app/src/test/resources/fixtures

It adds made-up todos to the starter projects (sub-items, statuses, effort,
a deadline, Later, someone else's todo, notes), then saves
`GET /api/sync/canonical-v2` and `GET /api/sync/board-order` as
starter_canonical_v2.json and starter_board_order.json. The JVM tests serve
those files from a fake Mac. Standard library only.
"""
from __future__ import annotations

import argparse
import json
import pathlib
import sys
import urllib.request
from datetime import date, timedelta


def call(base: str, method: str, path: str, body: dict | None = None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(base + path, data=data, method=method,
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=10) as resp:
        text = resp.read().decode()
        return json.loads(text) if text else None


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--url", required=True)
    parser.add_argument("--out", required=True)
    parser.add_argument("--no-fill", action="store_true", help="record the board as it is")
    args = parser.parse_args()
    base = args.url.rstrip("/")
    if base.endswith(":8552"):
        print("Refusing port 8552: that's the installed Agenda.", file=sys.stderr)
        return 2

    if not args.no_fill:
        call(base, "PATCH", "/api/settings", {"points_enabled": True})
        listing = call(base, "GET", "/api/projects")["projects"]
        projects = [p for row in listing.values() for p in row]
        first, second, third = (projects + projects + projects)[:3]
        # A second row, so the board shows more than one.
        fourth = call(base, "POST", "/api/projects",
                      {"name": "Reading group", "category": "in_development",
                       "northstars": ["Pick, read and discuss one book a month."]})
        soon = (date.today() + timedelta(days=3)).isoformat()

        def add(project, text, effort=None, **extra):
            todo = call(base, "POST", "/api/todos", {"project_id": project["id"], "text": text, **extra})
            if effort is not None:  # creating a todo doesn't take effort; an edit does
                todo = call(base, "PATCH", f"/api/todos/{todo['id']}", {"effort": effort, "effort_set": True})
            return todo

        draft = add(first, "Draft the quarterly update", effort=3, deadline=soon)
        add(first, "Collect the figures", parent_id=draft["id"], effort=2)
        add(first, "Ask for comments", parent_id=draft["id"], effort=1)
        add(first, "Reply to the venue about dates", in_progress=True, effort=1)
        add(first, "Book the meeting room", flagged=True)
        add(first, "Check the shared calendar", awaiting_review=True)
        add(first, "Wait for the signed form", owner="Alex")
        add(first, "Tidy the reading list", for_later=True)
        done = add(first, "Send the agenda")
        call(base, "POST", f"/api/todos/{done['id']}/complete")
        note = add(second, "Outline the next chapter", is_blocker=True, effort=5)
        call(base, "POST", f"/api/todos/{note['id']}/notes",
             {"text": "Start from the summary in the last draft.", "author": "human"})
        add(second, "Find two more examples", effort=2)
        add(third, "Try the new layout idea", for_later=True)
        add(third, "Sketch the first screen", effort=3)
        add(fourth, "Choose the next book", effort=1)
        add(fourth, "Send the discussion questions", effort=2)

    out = pathlib.Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    for name, path in (("starter_canonical_v2.json", "/api/sync/canonical-v2"),
                       ("starter_board_order.json", "/api/sync/board-order")):
        payload = call(base, "GET", path)
        (out / name).write_text(json.dumps(payload, indent=1, sort_keys=True) + "\n")
        print(f"wrote {out / name}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
