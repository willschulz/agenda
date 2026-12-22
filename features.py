"""Feature switches: one registry for every optional feature.

Every contributed feature is a switch that users can turn on or off in
Settings (CONTRIBUTING.md, "Every feature is a switch"). Adding one means
adding an entry to FEATURES below, a doc page in docs/features/ (copy
docs/features/_template.md), a test named test_<key>_off_unchanged, and
tutorial coverage: a Learn Agenda chapter or step named in `tutorial`, or a
reason in `no_tutorial` (docs/tutorial.md).
Nothing else: the Settings pane, GET/PATCH /api/features, and storage all
read this list, and the database never needs another migration for a switch.

Settings that predate this registry (points_enabled, board_sort, ...) stay
in the settings table, because the iPhone app syncs them. Board-scope
switches here live on this Mac's board and do not reach the iPhone.
"""
from __future__ import annotations

import json
import re
import sqlite3
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Union

DOCS_DIR = Path(__file__).resolve().parent / "docs" / "features"
APPENDIX_HEADING = re.compile(r"^##\s+Agent appendix\b", re.IGNORECASE | re.MULTILINE)
KEY_PATTERN = re.compile(r"^[a-z][a-z0-9_]{1,47}$")
# GitHub's rule for user names: letters, digits, single hyphens, 1-39 characters.
HANDLE_PATTERN = re.compile(r"^[A-Za-z0-9](?:[A-Za-z0-9]|-(?=[A-Za-z0-9])){0,38}$")
# Where a switch is taught: "web:<chapter>" or "web:<chapter>.<step>" in
# static/tutorial/tutorial.json, "ios:..." likewise in the iPhone's
# ios/Sources/Tutorial/tutorial-chapters.json. tests/test_tutorial_sync.py
# checks that the chapter and step exist.
TUTORIAL_REF = re.compile(r"^(web|ios):[a-z0-9][a-z0-9-]*(\.[a-z0-9][a-z0-9-]*)?$")
SCOPES = ("board", "device")
STAGES = ("labs", "stable")


@dataclass(frozen=True)
class Feature:
    key: str
    """Stable id, snake_case. Never rename it once released: stored values use it."""
    label: str
    """What the user sees in Settings, named after what they see ("Show calendar")."""
    summary: str
    """One plain-language sentence a non-technical user understands."""
    kind: Union[str, tuple[str, ...]]
    """"bool" for on/off, or a tuple of mode names (the first is usually the default)."""
    default: Any
    """Off (False) for new features; for modes, today's behavior."""
    scope: str
    """"board": stored in the board's database, the same in every window on this Mac.
    "device": stored in this browser's localStorage, so each device chooses."""
    stage: str
    """"labs": experimental, listed under Labs. "stable": listed under Features."""
    doc: str
    """File name under docs/features/, for example "show_calendar.md"."""
    contributors: tuple[str, ...] = field(default_factory=tuple)
    """GitHub handles of the people who built it, one entry per person
    (just the handle, no "@", no names or notes): Settings shows them as
    "Contributed by ...". Credit each contributor once, nothing more."""
    mode_labels: tuple[str, ...] = field(default_factory=tuple)
    """Optional button labels for modes, in the same order as kind."""
    tutorial: str = ""
    """Where Learn Agenda teaches it (docs/tutorial.md): "web:<chapter>" for a
    chapter of static/tutorial/tutorial.json, usually a short one marked
    "feature": "<key>" that Settings' "Show me" opens; "web:<chapter>.<step>"
    for a step in a main chapter; "ios:..." for the iPhone's chapters."""
    no_tutorial: str = ""
    """Instead of `tutorial`: why this switch needs none, in a sentence
    (nothing on screen changes, say). Every switch sets exactly one of the two."""

    @property
    def modes(self) -> tuple[str, ...] | None:
        return None if self.kind == "bool" else tuple(self.kind)


# ---------------------------------------------------------------------------
# The registry. Add new switches here (see the module docstring).
# ---------------------------------------------------------------------------
FEATURES: tuple[Feature, ...] = (
    Feature(
        key="sensitive_meetings",
        label="Sensitive meetings",
        summary="Lets you mark a meeting sensitive, so an agent reviewing it keeps "
                "everything on your own board: no summary page, nothing shared.",
        kind="bool",
        default=False,
        scope="board",
        stage="labs",
        doc="sensitive_meetings.md",
        contributors=("willschulz",),
        tutorial="web:sensitive-meetings",
    ),
    Feature(
        key="custom_style",
        label="Custom style",
        summary="Restyle the board with your own CSS, or ask your agent to: colours, fonts, "
                "sizes, corners. Every change can be undone.",
        kind="bool",
        default=False,
        scope="board",
        stage="labs",
        doc="custom_style.md",
        contributors=("willschulz", "pjesscarter"),
        tutorial="web:custom-style",
    ),
    Feature(
        key="start_with_agent",
        label="Start with Claude or Codex",
        summary="Adds buttons to each todo that open Claude or Codex in the right "
                "folder, with the first message written for you to check and send.",
        kind="bool",
        default=False,
        scope="board",
        stage="labs",
        doc="start_with_agent.md",
        contributors=("pjesscarter",),
        tutorial="web:start-with-agent",
    ),
    Feature(
        key="suggest_instructions",
        label="Suggest instructions",
        summary="Drafts your instructions when you start an agent on a todo, in grey, for you to "
                "accept or ignore. Needs Start with Claude or Codex, and the free Ollama app on this Mac.",
        kind="bool",
        default=False,
        scope="board",
        stage="labs",
        doc="suggest_instructions.md",
        contributors=("pjesscarter",),
        tutorial="web:suggest-instructions",
    ),
    Feature(
        key="calendar",
        label="Calendar",
        summary="A month calendar above the board, with a big circle for each day's points. "
                "Plan todos for a day with a calendar button, or drag them onto a day.",
        kind="bool",
        default=False,
        scope="board",
        stage="labs",
        doc="calendar.md",
        contributors=("danny-daneri",),
        tutorial="web:calendar",
    ),
    Feature(
        key="remote_devices",
        label="Use Agenda on your other devices",
        summary="Lets a phone you pair here, such as Agenda for Android, reach this Mac's board "
                "privately over Tailscale. Nothing is reachable until you pair a device.",
        kind="bool",
        default=False,
        scope="board",
        stage="labs",
        doc="remote_devices.md",
        contributors=("willschulz",),
        tutorial="web:remote-devices",
    ),
    Feature(
        key="todo_links",
        label="Open todos from links",
        summary="Lets a link such as agenda://todo/12, in a note, an email or a web page, "
                "open that todo here. A link only shows the todo; it can't change anything.",
        kind="bool",
        default=False,
        scope="board",
        stage="labs",
        doc="todo_links.md",
        contributors=("willschulz",),
        tutorial="web:todo-links",
    ),
)


def registry() -> tuple[Feature, ...]:
    """The live registry (read at call time so tests can substitute one)."""
    return FEATURES


def get_feature(key: str) -> Feature | None:
    return next((f for f in registry() if f.key == key), None)


def _value_ok(feature: Feature, value: Any) -> bool:
    if feature.kind == "bool":
        return isinstance(value, bool)
    return isinstance(value, str) and value in feature.modes


def validate_registry(features: tuple[Feature, ...] | None = None,
                      docs_dir: Path | None = None) -> list[str]:
    """Problems with the registry, as readable sentences (empty when fine)."""
    features = registry() if features is None else features
    docs_dir = DOCS_DIR if docs_dir is None else docs_dir
    problems: list[str] = []
    seen: set[str] = set()
    for f in features:
        name = f.key or "<missing key>"
        if not KEY_PATTERN.match(f.key or ""):
            problems.append(f"{name}: key must be snake_case (a-z, 0-9, _), 2-48 characters")
        if f.key in seen:
            problems.append(f"{name}: key is registered twice")
        seen.add(f.key)
        if not (f.label or "").strip():
            problems.append(f"{name}: needs a label")
        if not (f.summary or "").strip():
            problems.append(f"{name}: needs a one-sentence summary")
        kind_ok = True
        if f.kind != "bool":
            if not isinstance(f.kind, tuple) or len(f.kind) < 2 or len(set(f.kind)) != len(f.kind) \
                    or not all(isinstance(m, str) and m for m in f.kind):
                problems.append(f'{name}: kind must be "bool" or a tuple of two or more distinct modes')
                kind_ok = False
            elif f.mode_labels and len(f.mode_labels) != len(f.kind):
                problems.append(f"{name}: mode_labels must match the modes one to one")
        if kind_ok and not _value_ok(f, f.default):
            problems.append(f"{name}: default {f.default!r} isn't a valid value")
        if f.kind == "bool" and f.default is not False and f.stage == "labs":
            problems.append(f"{name}: a labs switch must default to off")
        if f.scope not in SCOPES:
            problems.append(f"{name}: scope must be one of {SCOPES}")
        if f.stage not in STAGES:
            problems.append(f"{name}: stage must be one of {STAGES}")
        if not f.doc or "/" in f.doc or not f.doc.endswith(".md") or f.doc.startswith("_"):
            problems.append(f"{name}: doc must be a file name in docs/features/, like {f.key}.md")
        elif not (docs_dir / f.doc).is_file():
            problems.append(f"{name}: doc docs/features/{f.doc} doesn't exist")
        if not f.contributors:
            problems.append(f"{name}: list at least one contributor")
        for who in f.contributors:
            if not isinstance(who, str) or not HANDLE_PATTERN.match(who):
                problems.append(f"{name}: contributor {who!r} must be a GitHub handle, like octocat")
        if len(set(f.contributors)) != len(f.contributors):
            problems.append(f"{name}: a contributor is listed twice")
        tutorial, no_tutorial = (f.tutorial or "").strip(), (f.no_tutorial or "").strip()
        if bool(tutorial) == bool(no_tutorial):
            problems.append(f'{name}: set tutorial= (a Learn Agenda chapter or step, like "web:{f.key.replace("_", "-")}") '
                            "or no_tutorial= (why it needs none), not both; see docs/tutorial.md")
        elif tutorial and not TUTORIAL_REF.match(tutorial):
            problems.append(f'{name}: tutorial {tutorial!r} must look like "web:<chapter>", '
                            '"web:<chapter>.<step>" or "ios:<chapter>.<step>"')
    return problems


# ---------------------------------------------------------------------------
# Storage: the feature_flags table (db._migrate_add_feature_flags).
# Values are JSON text. Rows for switches that are no longer registered are
# kept, never deleted, so turning a feature off or removing it loses nothing.
# ---------------------------------------------------------------------------

def _stored(conn: sqlite3.Connection) -> dict[str, Any]:
    out: dict[str, Any] = {}
    for row in conn.execute("SELECT key, value FROM feature_flags"):
        try:
            out[row[0]] = json.loads(row[1])
        except (TypeError, ValueError):
            continue
    return out


def board_value(conn: sqlite3.Connection, feature: Feature) -> Any:
    """A board-scope switch's value, or its default if unset or no longer valid."""
    value = _stored(conn).get(feature.key, feature.default)
    return value if _value_ok(feature, value) else feature.default


def effective_value(conn: sqlite3.Connection, key: str) -> Any:
    """Server-side helper: a board-scope switch's effective value (its default
    for device-scope or unknown keys, which the server can't see)."""
    feature = get_feature(key)
    if feature is None:
        return False
    if feature.scope != "board":
        return feature.default
    return board_value(conn, feature)


def describe(feature: Feature, stored: dict[str, Any]) -> dict[str, Any]:
    device = feature.scope == "device"
    value = feature.default if device else stored.get(feature.key, feature.default)
    if not _value_ok(feature, value):
        value = feature.default
    return {
        "key": feature.key,
        "label": feature.label,
        "summary": feature.summary,
        "kind": "bool" if feature.kind == "bool" else "mode",
        "modes": list(feature.modes) if feature.modes else None,
        "mode_labels": list(feature.mode_labels or feature.modes or ()) or None,
        "default": feature.default,
        "scope": feature.scope,
        "stage": feature.stage,
        "doc": f"docs/features/{feature.doc}",
        "contributors": list(feature.contributors),
        # A web chapter Settings can open with "Show me" (None otherwise).
        "tutorial": tutorial_chapter(feature),
        "value": value,
        "device_scoped": device,
    }


def tutorial_chapter(feature: Feature) -> str | None:
    """The web tutorial chapter a switch names as a whole ("web:<chapter>"),
    which Settings offers as "Show me"; None for a step or an iPhone chapter."""
    ref = (feature.tutorial or "").strip()
    if not TUTORIAL_REF.match(ref) or not ref.startswith("web:") or "." in ref:
        return None
    return ref[4:]


def list_features(conn: sqlite3.Connection) -> list[dict[str, Any]]:
    stored = _stored(conn)
    return [describe(f, stored) for f in registry()]


class FeatureError(ValueError):
    pass


def set_features(conn: sqlite3.Connection, patch: dict[str, Any]) -> list[dict[str, Any]]:
    """Validate every entry first, then write them all; nothing is written if
    any entry is wrong."""
    if not isinstance(patch, dict) or not patch:
        raise FeatureError("send an object of {key: value} pairs")
    rows: list[tuple[str, str]] = []
    for key, value in patch.items():
        feature = get_feature(key)
        if feature is None:
            raise FeatureError(f"unknown feature: {key!r}")
        if feature.scope != "board":
            raise FeatureError(
                f"{key!r} is device-scoped: each device keeps its own choice "
                "(browser localStorage 'agenda.features'), so the server doesn't store it")
        if not _value_ok(feature, value):
            allowed = "true or false" if feature.kind == "bool" else ", ".join(feature.modes)
            raise FeatureError(f"{key!r} must be {allowed}, not {value!r}")
        rows.append((key, json.dumps(value)))
    with conn:
        conn.executemany(
            "INSERT INTO feature_flags (key, value) VALUES (?, ?) "
            "ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            rows,
        )
    return list_features(conn)


def read_doc(key: str) -> str | None:
    """The people half of a switch's doc page (everything above "## Agent
    appendix"), for Settings' Learn more. None if unknown or missing."""
    feature = get_feature(key)
    if feature is None:
        return None
    path = DOCS_DIR / feature.doc
    if not path.is_file():
        return None
    text = path.read_text(encoding="utf-8")
    match = APPENDIX_HEADING.search(text)
    return (text[:match.start()] if match else text).rstrip() + "\n"
