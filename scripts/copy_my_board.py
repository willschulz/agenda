#!/usr/bin/env python3
"""Make a development copy of your own board from Agenda's latest backup.

Used by ``scripts/dev.sh --my-board``. It never opens the live database: it
reads the newest automatic backup (Agenda makes one at launch and every six
hours) and writes a copy you can change freely while you try a feature on
your real projects and deadlines.

The copy is made safe for a development server:

- Meetings are removed. Their rows point at real folders under
  ~/Documents/Agenda Meetings, and the server's trash and shred jobs would
  act on those folders.
- AI usage tracking is switched off, so the dev server never scans your
  coding tools' logs into the copy.

Usage:
    scripts/copy_my_board.py DEST [--source BACKUP.db] [--backups-dir DIR]
"""
from __future__ import annotations

import argparse
import os
import sqlite3
import sys
from pathlib import Path

DEFAULT_BACKUPS = Path(os.environ.get(
    "AGENDA_MY_BOARD_FROM",
    str(Path.home() / "Library" / "Application Support" / "Agenda" / "backups"),
))
LIVE_DATA_MARKER = "/Application Support/Agenda"


def newest_backup(backups_dir: Path) -> Path | None:
    """The newest rolling backup (agenda-*.db) in backups_dir, if any."""
    if not backups_dir.is_dir():
        return None
    candidates = [p for p in backups_dir.glob("agenda-*.db") if p.is_file()]
    if not candidates:
        return None
    return max(candidates, key=lambda p: p.stat().st_mtime)


def _tables(conn: sqlite3.Connection) -> list[str]:
    return [
        r[0]
        for r in conn.execute(
            "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'"
        )
    ]


def sanitize(conn: sqlite3.Connection) -> dict[str, int]:
    """Remove meeting rows and switch off usage tracking. Returns rows removed per table."""
    removed: dict[str, int] = {}
    conn.execute("PRAGMA foreign_keys = OFF")
    for table in _tables(conn):
        if table.startswith("meeting"):
            count = conn.execute(f'SELECT COUNT(*) FROM "{table}"').fetchone()[0]
            conn.execute(f'DELETE FROM "{table}"')
            removed[table] = count
    if "usage_config" in _tables(conn):
        cols = {r[1] for r in conn.execute("PRAGMA table_info(usage_config)")}
        if "enabled" in cols:
            conn.execute("UPDATE usage_config SET enabled = 0")
    conn.commit()
    return removed


def copy_board(source: Path, dest: Path) -> dict[str, int]:
    """Copy source (a backup file) to dest and sanitize the copy."""
    if LIVE_DATA_MARKER in str(dest.resolve()):
        raise ValueError(f"{dest} is inside an installed Agenda's data folder")
    if source.resolve() == dest.resolve():
        raise ValueError("source and destination are the same file")
    dest.parent.mkdir(parents=True, exist_ok=True)
    for suffix in ("", "-wal", "-shm"):
        Path(str(dest) + suffix).unlink(missing_ok=True)
    src = sqlite3.connect(f"file:{source}?mode=ro", uri=True)
    dst = sqlite3.connect(str(dest))
    try:
        src.backup(dst)
        removed = sanitize(dst)
        ok = dst.execute("PRAGMA integrity_check").fetchone()[0]
        if ok != "ok":
            raise sqlite3.DatabaseError(f"copy failed its integrity check: {ok!r}")
    finally:
        dst.close()
        src.close()
    return removed


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("dest", type=Path)
    parser.add_argument("--source", type=Path, help="a specific backup file to copy")
    parser.add_argument("--backups-dir", type=Path, default=DEFAULT_BACKUPS)
    args = parser.parse_args(argv)

    source = args.source or newest_backup(args.backups_dir)
    if source is None or not source.is_file():
        print(
            "No Agenda backup found. Open Agenda once (it backs up at launch), "
            "or make one with Settings → Reveal Backups in Finder.",
            file=sys.stderr,
        )
        return 1
    try:
        removed = copy_board(source, args.dest)
    except (ValueError, sqlite3.DatabaseError) as err:
        print(f"ERROR: {err}", file=sys.stderr)
        return 1
    meetings = removed.get("meetings", 0)
    print(f"==> Copied your board from backup {source.name}"
          + (f" ({meetings} meetings left out)" if meetings else ""))
    return 0


if __name__ == "__main__":
    sys.exit(main())
