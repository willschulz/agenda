# Shared meetings stage 3: three or more people, and Macs (design)

Status: **steps 1 to 5 built (iPhones, up to six people); steps 5b to 10
are design.** Agenda todo 2765 (more than two people) and Agenda todo 2763
(Mac recordings in shared meetings). What is built is described in
`SHARED_MEETINGS.md` (stages 0 to 3) and `docs/features/shared_meetings.md`;
"As built" below lists where it differs from this design.

Why a separate file: `SHARED_MEETINGS.md` describes formats that ship and
that agents must not break. Mixing a proposal into it would make it hard to
tell what exists from what is planned. When stage 3 is built, its formats
move into `SHARED_MEETINGS.md` as "Stage 3" (and the feature page gets the
plain-words part), and this file is deleted.

The maintainer's answers to questions T1 to T6 (December 2026) are
folded in below and listed under "Decisions" at the end. Two differ from
the first draft: a late joiner gets the whole meeting by default **[T2]**,
and the invitation code may also travel by AirDrop **[T5]**.

## As built: steps 1 to 5 (Agenda todo 2765)

Steps 1–5 of the plan (section N) are built: D1 and D2 on the iPhone, the
stage 3 core, and the N-person iPhone UI with its Learn Agenda chapter.
The formats as built are in `SHARED_MEETINGS.md` ("Stage 3"). Where the
build differs from this design:

- **Step 4 (coordinator refactor) replaced.** Instead of moving the
  two-person controller into a `SharedMeetingCoordinator`, the protocol is
  two platform-neutral state machines in core, `SharedMeetingHub` and
  `SharedMeetingMember`, which the Mac can drive as it is (step 7). The
  iPhone controller keeps only links, files and screen state.
- **Step 5b (AirDrop codes) not built.** The invite carries the arrival
  (`a`) and the roster records it, so 5b adds only the share sheet, the
  file type and "joined by AirDrop" on the approval.
- **Invite field `a`, not `h`,** for how a code is delivered: `h` was
  already the host card.
- **No reseal on rekey.** Members accept chunks under any epoch they hold
  a key for, from anyone on the current roster.
- **Stage 2 records are dropped, not finished,** at the update (section M
  said "finish under the stage 2 code or expire"): stage 2 code is gone,
  and a pairing-1 record fails to decode and is deleted. Both people are
  on Labs builds, so a swap still waiting at the update is lost; their own
  recordings stay.
- **Sensitivity to the Mac (step 8), the minimal part built:** copies and
  the own recording carry `sharedSensitivity`, and filing marks the Mac
  meeting sensitive. Locking the mark and the live-session record are
  still step 8.
- **D3 (step 6) not built,** as planned.

## In plain words

### What changes for people

Today two people can share a meeting from their iPhones. Stage 3 lets
**up to six people** do it (three is what we will test hardest), and lets
**a Mac** take part, either alongside phones or instead of them.

How it would work with three people, Avery, Blake and Casey:

1. Avery starts recording (on an iPhone or a Mac), taps **Invite people in
   the room**, and picks whether the meeting is **Sensitive** before
   showing the code. That choice is part of the invitation.
2. Blake scans the code. Blake's screen shows who is hosting, who is
   already in, whether the meeting is sensitive, and what will be shared,
   and asks Blake to agree. Avery checks Blake's short code and lets Blake
   in. Casey does the same with the same code (it stays usable while Avery
   keeps it on screen, at most 15 minutes, and every person still needs
   Avery's approval). Avery can also send the code by AirDrop to someone
   whose device can't scan it; that person still has to be approved, and
   Avery's screen shows how each person arrived (camera or AirDrop)
   **[T5]**.
3. Everyone's screen shows the list of people in the meeting. When someone
   new is let in, everyone already in sees "Casey joined", and anyone can
   stop sharing before the swap if they object **[T1]**.
4. Everyone records and stops as usual. When each device has transcribed,
   the transcripts travel through Avery's device to everyone else. Each
   person ends up with everyone's transcript, filed as more recordings of
   their own meeting, named after the person who made them ("Blake's
   recording"), never after the device.
5. Someone who joins late is caught up: by default they receive the
   whole meeting's transcripts, including what was said before they
   arrived. When letting a late joiner in, Avery can choose instead to
   share with them only the part from when they joined **[T2]**. Everyone
   already in agreed to this when they joined: their consent screen says
   that people the host lets in later may receive the whole meeting.
6. Someone who stops sharing early gets nothing further: only what had
   already reached them. Avery can also remove a person at any time; the
   meeting key changes, nothing further reaches them, and copies not yet
   delivered to them are dropped. Transcripts already delivered can't be
   called back, and the app says so.

If people drift apart before the swap finishes, it finishes later the same
way it does for two people today: open Agenda near the host within 24
hours. The host's device is the meeting point, so the swap can't finish
without it **[T3]**. A good host is the device most likely to stay put, for
example a Mac on the table.

What stays the same:

- **Only transcripts travel, never audio.** Nothing from anyone's board
  (projects, todos, notes, the meeting title) is shared.
- **Local network only.** No server in the middle and no iCloud between
  people. Each person's own iCloud still carries their own meetings
  between their own phone and Mac, as today.
- **A voice profile is needed to host or join** (decided), so each person's
  own voice can be named in what they send.
- **Every meeting needs approval and consent**, even with people you've met
  before. Agenda remembers people you've approved ("Blake, met before") and
  warns if someone using a familiar name shows a different code. You can
  forget a person at any time (decided).
- **Sensitivity is set in the invitation**, shown on every consent screen,
  and applies to every person's copy. Anyone can make it stricter when they
  join; nobody can make it less strict (decided).

### Macs

A Mac can host or join, with its own microphone:

- **Hosting on a Mac:** the code appears large in the recording window;
  phones scan it.
- **Joining from a Mac:** the Mac reads the host's code with its camera (a
  MacBook's built-in camera, or an iPhone used as the Mac's camera), or
  receives it by AirDrop from the host **[T5]**.
- The consent screen, the list of people and the "shared" banner look the
  same on the Mac as on the phone.
- If you record on both your phone and your Mac, only one of them joins the
  shared meeting. The other recording still combines into your own copy, as
  it does today, but it isn't sent to anyone.
- A Mac taking part files everyone's transcripts directly into its own
  board and combines them there. A phone taking part sends them to its
  owner's Mac through that person's own iCloud, as today.

### What this protects, and what it doesn't

The same as for two people, plus:

- You only ever send your transcript to the people on the list your screen
  shows. Someone the host doesn't list for everyone can't receive your
  transcript through Agenda.
- Nobody, not even the host relaying it, can change what you sent or pass
  it off as someone else's; and a copy meant for Blake can't be delivered
  to Casey as if it were Casey's.
- Someone who stops sharing, or whom the host removes, gets nothing
  further, and whatever of theirs hadn't been delivered yet is dropped.
- A code sent by AirDrop to the wrong person only lets that person ask to
  join: the host still sees their name and code and has to let them in.

It can't take back what was already delivered. If the host removes
someone after they received transcripts, they keep those.

It does not protect against a participant keeping what they received. With
three people that is two people who could keep your words, not one. And
because late joiners are caught up by default, you're trusting the host to
let in only people you'd be happy to hear the whole meeting. The
host sees everything that passes through it, but the host is a participant
who would receive all of it anyway. Only share with people you'd trust with
the transcript.

## Technical appendix

### A. Starting point (stages 0 to 2, as built)

- Per-device identity (Ed25519 signing + X25519 agreement), `AGID1` cards,
  80-bit fingerprints compared by eye; Data Protection keychain, this
  device only.
- `AGJN1` QR: host card, one-time nonce, 32-byte link secret, Bonjour name,
  15 min expiry. Link: TLS 1.2 ECDHE-PSK (ChaCha20-Poly1305) over
  Network.framework, peer-to-peer allowed; PSK from the link secret.
- Host-listens, guest-dials. `hello` (card, join proof, signed consent) →
  host review/approve → `welcome` (host consent + `AGKE1` HPKE envelope of
  the epoch key).
- `AGTX1` chunks: ChaCha20-Poly1305 under HKDF(epoch key, sender id),
  signed by the sender, per-sender `seq`, `transfer` id, ≤ 64 pieces.
- Stage 2: one keychain pairing record per meeting (meeting key, one peer
  card, counters, 24 h); reconnect PSK and Bonjour name derived from the
  meeting key; signed `resume` status; idempotent resend of missing pieces.
- What assumes two: `SharedMeetingGuest` only opens chunks from the QR's
  host; the pairing has one `peer`; `nonceUsed` admits one person; the
  iOS controller holds one `host`/`guest`/`connection`/`swap`; `leave`
  always rotates the epoch; `SharedMeetingHost.enroll` (admit without
  spending the code) already exists for a second guest.

### B. Topology: host hub with store-and-forward

Options considered:

| | Host hub (recommended) | Full mesh |
|---|---|---|
| Links | N−1, all to the host | N(N−1)/2 |
| Discovery | guests dial the host's name, as today | every member listens and dials; needs a rule for who dials whom |
| Reconnect | each guest ↔ host, the stage 2 code generalised | per pair, each with its own state |
| Host leaves early | others can't finish until it returns **[T3]** | others can finish among themselves |
| Trust | host can withhold, can't forge or misdeliver (signatures, recipient binding) | no relay |
| Code size | ~1 PR on top of stage 2 | ~2–3 PRs, more failure modes |

The hub keeps the existing roles, one listener, and one key authority (the
host already makes and rotates epoch keys). Its weakness, that the host
must be present, matches how in-room meetings work and is cheap to fix
later: every member holds the meeting key, so a later stage can let any
member open a resume link to any other ("finish without the host") without
changing the formats below.

### C. Joining

- **Invite `AGJN2`.** As `AGJN1` plus `c` capacity (2…6, default 6), `v`
  sensitivity (`normal` | `sensitive`), `h` how it is delivered (`qr` |
  `airdrop`), and terms `transcripts-only-v2`.
  The nonce admits up to `c − 1` people while the host keeps the code on
  screen (≤ 15 min); each joiner id is admitted at most once and each
  hello is single-use (join proof binds meeting id, nonce, joiner id, as
  today). The host can show a fresh code (new nonce and link secret) at any
  time; closing the code screen spends it. Size grows by a few characters;
  the QR version is unchanged.
- **AirDrop [T5].** "Send by AirDrop" makes a separate code (own nonce and
  link secret, `h = airdrop`, capacity one joiner, same 15 min expiry) and
  hands it to the share sheet as a small `.agendainvite` file. Because the
  host made that code for AirDrop, the host knows which way each joiner
  arrived from the nonce its hello proves, without trusting the joiner's
  word; the approval sheet shows "arrived by AirDrop" or "scanned the
  code". A mis-sent code only lets the wrong person ask; the host still
  approves by name and fingerprint.
- **Consent v2** (purpose `consent`, new terms string): adds `sensitivity`
  to the signed fields. A guest may consent with a stricter value than the
  invite; the host must accept it and raise the meeting (see F). The
  `transcripts-only-v2` terms cover the stage 3 rules: the transcript goes
  to everyone on the roster, including people the host admits later, who
  may receive the whole meeting (G).
- **Approval** stays with the host alone, per person **[T1]**: name,
  fingerprint, how they arrived, and the D3 marker ("met before" / "new" /
  "different code from the Blake you met before"). Admitting someone after
  the meeting started offers **Share the whole meeting** (default) or
  **Only from now** **[T2]**; the choice is the member's `from` (below).
  Everyone else sees "Casey joined" and can stop sharing.
- **Roster** (new, purpose `roster`): signed by the host over meeting id,
  roster version (UInt32, rising), epoch, sensitivity, and for each member
  its card, its own signed consent, how it arrived, and its `from`
  (Unix ms, or absent for the whole meeting) (G). Sent in `welcome` and to every linked member on every change.
  A member checks every consent's self-signature and card, that the host
  signed the roster, that versions only rise, and that sensitivity never
  drops. Guests can't compare fingerprints with each other: they rely on
  the host's approval, and the UI says so ("approved by Avery"), with D3
  markers computed locally against each card.
- **Epochs:** the host rotates on every admission and on every early leave
  or removal, and sends `rekey` to everyone still in. Admissions happen
  while recording, before anything is sealed, so this costs nothing and
  means a later joiner never holds a key used before they arrived. A
  finished member leaving (H) does not rotate: nothing new is sealed that
  they don't already hold.

### D. What is sent: recipient-bound transcripts `AGTX2`

- The sender seals **one copy per recipient** (N−1 copies, each a few
  hundred KB at most), trimmed to that recipient's `from` when the host
  chose "Only from now" **[T2]**, otherwise whole.
- Key: HKDF-SHA256(epoch key, salt `agenda-transcript-chunk-v2`, info
  `lp(sender id) ‖ lp(recipient id)`). AAD and signature add `recipient`
  to the `AGTX1` fields. `open` adds a check after `sender is admitted`:
  `recipient == me` (`wrongRecipient`), and the sender must be on the
  current roster.
- The host relays chunks whose recipient isn't itself, unchanged. It can't
  re-sign them, so it can't alter or misattribute them, and a recipient
  refuses a copy addressed to someone else.
- Per-recipient keys derived from the shared epoch key don't stop another
  member reading a copy they somehow obtain; they stop misdelivery. Real
  per-pair secrecy (X25519 between sender and recipient) would only guard
  against members who already hold, and could leak, the plaintext, so it
  isn't worth the extra state. Recorded here so the choice is deliberate.
- `SharedTranscript` gains `sensitivity` and the trimmed `startedAt` /
  `durationSeconds`; format `agenda-shared-transcript-2`. Still no audio,
  title, project, notes, attendees or bookmarks; the pinned-keys test
  extends.
- **Sender naming (D1):** the sender's voice is the speaker its voice
  profile matched; the 3 dB loudness fallback is removed for shared
  meetings. If nothing matched, no speaker is marked as the sender and the
  sender sees "Your voice wasn't recognised; others will see you as
  Speaker N".

### E. Receiving and combining N transcripts

- Each received transcript is filed once, as today (`shared-<session>-<sender
  id>`), with `recordedOn: "shared"` and the sender's name as label (D2:
  device-neutral; the protocol carries no device type). If the receiver
  remembers that identity (D3) under a local name, the local name wins.
  Two members with the same name get the first four characters of their
  fingerprint appended on the receiver's side.
- It stays tied to the receiver's own meeting (same session), so later
  title or project edits follow (D2).
- The Mac's combiner already takes any number of recordings of one session
  and recombines when a recording is added (`MeetingCombineQueue`), so N
  transcripts need no new combining logic. Each sender's voice arrives
  named (`labelSource = "participant"`); other voices arrive as "Speaker
  N" and are matched across recordings by the combiner's existing
  alignment. Test: three synthetic voices, three recordings, all three
  named in each Mac's combined transcript.
- Ordering and dedup: per-sender `seq` rising across links and relaunches
  (unchanged), `transfer` id per sealing, recipient's holdings tracked per
  sender. Relayed chunks keep the sender's `seq`, so the host can't replay
  or reorder them undetected.

### F. Sensitivity in the invitation (decided; stage 3)

- Chosen by the host before showing the code; in the invite (`v`), in every
  consent (signed), in the roster, and in every `SharedTranscript`.
- Strictest wins: a guest may consent with `sensitive` on a `normal`
  invite; the host must then raise the roster's sensitivity (a new roster
  version) before admitting them, or decline. It never goes down.
- Every copy is marked: the iPhone records the mark in the meeting's
  metadata so its owner's Mac sets the Sensitive mark on both the own
  recording and the received ones; a Mac participant marks them directly.
  On a shared meeting the mark can't be removed in the Mac UI. A second
  own device recording privately in the same session learns it through the
  own-devices live-session record (`MeetingLiveSession` gains `shared` and
  `sensitivity`; own iCloud, metadata only).
- Enforcement is what Agenda already does for sensitive meetings
  (instructions to the reviewing agent, no share links); it can't stop a
  participant ignoring it, and the consent screen says so.

### G. Who gets which part [T2]

- **Default: the whole meeting.** Catching up a late joiner is a feature:
  a member admitted after recording started still receives every other
  member's whole transcript. Everyone's consent (v2 terms) says that
  people the host admits later may receive the whole meeting, so this is
  covered by what each sender agreed to.
- **Host option, per admission: only from now.** The host may set the
  joiner's `from` to the admission time (the host's clock, Unix ms). The
  host signs it in the roster, so a joiner can't widen it. A sender trims
  that recipient's copy to words whose start is at or after `from`;
  speakers who say nothing in that part are left out. Device clocks are
  trusted to about a second; no margin is added.
- **Early leavers** get only what they consented to: someone who stops
  sharing or is removed (H) gets nothing sealed or relayed after that,
  whatever their `from`. Copies already delivered stay with them.
- A member whose recording or transcription failed has nothing to send:
  it sends a signed `empty` (purpose `empty`: meeting id, participant id),
  so the others don't wait 24 h for a transcript that will never come.

### H. Leaving, dropping, removing

- `depart` (new purpose, signed: meeting id, participant id, reason
  `done` | `stopped`) replaces stage 2's `leave` in v2 links.
- `done`: the member holds every expected transcript (one per other roster
  member, or that member's `empty` or `stopped`) and the host has taken
  all its outgoing copies. No rotation. The host keeps relaying for the
  rest.
- `stopped` (Stop sharing, Stop waiting, delete, shred, switch off): the
  host removes the member, rotates, publishes a roster without them, and
  drops their undelivered copies from the spool. Others reseal any copies
  still owed under the new epoch (the resume protocol already treats a
  resealed transfer as new).
- A dropped link is not a departure: the member stays on the roster and
  reconnects (I) within 24 h (R1).
- Host: **Remove Casey**, available at any time from the list of people
  (during recording, while waiting, or mid-swap) **[T5]**. It is the same
  as Casey stopping: the host rotates the key, publishes a roster without
  Casey, drops every spooled copy addressed to Casey, and refuses Casey's
  `resume` (`removed`). Its confirmation says plainly that transcripts
  already delivered to Casey can't be recalled. Waiting on a missing
  member is the same control ("Stop waiting for Casey"). **End for
  everyone** sends a host `stopped` to linked members; others learn on
  reconnect or at expiry. Guest: one **Stop waiting** (R2), which departs
  `stopped`, since everything goes through the host.

### I. Reconnect per peer

- Pairing record `agenda-shared-pairing-2` (keychain, this device only,
  24 h, same store and wipe rules): roster (cards, names, `from`, version),
  current epoch and key, role, own counters, per-sender `peerFloor` and
  `received`, per-recipient `delivered`. A few KB for six; still no
  transcript.
- **Host relay spool:** sealed `AGTX2` chunks waiting for another member,
  in the host's meeting folder (`shared-spool/`, file protection complete
  unless open, excluded from backup). Ciphertext only, under keys that
  live in the pairing record; deleted on delivery, `done`, removal,
  expiry, delete or shred. Needed so a guest's copy for Casey survives the
  host relaunching before Casey returns.
- The host listens on the resume names (stage 2 derivation, from the epoch
  key) of every epoch some current member may still hold, and accepts many
  connections; the first message on a link is the signed `resume`, whose
  sender must be on the current roster (else `removed`). A member on an old
  epoch gets `rekey` then the roster. One link per member; a new one
  replaces the old.
- `resume` v2: per sender, `complete` or `transfer` + held piece indices;
  the host answers with what it still needs from that member (copies for
  which recipients) and sends what it holds for them.
- The iPhone keeps resuming only the oldest unfinished meeting after a
  relaunch (R3); the Mac, which stays open, resumes all.

### J. Mac participants (Agenda todo 2763)

- **Shared code.** `AgendaMeetingCore` already builds for macOS 14. The
  platform-neutral state machine now inside the iOS
  `SharedMeetingController` (phases, retries, expiry, swap bookkeeping)
  moves into the core as `SharedMeetingCoordinator`; the iOS and Mac
  controllers become thin UI and storage adapters. This is the first step
  of the Mac work and also what lets the N-person logic be tested once.
- **Recording.** The Mac's own recording (`MeetingRecorderController`) is
  transcribed by the meeting helper as today; the result becomes its
  `SharedTranscript` with the owner's synced voice profile (D1 works on the
  Mac because the profile is already shared between own devices).
- **Host on Mac:** code shown large in the recorder window, roster beside
  it; listener as on iOS.
- **Join on Mac [T5]:** "Join a meeting…" opens a camera view
  (AVCaptureSession + Vision barcode detection; built-in camera or
  Continuity Camera), or the Mac opens an AirDropped `.agendainvite`
  (document type registered by the app). Needs `NSCameraUsageDescription`
  and the hardened runtime entitlement `com.apple.security.device.camera`. The code is about
  450 characters, too long to type, and a short typed code would need a
  PAKE, which Apple's public crypto doesn't offer (a short code as a TLS PSK
  could be guessed offline from one captured handshake), so typing is not
  offered.
- **Network:** `NSLocalNetworkUsageDescription` and `NSBonjourServices`
  (`_agenda-meet._tcp`) in the Mac `Info.plist` (macOS 15 asks for local
  network access, including for unsandboxed apps). Network.framework as on
  iOS; peer-to-peer Wi-Fi works on Macs too.
- **Keychain:** identity, pairing and remembered people in the Data
  Protection keychain (the signed builds carry `keychain-access-groups`).
  Builds without it (ad-hoc, `install-my-build.sh`, `swift test`) get
  `probe() == .noKeychain`: the feature shows as unavailable, never falls
  back to the login keychain. Tests use the memory stores.
- **Filing:** a received transcript goes straight to the Mac's local server
  as a recording of the session (a new local endpoint, mirroring what the
  iPhone's filing does through sync), then the combine queue runs.
- **Consent and banner:** a sheet with the same text as the phone, then a
  banner in the recorder window and the meeting's window; roster and
  per-person status in the meeting window.
- **One device per person.** A person's phone and Mac have different
  identities; only the device that joined takes part. The person's other
  device, if it recorded the same session through the existing own-device
  live sessions, is combined only into their own copy and is never sent.
  The live-session record tells it the meeting is shared and how sensitive.
- **Labels:** sender's name only (D2); nothing in the protocol says Mac or
  iPhone.
- **Settings:** the Mac gets its own `shared_meetings` Labs switch (device
  scope, like the iPhone's); a feature page update covers both.

### K. Remembered people (D3) and per-device identities

- Store: keychain items, service `Agenda remembered people`, account =
  participant id, this device only, holding the existing
  `TrustedParticipantRecord` (card, local name, trustedAt, lastSeen).
  Written when the user approves someone or consents to a host. A
  **Forget** control per person, and **Forget everyone**.
- Matching is by identity key, never by typed name. A known name with an
  unknown key shows "Blake, different code from before: compare codes".
- Because identities are per device, the same person on a new device (say,
  their Mac after their iPhone) looks new **[T4]**. Recommended for now: say
  "new device or someone else? compare codes" rather than a red warning,
  and remember each device separately.

### L. Threat model: what changes with N people and Macs

| Threat | Two people (today) | Stage 3 | UI must show |
|---|---|---|---|
| Impersonating a joiner | host compares fingerprint | same; guests rely on the host's approval of others | each member's name, "approved by <host>", D3 marker, fingerprint on tap |
| Impersonating a regular | none (no memory) | D3: key match, key-change flag | "met before" / "different code" |
| Photo of the code | one race, host declines | code admits up to `c − 1` while shown; each still approved | count admitted; closing the code spends it |
| Code AirDropped to the wrong person | n/a | separate single-joiner code; still needs the host's approval | "arrived by AirDrop" on the approval sheet; Remove at any time |
| Malicious host | reads what it receives | also relays: can withhold or delay, can't forge, alter, misdeliver or hide a member from senders (senders seal only for the roster they see) | per-person swap status, so withholding is visible |
| Malicious guest | keeps what it got | widens its `from`: signed by the host in the roster; replays or redirects chunks: `seq`, recipient binding | — |
| Late joiner hearing earlier talk | n/a | whole meeting by default (a feature); host may choose "only from now" per admission **[T2]** | every consent screen says later joiners may get the whole meeting; the joiner's says which part they get |
| Removed person keeps what they got | n/a | can't be recalled; nothing further sealed or relayed to them | said in the Remove confirmation and the docs |
| People in the room who didn't join | recorded, as with any recording | same | banner on every participating device |
| Someone stops sharing or is removed | other learns at next meeting | host drops their undelivered copies, rotates; others learn on next link | "Casey stopped sharing" / "Casey was removed" |
| Stolen pairing record (≤ 24 h) | reconnect to the one peer | reconnect to the host as that member; also needs that device's identity key to sign `resume` | — |
| Stolen identity key | impersonate that device later | same, and D3 would show it as "met before" | Forget person; a later "reset my identity" option |
| More copies exist | 2 | N, plus the host's spool until delivered | consent screen lists who receives |
| Sensitivity bypass | Mac-only mark | set in the invite, signed, strictest wins, locked on shared copies; advisory to agents | on every consent screen and banner |

Unchanged and still true: no audio type exists; nothing sealed or opened
before consent; ciphertext sizes and timing are visible on the local
network; a participant can always keep what they received.

### M. Wire compatibility

Stage 3 links refuse stage 2 peers (new invite tag, new chunk tag); both
stay in Labs, so everyone needs the same version. The app keeps reading
`AGJN1` only to say "the host has an older Agenda". Stage 2 pairing records
left from before an update finish under the stage 2 code or expire.

### N. Implementation plan

PR-sized steps. "After build 4" means after the iOS build 4 work (Stop
waiting, reconnect polish) has merged, because it edits the same iOS and
swap files.

| # | Step | Depends on | Parallel with |
|---|---|---|---|
| 1 | D1 + D2 on iPhone (voice profile required; name by person, tied to meeting) | build 4 | 2 |
| 2 | Core: `AGJN2`, consent v2 with sensitivity, roster, multi-admit code, epoch on every membership change; unit tests | build 4 (touches core files only) | 1 |
| 3 | Core: `AGTX2` recipient binding, `from` trimming, `empty`, `depart`, removal, hub relay + spool interface, pairing v2, `resume` v2; three-party loopback tests | 2 | 4 |
| 4 | Core: move the iOS controller's state machine into `SharedMeetingCoordinator` (pure refactor, existing tests pass) | build 4 | 3 |
| 5 | iPhone: N-person UI (invite more, roster, per-person status, joined/stopped notices, whole-meeting / only-from-now choice, Remove / End for everyone), sensitivity picker and consent text; three-simulator test | 3, 4 | 6, 7, 8 |
| 5b | AirDrop codes: "Send by AirDrop" on the host, `.agendainvite` opened on iPhone and Mac, "arrived by" on the approval sheet | 5 | 6, 7, 8 |
| 6 | D3 remembered people: store, markers, forget controls (iPhone first, Mac in 7) | 2 | 5, 7 |
| 7 | Mac: entitlements and plist (camera, local network), keychain probe, filing endpoint, controller on the coordinator, host / join / consent / banner UI, Labs switch | 3, 4 | 5, 6 |
| 8 | Sensitivity carried to the Mac and locked on shared copies; live-session `shared` / `sensitivity` | 2 | 5, 7 |
| 9 | Docs: stage 3 into `SHARED_MEETINGS.md` and the feature page (plain + appendix, threat notes, remove "no long-term trust"); delete this file | 5, 7 | — |
| 10 | Real devices: TestFlight build and a Mac build; test plan below | 5–8 | — |

A first usable three-person version for in-room use is steps 1–5 (iPhones
only). Macs (6–8) can follow a week later without blocking it.

**Tests**

- Unit (core): roster signature and monotonic version; sensitivity only
  rises; multi-admit code admits each joiner once and at most `c − 1`;
  `wrongRecipient`; relayed chunk unchanged verifies; host can't forge a
  member (consent self-signature); `from` trimming and whole-meeting default; removal drops spool and refuses `resume`; `done` doesn't rotate,
  `stopped` does and drops spool copies; resealing after rekey; replay
  across relaunch with three senders; six-party run; format keys pinned.
- Loopback (macOS `swift test`, through the wiretap): host + two guests;
  cut one guest mid-transfer and resume; early `stopped` while another is
  mid-transfer; late joiner gets a trimmed copy; wiretap sees no plaintext.
- Three iOS simulators (Debug, memory stores): synthetic three-voice
  meeting (extend `make_rapid_dialogue.py` to three voices) with real
  on-device transcription; each sim's combined result names all three.
  Booted simulators share the Mac's loopback, so give each app its own
  local ports where the app opens any.
- Mac: unit tests with memory stores; one simulator + one Mac app
  (Development-signed) sharing a meeting; Mac as host for two simulators.
- Real devices: three iPhones in a room (same Wi-Fi, then Wi-Fi off for
  peer-to-peer); one walks out mid-swap and returns; one relaunches; one
  joins late (whole meeting by default; "only from now" trims); the host
  removes one; one stops sharing; sensitive invite reaches
  all three Macs as Sensitive. Then two iPhones and a MacBook (camera
  join), then a Mac host.

### Decisions (maintainer, December 2026)

- **T1. Who lets a new person in:** the host alone. Everyone already in
  sees "Casey joined" and can stop sharing.
- **T2. What a late joiner gets:** catching up is a feature. By default a
  late joiner receives the whole meeting's transcripts; the host gets a
  per-admission option to share only the part from when the person joined.
  Someone who stops sharing early, or is removed, gets nothing further (only
  what they consented to and had already received).
- **T3. Host leaves before the swap finishes:** the others wait for the
  host's device. Finishing without the host is a later stage; the formats
  allow it.
- **T4. A known person on a new device:** remember each device separately,
  with the soft "new device or someone else? compare codes" prompt.
- **T5. Getting the code to a device:** the camera, and AirDrop as well.
  The undo path: the host's per-person approval stays, so a mis-sent code
  only lets someone ask; the host can remove a participant at any time
  (the key changes, nothing further reaches them, their undelivered copies
  are dropped); the approval sheet shows how each person arrived. The UI
  and docs say plainly that transcripts already delivered can't be
  recalled.
- **T6. Small defaults:** accepted as listed (up to six people, three tested
  hardest; one code can admit several, each approved; one device per
  person; unrecognised voice shows as "Speaker N" and the sender is told;
  a guest can make the meeting stricter, never less strict; every
  membership change starts a new key; iPhones first, Macs after).
