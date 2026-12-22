# harness_lib.sh — shared by walkthrough.sh and e2e.sh (source it; don't run it).
#
# Sets up what the instrumented harness tests talk to:
#   - your own emulator (an AVD by name, on its own console port),
#   - a dev server from this checkout on a throwaway board in a temp folder
#     (remote mode on; Tailscale never asked; no coding-tool logs read),
#     filled with made-up todos by make_fixture_board.py,
#   - serve_standin.py in front of it, standing in for `tailscale serve`,
#     with a device paired and its code written to a file,
#   - `adb reverse` for both, so the phone reaches them on 127.0.0.1.
# Never the installed Agenda: ports 8552 and 8562 are refused.

set -euo pipefail

HARNESS_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
ANDROID_HOME="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
export ANDROID_HOME
ADB_BIN="$ANDROID_HOME/platform-tools/adb"
EMULATOR_BIN="$ANDROID_HOME/emulator/emulator"
BUILD="debug"

AVD="${AGENDA_HARNESS_AVD:-agenda-harness}"
EMU_PORT="${AGENDA_HARNESS_EMU_PORT:-5570}"
DEV_PORT="${AGENDA_HARNESS_DEV_PORT:-8595}"
PROXY_PORT="${AGENDA_HARNESS_PROXY_PORT:-8596}"
KEEP_EMULATOR=0
NO_BUILD=0
LIKE_TAILSCALE=0

harness_usage_common() {
    cat <<'EOF'
  --avd NAME          the emulator to use (default agenda-harness); booted headless if it isn't running
  --emu-port N        its console port (default 5570, so adb calls it emulator-5570)
  --dev-port N        the dev server's port (default 8595)
  --proxy-port N      the stand-in for tailscale serve (default 8596)
  --keep-emulator     leave an emulator this script booted running
  --no-build          don't rebuild or reinstall the app and its tests
  --build debug|harness  which build to test (default debug). harness is the
                      release build shrunk by R8, debug-signed: it proves the keep rules
EOF
}

# Parses the common options; prints the rest one per line into HARNESS_REST.
harness_parse() {
    HARNESS_REST=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --avd) AVD="$2"; shift 2 ;;
            --emu-port) EMU_PORT="$2"; shift 2 ;;
            --dev-port) DEV_PORT="$2"; shift 2 ;;
            --proxy-port) PROXY_PORT="$2"; shift 2 ;;
            --keep-emulator) KEEP_EMULATOR=1; shift ;;
            --no-build) NO_BUILD=1; shift ;;
            --like-tailscale) LIKE_TAILSCALE=1; shift ;;
            --build) BUILD="$2"; shift 2 ;;
            *) HARNESS_REST+=("$1"); shift ;;
        esac
    done
    for port in "$DEV_PORT" "$PROXY_PORT"; do
        if [[ "$port" == 8552 || "$port" == 8562 ]]; then
            echo "Refusing port $port: it belongs to the installed Agenda (8552) or Agenda Sandbox (8562)." >&2
            exit 2
        fi
    done
    case "$BUILD" in
        debug|harness) ;;
        *) echo "--build is debug or harness" >&2; exit 2 ;;
    esac
    APP_ID="com.willschulz.agenda.$BUILD"
    TEST_ID="$APP_ID.test"
    RUNNER="$TEST_ID/androidx.test.runner.AndroidJUnitRunner"
    SERIAL="emulator-$EMU_PORT"
    export ANDROID_SERIAL="$SERIAL"
}

adb_() { "$ADB_BIN" -s "$SERIAL" "$@"; }

HARNESS_TMP=""
EMU_PID=""
MAC_PID=""
STANDIN_PID=""

harness_tmp() {
    if [[ -z "$HARNESS_TMP" ]]; then
        HARNESS_TMP="$(mktemp -d "${TMPDIR:-/tmp}/agenda-android-harness.XXXXXX")"
    fi
}

harness_cleanup() {
    local status=$?
    harness_stop_mac || true
    if [[ -n "$EMU_PID" && "$KEEP_EMULATOR" == 0 ]]; then
        echo "==> Stopping the emulator this script booted ($SERIAL)"
        adb_ emu kill >/dev/null 2>&1 || kill "$EMU_PID" 2>/dev/null || true
    fi
    [[ -n "$HARNESS_TMP" ]] && rm -rf "$HARNESS_TMP"
    exit $status
}

harness_boot() {
    if [[ "$(adb_ get-state 2>/dev/null || true)" == "device" ]]; then
        echo "==> Using the running emulator $SERIAL"
    else
        harness_tmp
        echo "==> Booting $AVD as $SERIAL (headless)"
        local gpu="${AGENDA_HARNESS_GPU:-swiftshader_indirect}"
        "$EMULATOR_BIN" -avd "$AVD" -port "$EMU_PORT" -no-window -no-audio -no-boot-anim \
            -gpu "$gpu" -no-snapshot-save >"$HARNESS_TMP/emulator.log" 2>&1 &
        EMU_PID=$!
        local deadline=$((SECONDS + 240))
        until [[ "$(adb_ shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" == "1" ]]; do
            if (( SECONDS > deadline )) || ! kill -0 "$EMU_PID" 2>/dev/null; then
                echo "The emulator didn't boot. Its log:" >&2; tail -20 "$HARNESS_TMP/emulator.log" >&2; exit 1
            fi
            sleep 2
        done
    fi
    # Steady screenshots: no animations, no keyboard suggestions, online, light, 1.0×.
    adb_ shell settings put global window_animation_scale 0
    adb_ shell settings put global transition_animation_scale 0
    adb_ shell settings put global animator_duration_scale 0
    adb_ shell cmd connectivity airplane-mode disable >/dev/null 2>&1 || true
    harness_appearance light 1.0
}

# harness_appearance light|dark <font scale>
harness_appearance() {
    adb_ shell cmd uimode night "$([[ "$1" == dark ]] && echo yes || echo no)" >/dev/null
    adb_ shell settings put system font_scale "$2"
}

harness_python() {
    local vendored="$HARNESS_ROOT/mac/Agenda/vendor/python/bin/python3"
    if [[ -n "${AGENDA_HARNESS_PYTHON:-}" ]]; then echo "$AGENDA_HARNESS_PYTHON"
    elif [[ -x "$vendored" ]]; then echo "$vendored"
    else command -v python3
    fi
}

wait_http() {
    local url="$1" deadline=$((SECONDS + 60))
    until curl -fsS -o /dev/null "$url" 2>/dev/null; do
        (( SECONDS > deadline )) && { echo "Nothing answered at $url" >&2; return 1; }
        sleep 0.5
    done
}

# A fresh board each time: the dev server (as scripts/dev.sh runs it, with
# --no-proxy-headers), the fixture todos, the stand-in, and a paired device.
harness_start_mac() {
    harness_tmp
    harness_stop_mac
    local py; py="$(harness_python)"
    local board="$HARNESS_TMP/board-$RANDOM"
    mkdir -p "$board/claude-config"
    echo "==> Dev server on 127.0.0.1:$DEV_PORT (throwaway board in a temp folder)"
    (
        cd "$HARNESS_ROOT"
        export AGENDA_DB_PATH="$board/agenda.db" AGENDA_TAILSCALE_CLI=none \
            CLAUDE_CONFIG_DIR="$board/claude-config" AGENDA_MEETINGS_DIR="$board/meetings" \
            AGENDA_FEEDBACK_DIR="$board/feedback" PYTHONDONTWRITEBYTECODE=1 AGENDA_PORT="$DEV_PORT"
        "$py" seed.py >/dev/null
        exec "$py" -m uvicorn main:app --no-proxy-headers --host 127.0.0.1 --port "$DEV_PORT" \
            --timeout-graceful-shutdown 3 >"$board/server.log" 2>&1
    ) &
    MAC_PID=$!
    wait_http "http://127.0.0.1:$DEV_PORT/api/projects" || { tail -20 "$board/server.log" >&2; exit 1; }
    "$py" -I "$HARNESS_ROOT/android/tools/make_fixture_board.py" --url "http://127.0.0.1:$DEV_PORT" \
        --out "$board/fixture" >/dev/null
    local extra=()
    [[ "$LIKE_TAILSCALE" == 1 ]] && extra+=(--like-tailscale)
    "$py" -I "$HARNESS_ROOT/android/tools/serve_standin.py" --upstream "http://127.0.0.1:$DEV_PORT" \
        --port "$PROXY_PORT" --code-file "$board/code.txt" ${extra[@]+"${extra[@]}"} >"$board/standin.log" 2>&1 &
    STANDIN_PID=$!
    local deadline=$((SECONDS + 30))
    until [[ -s "$board/code.txt" ]] && curl -fsS -o /dev/null "http://127.0.0.1:$PROXY_PORT/__standin/state" 2>/dev/null; do
        (( SECONDS > deadline )) && { cat "$board/standin.log" >&2; exit 1; }
        sleep 0.3
    done
    PAIRING_CODE="$(tr -d '\n' < "$board/code.txt")"
    MAC_BOARD="$board"
    adb_ reverse "tcp:$PROXY_PORT" "tcp:$PROXY_PORT" >/dev/null
    adb_ reverse "tcp:$DEV_PORT" "tcp:$DEV_PORT" >/dev/null
}

harness_stop_mac() {
    if [[ -n "$STANDIN_PID" ]]; then kill "$STANDIN_PID" 2>/dev/null || true; wait "$STANDIN_PID" 2>/dev/null || true; STANDIN_PID=""; fi
    if [[ -n "$MAC_PID" ]]; then kill "$MAC_PID" 2>/dev/null || true; wait "$MAC_PID" 2>/dev/null || true; MAC_PID=""; fi
}

harness_install() {
    if [[ "$NO_BUILD" == 1 ]]; then return; fi
    local cap; cap="$(tr '[:lower:]' '[:upper:]' <<<"${BUILD:0:1}")${BUILD:1}"
    echo "==> Building and installing the $BUILD app and its tests on $SERIAL"
    (cd "$HARNESS_ROOT/android" && ./gradlew -q -Pagenda.testBuildType="$BUILD" "install$cap" "install${cap}AndroidTest")
}

# harness_instrument <test class> <variant> — prints the runner's output, fails if a test did.
harness_instrument() {
    local klass="$1" variant="$2" out
    # adb sometimes reports the emulator offline for a moment; wait it out.
    timeout 60 "$ADB_BIN" -s "$SERIAL" wait-for-device 2>/dev/null || adb_ wait-for-device
    adb_ shell pm clear "$APP_ID" >/dev/null
    adb_ logcat -c 2>/dev/null || true
    out="$(adb_ shell am instrument -w -r -e class "$klass" -e pairingCode "$PAIRING_CODE" \
        -e macApi "http://127.0.0.1:$DEV_PORT" -e standin "http://127.0.0.1:$PROXY_PORT" \
        -e variant "$variant" "$RUNNER" | tr -d '\r')"
    if grep -q "^OK (" <<<"$out"; then
        grep -E "^OK \(" <<<"$out"
        return 0
    fi
    # The failing test's message and where in the tests it stopped.
    grep -E "INSTRUMENTATION_STATUS: stack=|^\s+at com\.willschulz\.agenda\.|^(FAILURES|Tests run)" <<<"$out" | head -30
    # What the app and the Mac said meanwhile (the board folder goes when the script ends).
    echo "--- the app's log (Agenda tags, last 40 lines):"
    adb_ logcat -d -s Agenda:V AgendaFeedback:V AgendaWalkthrough:V AndroidRuntime:E 2>/dev/null | tail -40 || true
    if [[ -n "${MAC_BOARD:-}" && -f "$MAC_BOARD/server.log" ]]; then
        echo "--- the dev server's log (last 40 lines):"
        tail -40 "$MAC_BOARD/server.log"
    fi
    [[ -n "${HARNESS_LOG:-}" ]] && printf '%s\n' "$out" >"$HARNESS_LOG"
    grep -q "OK (" <<<"$out"
}
