#!/usr/bin/env bash
# build-release.sh — a release APK of Agenda for Android, for a tester.
#
#   android/tools/build-release.sh [--out DIR] [--debug-signed]
#
# Builds the release variant (R8 on, its keep rules in app/proguard-rules.pro)
# and prints the APK's path and SHA-256, so the tester can check that what
# they install is what you sent.
#
# Signing (nothing is read from or written to the repository; a keystore
# must never be committed). Set up once as in android/README.md, "Release
# builds for a tester", it needs no variables at all:
#   AGENDA_ANDROID_KEYSTORE           the keystore; default ~/.config/agenda-android/release.jks
#                                     when that file exists
#   AGENDA_ANDROID_KEYSTORE_PASSWORD  its password; default: the login Keychain's generic
#                                     password, service agenda-android-keystore, account agenda
#   AGENDA_ANDROID_KEY_ALIAS          the key's alias (default agenda)
#   AGENDA_ANDROID_KEY_PASSWORD       the key's password (defaults to the keystore's)
# The password goes to Gradle in the environment only: never printed, never
# on a command line, never in a file.
# Without a keystore, --debug-signed signs with this computer's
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
        -h|--help) sed -n '2,29p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "Unknown option: $1" >&2; exit 2 ;;
    esac
done

# The maintainer's usual setup (android/README.md): the keystore in
# ~/.config/agenda-android, its password in the login Keychain. The two
# overrides below exist so the script can be tested with a throwaway key
# without going near the real one.
config_dir="${AGENDA_ANDROID_CONFIG_DIR:-$HOME/.config/agenda-android}"
keychain_service="${AGENDA_ANDROID_KEYCHAIN_SERVICE:-agenda-android-keystore}"
keychain_account="agenda"
if [[ -z "${AGENDA_ANDROID_KEYSTORE:-}" && "$debug_signed" == 0 && -f "$config_dir/release.jks" ]]; then
    export AGENDA_ANDROID_KEYSTORE="$config_dir/release.jks"
fi

if [[ -n "${AGENDA_ANDROID_KEYSTORE:-}" ]]; then
    [[ -f "$AGENDA_ANDROID_KEYSTORE" ]] || { echo "No keystore at $AGENDA_ANDROID_KEYSTORE" >&2; exit 1; }
    case "$(cd "$(dirname "$AGENDA_ANDROID_KEYSTORE")" && pwd)/" in
        "$ROOT"/*) echo "The keystore is inside the repository. Keep it outside, e.g. in ~/.config/agenda-android/." >&2; exit 1 ;;
    esac
    export AGENDA_ANDROID_KEY_ALIAS="${AGENDA_ANDROID_KEY_ALIAS:-agenda}"
    if [[ -z "${AGENDA_ANDROID_KEYSTORE_PASSWORD:-}" ]]; then
        # Straight into the variable: never echoed, never in a file or on a command line.
        if ! AGENDA_ANDROID_KEYSTORE_PASSWORD="$(security find-generic-password -s "$keychain_service" -a "$keychain_account" -w 2>/dev/null)" \
                || [[ -z "$AGENDA_ANDROID_KEYSTORE_PASSWORD" ]]; then
            echo "No password for the keystore: set AGENDA_ANDROID_KEYSTORE_PASSWORD, or store it in the login" >&2
            echo "Keychain (service $keychain_service, account $keychain_account; see android/README.md)." >&2
            exit 1
        fi
        export AGENDA_ANDROID_KEYSTORE_PASSWORD
        echo "==> Keystore password: from the login Keychain ($keychain_service)"
    fi
    echo "==> Keystore: $AGENDA_ANDROID_KEYSTORE (alias $AGENDA_ANDROID_KEY_ALIAS)"
    kind="release"
    unset AGENDA_ANDROID_DEBUG_SIGNED
elif [[ "$debug_signed" == 1 ]]; then
    kind="DEBUG-SIGNED"
    export AGENDA_ANDROID_DEBUG_SIGNED=1
else
    echo "No signing key: nothing at $config_dir/release.jks and AGENDA_ANDROID_KEYSTORE unset (see --help)." >&2
    echo "Set one up as in android/README.md, \"Release builds for a tester\"," >&2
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
