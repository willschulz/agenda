"""Custom style (Labs switch ``custom_style``): the board's own CSS.

One stylesheet per board, stored in the board's database with a short
history so any change can be undone. People edit it in Settings ›
Appearance; agents edit it through the local API (``/api/style``) and the
MCP tools ``get_style`` / ``set_style`` / ``style_history`` /
``revert_style``.

Custom CSS must never make the board contact another server (local-first).
CSS can't run code, but ``@import``, ``url()``, ``image-set()`` and friends
can fetch. ``sanitize`` removes every rule or declaration that could, before
anything is stored; the board then checks the stored text again with the
browser's own parser before it reaches the page (static/custom_style.js).

The styling API custom CSS should be written against lives here too:
``TOKENS`` (CSS custom properties the app reads) and ``HOOKS`` (selectors
for the board's parts). Both are listed in docs/features/custom_style.md and
tests/test_custom_style.py fails if the app stops providing any of them, so
a style written against them keeps working after updates.
"""

from __future__ import annotations

import re
import sqlite3
from datetime import datetime, timezone
from typing import Any, Optional

MAX_CSS = 20000
HISTORY_KEEP = 50
SOURCES = ("app", "agent")

# Prefix for every selector in a custom style. Its weight (three attribute or
# pseudo-class parts) matches the heaviest selector the built-in looks use to
# set tokens, and custom CSS comes last on the page, so a rule written this
# way always wins, in Classic and Alternate, light and dark.
STYLE_ROOT = ':root[data-custom-style][data-scheme]'

# (name, what it controls). Every token is read by static/index.html with
# var(--name...); tests/test_custom_style.py checks that.
TOKENS: tuple[tuple[str, str, str], ...] = (
    ("colour", "--bg", "Page background behind the rows"),
    ("colour", "--bg-elevated", "Cards, the Settings drawer, dialogs, menus"),
    ("colour", "--bg-hover", "Hovered rows and buttons"),
    ("colour", "--border", "Borders of cards, inputs and dialogs"),
    ("colour", "--border-soft", "Hairlines between todos and inside cards"),
    ("colour", "--text", "Main text"),
    ("colour", "--text-muted", "Secondary text: counts, hints, meta"),
    ("colour", "--text-faint", "Least important text: ids, placeholders"),
    ("colour", "--accent", "Accent: checkmarks, focus rings, highlights"),
    ("colour", "--accent-soft", "Light accent fill behind selected or focused things"),
    ("colour", "--link", "Links"),
    ("colour", "--link-hover", "Hovered links"),
    ("colour", "--green", "Done and progress"),
    ("status", "--inprogress-color", "In-progress todo: text and check"),
    ("status", "--inprogress-bg", "In-progress todo: row background"),
    ("status", "--inprogress-bar", "In-progress todo: left bar"),
    ("status", "--flagged-color", "Flagged todo: text and check"),
    ("status", "--flagged-bg", "Flagged todo: row background"),
    ("status", "--flagged-bar", "Flagged todo: left bar"),
    ("status", "--running-color", "Todo an agent is working on: text and check"),
    ("status", "--running-bg", "Todo an agent is working on: row background"),
    ("status", "--running-bar", "Todo an agent is working on: left bar"),
    ("status", "--review-color", "Needs-review todo: text"),
    ("status", "--review-bg", "Needs-review todo: row background"),
    ("status", "--review-bar", "Needs-review todo: left bar"),
    ("status", "--blocker-bg", "Blocker todo: row background"),
    ("status", "--blocker-bar", "Blocker todo: left bar"),
    ("type", "--sans", "Sans-serif font stack (most text)"),
    ("type", "--serif", "Serif font stack (row and card titles in Classic)"),
    ("type", "--todo-size", "Todo text size (Classic 14px)"),
    ("type", "--card-title-size", "Project card title size (Classic 18px, Alternate 15px)"),
    ("type", "--row-title-size", "Row title size (Classic 17px, Alternate 15px)"),
    ("shape", "--radius", "Corner radius of cards and dialogs"),
    ("shape", "--radius-sm", "Corner radius of buttons, inputs, small boxes"),
    ("shape", "--shadow", "Shadow of popovers and the drawer"),
    ("shape", "--shadow-card", "Shadow of project cards"),
    ("shape", "--card-w", "Project card width (300px)"),
    ("shape", "--card-min-h", "Project card minimum height (Classic 300px, Alternate 0)"),
    ("shape", "--card-gap", "Space between cards in a row (Classic 14px, Alternate 16px)"),
)

# (selector, what it is). Write them after STYLE_ROOT, e.g.
# ":root[data-custom-style][data-scheme] .card-title { ... }".
HOOKS: tuple[tuple[str, str], ...] = (
    ("#topbar", "The bar across the top"),
    ("#title", "The board's name in the top bar"),
    ("#app", "The board: every row of projects"),
    (".row", "One row of projects (a board section)"),
    (".row-title", "A row's name"),
    (".row-track", "The strip of cards in a row (scrolls sideways)"),
    (".card", "A project card"),
    (".card-header", "Top of a project card: title and buttons"),
    (".card-title", "A project's name"),
    (".todos", "The list of todos in a card"),
    (".todo", "One todo row"),
    (".todo-check", "A todo's checkbox"),
    (".todo-text", "A todo's text"),
    (".todo-id-label", "A todo's #number"),
    (".todo.completed", "A done todo"),
    (".todo.in-progress", "A todo the user marked in progress"),
    (".todo.flagged", "A flagged todo"),
    (".todo.running", "A todo an agent is working on"),
    (".todo.blocker", "A blocker todo"),
    (".todo.owned", "A todo someone else is responsible for"),
    ("#settings-pane", "The Settings drawer"),
    ("#project-modal", "The project and todo dialog"),
    ('[data-look="alternate"]', "On :root while the Alternate look is on (absent in Classic)"),
    ('[data-scheme="dark"]', 'On :root: the colour scheme in use, "light" or "dark"'),
)

EXAMPLE = f"""\
/* Light and dark */
{STYLE_ROOT} {{
  --radius: 6px;
  --card-title-size: 16px;
}}
/* Dark only (use [data-scheme="light"] for light only) */
:root[data-custom-style][data-scheme="dark"] {{
  --bg: #12161c;
  --accent: #7fb2ff;
}}
/* A part of the board */
{STYLE_ROOT} .todo.flagged .todo-text {{ font-weight: 600; }}
"""


class StyleError(ValueError):
    """CSS that can't be stored: too long, or not well-formed enough to check."""


# ---------------------------------------------------------------------------
# Sanitizer
# ---------------------------------------------------------------------------

# data: URLs carry their bytes inline and never fetch; everything else that
# can name a resource is refused. Conservative on purpose: a backslash escape
# or a "//" anywhere in a declaration drops it, because either could spell a
# URL the checks would otherwise miss.
_DATA_URL = re.compile(
    r"""url\(\s*(?:"data:[^"\\]*"|'data:[^'\\]*'|data:[^)"'\s\\]*)\s*\)""", re.IGNORECASE)
_FETCHING = re.compile(
    r"(?:url|src|image|image-set|cross-fade|element|expression)\s*\(|//|\\|@import|@namespace"
    r"|-moz-binding|\bbehavior\s*:",
    re.IGNORECASE)

# At-rules that hold ordinary rules or descriptors. Anything else (@import,
# @namespace, @charset, @page, @font-feature-values, ...) is dropped.
_BLOCK_AT_RULES = frozenset({
    "media", "supports", "container", "layer", "keyframes", "-webkit-keyframes",
    "font-face", "property", "scope", "starting-style",
})
_STATEMENT_AT_RULES = frozenset({"layer"})
_AT_NAME = re.compile(r"@(-?[a-zA-Z][\w-]*)")


def loads_remote(text: str) -> bool:
    """True if this piece of CSS could make the page fetch something."""
    return bool(_FETCHING.search(_DATA_URL.sub("", text or "")))


def _line(s: str, i: int) -> int:
    return s.count("\n", 0, i) + 1


class _Scanner:
    """Splits CSS into rules and declarations the way the CSS syntax spec
    does, strictly: an unterminated comment or string, or brackets that don't
    balance, is refused rather than repaired."""

    def __init__(self, css: str):
        self.s = css
        self.n = len(css)
        self.cuts: list[tuple[int, int, str, str]] = []  # (start, end, snippet, why)

    def cut(self, start: int, end: int, why: str) -> None:
        # A rule cut whole replaces any cuts already made inside it.
        self.cuts = [c for c in self.cuts if not (start <= c[0] and c[1] <= end)]
        snippet = " ".join(self.s[start:end].split())
        if len(snippet) > 120:
            snippet = snippet[:117] + "..."
        self.cuts.append((start, end, snippet, why))

    def comment_end(self, i: int) -> int:
        end = self.s.find("*/", i + 2)
        if end < 0:
            raise StyleError(f"Line {_line(self.s, i)}: a comment (/* ... */) is never closed.")
        return end + 2

    def string_end(self, i: int) -> int:
        quote, j = self.s[i], i + 1
        while j < self.n:
            c = self.s[j]
            if c == "\\":
                j += 2
                continue
            if c == quote:
                return j + 1
            if c == "\n":
                break
            j += 1
        raise StyleError(f"Line {_line(self.s, i)}: a string is never closed.")

    def skip_space(self, i: int) -> int:
        while i < self.n:
            if self.s[i].isspace():
                i += 1
            elif self.s.startswith("/*", i):
                end = self.comment_end(i)
                if loads_remote(self.s[i:end]):
                    self.cut(i, end, "a comment that looks like a web address")
                i = end
            else:
                break
        return i

    def read_until(self, i: int) -> tuple[int, Optional[str]]:
        """From i to the next ';', '{' or '}' outside brackets, strings and
        comments: (index of it, which) or (n, None) at the end."""
        depth = []
        while i < self.n:
            c = self.s[i]
            if c in "\"'":
                i = self.string_end(i)
                continue
            if self.s.startswith("/*", i):
                i = self.comment_end(i)
                continue
            if c in "([":
                depth.append(")" if c == "(" else "]")
            elif c in ")]":
                if not depth or depth.pop() != c:
                    raise StyleError(f"Line {_line(self.s, i)}: '{c}' doesn't match an opening bracket.")
            elif c in ";{}":
                if depth:
                    raise StyleError(f"Line {_line(self.s, i)}: a bracket is never closed before '{c}'.")
                return i, c
            i += 1
        if depth:
            raise StyleError("A bracket is never closed.")
        return self.n, None

    def block(self, i: int, nested: bool, font_face: bool = False) -> int:
        """Read rules and declarations until the '}' closing this block (its
        index) or, at the top level, the end."""
        while True:
            i = self.skip_space(i)
            if i >= self.n:
                if nested:
                    raise StyleError("A '{' is never closed with '}'.")
                return i
            c = self.s[i]
            if c == "}":
                if not nested:
                    raise StyleError(f"Line {_line(self.s, i)}: '}}' without a matching '{{'.")
                return i
            if c == ";":
                i += 1
                continue
            start = i
            j, stop = self.read_until(i)
            head = self.s[start:j].strip()
            at = _AT_NAME.match(head)
            if stop == "{":
                close = self.block(j + 1, True, font_face=bool(at) and at.group(1).lower() == "font-face")
                end = close + 1
                if at and at.group(1).lower() not in _BLOCK_AT_RULES:
                    self.cut(start, end, f"@{at.group(1)} isn't allowed in a custom style")
                elif loads_remote(head):
                    self.cut(start, end, "its selector could load from the network")
                i = end
                continue
            end = j + 1 if stop == ";" else j
            if stop is None and nested:
                raise StyleError("A '{' is never closed with '}'.")
            if at:
                name = at.group(1).lower()
                if name not in _STATEMENT_AT_RULES or loads_remote(head):
                    why = ("@import would load a stylesheet from elsewhere" if name == "import"
                           else f"@{at.group(1)} isn't allowed in a custom style")
                    self.cut(start, end, why)
            elif not nested:
                self.cut(start, end, "text outside any rule")
            elif loads_remote(head):
                if font_face and head.lower().startswith("src"):
                    why = "a web font: only fonts already on this computer (local()) can be used"
                elif "\\" in head:
                    why = "backslash escapes aren't allowed (they can hide a web address)"
                else:
                    why = "it would load something from the network"
                self.cut(start, end, why)
            i = end


def sanitize(css: str) -> tuple[str, list[dict[str, str]]]:
    """(css safe to store and apply, what was removed and why). Raises
    StyleError for CSS too long or too malformed to check."""
    text = (css or "").replace("\r\n", "\n").replace("\x00", "")
    if len(text) > MAX_CSS:
        raise StyleError(f"Custom style is limited to {MAX_CSS} characters (this is {len(text)}).")
    if not text.strip():
        return "", []
    scanner = _Scanner(text)
    scanner.block(0, nested=False)
    out, pos = [], 0
    for start, end, _snippet, _why in sorted(scanner.cuts):
        out.append(text[pos:start])
        pos = end
    out.append(text[pos:])
    clean = re.sub(r"\n[ \t]*\n(?:[ \t]*\n)+", "\n\n", "".join(out)).strip()
    if clean:
        clean += "\n"
    # Belt and braces: whatever survived is checked as one piece.
    if loads_remote(clean):
        raise StyleError("This CSS couldn't be made safe: something in it could load from the network.")
    dropped = [{"removed": snip, "why": why} for _s, _e, snip, why in sorted(scanner.cuts)]
    return clean, dropped


# ---------------------------------------------------------------------------
# Storage: custom_style_versions, newest row = the current style.
# ---------------------------------------------------------------------------

def migrate(conn: sqlite3.Connection) -> None:
    conn.execute("""
        CREATE TABLE IF NOT EXISTS custom_style_versions (
          id          INTEGER PRIMARY KEY AUTOINCREMENT,
          css         TEXT NOT NULL,
          summary     TEXT NOT NULL DEFAULT '',
          source      TEXT NOT NULL DEFAULT 'app',
          dropped     INTEGER NOT NULL DEFAULT 0,
          created_at  TEXT NOT NULL
        )
    """)


def _row(r: Optional[sqlite3.Row], with_css: bool = True) -> dict[str, Any]:
    if r is None:
        return {"version": 0, "css": "", "summary": "", "source": None, "created_at": None}
    d = {"version": r["id"], "summary": r["summary"], "source": r["source"],
         "created_at": r["created_at"], "size": len(r["css"])}
    if with_css:
        d["css"] = r["css"]
    return d


def current(conn: sqlite3.Connection) -> dict[str, Any]:
    return _row(conn.execute(
        "SELECT * FROM custom_style_versions ORDER BY id DESC LIMIT 1").fetchone())


def history(conn: sqlite3.Connection, limit: int = 10, with_css: bool = True) -> list[dict[str, Any]]:
    limit = max(1, min(int(limit), HISTORY_KEEP))
    rows = conn.execute(
        "SELECT * FROM custom_style_versions ORDER BY id DESC LIMIT ?", (limit,)).fetchall()
    return [_row(r, with_css) for r in rows]


def _insert(conn: sqlite3.Connection, css: str, summary: str, source: str, dropped: int) -> None:
    now = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S+00:00")
    conn.execute(
        "INSERT INTO custom_style_versions (css, summary, source, dropped, created_at) VALUES (?, ?, ?, ?, ?)",
        (css, summary[:200], source, dropped, now))
    conn.execute(
        "DELETE FROM custom_style_versions WHERE id NOT IN "
        "(SELECT id FROM custom_style_versions ORDER BY id DESC LIMIT ?)", (HISTORY_KEEP,))
    conn.commit()


def save(conn: sqlite3.Connection, css: str, summary: str = "", source: str = "app",
         dry_run: bool = False) -> dict[str, Any]:
    """Sanitize and store css as the new current style (unless it equals the
    current one, or dry_run). Returns the result with a removal report."""
    if source not in SOURCES:
        source = "app"
    clean, dropped = sanitize(css)
    before = current(conn)
    changed = clean != before["css"]
    if changed and not dry_run:
        _insert(conn, clean, (summary or "").strip(), source, len(dropped))
    after = current(conn) if not dry_run else {**before, "css": clean}
    return {**after, "changed": changed, "dry_run": dry_run, "dropped": dropped,
            "previous_version": before["version"]}


def revert(conn: sqlite3.Connection, version: Optional[int] = None, source: str = "app") -> dict[str, Any]:
    """Make an earlier version current again (as a new version, so a revert
    can itself be undone). Without a version: the one before the current."""
    now = current(conn)
    if version is None:
        row = conn.execute("SELECT * FROM custom_style_versions WHERE id < ? ORDER BY id DESC LIMIT 1",
                           (now["version"],)).fetchone()
        if row is None:
            if not now["css"]:
                raise StyleError("There is no earlier style to go back to.")
            target_css, target_id = "", 0  # the first style: back to none
        else:
            target_css, target_id = row["css"], row["id"]
    else:
        row = conn.execute("SELECT * FROM custom_style_versions WHERE id = ?", (version,)).fetchone()
        if row is None:
            raise StyleError(f"There is no style version {version} (style_history lists the kept ones).")
        target_css, target_id = row["css"], row["id"]
    summary = f"Back to version {target_id}" if target_id else "Back to no custom style"
    if target_css != now["css"]:
        _insert(conn, target_css, summary, source if source in SOURCES else "app", 0)
    return {**current(conn), "reverted_to": target_id, "previous_version": now["version"]}


def reference() -> dict[str, Any]:
    """The styling API, for agents (GET /api/style?reference=true)."""
    return {
        "style_root": STYLE_ROOT,
        "rules": [
            f"Start every selector with {STYLE_ROOT} (or [data-scheme=\"dark\"] / "
            "[data-scheme=\"light\"] in place of [data-scheme] for one scheme). Rules written "
            "that way win over Classic and Alternate in light and dark.",
            "Prefer tokens (CSS custom properties) to restyling parts directly: they keep "
            "contrast and every state consistent, and they are kept stable across updates.",
            "Hooks are the parts of the board kept stable for custom styles; other classes "
            "may change in an update.",
            "Nothing can load from the network: url() other than data:, @import, web fonts, "
            "image-set() and backslash escapes are removed. Use fonts already on the Mac.",
            f"At most {MAX_CSS} characters.",
        ],
        "tokens": [{"name": n, "group": g, "what": w} for g, n, w in TOKENS],
        "hooks": [{"selector": s, "what": w} for s, w in HOOKS],
        "example": EXAMPLE,
    }
