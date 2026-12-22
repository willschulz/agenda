"""Links other tools attach to todos (docs/links_from_tools.md).

A tool on this Mac that keeps pages about the user's todos (a report index, a
paper library, an issue tracker) can say which page belongs to which todo.
The todo's window then shows them as buttons, like the links in its brief.

Each tool owns one named list and replaces it whole, so a page that's gone
from the list is gone from the todo. Nothing here fetches anything: a tool
has to send its list, and until one does the table is empty and nothing
shows. Not part of iCloud sync, and never written into a todo.
"""
from __future__ import annotations

import re
import sqlite3
from typing import Any, Iterable
from urllib.parse import urlsplit

SOURCE = re.compile(r"[a-z0-9][a-z0-9-]{0,39}")
MAX_LINKS = 5000
MAX_URL = 2000
MAX_TITLE = 300
UNSAFE = re.compile(r"[\x00-\x20\x7f]")


class LinkError(ValueError):
    """The list can't be stored; nothing was changed."""


def migrate(conn: sqlite3.Connection) -> None:
    conn.execute("""
        CREATE TABLE IF NOT EXISTS todo_links (
          source    TEXT NOT NULL,
          todo_id   INTEGER NOT NULL,
          position  INTEGER NOT NULL,
          url       TEXT NOT NULL,
          title     TEXT NOT NULL,
          PRIMARY KEY (source, todo_id, url)
        )
    """)
    conn.execute("CREATE INDEX IF NOT EXISTS idx_todo_links_todo ON todo_links(todo_id)")


def _clean(link: dict[str, Any]) -> tuple[int, str, str]:
    url = str(link["url"]).strip()
    if len(url) > MAX_URL or UNSAFE.search(url):
        raise LinkError(f"not a web address: {url[:80]!r}")
    try:
        parts = urlsplit(url)
        ok = parts.scheme.lower() in ("http", "https") and bool(parts.hostname)
        signed_in = parts.username is not None or parts.password is not None
    except ValueError:
        ok, signed_in = False, False
    if not ok:
        raise LinkError(f"links must be http or https addresses: {url[:80]!r}")
    if signed_in:
        # A name or password in the address would be shown in the tooltip and
        # kept in the table; refuse it without echoing it back.
        raise LinkError("a link can't carry a user name or password")
    title = " ".join(str(link["title"]).split())[:MAX_TITLE]
    if not title:
        raise LinkError(f"a link needs a title: {url[:80]!r}")
    return int(link["todo"]), url, title


def replace(conn: sqlite3.Connection, source: str, links: Iterable[dict[str, Any]]) -> dict[str, Any]:
    """Make `links` the whole list of `source`, in this order; an empty list
    removes it. All or nothing: one bad link refuses the list. Call it inside
    db.transaction()."""
    if not SOURCE.fullmatch(source):
        raise LinkError("a source name is lowercase letters, digits and hyphens, at most 40")
    rows: dict[tuple[int, str], tuple] = {}
    for link in links:
        todo, url, title = _clean(link)
        rows.setdefault((todo, url), (source, todo, len(rows), url, title))
        if len(rows) > MAX_LINKS:
            raise LinkError(f"at most {MAX_LINKS} links per source")
    new = list(rows.values())
    old = [tuple(r) for r in conn.execute(
        "SELECT source, todo_id, position, url, title FROM todo_links WHERE source = ? ORDER BY position", (source,))]
    if new != old:
        conn.execute("DELETE FROM todo_links WHERE source = ?", (source,))
        conn.executemany("INSERT INTO todo_links (source, todo_id, position, url, title) VALUES (?, ?, ?, ?, ?)", new)
    return {"source": source, "links": len(new), "changed": new != old}


def sources(conn: sqlite3.Connection) -> list[dict[str, Any]]:
    return [{"source": r[0], "links": r[1]} for r in conn.execute(
        "SELECT source, COUNT(*) FROM todo_links GROUP BY source ORDER BY source")]


def for_todos(conn: sqlite3.Connection, ids: Iterable[int]) -> dict[int, list[dict[str, str]]]:
    """Each todo's links, in the order their tools gave them. Todos without
    any are left out."""
    wanted = list(ids)
    out: dict[int, list[dict[str, str]]] = {}
    if wanted:
        marks = ",".join("?" for _ in wanted)
        for r in conn.execute(f"SELECT todo_id, title, url, source FROM todo_links WHERE todo_id IN ({marks}) "
                              "ORDER BY source, position", wanted):
            out.setdefault(r[0], []).append({"title": r[1], "url": r[2], "source": r[3]})
    return out
