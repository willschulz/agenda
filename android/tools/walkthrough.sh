#!/usr/bin/env bash
# walkthrough.sh — the Android app's emulator walkthrough, with screenshots.
#
#   android/tools/walkthrough.sh <out-dir> [options]
#
# Boots the emulator if it isn't running, builds and installs the debug app,
# and for each look (light and dark, at 1.0× and 1.5× font) starts a fresh
# dev server from this checkout (remote mode on, a device paired, made-up
# todos), the stand-in for `tailscale serve` and `adb reverse`, then runs
# WalkthroughTest: pair, then every screen and main action, each change
# checked on the Mac's side too. Screenshots land in
#   <out-dir>/<look>/NN-<step>.png      (look: light-1.0x, dark-1.0x, light-1.5x, dark-1.5x)
# with stable names, so two runs can be compared file by file, and
# <out-dir>/index.html puts every look side by side, step by step.
#
# Options:
#   --looks LIST        comma-separated subset, e.g. light-1.0x,dark-1.5x
#   --like-tailscale    the stand-in sends every header tailscale serve adds
# plus the common ones:
#   --avd NAME, --emu-port N, --dev-port N, --proxy-port N, --keep-emulator, --no-build
#
# Never touches the installed Agenda (ports 8552/8562 refused) or Tailscale.
set -euo pipefail
source "$(dirname "$0")/harness_lib.sh"

if [[ $# -lt 1 || "$1" == -* ]]; then
    sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'; harness_usage_common; exit 2
fi
OUT="$1"; shift
LOOKS="light-1.0x,dark-1.0x,light-1.5x,dark-1.5x"
harness_parse "$@"
set -- ${HARNESS_REST[@]+"${HARNESS_REST[@]}"}
while [[ $# -gt 0 ]]; do
    case "$1" in
        --looks) LOOKS="$2"; shift 2 ;;
        *) echo "Unknown option: $1" >&2; exit 2 ;;
    esac
done

mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"
trap harness_cleanup EXIT
harness_boot
harness_install

failed=()
IFS=',' read -ra looks <<<"$LOOKS"
for look in "${looks[@]}"; do
    theme="${look%%-*}"; scale="${look#*-}"; scale="${scale%x}"
    echo "==> Walkthrough: $look"
    harness_appearance "$theme" "$scale"
    harness_start_mac
    if harness_instrument com.willschulz.agenda.harness.WalkthroughTest "$look"; then :; else failed+=("$look"); fi
    rm -rf "$OUT/$look"
    adb_ pull "/sdcard/Android/data/$APP_ID/files/walkthrough/$look" "$OUT/$look" >/dev/null 2>&1 \
        || echo "   (no screenshots to pull for $look)"
    # The feedback the walkthrough sent, as the Mac saved it.
    [[ -d "$MAC_BOARD/feedback" ]] && cp -R "$MAC_BOARD/feedback" "$OUT/$look/mac-feedback" 2>/dev/null || true
    echo "   $(ls "$OUT/$look" 2>/dev/null | grep -c '\.png$' || true) screenshots in $OUT/$look"
done
harness_appearance light 1.0

# A contact sheet: one row per step, one column per look.
"$(harness_python)" -I - "$OUT" "$LOOKS" <<'PY'
import html, pathlib, sys
out, ran = pathlib.Path(sys.argv[1]), sys.argv[2].split(",")
# Every look in the folder, this run's and earlier ones, in the usual order.
order = ["light-1.0x", "dark-1.0x", "light-1.5x", "dark-1.5x"]
present = {p.name for p in out.iterdir() if p.is_dir() and any(p.glob("*.png"))} | set(ran)
looks = [l for l in order if l in present] + sorted(present - set(order))
steps = sorted({p.name for look in looks for p in (out / look).glob("*.png")})
rows = []
for step in steps:
    cells = "".join(
        f'<td>{"<img src=%s loading=lazy>" % html.escape(look + "/" + step) if (out / look / step).exists() else "missing"}</td>'
        for look in looks)
    rows.append(f"<tr><th>{html.escape(step[:-4])}</th>{cells}</tr>")
head = "".join(f"<th>{html.escape(l)}</th>" for l in looks)
(out / "index.html").write_text(
    "<!doctype html><meta charset=utf-8><title>Agenda for Android walkthrough</title>"
    "<style>body{font:14px system-ui;margin:16px}td,th{vertical-align:top;padding:4px}"
    "img{width:270px;border:1px solid #ccc}th{text-align:left}</style>"
    f"<table><tr><th>step</th>{head}</tr>{''.join(rows)}</table>\n")
print(f"==> {len(steps)} steps × {len(looks)} looks: {out / 'index.html'}")
PY

if [[ ${#failed[@]} -gt 0 ]]; then
    echo "FAILED: ${failed[*]}" >&2
    exit 1
fi
echo "==> Walkthrough passed: ${LOOKS}"
