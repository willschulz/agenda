# Shared meetings

## What it does

When two people who both use Agenda on their iPhones meet in person, each
phone can record the meeting, and afterwards the phones swap transcripts.
Each phone hears its own owner loudest, so between them they get a better
transcript than either alone, and each person's Mac combines the two with
both people named.

Only transcripts travel: the words, when they were said, and how loud the
room was (so the two recordings can be lined up). **Audio never leaves
either phone.** Nothing from your board (projects, todos, notes, the
meeting's title or project) is shared. Each person keeps their own copy and
files it to their own Mac, and each person's agent only ever works on their
own board.

How to use it:

1. One person starts recording as usual, then taps **Invite someone in the
   room**, types the name the other person will see, and shows the code.
2. The other person opens **Meetings › Join someone's meeting…** and scans
   the code. Their phone explains what will be shared and asks them to
   agree. Agreeing starts their recording.
3. The first person sees "Blake wants to join" with a short code, checks
   that the other phone shows the same code under **Your code**, and taps
   **Let them join**.
4. Both phones show a banner for as long as the meeting is shared. Record
   and stop as usual. When both phones have transcribed, they swap
   transcripts, and each files the other's as another recording of the same
   meeting.

Keep Agenda open on both phones, near each other, until both say
"Transcripts swapped". For now both people need to be in the same room, on
the same Wi-Fi or close enough for the phones to reach each other directly.

Things to know before you share:

- Whoever you share with can keep what you share. Only share meetings with
  people you'd trust with the transcript.
- Anyone who sees the code could try to join, which is why the person who
  showed it approves each person by name and code.
- A code works once, for 15 minutes.

## How to turn it on

On your iPhone: **Meetings › Settings (gear) › Labs › Shared meetings**.
Each iPhone chooses for itself; both people need it on.

## Turning it off

Switch it off in the same place. Meetings work exactly as before, and the
join buttons disappear. Turning it off during a shared meeting stops the
sharing; recordings already swapped stay where they are.

## Agent appendix

- **Setting key:** `shared_meetings`. iPhone-only, so it isn't in
  `FEATURES` (`features.py` switches live in the Mac board's database and
  don't reach the iPhone). On the iPhone it's `UserDefaults` key
  `agenda.labs.sharedMeetings` (`SharedMeetingsLab` in
  `ios/Sources/Meetings/SharedMeetingController.swift`).
- **Kind and default:** `bool`, default `false`. **Scope:** device (each
  iPhone). **Stage:** labs.
- **Off test:** `test_shared_meetings_off_unchanged` in
  `ios/Tests/SharedMeetingsTests.swift`: off by default, the controller
  stays idle, a meeting transcribed as usual adds no recording and stores
  no consent file.
- **Files:** `apple/AgendaMeetingCore/Sources/AgendaMeetingCore/`
  `SharedMeetingInvite.swift` (QR code), `SharedMeetingSession.swift`
  (protocol and consent), `SharedTranscript.swift` (what is shared, sealed
  chunks), `SharedMeetingLink.swift` (local network); `ios/Sources/Meetings/`
  `SharedMeetingController.swift`, `SharedMeetingViews.swift`, small hooks
  in `MeetingLibrary.swift`, `MeetingsHomeView.swift`,
  `MeetingDetailView.swift`, `MeetingSettingsView.swift`; `ios/Info.plist`
  (local network, Bonjour service `_agenda-meet._tcp`, camera usage
  strings; no new entitlement).
- **Data it stores:** per participant identity in the Data Protection
  keychain (from stage 0, this device only); `shared-consent.json` (the
  signed consent log) in the meeting's folder; the other person's transcript
  as a new meeting (`recordedOn: "shared"`, same `sessionID`). Nothing is
  deleted when the switch is turned off.
- **Formats and protocol:** see
  `apple/AgendaMeetingCore/SHARED_MEETINGS.md` ("Stage 1").

### Trust model (summary)

- The QR code (`AGJN1`) carries the host's signed identity card, a one-time
  nonce, a 32-byte link secret and the Bonjour name. Scanning it is how the
  guest authenticates the host. The host authenticates the guest by approving
  their name and 80-bit fingerprint, compared by eye.
- The link is TLS 1.2 ECDHE-PSK (ChaCha20-Poly1305) with a key derived from
  the code, so only someone who scanned it can connect, and each session has
  forward secrecy. Inside it, every transcript is sealed again
  (ChaCha20-Poly1305, `AGTX1`) under the meeting key the host sent in an
  `AGKE1` envelope, signed by the sender, with a per-sender sequence number.
- Nothing is sealed or opened before both signed consents exist (the
  guest's in its hello, the host's in its welcome). Leaving is signed; the
  host then starts a new key epoch the leaver never gets.

### Threat notes

- Someone who photographs the code can race to join; the host sees a name
  and fingerprint they don't expect and declines. The code is spent only on
  approval.
- A participant can always keep what they received (screenshots, copies);
  consent is the control, not cryptography.
- Not hidden: that two phones talked, when, and roughly how much
  (ciphertext sizes), from anyone watching the local network.
- Stage 1 keeps no long-term trust between people (no remembered
  participants); every meeting is a fresh approval.
- The transcript received is stored and sent to the receiver's own Mac like
  their own recordings: in plaintext at rest under iOS Data Protection, as
  for every meeting today.
