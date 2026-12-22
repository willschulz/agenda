# Agenda for Android

A native Android app (Kotlin, Jetpack Compose, Material 3) that shows and edits
an Agenda board kept on the user's Mac. It's an early test version. For what
it does and how to set it up as a user, see [`docs/ANDROID.md`](../docs/ANDROID.md).

The Mac stays the only authority, as with the iPhone. The phone reaches it
over Tailscale through the Mac's **Settings › Other devices** (see
`docs/remote_devices.md`), reads
`/api/sync/canonical-v2` and `/api/sync/board-order`, and writes by posting
wire-schema-2 mutations to `/api/sync/mutations`, the same contract the
iPhone uses (`apple/AgendaSyncCore`, `sync_contract.py`).

- No Google Play services, Firebase, analytics or crash reporting. The only
  network traffic is to the paired Mac.
- HTTPS only (`res/xml/network_security_config.xml`). Debug builds also allow
  plain http to the device's own loopback address, for testing against a dev
  server through `adb reverse`.
- `applicationId com.willschulz.agenda` (debug builds: `.debug`; the R8-tested
  `harness` build: `.harness`), minSdk 31, targetSdk 36.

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
- `FeedbackOutboxTest`: what feedback sends, with the token; it waits while
  the Mac can't be reached and goes in order; a refused phone keeps it, a
  too-large item is dropped; unpairing clears it.
- `harness/WalkthroughTest` and `harness/EndToEndTest` (instrumented): see
  "The test harness" below.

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
# 2. A stand-in for `tailscale serve`: sets a made-up Tailscale name and
#    adds a device (which opens remote mode) and writes its pairing code (pointed at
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

`serve_standin.py --forwarded-for` also sends `X-Forwarded-For`, and
`--like-tailscale` every header real `tailscale serve` adds (the forwarding
headers and the `Tailscale-User-*` identity headers). Agenda's launchers pass
`--no-proxy-headers` to uvicorn, so the Mac still sees the loopback peer it
requires (#195); `e2e.sh` checks both ways.

## The test harness (emulator walkthrough and end-to-end checks)

Nobody on the maintainer's side has an Android phone, so the emulator is
where a build gets tried before a tester sees it. Two scripts do everything
above in one command each: boot the emulator if it isn't running (headless),
start a dev server from this checkout on a throwaway board in a temp folder
(remote mode on, Tailscale never asked, `CLAUDE_CONFIG_DIR` empty), fill it
with made-up todos, start the stand-in for `tailscale serve` with a device
paired, `adb reverse` both ports, build and install the app and its tests,
and run them.

```bash
android/tools/walkthrough.sh /tmp/agenda-shots      # ~10 min: 4 looks × every screen
android/tools/e2e.sh                                # ~4 min: round trips, plain and tailscale headers
```

Both take `--avd NAME` (default `agenda-harness`), `--emu-port` (default
5570, so `adb -s emulator-5570`), `--dev-port` (8595), `--proxy-port`
(8596), `--keep-emulator` (otherwise an emulator the script booted is shut
down at the end; one that was already running is left alone), `--no-build`,
and `--build harness` (below). Ports 8552 and 8562 are refused. Make the AVD
once:

```bash
sdkmanager "system-images;android-36;google_apis;arm64-v8a"   # x86_64 on Intel/Linux
avdmanager create avd -n agenda-harness -k "system-images;android-36;google_apis;arm64-v8a" -d pixel_8
```

**The walkthrough** (`WalkthroughTest`) pairs by pasting the code, then visits
every screen and main action: the board, a project, add, edit (text, effort,
deadline), the status cycle, the long-press menu, Later, indent, outdent and
move up, a Mac edit arriving, airplane mode with the Mac out of reach and the
change replaying when it's back, a conflict and Retry Mine, search, the
feedback offer after a screenshot, Settings, Send feedback, a revoked phone,
and unpairing. Meetings too: the empty list, a new meeting's details and
project picker, recording (timer and level meter), paused, the list with the
live banner, stopped while the Mac is out of reach ("Waiting for your Mac",
on the meeting and in the list), Send now and filed on the Mac, transcribed
(the dev server is given a made-up transcript, standing in for Agenda for
Mac's meeting helper), and the delete confirmation. The recorder reads a
made-up WAV through `DebugAudio` (no microphone needed; the permissions are
granted by the test, so no system dialog shows). Each change is also
checked on the Mac through its own API. It runs in four looks (light and
dark, 1.0× and 1.5× font; `--looks` picks some) and saves `<out>/<look>/NN-<step>.png` with stable names, so two runs
compare file by file; `<out>/index.html` shows every step in every look side
by side, and `<out>/<look>/mac-feedback/` holds the feedback as the Mac saved
it.

**The end-to-end checks** (`EndToEndTest`) make the same kinds of changes
through the app's repository rather than taps, so a failure points at the
transport or the Mac: create, edit, complete and reorder (up, into a sub-item,
to Later) reaching the Mac; Mac edits reaching the phone; a conflict resolved
with Keep Mac and with Retry Mine; changes made in airplane mode with the Mac
unreachable, replayed when back; feedback reaching the Mac, and waiting while
it can't; the screenshot offer; and a revoked phone refused, keeping its
changes, and saying so. `e2e.sh` runs them twice, with plain forwarding and
with every header `tailscale serve` adds (`--modes plain,tailscale`).

When a test fails, the scripts print, after its message, the app's log
(the `Agenda…` tags, from a logcat cleared at the start of the run) and the
last lines of the dev server's log, since the throwaway board is deleted
when the script ends. Waits in these tests poll with a deadline (never a
fixed sleep before an assertion): the Mac can apply a change before the
phone has read its answer, and the system's screenshot preview holds window
focus for a few seconds after a screenshot.

"Offline" is the stand-in dropping connections (`POST /__standin/offline`)
plus airplane mode: `adb reverse` carries loopback traffic over adb, so
airplane mode alone doesn't cut the emulator off from the dev server.

**R8 and the `harness` build.** Release builds are shrunk by R8
(`app/proguard-rules.pro`). The `harness` build type is release, shrunk the
same way, but debug-signed and allowed to reach the dev server; `--build
harness` runs the walkthrough or the end-to-end checks on it, which is how the
keep rules are tested (`proguard-harness.pro` keeps only the few entry points
the tests call).

The plain `connectedDebugAndroidTest` runs `SmokeTest` (a fake Mac on the
device); the harness tests skip themselves without a pairing code.

## Feedback from a tester

Settings › **Send feedback** (and an offer after a system screenshot, Android
14+) keeps a note, a screenshot of the screen, the app's version and the
screen's name in an outbox on the phone (`feedback/FeedbackOutbox.kt`) and
sends it to the paired Mac with `POST /api/remote/feedback`: on
`REMOTE_ROUTES`, bearer token like the rest, capped at 6 MB (413 past it),
kept once per id (replays are safe). Nothing goes anywhere else; unpairing
deletes what's unsent. The Mac saves it next to the board,
`<board folder>/feedback/<time>-<id>/feedback.json` and `screenshot.png`
(`android_feedback.py`). To read it on the tester's Mac:

```bash
scripts/android-feedback.sh list          # newest first
scripts/android-feedback.sh show <id>     # everything, with the screenshot's path
```

or `GET /api/feedback`, `/api/feedback/<id>`, `/api/feedback/<id>/screenshot`
(local only; not reachable from a phone).

## Release builds for a tester

```bash
android/tools/build-release.sh        # prints the APK, its SHA-256 and the R8 mapping file
android/tools/build-release.sh --debug-signed   # no keystore: signed with the SDK debug key, named …-DEBUG-SIGNED
```

With the setup below, `build-release.sh` needs no variables: it signs with
`~/.config/agenda-android/release.jks` (alias `agenda`) and reads the
password from the login Keychain (generic password, service
`agenda-android-keystore`, account `agenda`; the key's password is the same).
The password goes to Gradle only in the environment: it isn't printed, put
on a command line or written to a file. `AGENDA_ANDROID_KEYSTORE`,
`AGENDA_ANDROID_KEYSTORE_PASSWORD`, `AGENDA_ANDROID_KEY_ALIAS` and
`AGENDA_ANDROID_KEY_PASSWORD` still override each part (`--help`). A
keystore inside the repository is refused.

**Make the key once**, in Terminal.app (not an agent's shell: this is the
one secret the release depends on). The password is random and goes
straight into the Keychain; nobody types or sees it:

```bash
mkdir -p ~/.config/agenda-android && chmod 700 ~/.config/agenda-android
security add-generic-password -s agenda-android-keystore -a agenda -w "$(openssl rand -base64 30)"
P="$(security find-generic-password -s agenda-android-keystore -a agenda -w)" \
  keytool -genkeypair -keystore ~/.config/agenda-android/release.jks -alias agenda \
  -keyalg RSA -keysize 4096 -validity 10000 -dname "CN=Agenda for Android" \
  -storepass:env P -keypass:env P
chmod 600 ~/.config/agenda-android/release.jks
```

**Back up both, together:** the `release.jks` file and its password, as one
entry in your password manager with the file attached (to copy the password
out, in Terminal.app: `security find-generic-password -s
agenda-android-keystore -a agenda -w | pbcopy`). Every later APK must be signed
with this same key. Lose either the file or the password and the next build
can't be signed with it: each tester then has to uninstall the app (which
deletes its copy of the board and its pairing), install the new build and
pair again.

Keep each build's `…-mapping.txt`: it turns a tester's stack trace back into
names. How a tester installs it: `docs/ANDROID.md`.

## Before an APK goes to a tester

1. **Version:** bump `versionCode` (always) and `versionName` in
   `app/build.gradle.kts`. A phone won't install a lower `versionCode` over a
   higher one.
2. **Unit tests and lint:** `./gradlew test lint` (what CI runs), plus the
   Python tests if the Mac side changed.
3. **Walkthrough:** `android/tools/walkthrough.sh <dir>`. It must pass in all
   four looks.
4. **Screenshot review:** open `<dir>/index.html` and look at every step in
   every look: nothing cut off at 1.5×, nothing unreadable in dark, no
   placeholder text, the words match what the step did. Compare with the
   previous release's folder where a screen changed.
5. **End to end:** `android/tools/e2e.sh` (both modes).
6. **The shrunk build:** `android/tools/e2e.sh --build harness` and
   `android/tools/walkthrough.sh <dir> --build harness --looks light-1.0x`.
7. **Build and record:** `android/tools/build-release.sh`; send the APK with
   its SHA-256; keep the mapping file; note the version and what changed in
   the tester's checklist issue.
8. **After they install:** `scripts/android-feedback.sh list` on their Mac
   (their agent) to see what came back.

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
| `feedback/` | Send feedback: the outbox, its sender, the screen and the offer after a screenshot |
| `tools/` | The harness scripts (`walkthrough.sh`, `e2e.sh`, `harness_lib.sh`), `serve_standin.py`, `make_fixture_board.py`, `build-release.sh` |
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
