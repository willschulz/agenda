"""Can the signed Mac app safely run Agenda's server from a contributor's copy?

Agenda for Mac can run its Python server and board from a folder outside the
app ("run my own code", see CONTRIBUTING.md), so a contributor's agent can
try a change in their everyday Agenda without losing iCloud sync. The app
runs this script from its own bundled server folder before it does:

    python3 own_code_check.py <bundled server folder> <your copy>

Exit 0 means go ahead. Exit 1 prints one plain sentence saying why not, and
the app keeps using its built-in code.

The guard is about sync. The app's signed Swift side talks to the server's
sync endpoints, so a copy may change anything except the sync code: the
sync_*.py modules and the /api/sync routes in main.py must match the app's
own exactly. A copy that's behind or ahead of the installed release on sync
is refused until it matches (update the copy, or update the app).
"""

from __future__ import annotations

import ast
import sys
from pathlib import Path

SYNC_MODULES = ("sync_contract.py", "sync_recovery.py", "sync_tombstones.py")
REQUIRED = ("main.py", "db.py", "seed.py", "static/index.html")
ROUTE_METHODS = {"get", "post", "put", "patch", "delete"}


def sync_routes(main_py: Path) -> dict[str, str]:
    """Each /api/sync route in main.py, keyed by method and path, with the
    source of its handler (decorators included)."""
    source = main_py.read_text(encoding="utf-8")
    tree = ast.parse(source)
    routes: dict[str, str] = {}
    for node in tree.body:
        if not isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
            continue
        for deco in node.decorator_list:
            if not (
                isinstance(deco, ast.Call)
                and isinstance(deco.func, ast.Attribute)
                and deco.func.attr in ROUTE_METHODS
                and deco.args
                and isinstance(deco.args[0], ast.Constant)
                and isinstance(deco.args[0].value, str)
                and deco.args[0].value.startswith("/api/sync")
            ):
                continue
            first = min([node.lineno] + [d.lineno for d in node.decorator_list])
            lines = source.splitlines()[first - 1 : node.end_lineno]
            routes[f"{deco.func.attr.upper()} {deco.args[0].value}"] = "\n".join(lines)
    return routes


def problem(bundled: Path, copy: Path) -> str | None:
    """None if the app may run `copy`, else the reason it may not."""
    if not copy.is_dir():
        return f"{copy} isn't a folder."
    try:
        copy_resolved = copy.resolve()
        if copy_resolved == bundled.resolve() or ".app/Contents/" in str(copy_resolved):
            return "That folder is inside an app; point at your own copy of the code."
    except OSError as exc:
        return f"Can't read {copy}: {exc}"
    missing = [name for name in REQUIRED if not (copy / name).is_file()]
    if missing:
        return f"{copy} doesn't look like Agenda's code (missing {', '.join(missing)})."
    for name in SYNC_MODULES:
        ours, theirs = bundled / name, copy / name
        if not theirs.is_file() or ours.read_bytes() != theirs.read_bytes():
            return (
                f"Your copy's sync code ({name}) differs from this app's. "
                "Update your copy to match the installed release, or update the app."
            )
    try:
        ours, theirs = sync_routes(bundled / "main.py"), sync_routes(copy / "main.py")
    except (SyntaxError, UnicodeDecodeError) as exc:
        return f"Your copy's main.py doesn't parse: {exc}"
    if ours != theirs:
        changed = sorted(set(ours) ^ set(theirs) | {k for k in ours if theirs.get(k) != ours[k]})
        return (
            "Your copy's sync routes in main.py differ from this app's "
            f"({', '.join(changed[:3])}). Update your copy to match the installed release."
        )
    return None


def main(argv: list[str]) -> int:
    if len(argv) != 3:
        print("usage: own_code_check.py <bundled server folder> <your copy>")
        return 2
    reason = problem(Path(argv[1]), Path(argv[2]).expanduser())
    if reason:
        print(reason)
        return 1
    print("ok")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
