#!/usr/bin/env bash
# install-device.sh — build a Debug Agenda for iPhone and install it on a
# connected (or same-network, paired) device. Uses the signing settings in
# project.yml; Xcode must be signed in to that team.
#
# Usage: ios/scripts/install-device.sh [device-name-or-udid]
set -euo pipefail
cd "$(dirname "$0")/.."
xcodegen generate >/dev/null
DEVICE="${1:-}"
if [[ -z "$DEVICE" ]]; then
    DEVICE=$(xcrun devicectl list devices 2>/dev/null | grep -E 'iPhone' | grep -Ev 'unavailable' | grep -Eo '[0-9A-F]{8}-([0-9A-F]{4}-){3}[0-9A-F]{12}' | head -1 || true)
fi
[[ -n "$DEVICE" ]] || { echo "No available iPhone. Connect it (USB or same Wi-Fi), unlock it, and retry." >&2; exit 1; }
DD="${TMPDIR:-/tmp}/agenda-ios-device"
xcodebuild -project AgendaMobile.xcodeproj -scheme AgendaMobile -configuration Debug \
    -destination "generic/platform=iOS" -derivedDataPath "$DD" -allowProvisioningUpdates build
xcrun devicectl device install app --device "$DEVICE" "$DD/Build/Products/Debug-iphoneos/Agenda.app"
echo "Installed. Open Agenda on the phone; tap … at the top right for Meetings, Search, AI usage and Settings."
