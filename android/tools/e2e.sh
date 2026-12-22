#!/usr/bin/env bash
# e2e.sh — round trips between the Android app and the real Mac code.
#
#   android/tools/e2e.sh [options]
#
# Runs EndToEndTest on the emulator against a dev server from this checkout,
# behind the stand-in for `tailscale serve`, twice: once forwarding plainly,
# once with every header real tailscale serve adds (X-Forwarded-For/-Host/
# -Proto and the Tailscale-User-* identity headers; a bug once hid there, #195).
# Each run starts from a fresh board and checks, on the Mac's side through its
# own API: create, edit, complete and reorder from the phone; Mac edits on the
# phone; a conflict resolved both ways; airplane mode with the Mac out of
# reach, then back, replaying; feedback reaching the Mac (and waiting while it
# can't); a revoked phone locked out and saying so.
#
# Options:
#   --modes LIST        plain,tailscale (default both)
# plus the common ones:
#   --avd NAME, --emu-port N, --dev-port N, --proxy-port N, --keep-emulator, --no-build
set -euo pipefail
source "$(dirname "$0")/harness_lib.sh"

MODES="plain,tailscale"
harness_parse "$@"
set -- ${HARNESS_REST[@]+"${HARNESS_REST[@]}"}
while [[ $# -gt 0 ]]; do
    case "$1" in
        --modes) MODES="$2"; shift 2 ;;
        -h|--help) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; harness_usage_common; exit 0 ;;
        *) echo "Unknown option: $1" >&2; exit 2 ;;
    esac
done

trap harness_cleanup EXIT
harness_boot
harness_install

failed=()
IFS=',' read -ra modes <<<"$MODES"
for mode in "${modes[@]}"; do
    case "$mode" in
        plain) LIKE_TAILSCALE=0 ;;
        tailscale) LIKE_TAILSCALE=1 ;;
        *) echo "Unknown mode: $mode" >&2; exit 2 ;;
    esac
    echo "==> End to end, $mode forwarding"
    harness_start_mac
    if harness_instrument com.willschulz.agenda.harness.EndToEndTest "e2e-$mode"; then :; else failed+=("$mode"); fi
done

if [[ ${#failed[@]} -gt 0 ]]; then
    echo "FAILED: ${failed[*]}" >&2
    exit 1
fi
echo "==> End to end passed: $MODES"
