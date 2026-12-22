#!/usr/bin/env bash
# assemble-app.sh — lay out a complete Agenda.app bundle at <dest>.
#
# Assembly only: it does not build, sign, or launch anything. Both
# install.sh (development) and scripts/package-release.sh (distribution)
# call this, so the bundle you test every day and the bundle that ships are
# structurally identical. Layout drift between the two is the kind of bug
# that only shows up on someone else's Mac.
#
# Usage: scripts/assemble-app.sh /path/to/Agenda.app

set -euo pipefail

DEST="${1:-}"
if [[ -z "$DEST" ]]; then
    echo "usage: $0 <dest-app-path>" >&2
    exit 2
fi

PKG_DIR="$(cd "$(dirname "$0")/.." && pwd)"   # mac/Agenda
REPO_DIR="$(cd "$PKG_DIR/../.." && pwd)"      # agenda
BINARY_NAME="Agenda"
BINARY_SRC="$PKG_DIR/.build/release/$BINARY_NAME"
AI_HELPER_SRC="$PKG_DIR/.build/release/AgendaAIHelper"
MEETING_HELPER_SRC="$REPO_DIR/apple/AgendaMeetingPipeline/.build/release/agenda-meeting-helper"
PLIST_SRC="$PKG_DIR/Sources/Agenda/Info.plist"
ICON_SRC="$PKG_DIR/Sources/Agenda/AppIcon.icns"
PYTHON_SRC="$PKG_DIR/vendor/python"
SPARKLE_SRC="$PKG_DIR/.build/release/Sparkle.framework"
AGENT_PACK_SRC="$REPO_DIR/agent-integration"

if [[ ! -f "$BINARY_SRC" ]]; then
    echo "ERROR: binary not found at $BINARY_SRC" >&2
    echo "       run: (cd $PKG_DIR && swift build -c release)" >&2
    exit 1
fi
if [[ ! -x "$AI_HELPER_SRC" ]]; then
    echo "ERROR: local AI helper not found at $AI_HELPER_SRC" >&2
    echo "       run: (cd $PKG_DIR && swift build -c release)" >&2
    exit 1
fi
if [[ ! -x "$MEETING_HELPER_SRC" ]]; then
    echo "ERROR: meeting helper not found at $MEETING_HELPER_SRC" >&2
    echo "       run: $PKG_DIR/scripts/build-meeting-helper.sh" >&2
    exit 1
fi
if [[ ! -f "$PLIST_SRC" ]]; then
    echo "ERROR: Info.plist not found at $PLIST_SRC" >&2
    exit 1
fi
if [[ ! -x "$PYTHON_SRC/bin/python3" ]]; then
    "$PKG_DIR/scripts/vendor-python.sh"
fi
if [[ ! -d "$SPARKLE_SRC" ]]; then
    echo "ERROR: Sparkle.framework not found at $SPARKLE_SRC" >&2
    echo "       run: (cd $PKG_DIR && swift build -c release)" >&2
    exit 1
fi
if [[ ! -x "$AGENT_PACK_SRC/scripts/verify-pack.sh" ]]; then
    echo "ERROR: agent integration verifier is missing." >&2
    exit 1
fi
"$AGENT_PACK_SRC/scripts/verify-pack.sh"

rm -rf "$DEST"
mkdir -p "$DEST/Contents/MacOS" "$DEST/Contents/Resources" "$DEST/Contents/Frameworks"
cp "$BINARY_SRC" "$DEST/Contents/MacOS/$BINARY_NAME"
mkdir -p "$DEST/Contents/Resources/bin"
cp "$AI_HELPER_SRC" "$DEST/Contents/Resources/bin/AgendaAIHelper"
chmod 755 "$DEST/Contents/Resources/bin/AgendaAIHelper"
cp "$MEETING_HELPER_SRC" "$DEST/Contents/Resources/bin/AgendaMeetingHelper"
chmod 755 "$DEST/Contents/Resources/bin/AgendaMeetingHelper"

# The Swift driver links in an absolute rpath into the build machine's
# toolchain (/Applications/Xcode.app/…/usr/lib/swift-6.2/macosx, or the
# Command Line Tools equivalent). Nothing loads through it: the Swift runtime
# comes from /usr/lib/swift by absolute path and Sparkle through
# @executable_path/../Frameworks. But a shipped binary that searches a
# developer folder on someone else's Mac is the kind of thing XProtect flags,
# so drop it from our copies. /usr/bin/install_name_tool on purpose: other
# copies on PATH (conda's cctools port) leave the binary unsigned, and Apple's
# re-applies the ad-hoc linker signature, which install.sh relies on for the
# helpers.
strip_toolchain_rpaths() {
    local bin="$1" rp
    while IFS= read -r rp; do
        case "$rp" in
            */Toolchains/*|/Applications/Xcode*|/Library/Developer/*)
                /usr/bin/install_name_tool -delete_rpath "$rp" "$bin" ;;
        esac
    done < <(otool -l "$bin" | awk '$1 == "cmd" { rpath = ($2 == "LC_RPATH") } rpath && $1 == "path" { print $2 }')
}
for bin in "$DEST/Contents/MacOS/$BINARY_NAME" \
           "$DEST/Contents/Resources/bin/AgendaAIHelper" \
           "$DEST/Contents/Resources/bin/AgendaMeetingHelper"; do
    strip_toolchain_rpaths "$bin"
done

cp "$PLIST_SRC" "$DEST/Contents/Info.plist"
if [[ -f "$ICON_SRC" ]]; then
    cp "$ICON_SRC" "$DEST/Contents/Resources/AppIcon.icns"
fi

cp -R "$PYTHON_SRC" "$DEST/Contents/Resources/python"
cp -R "$SPARKLE_SRC" "$DEST/Contents/Frameworks/Sparkle.framework"
mkdir -p "$DEST/Contents/Resources/server"
cp "$REPO_DIR/main.py" "$REPO_DIR/db.py" "$REPO_DIR/seed.py" \
   "$REPO_DIR/board_order.py" "$REPO_DIR/claude_statusline_setup.py" \
   "$REPO_DIR/insights.py" "$REPO_DIR/sync_tombstones.py" \
   "$REPO_DIR/sync_recovery.py" "$REPO_DIR/sync_contract.py" \
   "$REPO_DIR/todo_structure.py" "$REPO_DIR/meetings.py" "$REPO_DIR/meeting_drop.py" "$REPO_DIR/meeting_store.py" "$REPO_DIR/meeting_shred.py" "$REPO_DIR/meeting_crypto_trial.py" \
   "$REPO_DIR/usage_collect.py" "$REPO_DIR/usage_ledger.py" \
   "$REPO_DIR/usage_quota.py" "$REPO_DIR/usage_statusline.py" "$REPO_DIR/features.py" \
   "$REPO_DIR/custom_style.py" "$REPO_DIR/todo_links.py" "$REPO_DIR/own_code_check.py" "$REPO_DIR/agent_start.py" "$REPO_DIR/suggest.py" "$REPO_DIR/remote_devices.py" "$REPO_DIR/remote_meetings.py" "$REPO_DIR/android_feedback.py" \
   "$REPO_DIR/pricing.json" \
   "$DEST/Contents/Resources/server/"
cp -R "$REPO_DIR/static" "$DEST/Contents/Resources/server/static"
# Feature switch docs, shown by Settings → Learn more (features.read_doc).
mkdir -p "$DEST/Contents/Resources/server/docs"
cp -R "$REPO_DIR/docs/features" "$DEST/Contents/Resources/server/docs/features"
mkdir -p "$DEST/Contents/Resources/agent-integration"
cp "$AGENT_PACK_SRC/README.md" "$DEST/Contents/Resources/agent-integration/"
cp -R "$AGENT_PACK_SRC/docs" "$AGENT_PACK_SRC/cursor" \
   "$AGENT_PACK_SRC/claude" "$AGENT_PACK_SRC/mcp" \
   "$DEST/Contents/Resources/agent-integration/"

# codesign refuses to sign a bundle carrying extended attributes ("resource
# fork, Finder information, or similar detritus not allowed in a bundle"), and
# quarantine flags inherited from the downloaded CPython archive count. Strip
# them here so both callers get a signable tree.
find "$DEST" -name '.DS_Store' -delete 2>/dev/null || true

# Precompile every .py in the bundle to "unchecked-hash" bytecode, so the
# bundled Python never writes into the signed bundle.
#
# `cp -R` above gives every .py a new mtime, which makes the vendored
# runtime's timestamp-based .pyc files stale, and our own server and MCP
# sources have no .pyc at all. CPython then rewrites the stale ones on start
# (encodings, linecache: even under -B and PYTHONDONTWRITEBYTECODE=1, because
# they load before that setting applies) and writes new ones without -B. Any
# such write breaks the bundle's code seal. On a Developer ID copy that
# Gatekeeper has not yet checked, its first-launch scan then fails with
# errSecCSBadResource and reports "Agenda is damaged and can't be opened".
# Unchecked-hash .pyc files are never compared to their source, so Python
# never regenerates them, and with one for every .py it never adds any.
"$DEST/Contents/Resources/python/bin/python3" -I -m compileall -q -f -j0 \
    --invalidation-mode unchecked-hash "$DEST/Contents/Resources" >/dev/null
"$PKG_DIR/scripts/check-bundle-bytecode.sh" "$DEST"
xattr -cr "$DEST" 2>/dev/null || true
xattr -cr "$DEST" 2>/dev/null || true

echo "==> Assembled: $DEST"
