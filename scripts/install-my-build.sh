#!/usr/bin/env bash
# install-my-build.sh — use your own features day to day, before they're released.
#
# Builds current upstream main plus your feature branches (normally the ones
# with open pull requests) and installs the result as your Agenda, on your
# real board. Rerun it whenever main moves or a branch changes: it starts
# again from upstream main each time, so a merged branch simply adds nothing.
#
# Usage:
#   scripts/install-my-build.sh [--dry-run] [--yes] [branch ...]
#
#   branch ...  local branches to include. With none, it reads
#               .my-build-branches (one per line, gitignored); with no such
#               file, it uses the branch you're on.
#   --dry-run   show what would be built and stop. Changes nothing.
#   --yes       don't ask before replacing the installed Agenda.
#
# What it costs: your own build has no iCloud sync and doesn't update itself
# (rerun this to update). It opens and may migrate your real database, so it
# backs it up first. To go back, install the official release DMG; Agenda
# migrations only add, so the release still opens your board.
#
# Needs Xcode or the Command Line Tools (swift). It builds in its own
# worktree, data/my-build, so your checkout and its branch are left as they are.

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

dry_run=0
assume_yes=0
branches=()
for arg in "$@"; do
    case "$arg" in
        --dry-run) dry_run=1 ;;
        --yes) assume_yes=1 ;;
        -h|--help) sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        -*) echo "Unknown option: $arg (try --help)" >&2; exit 2 ;;
        *) branches+=("$arg") ;;
    esac
done

if [[ ${#branches[@]} -eq 0 && -f .my-build-branches ]]; then
    while IFS= read -r line; do
        line="${line%%#*}"
        line="$(echo "$line" | tr -d '[:space:]')"
        [[ -n "$line" ]] && branches+=("$line")
    done < .my-build-branches
fi
if [[ ${#branches[@]} -eq 0 ]]; then
    current="$(git symbolic-ref --quiet --short HEAD || true)"
    if [[ -n "$current" && "$current" != "main" ]]; then
        branches=("$current")
    fi
fi

# Upstream is willschulz/agenda: the "upstream" remote in a fork made by
# `gh repo fork --clone`, otherwise "origin".
if git remote get-url upstream >/dev/null 2>&1; then remote=upstream; else remote=origin; fi
echo "==> Fetching $remote/main…"
git fetch -q "$remote" main
base="$remote/main"

for b in ${branches[@]+"${branches[@]}"}; do
    if ! git rev-parse --verify -q "refs/heads/$b" >/dev/null; then
        echo "ERROR: no local branch named '$b'." >&2
        exit 1
    fi
done

echo "==> Your build: $base ($(git rev-parse --short "$base"))"
if [[ ${#branches[@]} -eq 0 ]]; then
    echo "    plus no branches of your own (that's plain main)."
else
    for b in "${branches[@]}"; do
        ahead="$(git rev-list --count "$base..$b")"
        if [[ "$ahead" == 0 ]]; then
            echo "    + $b (already in main, adds nothing)"
        else
            echo "    + $b ($ahead commit(s) not in main)"
        fi
    done
fi
if [[ "$dry_run" == 1 ]]; then
    echo "==> Dry run: nothing built or installed."
    exit 0
fi

# --- assemble the build in its own worktree ---
WT="$ROOT/data/my-build"
mkdir -p "$ROOT/data"
if [[ -d "$WT" ]]; then
    git -C "$WT" merge --abort >/dev/null 2>&1 || true
    git -C "$WT" checkout -q --detach "$base"
    git -C "$WT" reset -q --hard "$base"
else
    git worktree add -q --detach "$WT" "$base"
fi
for b in ${branches[@]+"${branches[@]}"}; do
    if ! git -C "$WT" merge -q --no-edit "refs/heads/$b" >/dev/null; then
        git -C "$WT" merge --abort >/dev/null 2>&1 || true
        cat >&2 <<EOF
ERROR: '$b' conflicts with main or with a branch listed before it.
Update '$b' on current main first (git rebase $base), or build without it.
Nothing was installed.
EOF
        exit 1
    fi
done

# --- confirm, back up, install ---
if [[ "$assume_yes" != 1 ]]; then
    if [[ ! -t 0 ]]; then
        echo "ERROR: replacing your installed Agenda needs a yes. Rerun with --yes, or from a terminal." >&2
        exit 1
    fi
    read -r -p "Replace ~/Applications/Agenda.app with this build? [y/N] " reply
    [[ "$reply" == [yY]* ]] || { echo "Nothing installed."; exit 0; }
fi

LIVE_DB="$HOME/Library/Application Support/Agenda/agenda.db"
if [[ -f "$LIVE_DB" ]]; then
    BACKUP_DIR="$HOME/Library/Application Support/Agenda/backups"
    mkdir -p "$BACKUP_DIR"
    dest="$BACKUP_DIR/before-my-build-$(date -u +%Y%m%dT%H%M%SZ).db"
    sqlite3 "$LIVE_DB" ".backup '$dest'"
    echo "==> Backed up your board to $dest"
fi

# install.sh's own guard asks for --replace-signed before replacing a signed
# release; running this script is that request.
"$WT/mac/Agenda/install.sh" --replace-signed
echo "==> Installed your build. Rerun this script to update it; install the"
echo "    official release DMG to go back."
