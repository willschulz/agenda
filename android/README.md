# Agenda for Android

A native Android app (Kotlin, Jetpack Compose, Material 3) that shows and edits
an Agenda board kept on the user's Mac. It's an early test version. For what
it does and how to set it up as a user, see [`docs/ANDROID.md`](../docs/ANDROID.md).

The Mac stays the only authority, as with the iPhone. The phone reaches it
over Tailscale through the Mac's **Use Agenda on your other devices** Labs
switch (`remote_devices`, see `docs/features/remote_devices.md`), reads
`/api/sync/canonical-v2` and `/api/sync/board-order`, and writes by posting
wire-schema-2 mutations to `/api/sync/mutations`, the same contract the
iPhone uses (`apple/AgendaSyncCore`, `sync_contract.py`).

- No Google Play services, Firebase, analytics or crash reporting. The only
  network traffic is to the paired Mac.
- HTTPS only (`res/xml/network_security_config.xml`). Debug builds also allow
  plain http to the device's own loopback address, for testing against a dev
  server through `adb reverse`.
- `applicationId com.willschulz.agenda` (debug builds: `.debug`), minSdk 31,
  targetSdk 36.

## Build and test

You need JDK 17 or newer (21 recommended) and the Android SDK with platform 36
and build-tools 36.1.0. On a Mac with Android Studio's SDK:

```bash
export ANDROID_HOME=$HOME/Library/Android/sdk
cd android
./gradlew test lint assembleDebug     # what CI runs
```

The debug APK lands in `app/build/outputs/apk/debug/`. It's signed with the
SDK's debug key; no keystore is kept in this repository (`.gitignore` refuses
`*.keystore` and `*.jks`).

### What the tests cover

- `SyncContractVectorsTest` runs the shared wire-schema-2 vectors
  (`apple/AgendaSyncCore/Tests/AgendaSyncCoreTests/Fixtures/sync_contract_v2_cases.json`,
  the same file the Python and Swift tests read): mutation decisions,
  deletion guards, fingerprints, result records and encoding round trips.
- `MacBoardRepositoryTest` runs the repository against `FakeMac`, a
  MockWebServer that serves a recorded starter board
  (`app/src/test/resources/fixtures/`) and applies mutations by the same
  contract: pulling, edits, the offline queue and its replay, a lost reply
  replayed with the same bytes, conflicts (Keep Mac / Retry Mine), creating
  and deleting offline, moves to Later, indent and outdent, refusals and
  quarantines.
- `StructurePlannerTest`, `ChangeApplierTest`, `WireFormatTest`,
  `PairingCodeTest` (including decoding a QR code with ZXing on the JVM).
- `LiveMacTest` runs create, edit, move and delete against a real Agenda
  server. It's skipped unless `AGENDA_LIVE_URL` is set (see below).
- `MeetingUploaderTest` runs the upload state machine against
  `FakeMeetingMac`: filing, a Mac that's away, resuming after a dropped
  chunk, a lost reply to finish, a damaged chunk, refusals, the Mac
  removing a meeting, details sent after filing, and when audio is deleted.
- `SmokeTest` (instrumented, `app/src/androidTest`) pairs the app with a fake
  Mac on the device and checks the board, a project and one status change.

### The fixtures

`tools/make_fixture_board.py` fills a fresh dev server's starter board with a
few made-up todos (sub-items, statuses, effort, a deadline, Later, someone
else's todo, a note) and writes the two fixture files:

```bash
AGENDA_TAILSCALE_CLI=none AGENDA_DEV_PORT=8586 scripts/dev.sh --fresh --no-open &
python3 android/tools/make_fixture_board.py --url http://127.0.0.1:8586 \
    --out android/app/src/test/resources/fixtures
```

Never point it at the installed Agenda (it refuses port 8552).

## Run it in the emulator against a dev server

This exercises the real remote mode: tokens, the allowlist and refusals are
decided by the dev server.

```bash
export ANDROID_HOME=$HOME/Library/Android/sdk
# 1. A dev server on its own port, never asking the real Tailscale app.
AGENDA_TAILSCALE_CLI=none AGENDA_DEV_PORT=8586 scripts/dev.sh --fresh --no-open &
# 2. A stand-in for `tailscale serve`: turns the switch on, sets a made-up
#    Tailscale name, adds a device and writes its pairing code (pointed at
#    http://127.0.0.1:8587 on the phone, which adb reverse carries here).
python3 android/tools/serve_standin.py --upstream http://127.0.0.1:8586 --port 8587 \
    --code-file /tmp/agenda-pair-code.txt &
# 3. The emulator (one at a time), headless.
$ANDROID_HOME/emulator/emulator -avd agenda-pixel -no-window -no-audio -gpu swiftshader_indirect &
adb wait-for-device
adb reverse tcp:8587 tcp:8587
cd android && ./gradlew installDebug
adb shell am start -n com.willschulz.agenda.debug/com.willschulz.agenda.ui.MainActivity
```

Then choose **Paste a code** and paste the code from the file (`adb shell
input text` works if typed in pieces of 20 or so characters). Take
screenshots with `adb exec-out screencap -p > shot.png`; `adb shell cmd
uimode night yes` switches to dark; `adb shell cmd connectivity
airplane-mode enable` takes the phone offline. Stop with `adb emu kill`.

The same stand-in serves `LiveMacTest`:

```bash
AGENDA_LIVE_URL=http://127.0.0.1:8587 AGENDA_LIVE_TOKEN=<token from the code> \
    ./gradlew testDebugUnitTest --tests '*LiveMacTest*'
```

`serve_standin.py --forwarded-for` also sends `X-Forwarded-For`, as real
`tailscale serve` does. Agenda's server runs uvicorn with
`--no-proxy-headers`, so remote mode still sees the loopback peer; use the
flag in emulator runs so they match a real tailnet.

## Meetings

The phone records; the Mac transcribes. A recording is ADTS AAC-LC (16 kHz
mono, 48 kbps, about 21 MB an hour) written to app-private storage
(`files/meetings/<id>/audio.aac`, beside `meeting.json`), flushed every two
seconds. ADTS has no index to finish, so after a crash the file is cut back
to its last whole frame and kept (`MeetingRecovery`). A foreground service
of type `microphone` does the recording, with a notification (elapsed time,
Pause/Resume/Stop). Phone calls, another app silencing the microphone, and
a passing loss of audio focus pause it and mark the gap; a lasting loss
doesn't stop it. It stops itself, keeping what it has, below 30 MB free.

Uploads go over remote mode to the `/api/remote/meetings/*` routes
(`remote_meetings.py` on the Mac): declare (size, SHA-256, type), send 8 MB
chunks at offsets the Mac confirms (a dropped connection resumes where the
Mac says it got to), then finish, which files the meeting in the Mac's
meetings folder with `source = android` and tags its project. Everything is
keyed on the phone's meeting id, so a repeat is harmless. `MeetingUploader`
retries with backoff (15 s up to 15 min) from a JobScheduler job that needs
a network, and on app start. Agenda for Mac's meeting queue then transcribes
the file with the same helper it uses for its own recordings, and the phone
learns that from `/api/remote/meetings/status`. The audio is deleted on the
phone only once the Mac reports the transcript, unless **Keep audio after
it's transcribed** is on.

### Recording real speech in the emulator

The emulator's microphone isn't used (`-no-audio`). Debug builds read
`files/debug-input.wav` instead, if it's there (16 kHz mono 16-bit PCM),
in real time, then silence (`src/debug/.../DebugAudio.kt`; release builds
have no such hook):

```bash
adb push speech.wav /data/local/tmp/speech.wav
adb shell run-as com.willschulz.agenda.debug cp /data/local/tmp/speech.wav files/debug-input.wav
```

For speech, `apple/AgendaMeetingPipeline/scripts/make_test_dialogue.py`
makes a two-voice dialogue with macOS `say` (synthetic; nothing recorded).
`adb emu gsm call <number>` / `gsm accept` / `gsm cancel` exercise the
pause for a phone call. To transcribe without Agenda for Mac, build
`agenda-meeting-helper` (`swift build -c release --product
agenda-meeting-helper` in `apple/AgendaMeetingPipeline`), take the item
from `GET /api/meeting-transcriptions/pending`, write the job the way
`MeetingCombineQueue.swift` does, run `agenda-meeting-helper process
<job.json>` and `PUT` its transcript to
`/api/meeting-transcriptions/<meeting_id>`.

## Where things are

| | |
|---|---|
| `contract/` | Wire schema 2: `SyncContract` (a port of `sync_contract.py` / `SyncContract.swift`), `MutationCodec` |
| `remote/` | `MacTransport` (the interface a later relay transport also implements) and `HttpMacTransport`; parsing of the Mac's replies |
| `data/` | `BoardRepository` (what the UI uses), `MacBoardRepository` (pull, outbox, conflicts), `BoardStore` and its Room version |
| `model/` | Board records, `StructurePlanner` (moves, as the iPhone plans them), `BoardPresentation` (rows, cards, sections) |
| `pairing/` | Pairing codes, and the token kept with an Android Keystore key |
| `meetings/` | Recording (`RecorderService`, `AudioCapture`, `Adts`, `Recovery`), the meeting store and the upload state machine (`MeetingUploader`, `MeetingUploads`) |
| `ui/` | Compose screens: pairing, board, project, todo details and menu, search, settings, "Needs a decision" |
| `AppContainer.kt` | Wires it together (one per app process) |

## Dependencies and licences

Meetings added no dependencies: recording uses the platform's AudioRecord
and MediaCodec, and retries use JobScheduler.

All pinned in `gradle/libs.versions.toml`. Everything shipped in the app is
Apache-2.0, which is compatible with Agenda's GPL-3.0.

| Library | Licence | In the app? |
|---|---|---|
| Kotlin standard library, kotlinx.coroutines, kotlinx.serialization | Apache-2.0 | yes |
| AndroidX: core, activity, lifecycle, Compose (BOM 2025.12.01) and Material 3, Room, CameraX | Apache-2.0 | yes |
| OkHttp and Okio | Apache-2.0 | yes |
| ZXing core (QR decoding, pure Java, no Play services) | Apache-2.0 | yes |
| Guava `listenablefuture`, AutoValue annotations (via CameraX), JetBrains annotations, JSpecify | Apache-2.0 | yes |
| MockWebServer | Apache-2.0 | tests only |
| JUnit 4 | EPL-1.0 | tests only, never distributed |
| Hamcrest | BSD-3-Clause | tests only |
| AndroidX Test, Espresso, Compose UI test | Apache-2.0 | tests only |

Build tools (not shipped): Gradle 8.14.3, Android Gradle Plugin 8.13.2,
Kotlin 2.2.21, KSP, all Apache-2.0.

Why ZXing core and not ML Kit or zxing-cpp: ML Kit's barcode scanner needs
Google Play services; zxing-cpp ships native libraries per CPU. ZXing core is
plain Java, small, decodes the camera frames CameraX hands it, and runs in
JVM unit tests.
