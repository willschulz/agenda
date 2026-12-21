"""Suggested instructions for Start with agent (Labs switch suggest_instructions).

Asks a small model in Ollama, on this Mac, for a sentence or two the user
might want to tell the agent. It only drafts: static/index.html shows the
text in grey, and it counts only once the user accepts it.

Talks to 127.0.0.1 and nowhere else. http.client follows no redirects and
reads no proxy settings, and models Ollama runs in its cloud are left out.
"""
from __future__ import annotations

import http.client
import json
import math
import os
import re
import stat
from pathlib import Path
from typing import Any, Optional

HOST, PORT = "127.0.0.1", 11434
PREFERRED = "gemma4:e4b"
MAX_TYPED = 1000
MAX_LENGTH = 300
MAX_FILES = 20
MAX_SCANNED = 2000
SKIP_FOLDERS = {"node_modules", "__pycache__", "venv", "build", "dist", "renv"}
FILE_NAME = re.compile(r"(?<![\w@/.:-])[\w~./-]*[A-Za-z_]\w*\.[A-Za-z][A-Za-z0-9]{0,5}\b(?!\.\w)")
COMMON = {w[:5] for w in ("data", "file", "files", "with", "from", "this", "that", "into", "full", "code", "note", "notes",
                         "test", "tests", "final", "draft", "paper", "check", "update", "review")}
SAYS_NOTHING = {w[:5] for w in (
    "start", "begin", "work", "produce", "create", "make", "complete", "finish", "finished", "provide", "deliver", "task",
    "project", "version", "updated", "revised", "resulting", "results", "output", "document", "report", "current",
    "existing", "then", "using", "based")}
READABLE = {".md", ".txt", ".qmd", ".rmd", ".tex", ".org", ".rst", ".r", ".py", ".stan", ".do", ".js", ".ts", ".swift", ".sh"}
PRIVATE_NAME = re.compile(r"secret|credential|password|passwd|token|api.?key|private|\.env|id_rsa", re.I)
PRIVATE_TEXT = re.compile(
    r"(secret|passw|token|api.?key|credential|bearer)\w*\W{0,3}[:=]"
    r"|\b(sk|pk|ghp|gho|github_pat|xox[a-z]|hf|AKIA)[-_A-Za-z0-9]{12,}"
    r"|\b(?=[A-Za-z]*\d)[A-Za-z0-9]{24,}|-----BEGIN", re.I)
MAX_READ = 200_000
MAX_READ_FILES = 60
MAX_PASSAGE = 450
MAX_PASSAGES = 4
ONLINE_ONLY = 0x40000000  # macOS SF_DATALESS: opening the file would download it
NOT_FILES = {"e.g", "i.e", "a.m", "p.m", "u.s", "u.k", "ph.d"}

SYSTEM = (
    "You help someone tell a coding or research assistant how to begin one task on their to-do list. Write as "
    "that person, speaking to the assistant: one or two plain sentences, at most 40 words. The assistant already "
    "knows the task's title, so don't repeat it. Say the most useful specific thing it wouldn't know from the "
    "title: where to start, which file or decision matters, or what the result should contain. Say what to do, "
    "not only what to check. "
    "Take that from the notes on the task first. Use the background only where it is clearly about this same "
    "task. Use only facts you were given: don't invent requirements, deadlines, people, files or formats, and "
    "don't ask questions. Reply with the instruction alone.\n\n"
    "Example. Task: Book the community hall. Note on the task: Ana prefers Saturdays. Last year's quote is in "
    "quotes.md.\nInstruction: Start from last year's quote in quotes.md and ask about Saturdays first, since Ana "
    "prefers them.")


class Unavailable(Exception):
    """Ollama isn't running, is too slow, or gave no usable answer."""


def _ask(method: str, path: str, body: Optional[dict[str, Any]] = None, timeout: float = 3) -> dict[str, Any]:
    conn = http.client.HTTPConnection(HOST, PORT, timeout=timeout)
    try:
        conn.request(method, path, json.dumps(body) if body is not None else None,
                     {"Content-Type": "application/json"})
        response = conn.getresponse()
        raw = response.read(4_000_000)
        if response.status != 200:
            raise Unavailable(f"Ollama answered {response.status}")
        answer = json.loads(raw)
    except (OSError, http.client.HTTPException, ValueError) as error:
        raise Unavailable(str(error)) from error
    if not isinstance(answer, dict):
        raise Unavailable("unexpected answer from Ollama")
    return answer


def models() -> list[str]:
    """Installed models that run on this Mac, smallest first. Empty without Ollama."""
    try:
        listed = _ask("GET", "/api/tags").get("models")
    except Unavailable:
        return []
    found = []
    for m in listed if isinstance(listed, list) else []:
        name = m.get("name") if isinstance(m, dict) else None
        if not isinstance(name, str) or m.get("remote_host") or m.get("remote_model") or name.endswith("cloud"):
            continue
        if "completion" not in (m.get("capabilities") or ["completion"]):
            continue
        found.append((m.get("size") or 0, name))
    return [name for _, name in sorted(found)]


def default_model(installed: list[str]) -> Optional[str]:
    return PREFERRED if PREFERRED in installed else installed[0] if installed else None


def file_names(folder: Optional[Path]) -> list[str]:
    """Names in the folder and one level down. Never opens a file."""
    if folder is None:
        return []
    names: list[str] = []
    seen = 0

    def scan(where: Path, prefix: str) -> list[os.DirEntry]:
        nonlocal seen
        inner = []
        try:
            with os.scandir(where) as entries:
                for entry in entries:
                    seen += 1
                    if seen > MAX_SCANNED:
                        break
                    if entry.name.startswith(".") or entry.name in SKIP_FOLDERS:
                        continue
                    if entry.is_dir(follow_symlinks=False):
                        inner.append(entry)
                    else:
                        names.append(prefix + entry.name)
        except OSError:
            pass
        return sorted(inner, key=lambda e: e.name)

    for sub in scan(folder, ""):
        scan(Path(sub.path), sub.name + "/")
    return sorted(names, key=lambda n: (n.count("/"), n.lower()))


def _words(text: str) -> set[str]:
    split = re.sub(r"([a-z])([A-Z])", r"\1 \2", text)
    return {w.lower()[:5] for w in re.findall(r"[^\W\d_]{4,}", split)} - COMMON


def related_files(names: list[str], about: str) -> list[str]:
    """The files that share a word with the todo. Given every name, small
    models start from whichever one comes first."""
    words, spoken = _words(about), about.lower()
    return [n for n in names if n.rsplit("/", 1)[-1].lower() in spoken
            or words & _words(n.rsplit("/", 1)[-1].rsplit(".", 1)[0])][:MAX_FILES]


def _read(path: Path) -> str:
    """The start of a text file that is already on this Mac, or nothing."""
    try:
        info = path.lstat()
        if not stat.S_ISREG(info.st_mode) or getattr(info, "st_flags", 0) & ONLINE_ONLY:
            return ""
        with path.open("rb") as f:
            raw = f.read(MAX_READ)
    except OSError:
        return ""
    return "" if b"\0" in raw else raw.decode("utf-8", "replace")


def passages(folder: Optional[Path], names: list[str], about: str) -> list[tuple[str, str]]:
    """The few paragraphs in the folder that say most about the todo, as
    (file, text). Files that look private are never opened, and lines that
    look like a password or key are left out."""
    wanted = _words(about) - SAYS_NOTHING
    if folder is None or len(wanted) < 2:
        return []
    readable = [n for n in names if os.path.splitext(n)[1].lower() in READABLE and not PRIVATE_NAME.search(n)]
    found = []
    for name in readable[:MAX_READ_FILES]:
        for block in re.split(r"\n\s*\n", _read(folder / name)):
            text = " ".join(" ".join(line.split()) for line in block.splitlines() if not PRIVATE_TEXT.search(line))
            said = wanted & _words(text)
            if len(text) >= 40:
                found.append((name, text, said | (wanted & _words(name)) if said else said))
    # A word that turns up everywhere says little about which paragraph matters.
    weight = {w: math.log(1 + len(found) / sum(w in has for _, _, has in found)) for w in wanted
              if any(w in has for _, _, has in found)}
    scored = sorted(((sum(weight[w] for w in has), -i) for i, (_, _, has) in enumerate(found) if len(has) >= 2), reverse=True)
    best = [-i for score, i in scored[:MAX_PASSAGES] if score >= 0.6 * scored[0][0]]
    return [(found[i][0], _around(found[i][1], found[i][2])) for i in sorted(best)]


def _around(text: str, words: set[str]) -> str:
    """The part of a long paragraph where the todo's words first appear."""
    if len(text) <= MAX_PASSAGE:
        return text
    first = min((m.start() for m in re.finditer(r"[^\W\d_]{4,}", text) if m.group().lower()[:5] in words), default=0)
    start = max(0, min(first - 80, len(text) - MAX_PASSAGE))
    return text[start:start + MAX_PASSAGE]


def recent_commits(folder: Optional[Path]) -> list[str]:
    """Subjects of the last commits made on this Mac, newest first. Reads git's
    own log file: running git can pop up Apple's developer tools installer."""
    if folder is None:
        return []
    found = re.findall(r"\tcommit(?: \([a-z]+\))?: (.+)", _read_end(folder / ".git" / "logs" / "HEAD"))
    return [line[:120] for line in found[:-6:-1] if not PRIVATE_TEXT.search(line)]


def _read_end(path: Path) -> str:
    try:
        with path.open("rb") as f:
            f.seek(0, os.SEEK_END)
            f.seek(max(0, f.tell() - 20_000))
            return f.read().decode("utf-8", "replace")
    except OSError:
        return ""


def _only_restates(text: str, todo: dict[str, Any], project: dict[str, Any]) -> bool:
    """True when a draft adds nothing to the title, which the agent gets anyway."""
    return not (_words(text) - _words(todo["text"]) - _words(project["name"]) - SAYS_NOTHING)


def _about(todo: dict[str, Any]) -> str:
    notes = [n.get("text", "") if isinstance(n, dict) else str(n) for n in (todo.get("notes") or [])[:3]]
    return "\n".join([todo["text"], todo.get("brief") or "", *notes])


def _texts(notes: Any, count: int, limit: int) -> list[str]:
    return [(n.get("text", "") if isinstance(n, dict) else str(n))[:limit] for n in (notes or [])[:count]]


def _facts(todo: dict[str, Any], project: dict[str, Any], around: dict[str, list[str]], files: list[str],
           read: list[tuple[str, str]], commits: list[str]) -> str:
    """What the model is told: background first, the task itself last, where
    a small model pays most attention."""
    lines = [f'Project: {project["name"][:200]}']
    lines += [f"Project goal: {g}" for g in _texts(project.get("northstars"), 3, 300)]
    lines += [f"Project note: {n}" for n in _texts(project.get("notes"), 2, 400)]
    if commits:
        lines.append("Recently done in the project: " + "; ".join(commits))
    if around.get("done"):
        lines.append("Recently finished tasks: " + "; ".join(t[:100] for t in around["done"][:5]))
    if around.get("nearby"):
        lines.append("Other open tasks, not part of this one: " + "; ".join(t[:100] for t in around["nearby"][:8]))
    lines += [f"Background from {name}: {text}" for name, text in read]
    if files:
        lines.append("Files that may belong to the task: " + ", ".join(files))
    lines += ["", f'Task: {todo["text"][:400]}']
    if around.get("parent"):
        lines.append("This is a step of: " + around["parent"][0][:200])
    if around.get("steps"):
        lines.append("Its steps: " + "; ".join(t[:100] for t in around["steps"][:8]))
    if todo.get("deadline"):
        lines.append(f'Deadline: {todo["deadline"]}')
    if todo.get("brief"):
        lines.append(f'Brief: {todo["brief"][:600]}')
    lines += [f"Note on the task: {n}" for n in _texts(todo.get("notes"), 4, 700)]
    return "\n".join(lines)


def _drop_invented_files(text: str, known: str) -> str:
    """Leave out every sentence that names a file nobody mentioned."""
    known = known.lower()
    kept = []
    for sentence in re.split(r"(?<=[.!?])\s+(?=[A-Z\"'])", text):
        named = [n for n in FILE_NAME.findall(sentence) if n.lower() not in NOT_FILES]
        if all(re.search(rf"(?<![\w-]){re.escape(n.lower())}(?![\w-])", known) for n in named):
            kept.append(sentence)
    return " ".join(kept)


def clean(answer: Any, *, typed: str, known: str) -> str:
    text = re.sub(r"<think>.*?(</think>|$)", "", answer if isinstance(answer, str) else "", flags=re.S)
    text = " ".join(text.split()).strip("\"“”`* ")
    space = " " if typed and not typed[-1].isspace() and text[:1] not in ",.;:!?)" else ""
    if typed:
        flat = " ".join(typed.split())
        if text.lower().startswith(flat.lower()):
            rest = text[len(flat):]
            if not rest[:1].isspace():
                space = ""  # the typed text stopped inside a word
            text = rest.strip()
        elif text.lower().split()[:2] == flat.lower().split()[:2]:
            return ""  # started the sentence over in other words
    text = _drop_invented_files(text, known + "\n" + typed)
    if len(text) > MAX_LENGTH:
        cut = text[:MAX_LENGTH]
        text = cut[:cut.rfind(". ") + 1] if ". " in cut else ""
    return space + text if text else ""


def suggest(model: str, todo: dict[str, Any], project: dict[str, Any], around: dict[str, list[str]],
            folder: Optional[Path], typed: str = "") -> str:
    """A draft instruction, or the rest of the sentence the user is typing.
    Empty when the model has nothing usable to say."""
    names, about = file_names(folder), "\n".join([_about(todo), *around.get("parent", []), *around.get("steps", [])])
    files, read = related_files(names, about), passages(folder, names, about)
    if not (typed.strip() or files or read or todo.get("notes") or todo.get("brief") or around.get("steps")):
        return ""  # nothing known beyond the title, so a draft could only be filler
    facts = _facts(todo, project, around, files, read, recent_commits(folder))
    ask = facts + "\n\nInstruction:"
    if typed.strip():
        ask = (facts + f"\n\nThe person has typed this much of the instruction:\n{typed}\n\n"
               "Write the whole instruction: their exact words first, then finish it in at most 20 more words.")
    answer = _ask("POST", "/api/generate", {
        "model": model, "system": SYSTEM, "prompt": ask, "stream": False, "think": False,
        "options": {"temperature": 0.2, "num_predict": 120 + len(typed) // 3, "num_ctx": 8192},
    }, timeout=30)
    text = clean(answer.get("response"), typed=typed, known=facts)
    return "" if not typed.strip() and _only_restates(text, todo, project) else text
