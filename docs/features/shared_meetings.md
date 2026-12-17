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

You don't have to stay together until the end. If the phones lose each
other (someone walks out, a phone locks, Agenda is closed, or one phone
takes much longer to transcribe), the banner says **Waiting to swap with
Avery: open Agenda near them**. The next time both of you have Agenda open
near each other, on the same Wi-Fi or close enough for the phones to reach
each other directly, they find each other on their own and finish, sending
only what's still missing. The banner then says **Transcripts swapped**.
There is no sending over the internet: the phones have to meet again.

Each phone waits for at most 24 hours. After that, or as soon as the swap
is done, it forgets how to reach the other phone. To give up sooner, open
the meeting and tap **Stop waiting**: your phone forgets the pairing, and
your own recording and transcript stay. Deleting the meeting on your phone,
or turning the switch off, also stops the wait for good.
The 24-hour limit is deliberate: it may be lengthened if people often meet
again days later, but not before real use shows that.

Things to know before you share:

- Whoever you share with can keep what you share. Only share meetings with
  people you'd trust with the transcript.
- Anyone who sees the code could try to join, which is why the person who
  showed it approves each person by name and code.
- A code works once, for 15 minutes. Reconnecting later doesn't use the
  code at all, so a photo of it is no help to anyone afterwards.
- Every meeting is approved afresh. Agenda doesn't yet remember people
  you've shared with before.

## Planned

These changes are decided but not built yet. Until they ship, the app
works as described above.

- **A voice profile to host or join.** Each phone names its owner in the
  transcript it sends by matching their voice profile. Without one it
  guesses the loudest voice, and if the other person sits closer or talks
  louder, words end up under the wrong name in both people's transcripts.
  Hosting or joining will ask you to record a voice profile first (a
  one-time sample of about 30 seconds).
- **"Met before."** When someone you've approved in an earlier meeting
  joins again, their request will say so (for example "Avery, met
  before"), matched on their phone's identity, not the name they typed. If
  a known name arrives with a different identity, Agenda will warn you.
  You still approve every meeting, the person joining still sees what will
  be shared and agrees, and you'll be able to forget a person.
- **Their recording under their name.** On your Mac, the other person's
  transcript will appear as their recording (for example "Avery's
  recording"), not as one of your devices, and it stays part of your
  meeting, so later changes to the meeting's title or project apply to it
  too.
- **Macs and more people.** Sharing a recording made on a Mac, alongside
  or instead of an iPhone's, and meetings of three or more people. Today
  it's two iPhones.

## How to turn it on

On your iPhone: **Meetings › Settings (gear) › Labs › Shared meetings**.
Each iPhone chooses for itself; both people need it on.

## Turning it off

Switch it off in the same place. Meetings work exactly as before, and the
join buttons disappear. Turning it off during a shared meeting stops the
sharing, and each phone forgets any swap still waiting; recordings
already swapped stay where they are.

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
  no consent file, and a stored pairing is neither resumed nor touched.
- **Tutorial:** none: it needs two iPhones in one room, so the iPhone's
  one-device Learn Agenda can't walk it; the phones' own invite, consent
  and approval screens explain each step as it happens. A guided version
  is a follow-up once the iPhone tutorial can run a chapter per feature.
- **Files:** `apple/AgendaMeetingCore/Sources/AgendaMeetingCore/`
  `SharedMeetingInvite.swift` (QR code), `SharedMeetingSession.swift`
  (protocol and consent), `SharedTranscript.swift` (what is shared, sealed
  chunks), `SharedMeetingLink.swift` (local network), `SharedMeetingSwap.swift`
  (stage 2: pairing records and finishing the swap later); `ios/Sources/Meetings/`
  `SharedMeetingController.swift`, `SharedMeetingViews.swift`, small hooks
  in `MeetingLibrary.swift`, `MeetingsHomeView.swift`,
  `MeetingDetailView.swift`, `MeetingSettingsView.swift`; `ios/Info.plist`
  (local network, Bonjour service `_agenda-meet._tcp`, camera usage
  strings; no new entitlement).
- **Data it stores:** per participant identity in the Data Protection
  keychain (from stage 0, this device only); `shared-consent.json` (the
  signed consent log) in the meeting's folder; the other person's transcript
  as a new meeting (`recordedOn: "shared"`, same `sessionID`); while a swap
  is unfinished, a pairing record per shared meeting in the Data Protection
  keychain (service `Agenda shared meeting pairing`, account = meeting id,
  this device only, at most 24 hours). Turning the switch off deletes the
  pairing records (unfinished swaps stop) and nothing else.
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
- Swapping later reuses what joining established, never the QR code: the
  reconnect link's TLS key and the host's reconnect Bonjour name are both
  derived from the meeting key, which only the two participants hold. Each
  side opens every reconnect with a signed status (what it already holds),
  and the other resends only the missing pieces, with sequence numbers that
  keep rising across links and relaunches.

### Threat notes

- Someone who photographs the code can race to join; the host sees a name
  and fingerprint they don't expect and declines. The code is spent only on
  approval.
- A participant can always keep what they received (screenshots, copies);
  consent is the control, not cryptography.
- Not hidden: that two phones talked, when, and roughly how much
  (ciphertext sizes), from anyone watching the local network.
- No long-term trust between people is kept yet: every meeting is a fresh
  approval. Planned: people approved before are remembered on this device
  only (matched on their identity key, shown as "met before", with a
  warning when a known name brings a new key, and a way to forget them),
  but each meeting still needs the host's approval and the guest's
  consent. There is no tier that admits anyone without approval.
- The transcript received is stored and sent to the receiver's own Mac like
  their own recordings: in plaintext at rest under iOS Data Protection, as
  for every meeting today.
- Stored pairing material (stage 2) is the meeting key, the other person's
  card and name, and counters; no transcript. Someone who can read it (an
  unlocked, compromised phone) could reconnect as that phone within the 24
  hours, but only to the other participant, and it can't read more than
  that phone already holds. It is kept in the keychain only on this device
  (`AfterFirstUnlockThisDeviceOnly`, never synced to iCloud Keychain or
  restored to another device), and wiped when the swap is done, when either
  person stops sharing or taps Stop waiting (a signed leave, sent if the
  phones are linked at that moment), when the meeting is deleted or
  shredded on that phone, when the switch is turned off, or after 24 hours.
  A keychain item survives deleting the app; the 24-hour limit bounds that.
- If one person stops sharing while the phones are apart, the other phone
  only learns it when they meet again; until then (at most 24 hours) it keeps
  waiting, and its host keeps listening while Agenda is open.
- While a swap waits, the host's phone advertises a Bonjour name on the
  local network. The name is random-looking and fixed for that meeting, so
  someone on the same network could see that the same phone is waiting
  over time; it doesn't reveal who or which meeting.
