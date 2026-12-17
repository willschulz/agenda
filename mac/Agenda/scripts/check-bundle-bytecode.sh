#!/usr/bin/env bash
# check-bundle-bytecode.sh — fail unless the bundled Python can never write
# into the app bundle.
#
# Every .py under Contents/Resources must have an "unchecked-hash" .pyc next
# to it (assemble-app.sh compiles them). A missing or timestamp-based .pyc
# lets CPython write bytecode into the bundle at runtime, which breaks the
# code seal; Gatekeeper then calls a Developer ID copy "damaged" on its first
# launch. Static, read-only: it runs nothing from the bundle.
#
# Usage: scripts/check-bundle-bytecode.sh /path/to/Agenda.app

set -euo pipefail

APP="${1:?usage: $0 <Agenda.app>}"
RESOURCES="$APP/Contents/Resources"

/usr/bin/python3 -I -B - "$RESOURCES" <<'PY'
import importlib.util
import os
import struct
import sys

root = sys.argv[1]
tag = "cpython-313"
problems = []
checked = 0
for dirpath, dirnames, filenames in os.walk(root):
    dirnames[:] = [d for d in dirnames if d != "__pycache__"]
    for name in filenames:
        if not name.endswith(".py"):
            continue
        checked += 1
        source = os.path.join(dirpath, name)
        pyc = os.path.join(dirpath, "__pycache__", f"{name[:-3]}.{tag}.pyc")
        rel = os.path.relpath(source, root)
        try:
            with open(pyc, "rb") as handle:
                header = handle.read(8)
        except OSError:
            problems.append(f"no .pyc: {rel}")
            continue
        flags = struct.unpack("<I", header[4:8])[0]
        if flags != 0b01:  # hash-based, check_source off
            problems.append(f"not unchecked-hash (flags={flags}): {rel}")

if checked == 0:
    print("ERROR: no .py files found; is this an assembled Agenda.app?", file=sys.stderr)
    sys.exit(1)
if problems:
    print(f"ERROR: {len(problems)} of {checked} .py files could make Python "
          "write into the signed bundle:", file=sys.stderr)
    for line in problems[:20]:
        print(f"    {line}", file=sys.stderr)
    print("    Rebuild with scripts/assemble-app.sh, which precompiles them.",
          file=sys.stderr)
    sys.exit(1)
print(f"==> Bytecode: all {checked} .py files have unchecked-hash .pyc")
PY
