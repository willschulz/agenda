"""Start with agent (Labs switch start_with_agent): open a todo in Claude or Codex.

Builds a short prompt that points an agent at a todo, and the link that opens
the agent's own app with the folder and prompt filled in. Every one of these
apps leaves sending to the user. Nothing here talks to the network, and
nothing runs through a shell: main.py hands the commands below to macOS
`open` as argument lists.

Link formats:
- Claude desktop: https://support.claude.com/en/articles/14729294
- Claude Code in a terminal: https://code.claude.com/docs/en/deep-links
- Claude Code in VS Code: the extension's own link. It has no folder
  parameter; the chat opens in whichever VS Code window is in front, so the
  folder is opened first, as a separate step the user confirms.
- Codex: the ChatGPT app's codex:// link. For a folder it doesn't trust yet,
  Codex asks first and fills in the prompt only after the answer.
"""
from __future__ import annotations

import plistlib
import subprocess
import tempfile
from dataclasses import dataclass
from functools import lru_cache
from pathlib import Path
from typing import Any, Optional
from urllib.parse import quote

MODES = ("plan", "go")
MAX_INSTRUCTIONS = 3000
"""Keeps the whole prompt inside the 5,000 characters a claude-cli:// link allows."""
MAX_TITLE = 300
MAX_FOLDER = 800
"""The folder is part of the prompt too: with the longest instructions and
title, a folder this long still leaves the prompt under 5,000 characters."""


@dataclass(frozen=True)
class Agent:
    key: str
    label: str
    scheme: str
    two_steps: bool = False
    """The link can't name a folder, so opening the folder is its own step."""
    icon_app: Optional[str] = None
    """Whose icon to show, when it isn't the app that opens the link."""


AGENTS = (
    Agent("claude_desktop", "Claude", "claude"),
    Agent("claude_terminal", "Claude in Terminal", "claude-cli",
          icon_app="/System/Applications/Utilities/Terminal.app"),
    Agent("claude_vscode", "Claude in VS Code", "vscode", two_steps=True),
    Agent("codex", "Codex", "codex"),
)


def get_agent(key: str) -> Optional[Agent]:
    return next((a for a in AGENTS if a.key == key), None)


def _app_dirs() -> list[Path]:
    return [Path("/Applications"), Path.home() / "Applications"]


def _app_for_scheme(scheme: str) -> Optional[Path]:
    """The installed app whose Info.plist registers a URL scheme."""
    for folder in _app_dirs():
        for plist in sorted(folder.glob("*.app/Contents/Info.plist")):
            try:
                with plist.open("rb") as f:
                    types = plistlib.load(f).get("CFBundleURLTypes") or []
                schemes = {str(s).lower() for t in types for s in t.get("CFBundleURLSchemes") or []}
            except (OSError, ValueError, AttributeError, TypeError, plistlib.InvalidFileException):
                continue
            if scheme in schemes:
                return plist.parent.parent
    return None


def _vscode_extension() -> bool:
    return any((Path.home() / ".vscode" / "extensions").glob("anthropic.claude-code-*/package.json"))


def installed_agents() -> list[Agent]:
    return [a for a in AGENTS
            if _app_for_scheme(a.scheme) and (a.key != "claude_vscode" or _vscode_extension())]


@lru_cache(maxsize=8)
def _icon_png(app: Path) -> Optional[bytes]:
    try:
        with (app / "Contents" / "Info.plist").open("rb") as f:
            name = str(plistlib.load(f).get("CFBundleIconFile") or "")
        icon = app / "Contents" / "Resources" / (name if name.endswith(".icns") else name + ".icns")
        with tempfile.TemporaryDirectory() as temp:
            png = Path(temp) / "icon.png"
            subprocess.run(["/usr/bin/sips", "-s", "format", "png", "-Z", "64", str(icon), "--out", str(png)],
                           capture_output=True, timeout=10, check=True)
            return png.read_bytes()
    except (OSError, ValueError, plistlib.InvalidFileException, subprocess.SubprocessError):
        return None


def icon(agent: Agent) -> Optional[bytes]:
    """The app's own icon, read from the copy installed on this Mac, so Agenda
    ships nobody's logo and a new version's icon shows up by itself."""
    app = Path(agent.icon_app) if agent.icon_app else _app_for_scheme(agent.scheme)
    return _icon_png(app) if app else None


def resolve_folder(raw: Any) -> Optional[Path]:
    """An existing absolute folder for a path the user typed or stored: a
    file gives its own folder, "~" is expanded, anything else gives None."""
    text = str(raw or "").strip()
    if not text or any(ord(c) < 32 for c in text):
        return None
    try:
        path = Path(text).expanduser()
        if not path.is_absolute():
            return None
        path = path.resolve()
        if path.is_file():
            path = path.parent
        return path if path.is_dir() else None
    except (OSError, RuntimeError, ValueError):
        return None


def folder_choices(todo: dict[str, Any], project: dict[str, Any]) -> list[str]:
    """Folders to offer, best first: the todo's own, the repo, the project's."""
    found: list[str] = []
    for raw in [*(todo.get("paths") or []), project.get("git_repo"), *(project.get("paths") or [])]:
        folder = resolve_folder(raw)
        if folder and len(str(folder)) <= MAX_FOLDER and str(folder) not in found:
            found.append(str(folder))
    return found


def _one_line(text: Any, limit: int) -> str:
    line = " ".join(str(text or "").split())
    return line if len(line) <= limit else line[:limit - 1].rstrip() + "…"


def build_prompt(todo: dict[str, Any], project: dict[str, Any], *, folder: Optional[str],
                 mode: str, instructions: str, api: str) -> str:
    """A pointer to the todo, not a copy: the agent reads the current details
    through Agenda's tools."""
    parts = [f'Pick up Agenda task #{todo["id"]}, "{_one_line(todo["text"], MAX_TITLE)}", '
             f'in the project {_one_line(project["name"], 200)}.']
    if folder:
        parts.append(f"Work in this folder: {folder}. If this chat is open somewhere else, "
                     "tell me before doing anything.")
    parts.append("First read the task with Agenda's get_todo tool. If its title doesn't match, stop and "
                 f"tell me. If you don't have Agenda's tools, read {api}/api/projects instead.")
    if mode == "go":
        parts.append("You have my go-ahead. Mark the task running before your first change, and ask only "
                     "if something essential is missing.")
    else:
        parts.append("Then summarize the task, propose a short plan, and wait for my go-ahead before "
                     "changing anything.")
    if instructions.strip():
        parts.append("My instructions: " + instructions.strip())
    return "\n\n".join(parts)


def open_commands(agent: Agent, prompt: str, folder: Optional[str]) -> dict[str, list[str]]:
    """The macOS `open` command for each step: "chat", and for an agent whose
    link can't name a folder, "folder" before it."""
    def link(base: str, **params: Optional[str]) -> str:
        return base + "?" + "&".join(f"{k}={quote(v, safe='')}" for k, v in params.items() if v)

    if agent.key == "claude_desktop":
        url = link("claude://code/new", q=prompt, folder=folder)
    elif agent.key == "claude_terminal":
        url = link("claude-cli://open", q=prompt, cwd=folder)
    elif agent.key == "codex":
        url = link("codex://new", prompt=prompt, path=folder)
    else:
        url = link("vscode://anthropic.claude-code/open", prompt=prompt)
    steps = {"chat": ["/usr/bin/open", url]}
    if agent.two_steps and folder:
        app = _app_for_scheme(agent.scheme)
        steps["folder"] = ["/usr/bin/open", "-a", str(app or "Visual Studio Code"), folder]
    return steps
