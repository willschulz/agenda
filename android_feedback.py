"""Feedback from a paired Android phone (remote mode, docs/remote_devices.md).

A tester taps "Send feedback" in Agenda for Android (or answers its offer
after taking a screenshot). The phone sends a typed note, a screenshot of the
screen it was on, the app's version and the screen's name to this Mac with
`POST /api/remote/feedback`, the one remote route that writes anything other
than the board. Nothing goes anywhere else: the phone talks only to the Mac
it's paired with, and the Mac keeps the feedback in a folder next to the
board:

    <board folder>/feedback/<YYYYMMDD-HHMMSS>-<id>/feedback.json
                                                  /screenshot.png (or .jpg)

The local API (`GET /api/feedback`, `GET /api/feedback/{id}`,
`GET /api/feedback/{id}/screenshot`) and `scripts/android-feedback.sh`
read it back for the maintainer's agent on this Mac. Neither is reachable
from a phone (they aren't on remote_devices.REMOTE_ROUTES).

Replays are safe: the phone keeps unsent feedback in an outbox and sends it
again until the Mac answers, so the same id saved twice is kept once.
Standard library only, so the CLI runs without the server.
"""
from __future__ import annotations

import base64
import binascii
import json
import os
import re
import shutil
import sys
import tempfile
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Optional

# The whole request body, screenshot included (base64 adds a third). The app
# shrinks a screenshot until it fits; the Mac refuses anything larger, unread.
MAX_BODY_BYTES = 6 * 1024 * 1024
MAX_NOTE_CHARS = 4000
MAX_FIELD_CHARS = 120
# A phone that keeps sending can't fill the disk: past this many items the Mac
# refuses new ones (507) until some are deleted.
MAX_ITEMS = 500

ID_PATTERN = re.compile(r"^[A-Za-z0-9-]{8,64}$")
PNG_MAGIC = b"\x89PNG\r\n\x1a\n"
JPEG_MAGIC = b"\xff\xd8\xff"


class FeedbackError(ValueError):
    def __init__(self, status: int, message: str):
        super().__init__(message)
        self.status = status


def feedback_dir(db_path: Optional[Path] = None) -> Path:
    """Where feedback is kept: AGENDA_FEEDBACK_DIR, else `feedback` beside the
    board's database (the server passes db.DB_PATH; the CLI reads
    AGENDA_DB_PATH as db.py does, else the installed app's folder)."""
    override = os.environ.get("AGENDA_FEEDBACK_DIR", "").strip()
    if override:
        return Path(override).expanduser()
    if db_path is None:
        env = os.environ.get("AGENDA_DB_PATH", "").strip()
        db_path = Path(env) if env else Path.home() / "Library" / "Application Support" / "Agenda" / "agenda.db"
    return Path(db_path).expanduser().parent / "feedback"


def _now() -> str:
    return datetime.now(timezone.utc).replace(microsecond=0).isoformat()


def _clean(value: Any, limit: int = MAX_FIELD_CHARS) -> str:
    text = " ".join(str(value or "").split())
    return text[:limit]


def _folders(root: Path) -> list[Path]:
    if not root.is_dir():
        return []
    return sorted((p for p in root.iterdir() if p.is_dir() and (p / "feedback.json").is_file()),
                  key=lambda p: p.name, reverse=True)


def _find(root: Path, item_id: str) -> Optional[Path]:
    if not ID_PATTERN.match(item_id or ""):
        return None
    for folder in _folders(root):
        if folder.name.endswith("-" + item_id):
            return folder
    return None


def save(payload: dict[str, Any], device: Optional[dict[str, Any]], root: Optional[Path] = None) -> dict[str, Any]:
    """Keep one piece of feedback. Raises FeedbackError (status, message)."""
    root = root or feedback_dir()
    item_id = str(payload.get("id") or "")
    if not ID_PATTERN.match(item_id):
        raise FeedbackError(400, "Feedback needs an id (letters, digits and dashes).")
    note = str(payload.get("note") or "").strip()[:MAX_NOTE_CHARS]
    image = None
    encoded = payload.get("screenshot_base64")
    if encoded:
        try:
            image = base64.b64decode(str(encoded), validate=True)
        except (binascii.Error, ValueError):
            raise FeedbackError(400, "The screenshot isn't valid base64.")
        if image.startswith(PNG_MAGIC):
            ext = "png"
        elif image.startswith(JPEG_MAGIC):
            ext = "jpg"
        else:
            raise FeedbackError(400, "The screenshot must be a PNG or JPEG image.")
    if not note and image is None:
        raise FeedbackError(400, "Feedback needs a note or a screenshot.")

    existing = _find(root, item_id)
    if existing is not None:  # a replay of something already kept
        return {"ok": True, "id": item_id, "duplicate": True}
    if len(_folders(root)) >= MAX_ITEMS:
        raise FeedbackError(507, f"This Mac already holds {MAX_ITEMS} pieces of feedback. "
                                 "Delete some from its feedback folder first.")

    received = _now()
    meta = {
        "id": item_id,
        "platform": "android",
        "received_at": received,
        "created_at": _clean(payload.get("created_at"), 40) or received,
        "note": note,
        "screen": _clean(payload.get("screen")),
        "app_version": _clean(payload.get("app_version"), 40),
        "device_model": _clean(payload.get("device_model")),
        "android_version": _clean(payload.get("android_version"), 40),
        "device": (device or {}).get("name"),
        "screenshot": f"screenshot.{ext}" if image is not None else None,
    }
    stamp = datetime.now(timezone.utc).strftime("%Y%m%d-%H%M%S")
    root.mkdir(parents=True, exist_ok=True)
    # Written to a temporary folder, then renamed: a half-written item is never listed.
    staging = Path(tempfile.mkdtemp(prefix=".incoming-", dir=root))
    try:
        if image is not None:
            (staging / meta["screenshot"]).write_bytes(image)
        (staging / "feedback.json").write_text(json.dumps(meta, indent=2, ensure_ascii=False) + "\n",
                                               encoding="utf-8")
        staging.rename(root / f"{stamp}-{item_id}")
    except OSError:
        shutil.rmtree(staging, ignore_errors=True)
        raise
    return {"ok": True, "id": item_id, "duplicate": False}


def _summary(folder: Path) -> dict[str, Any]:
    meta = json.loads((folder / "feedback.json").read_text(encoding="utf-8"))
    shot = meta.get("screenshot")
    meta["folder"] = str(folder)
    meta["screenshot_path"] = str(folder / shot) if shot else None
    return meta


def list_items(root: Optional[Path] = None) -> list[dict[str, Any]]:
    """Newest first."""
    out = []
    for folder in _folders(root or feedback_dir()):
        try:
            out.append(_summary(folder))
        except (OSError, ValueError):
            continue
    return out


def get_item(item_id: str, root: Optional[Path] = None) -> Optional[dict[str, Any]]:
    folder = _find(root or feedback_dir(), item_id)
    return _summary(folder) if folder else None


def main(argv: Optional[list[str]] = None) -> int:
    """`python3 android_feedback.py list|show <id> [--json]` (scripts/android-feedback.sh)."""
    import argparse

    parser = argparse.ArgumentParser(prog="android-feedback",
                                     description="Read feedback sent from Agenda for Android to this Mac.")
    parser.add_argument("--dir", help="the feedback folder (default: next to the board)")
    parser.add_argument("--json", action="store_true", help="print JSON")
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("list", help="every piece of feedback, newest first")
    show = sub.add_parser("show", help="one piece of feedback, with its screenshot's path")
    show.add_argument("id")
    sub.add_parser("where", help="print the feedback folder")
    # --json and --dir may come before or after the command.
    argv = list(sys.argv[1:] if argv is None else argv)
    flags = []
    for flag in ("--json",):
        if flag in argv:
            argv.remove(flag)
            flags.append(flag)
    if "--dir" in argv:
        at = argv.index("--dir")
        flags += argv[at:at + 2]
        del argv[at:at + 2]
    args = parser.parse_args(flags + argv)
    root = Path(args.dir).expanduser() if args.dir else feedback_dir()

    if args.command == "where":
        print(root)
        return 0
    if args.command == "list":
        items = list_items(root)
        if args.json:
            print(json.dumps(items, indent=2, ensure_ascii=False))
            return 0
        if not items:
            print(f"No feedback in {root}")
            return 0
        for item in items:
            first = (item.get("note") or "(no note)").splitlines()[0][:70]
            print(f"{item['id']}  {item.get('created_at', '')}  {item.get('screen') or '?':<18} {first}")
        return 0
    item = get_item(args.id, root)
    if item is None:
        print(f"No feedback with id {args.id} in {root}")
        return 1
    if args.json:
        print(json.dumps(item, indent=2, ensure_ascii=False))
        return 0
    for key in ("id", "created_at", "received_at", "device", "device_model", "android_version",
                "app_version", "screen", "screenshot_path"):
        print(f"{key + ':':<17}{item.get(key) or ''}")
    print("note:")
    print(item.get("note") or "(none)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
