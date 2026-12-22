# Shared meetings

## What it does

When people who use Agenda on their iPhones meet in person, up to six of
them can record the same meeting, each on their own phone. Afterwards
everyone gets everyone's transcript. Each phone hears its own owner
loudest, so together they make a better transcript than any one phone, and
each person's Mac combines them with everyone named.

Only transcripts travel: the words, when they were said, and how loud the
room was (so the recordings can be lined up). **Audio never leaves anyone's
phone.** Nothing from your board (projects, todos, notes, the meeting's
title or project) is shared. Each person keeps their own copy and files it
to their own Mac, and each person's agent only ever works on their own
board.

How to use it:

Everyone needs a voice profile first (**Meetings › Settings › Your voice**,
about 30 seconds, kept on the phone). Each phone names its owner in the
transcript it sends by matching their voice; without a profile, words could
end up under the wrong name in everyone's transcripts. If your voice isn't
recognised in a recording, the others see you as a numbered speaker
("Speaker 2"), and your phone tells you so.

1. One person, the host, starts recording as usual, then taps **Invite
   people in the room**, types the name the others will see, and taps
   **Show the join code**. They can also mark the meeting **Sensitive**
   first (see below).
2. Each other person opens **Meetings › Join someone's meeting…** and scans
   the code. Their phone explains what will be shared and asks them to
   agree. Agreeing starts their recording.
3. The host sees "Blake wants to join" with a short code, checks that
   Blake's phone shows the same code under **Your code**, and taps **Share
   the whole meeting** or **Only from now**. Someone who arrives late gets
   the whole meeting by default, including what was said before they
   came; **Only from now** gives them only what's said from then on.
   One code lets in each person once, for 15 minutes, up to six people in
   all. **Invite someone else** shows a new code.
4. Everyone sees a banner for as long as the meeting is shared, and a note
   when someone joins or stops ("Casey joined"). Record and stop as usual.
   As each phone finishes transcribing, its transcript goes to everyone,
   and each person files the others' as more recordings of the same
   meeting, named after the person ("Avery's recording"), never after
   their device. They stay part of your meeting: changing the meeting's
   title or project on your phone changes them too.

The host's phone is the meeting's hub: everyone else's phone talks only to
it, and it passes each person's transcript on to the others, sealed so the
host's phone can't read anyone else's copy (the host gets their own copy
from each person, like everyone else).

You don't have to stay together until the end. If a phone loses the host's
(someone walks out, a phone locks, Agenda is closed, or someone takes much
longer to transcribe), its banner says to **open Agenda near** the host to
finish. The next time that phone and the host's have Agenda open near each
other, on the same Wi-Fi or close enough to reach each other directly,
they find each other on their own and send only what's still missing. The
others don't have to be there. There is no sending over the internet.

Each phone waits for at most 24 hours. After that, or as soon as it has
everything, it forgets how to reach the others. To give up sooner, a guest
opens the meeting and taps **Stop waiting** (or **Stop sharing** from the
banner); their own recording and transcript stay. Deleting the meeting on
your phone, or turning the switch off, also stops it for good.

The host can, at any time:

- **Remove** someone (in the list of people). They get nothing further,
  and copies on their way to them are dropped. Anything that already
  reached their phone can't be taken back.
- **End for everyone**. Nobody gets anything further; transcripts already
  shared stay with the people who got them.

**Sensitive meetings.** The host can mark a meeting Sensitive before
showing the code, and someone joining can ask for it too (if the host lets
them in, it becomes Sensitive for everyone). It never goes back. Every
copy is marked, and each person's Mac marks the meeting sensitive when it's
filed, which keeps its review on their own board. It's an agreement, not a
lock: it can't stop someone ignoring it, and the consent screen says so.
With the iPhone's **Sensitive meetings** Labs switch, it's the same mark as
marking a meeting sensitive on the phone: a meeting you marked is shared as
Sensitive, and joining with your meeting marked asks for it
(docs/features/sensitive_meetings.md).

Things to know before you share:

- Whoever you share with can keep what you share, and that includes
  anyone the host lets in later, who gets the whole meeting unless the
  host picks **Only from now**. Only share meetings with people you'd
  trust with the transcript, and a host you trust to let the right people
  in.
- Anyone who sees the code could try to join, which is why the host
  approves each person by name and code. Everyone sees who is in the
  meeting.
- Reconnecting later doesn't use the code at all, so a photo of it is no
  help to anyone afterwards.
- Every meeting is approved afresh. Agenda doesn't yet remember people
  you've shared with before.

## Planned

These changes are decided but not built yet. Until they ship, the app
works as described above.

- **"Met before."** When someone you've approved in an earlier meeting
  joins again, their request will say so (for example "Avery, met
  before"), matched on their phone's identity, not the name they typed. If
  a known name arrives with a different identity, Agenda will warn you.
  You still approve every meeting, the person joining still sees what will
  be shared and agrees, and you'll be able to forget a person.
- **Macs.** Sharing a recording made on a Mac, alongside or instead of an
  iPhone's. Today it's iPhones.
- **AirDrop.** Sending the join code by AirDrop to someone across the
  table, as well as showing it, with "joined by AirDrop" on the approval.
- **Locked mark on the Mac.** Today a Sensitive shared meeting is marked
  sensitive on each Mac when it's filed; the mark will also be locked there
  so it can't be removed by mistake.

## How to turn it on

On your iPhone: **Meetings › Settings (gear) › Labs › Shared meetings**.
Each iPhone chooses for itself; everyone taking part needs it on. **Show
me** under the switch plays its Learn Agenda chapter.

## Turning it off

Switch it off in the same place. Meetings work exactly as before, and the
join buttons and the chapter disappear. Turning it off during a shared
meeting stops the sharing (a host ends it for everyone), and the phone
forgets anything still waiting; recordings already shared stay where they
are.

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
  no consent file, relay folder or sensitive mark, and a stored pairing is
  neither resumed nor touched. The chapter map hides the chapter
  (`testOfferDismissedAndChapterMap`).
- **Tutorial:** `ios:shared-meetings`. A Labs chapter
  (`"labs": "agenda.labs.sharedMeetings"` in
  `ios/Sources/Tutorial/tutorial-chapters.json`), offered only while the
  switch is on; **Show me** under the switch starts it. It points at
  Meetings, Record and Join someone's meeting… and explains hosting,
  joining and what happens afterwards; the real flow needs several phones,
  so the invite, consent and approval screens explain each step as it
  happens. Played by `testSharedMeetingsChapter` in
  `ios/UITests/TutorialWalkthroughUITests.swift`.
- **Files:** `apple/AgendaMeetingCore/Sources/AgendaMeetingCore/`
  `SharedMeetingInvite.swift` (QR code), `SharedMeetingSession.swift`
  (consent, signed roster, messages, sealing), `SharedMeetingHub.swift`
  (the host's state machine: admitting, relaying, removing),
  `SharedMeetingMember.swift` (a guest's), `SharedTranscript.swift` (what is
  shared, sealed chunks, trimming), `SharedMeetingPairing.swift` (pairing
  records, the relay spool), `SharedMeetingLink.swift` (local network);
  `ios/Sources/Meetings/` `SharedMeetingController.swift`,
  `SharedMeetingViews.swift`, small hooks in `MeetingLibrary.swift`,
  `MeetingsHomeView.swift`, `MeetingDetailView.swift`,
  `MeetingSettingsView.swift`; `ios/Info.plist` (local network, Bonjour
  service `_agenda-meet._tcp`, camera usage strings; no new entitlement);
  on the Mac, `meetings.shared_sensitive` and two calls in `main.py`
  (filing marks a Sensitive shared meeting sensitive; nothing unmarks it).
- **Data it stores:** per participant identity in the Data Protection
  keychain (from stage 0, this device only); `shared-consent.json`
  (everyone's signed consent, rewritten as people join) in the meeting's
  folder; each transcript received as a new meeting (`recordedOn:
  "shared"`, `sharedBy`, same `sessionID`, `sharedSensitivity:
  "sensitive"` when marked; the own recording gets that mark too); while
  the meeting is unfinished, a pairing record in the Data Protection
  keychain (service `Agenda shared meeting pairing`, account = meeting id,
  this device only, at most 24 hours), and on the host the sealed copies
  it still has to pass on, in `shared-relay/` in the meeting's folder.
  Turning the switch off deletes the pairing records and nothing else;
  finishing, removal or ending empties the relay folder, and deleting the
  meeting removes it.
- **Formats and protocol:** see
  `apple/AgendaMeetingCore/SHARED_MEETINGS.md` ("Stage 3"). Stage 1 and 2
  phones can't take part (new code, chunk and pairing formats); an older
  code says so ("from an older Agenda").

### Trust model (summary)

- The QR code (`AGJN2`) carries the host's signed identity card, a one-time
  nonce, a 32-byte link secret, the Bonjour name, the meeting's
  sensitivity and how it's delivered. Scanning it is how a guest
  authenticates the host. The host authenticates each guest by approving
  their name and 80-bit fingerprint, compared by eye. Guests trust the
  host's approval of everyone else: everyone's signed consent is in the
  roster the host signs, and every phone shows who is in.
- Links are TLS 1.2 ECDHE-PSK (ChaCha20-Poly1305) with a key derived from
  the code (joining) or from the meeting key (reconnecting), so only
  someone who scanned the code, or holds the meeting key, can connect, and
  each link has forward secrecy.
- Inside, every transcript is sealed once per recipient (ChaCha20-Poly1305,
  `AGTX2`) under a key derived from the meeting key, the sender and the
  recipient, and signed by the sender. The host relays guests' copies
  unchanged and can't open copies addressed to others; a copy can't be
  re-addressed, altered or replayed.
- The meeting key changes (a new epoch) every time someone is let in or
  leaves: a late joiner never gets an earlier key, and someone who left or
  was removed never gets a later one. Copies made before a change still
  open for those who hold that key.
- Nothing is sealed or opened before the person's signed consent is on the
  host-signed roster. Leaving and removal are signed.

### Threat notes

- Someone who photographs the code can race to join; the host sees a name
  and fingerprint they don't expect and declines. Each person can use a
  code once.
- A host who approves the wrong person (or is careless) shares everyone's
  transcripts with them: guests rely on the host's approval. Everyone sees
  who is in, and the host can remove anyone, but what already reached a
  phone can't be recalled.
- A participant can always keep what they received (screenshots, copies);
  consent is the control, not cryptography. Sensitive is likewise an
  agreement each Agenda honours, not enforcement.
- Not hidden: that phones talked to the host's, when, and roughly how much
  (ciphertext sizes), from anyone watching the local network.
- No long-term trust between people is kept yet: every meeting is a fresh
  approval. Planned: people approved before are remembered on this device
  only (matched on their identity key, shown as "met before", with a
  warning when a known name brings a new key, and a way to forget them),
  but each meeting still needs the host's approval and the guest's
  consent. There is no tier that admits anyone without approval.
- Transcripts received are stored and sent to the receiver's own Mac like
  their own recordings: in plaintext at rest under iOS Data Protection, as
  for every meeting today. The host's relay folder holds only sealed copies
  it can't open.
- Stored pairing material is the meeting keys, the roster and counters; no
  transcript. Someone who can read it (an unlocked, compromised phone) could
  reconnect as that phone within the 24 hours, but only to the host, and
  can't read more than that phone already holds. It is kept in the
  keychain only on this device (`AfterFirstUnlockThisDeviceOnly`, never
  synced or restored to another device), and wiped when the phone has
  everything, when the person stops sharing or is removed, when the host
  ends the meeting (for guests linked then), when the meeting is deleted or
  shredded on that phone, when the switch is turned off, or after 24 hours.
  A keychain item survives deleting the app; the 24-hour limit bounds that.
- Someone who stops sharing or is removed while apart from the host learns
  it only when they meet again; until then (at most 24 hours) their phone
  keeps waiting.
- While a meeting is unfinished, the host's phone advertises a Bonjour name
  for each key a guest may still hold. The names are random-looking and
  fixed per key, so someone on the same network could see that the same
  phone is waiting over time; they don't reveal who or which meeting.
