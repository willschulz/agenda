#!/usr/bin/env bash
# build-release.sh — a release APK of Agenda for Android, for a tester.
#
#   android/tools/build-release.sh [--out DIR] [--debug-signed]
#
# Builds the release variant (R8 on, its keep rules in app/proguard-rules.pro)
# and prints the APK's path and SHA-256, so the tester can check that what
# they install is what you sent.
#
# Signing, from the environment only (nothing is read from or written to the
# repository; a keystore must never be committed):
#   AGENDA_ANDROID_KEYSTORE           path to the keystore (.jks / .keystore)
#   AGENDA_ANDROID_KEYSTORE_PASSWORD  its password
#   AGENDA_ANDROID_KEY_ALIAS          the key's alias
#   AGENDA_ANDROID_KEY_PASSWORD       the key's password (defaults to the keystore's)
# Without AGENDA_ANDROID_KEYSTORE, --debug-signed signs with this computer's
# Android SDK debug key instead, and the file is named ...-DEBUG-SIGNED: fine
# for trying a release build, but a phone that installed it can't update to a
# properly signed one without uninstalling first (which deletes its copy of
# the board and its pairing). Anything else is refused.
#
# Before sending a build to a tester, see "Before an APK goes to a tester"
# in android/README.md.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
export ANDROID_HOME="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
OUT="$ROOT/android/app/build/outputs/tester"
debug_signed=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --out) OUT="$2"; shift 2 ;;
        --debug-signed) debug_signed=1; shift ;;
        -h|--help) sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "Unknown option: $1" >&2; exit 2 ;;
    esac
done

if [[ -n "${AGENDA_ANDROID_KEYSTORE:-}" ]]; then
    [[ -f "$AGENDA_ANDROID_KEYSTORE" ]] || { echo "No keystore at $AGENDA_ANDROID_KEYSTORE" >&2; exit 1; }
    case "$(cd "$(dirname "$AGENDA_ANDROID_KEYSTORE")" && pwd)/" in
        "$ROOT"/*) echo "The keystore is inside the repository. Keep it outside, e.g. in ~/.config/agenda-android/." >&2; exit 1 ;;
    esac
    for var in AGENDA_ANDROID_KEYSTORE_PASSWORD AGENDA_ANDROID_KEY_ALIAS; do
        [[ -n "${!var:-}" ]] || { echo "Set $var too." >&2; exit 1; }
    done
    kind="release"
    unset AGENDA_ANDROID_DEBUG_SIGNED
elif [[ "$debug_signed" == 1 ]]; then
    kind="DEBUG-SIGNED"
    export AGENDA_ANDROID_DEBUG_SIGNED=1
else
    echo "No signing key. Set AGENDA_ANDROID_KEYSTORE (and its passwords, see --help)," >&2
    echo "or pass --debug-signed for a build signed with this computer's debug key." >&2
    exit 2
fi

cd "$ROOT/android"
echo "==> Building the release APK (R8 on), signed: $kind"
./gradlew -q --no-configuration-cache clean assembleRelease
apk="app/build/outputs/apk/release/app-release.apk"
[[ -f "$apk" ]] || { echo "No signed APK came out (look in app/build/outputs/apk/release)." >&2; exit 1; }

version="$(sed -n 's/.*versionName = "\(.*\)".*/\1/p' app/build.gradle.kts | head -1)"
code="$(sed -n 's/.*versionCode = \([0-9]*\).*/\1/p' app/build.gradle.kts | head -1)"
mkdir -p "$OUT"
name="agenda-android-$version-$code"
[[ "$kind" == "DEBUG-SIGNED" ]] && name="$name-DEBUG-SIGNED"
cp "$apk" "$OUT/$name.apk"
cp app/build/outputs/mapping/release/mapping.txt "$OUT/$name-mapping.txt"

# Who signed it, as the phone will see it.
apksigner="$(ls -d "$ANDROID_HOME"/build-tools/*/apksigner 2>/dev/null | sort -V | tail -1)"
if [[ -n "$apksigner" ]]; then
    "$apksigner" verify --print-certs "$OUT/$name.apk" | grep -E "Signer #1 certificate (DN|SHA-256)" || true
fi
sha="$(shasum -a 256 "$OUT/$name.apk" | awk '{print $1}')"
echo
echo "APK:      $OUT/$name.apk"
echo "Version:  $version ($code)"
echo "Signed:   $kind"
echo "SHA-256:  $sha"
echo "Mapping:  $OUT/$name-mapping.txt  (keep it: it turns this build's stack traces back into names)"
