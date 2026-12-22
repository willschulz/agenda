# Shared meetings: identities and meeting keys

Status: stage 2. Two people in the same room can share a meeting from
their iPhones (always available since it left Labs; see
`docs/shared_meetings.md`), and finish swapping transcripts later
if the phones lose each other. Identities and key envelopes below are the
stage 0 groundwork; "Stage 1" describes the QR code, the local link and the
sealed transcripts; "Stage 2" at the end describes swapping later. Nothing changes how a meeting that
isn't shared is recorded, synced or shredded.

## In plain words

The plan is for several people in the same meeting to pool their
recordings: each phone or Mac transcribes what it heard, and they share the
transcripts (never the audio) so everyone gets a better combined transcript
and summary.

To do that safely, three things are needed, and this part of the code
provides them:

1. **Each installed Agenda has its own identity.** Think of it as a
   personal seal. It is made once on each device, stays on that device
   (it isn't copied to iCloud or to your other devices), and is used to sign
   things so others can tell they came from you.
2. **People check each other once, by eye.** When two people connect (for
   example by scanning a QR code), each screen shows a short code like
   `3f9a 0c12 77be 41d0 9e05`. If both screens show the same code for the
   same person, you're connected to who you think you are. (Planned:
   after that, your Agenda remembers them, though you still approve each
   meeting. Today every meeting is checked afresh.)
3. **Each meeting gets its own secret key.** The person hosting the meeting
   makes a fresh key and sends it to each participant in a sealed envelope
   only that participant can open, signed so they know it came from the
   host. Everything shared in that meeting is locked with that key. If
   someone leaves, the host can switch to a new key ("a new epoch") that the
   leaver never gets. Because the key is per meeting, destroying it later
   makes every locked copy unreadable at once (the same idea as Agenda's
   meeting shredding).

### What this protects

- Someone who copies the shared files, intercepts the network traffic, or
  reads an iCloud or backup copy can't read a meeting without its key.
- Someone pretending to be the host can't hand you a key of their own, and
  someone can't take an envelope meant for one person and use it for
  another, another meeting, or a later round of the same meeting.

### What it doesn't protect

- **Anyone in the meeting can keep what they saw.** A participant can
  always copy the text, take a screenshot, or keep notes before the meeting
  is shredded. Shredding removes Agenda's copies, not people's memories or
  their own copies. Only share a meeting with people you'd trust with it.
- A participant's device that is unlocked and compromised can read
  whatever that participant can read.
- Comparing the short code is what makes a connection trustworthy. If
  nobody compares it, a stranger could slip in between two people.
- Who was in which meeting, and when, isn't hidden from the participants.

## Appendix for agents: formats and invariants

Code: `Sources/AgendaMeetingCore/MeetingIdentity.swift`,
`Sources/AgendaMeetingCore/MeetingKeyEnvelope.swift`; tests in
`Tests/AgendaMeetingCoreTests/MeetingIdentityTests.swift`. CryptoKit only.
The design follows a common pattern (Ed25519 device identity, signed
canonical bytes, trusted-peer records).

### Identity (`MeetingIdentity`)

- Two independent keys: Ed25519 signing key, X25519 agreement key (never
  derived from each other).
- Storage form (`rawRepresentation`): `0x01 ‖ ed25519 private (32) ‖ x25519
  private (32)`, 65 bytes. Other version bytes are refused.
- `id`: base64url (no padding) of the first 16 bytes of SHA-256(signing
  public key). Machine use only.
- `fingerprint`: first 10 bytes of SHA-256(`agenda-fingerprint-v1` ‖
  signing public ‖ agreement public), lowercase hex in five groups of four
  separated by spaces (80 bits). Pinned by a test vector; changing it
  changes every user's fingerprint, so don't, except with a new version
  string.
- Storage: `ParticipantIdentityStore`. `MemoryParticipantIdentityStore` for
  tests. `KeychainParticipantIdentityStore`: Data Protection keychain,
  generic password, service `Agenda participant identity`, account
  `identity-v1`, `kSecAttrSynchronizable = false`,
  `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, the app's default
  access group unless one is passed. It must stay separate from the
  crypto-shred trial's `KeychainMeetingKeyStore` (service `Agenda meeting
  key`, synchronizable, shared meeting-key group). Ad-hoc builds and
  `swift test` can't use the Data Protection keychain: `probe()` returns
  `noKeychain`; never fall back to the login keychain.

### Signed messages (`MeetingTrust.message`)

Every signature is Ed25519 over: `lp("agenda-meeting-trust-v1") ‖
lp(purpose) ‖ lp(field1) ‖ …`, where `lp(x)` = UInt32 big-endian length ‖
x. Purposes: `card`, `key-envelope`, `join`, `consent`,
`transcript-chunk`, `leave`, `resume`. A signature for one purpose
never verifies for another. Add new purposes rather than reusing one; bump
the context string only for a new layout.

### Participant card (`MeetingParticipantCard`, `AGID1`)

- Fields: signing public (32), agreement public (32), signature (64) by the
  signing key over purpose `card`, fields `[signing public, agreement
  public]`.
- Text form for QR codes: `AGID1.` + base64url(signing ‖ agreement ‖
  signature), 177 characters. JSON (Codable) form also exists.
- Every initializer, including decoding, verifies the signature. A card
  proves self-consistency, not who owns it: trust comes from the human
  fingerprint comparison, after which the app keeps a
  `TrustedParticipantRecord` (card, display name chosen locally,
  trustedAt, lastSeen).

### Join proof

`identity.joinProof(meetingID:sessionNonce:)` signs purpose `join`, fields
`[meeting id, session nonce, joiner id]`. The host puts a fresh random
nonce (≥ 16 bytes) in each QR code and accepts each nonce once; checked by
`MeetingTrust.verifyJoin`.

### Meeting key envelope (`MeetingKeyEnvelope`, `AGKE1`; macOS 14 / iOS 17)

- Wraps one `MeetingKeyGrant` (meeting id, epoch ≥ 1, 32-byte key) to one
  recipient card.
- HPKE (RFC 9180) base mode, ciphersuite `Curve25519_SHA256_ChachaPoly`
  (DHKEM X25519 / HKDF-SHA256 / ChaCha20-Poly1305), CryptoKit's preset.
- `header = MeetingTrust.message(.keyEnvelope, [format "AGKE1", meeting id
  utf8, epoch UInt32 BE, host signing public, recipient agreement
  public])`. `header` is both the HPKE `info` and the AEAD authenticated
  data.
- Signature: host's Ed25519 over purpose `key-envelope`, fields = the five
  header fields + `[encapsulated key, ciphertext]`. HPKE base mode doesn't
  authenticate the sender; this signature does.
- Unwrap checks, in order, throwing the first failure (`MeetingTrustError`):
  format (`unsupportedVersion`), meeting id equals the expected one
  (`wrongMeeting`), host signing key equals the trusted host card's
  (`wrongHost`), signature (`badSignature`), recipient agreement key is
  ours (`wrongRecipient`), epoch ≥ 1, HPKE open (`decryptFailed`), 32-byte
  plaintext.
- JSON transport via Codable (`Data` as standard base64).

### Epochs and replay (`MeetingKeyRing`)

- Host: `rotate()` makes a fresh random key at `currentEpoch + 1`.
- Participant: `accept(grant)` refuses a grant for another meeting, an
  epoch below `currentEpoch` (`staleEpoch`), and a different key for an
  epoch it already holds (`epochConflict`). Re-accepting the same key is a
  no-op. Gaps are allowed (a participant may miss epochs).
- Persist `currentEpoch` per meeting (not secret) and pass it to `init`, so
  a replayed old envelope stays refused after a restart. An old envelope
  can't be relabelled as a newer epoch: the epoch is in `info`, the AAD and
  the signature.

### Interop with AGSH1 shadows

- A grant's AGSH1 key name is `MeetingKeyGrant.keyName(meetingID:epoch:)`
  = `s-<sanitized meeting id, ≤120 chars>-e<epoch>`. The `s-` prefix keeps
  shared-meeting keys apart from the trial's `m-` (Mac) and `p-` (iPhone)
  names. The key name is bound into every AGSH1 chunk's AAD, so content
  sealed under one epoch opens only with that epoch's key and name.
- `MeetingShadow(root:keyName: grant.keyName).seal(..., key: grant.key)`
  seals as in the trial; a participant opens it with the unwrapped grant.

### Invariants for future changes

- Never put private keys or meeting keys in the database, a file, a log, a
  CloudKit field or a backup-included path.
- Never weaken the order or completeness of unwrap's checks; add a test for
  any new failure case.
- Format changes get a new tag (`AGID2`, `AGKE2`) and keep reading the old
  one until a migration is decided; the pinned fingerprint vector stays.
- Not yet designed here: relays (beyond the room). Stage 2 stores a
  shared meeting's key only in its pairing record (keychain, this device
  only, ≤ 24 h).
- Remembered participants, decided 2026-12-17 (option a), not built yet:
  keep a `TrustedParticipantRecord` per person approved before, on this
  device only (like identities: never synced, never in the database). It
  only marks a join request "met before", matched on the card's signing
  key, never the typed name; a known name with a different key is flagged.
  Every meeting still needs the host's approval and the guest's consent;
  there is no auto-approve tier. Removing trust is a "forget" control that
  deletes the record.

## Stage 1: two people by QR

> Stage 3 replaced this stage's wire formats (`AGJN1`, `AGTX1`,
> `agenda-shared-pairing-1`); this section and stage 2's are kept as the
> record of how they worked. Current formats are under "Stage 3".

Code: `SharedMeetingInvite.swift`, `SharedMeetingSession.swift`,
`SharedTranscript.swift`, `SharedMeetingLink.swift`; tests in
`SharedMeetingSessionTests.swift` (protocol) and
`SharedMeetingLinkTests.swift` (end to end over loopback, through a wiretap).
The iPhone side is `ios/Sources/Meetings/SharedMeeting*.swift`.

### Flow

1. Host (recording, with a `sessionID`) makes an invite and shows it as a
   QR code; listens with `SharedMeetingListener` (Bonjour
   `_agenda-meet._tcp`, peer-to-peer allowed).
2. Guest scans, sees the host's name and the terms, consents: `hello` =
   guest card + join proof (meeting id, the code's nonce) + signed guest
   consent. The guest connects to the Bonjour name with
   `SharedMeetingConnection`.
3. Host `review`s the hello (code unexpired and unspent, proof, consent
   signed by the same keys, role `guest`, current terms), shows name and
   fingerprint; on approval `admit` spends the code and sends `welcome` =
   signed host consent + `AGKE1` envelope of the current epoch (1 at first).
4. Guest checks the host consent against the card in the QR and unwraps
   the envelope (same checks as stage 0). Both now hold the same consent
   log: `[host, guest]`.
5. When each phone's own recording is transcribed, it sends its
   `SharedTranscript` as `chunk`s. Each side files the other's as a new
   meeting in the same session (`recordedOn: "shared"`), which its own Mac
   combines like any other device's recording. The filed transcript
   carries `sharedBy` (the sender's name); the Mac labels it "Avery's
   recording" in the combined transcript, never with a device type
   (`meeting_store._shared_recording_label`). On the iPhone it stays tied
   to the receiver's meeting: editing that meeting's title or projects
   updates the shared recording too (`MeetingLibrary.followSharedRecordings`),
   which resends it to the Mac.
6. Guest sends a signed `leave`; host removes them and `rotate`s to a new
   epoch, sending `rekey` envelopes to anyone still in (none, with two).

### Invite (`AGJN1`)

`AGJN1.` + base64url(JSON, sorted keys): `m` meeting id (≤ 64 bytes, the
session id), `h` host card (`AGID1`), `d` host display name (≤ 40 chars),
`n` nonce (16 bytes, b64url), `k` link secret (32 bytes, b64url), `s`
Bonjour instance name (`agenda-` + 12 hex), `x` expiry (Unix seconds, 15
minutes). About 450 characters. Decoding verifies the card.

### Link

- TLS 1.2 only, ciphersuite `TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256`,
  PSK identity `agenda-meet-1`, PSK = HKDF-SHA256(ikm: link secret, salt:
  `agenda-shared-meeting-link-v1`, info: `MeetingTrust.message(.join,
  [meeting id, nonce])`, 32 bytes). A wrong code fails the handshake; no
  message is read.
- Frames: UInt32 BE length (≤ 1 MiB) then one `SharedMeetingMessage` as
  JSON. Unreadable or oversized frames close the link.

### Consent (`SharedMeetingConsent`)

Fields signed with purpose `consent`: meeting id, signing public key,
name, role (`host`/`guest`), terms (`transcripts-only-v1`), consented-at
(Unix milliseconds, UInt64 BE). Changing what is shared needs new terms.

### What is shared (`SharedTranscript`)

`format` (`agenda-shared-transcript-1`), meeting id, sender id and name,
startedAt, duration, words (text, start, end), a speaker key per word,
speakers (key, label, isSender), separated, levels (Int8 dB per frame,
-127...0) and their rate. Never audio, title, project, notes, attendees or
bookmarks. The sender's own voice is the speaker its voice profile matched,
and only that one; it is named after the sender. If the profile matched no
speaker, nobody is marked as the sender (`namesSender` is false), the
receivers see the sender as "Speaker N", and the sender's phone says so.
There is no loudness guess (removed 2026-12-18, decision D1): a closer or
louder other person put words under the wrong name on both sides. A voice
profile is required to host or join (the iPhone shows "First, teach
Agenda your voice" instead of the first step until there is one).
Other speakers are renamed `Speaker N`, so names the sender typed don't
travel. The receiver uses it as a `MeetingCombineInput`
(sender's voice: `isOwner = false`, `labelSource = "participant"`, so the
name wins over "Speaker N" in the combiner).

### Sealed chunk (`AGTX1`)

The transcript's JSON in pieces of ≤ 192 KiB (≤ 64 pieces). Each:
ChaCha20-Poly1305 with key HKDF-SHA256(meeting key of `epoch`, salt
`agenda-transcript-chunk-v1`, info sender id) and AAD
`MeetingTrust.message(.transcriptChunk, [format, meeting id, epoch UInt32,
sender id, seq UInt64, transfer id, index UInt32, count UInt32])`; the
sender signs the same fields plus the ciphertext. `open` checks, in order:
format, meeting, sender is admitted (host: a guest it admitted; guest: the
QR's host), signature, epoch is the current one, `seq` greater than the
last from that sender (replay), decryption, piece index. A transfer
completes when all its pieces have arrived.

### Invariants

- Nothing is sealed or opened before both consents: the guest only after a
  valid welcome, the host only with an admitted guest.
- A code admits one person, once. A second scan, or a replayed hello,
  is refused.
- After `leave` (or `remove`), the leaver's chunks are refused and
  everything later is sealed under an epoch they never received.
- No audio type exists in the protocol; the shared transcript's keys are
  pinned by a test.

## Stage 2: swapping later (superseded by stage 3)

Code: `SharedMeetingSwap.swift` (`SharedMeetingPairing`, the pairing stores,
`SharedMeetingSwap`), reconnect parameters in `SharedMeetingLink.swift`;
tests in `SharedMeetingSwapTests.swift` (protocol) and
`SharedMeetingLinkTests.testSwapResumesAfterTheLinkDrops` (loopback, the
relay cut mid-transfer). The iPhone side is `SharedMeetingController`.

### Pairing record (`agenda-shared-pairing-1`)

Made by each side right after the welcome (`SharedMeetingHost.pairing(with:
localRef:)`, `SharedMeetingGuest.pairing(localRef:)`): meeting id, role,
own participant id and name, the other's card and name, epoch and its
32-byte meeting key, `localRef` (the app's id for its own recording),
createdAt, expiresAt (createdAt + 24 h), `nextSeq` (own), `peerFloor` (the
other's last seq taken, once complete), `received`, `delivered`. JSON, a
few hundred bytes; no transcript.

Stores: `MemorySharedMeetingPairingStore` (tests, unsigned simulator
builds) and `KeychainSharedMeetingPairingStore`: Data Protection keychain,
generic password, service `Agenda shared meeting pairing`, account =
meeting id, `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`,
`kSecAttrSynchronizable = false`. `probe()` writes and deletes a probe item
(an unsigned build's lookup succeeds but its write fails with
`errSecMissingEntitlement`). Never the login keychain, a file, the database
or a log.

### Reconnect link

- PSK = HKDF-SHA256(ikm: meeting key, salt
  `agenda-shared-meeting-resume-v1`, info: `MeetingTrust.message(.resume,
  [meeting id, epoch UInt32])`, 32 bytes). Same TLS settings and PSK
  identity (`agenda-meet-1`) as a join, so the network can't tell the two
  apart. The QR code's link secret plays no part: a photo of the code can't
  open a reconnect.
- The host listens on Bonjour name `agenda-` + hex(HKDF-SHA256(meeting key,
  salt `agenda-shared-meeting-resume-name-v1`, info meeting id, 6 bytes)),
  from approval until the guest leaves or the pairing expires; a new
  incoming link replaces the old one. The guest dials it, retrying every
  2, 5, 10, 20, then 30 s while Agenda is open.

### Resume status (`resume`)

Fields signed with purpose `resume`: meeting id, sender id, epoch UInt32,
complete (one byte), transfer id, held piece indices (UInt32 BE each).
Each side sends one at the start of every link, and again when the other's
transcript completes (that status is the delivery receipt). Checks: not
left, not expired, meeting, sender is the paired peer, signature, epoch is
the pairing's (`staleEpoch` otherwise).

### Swap rules (`SharedMeetingSwap`)

- `prepare` seals the own transcript once into an outbox (memory only;
  after a relaunch it is resealed as a new transfer, with `nextSeq` carried
  on from the record so numbers keep rising). Never resealed once
  delivered.
- On a status: if complete, mark delivered; else send the outbox pieces
  not held (by index, when the transfer id matches; all, when it doesn't)
  and not yet sent on this link.
- On a chunk: refused once the transcript is in (`replayed`); otherwise
  stage 1's checks (seq above the last taken: the in-memory one, or
  `peerFloor` after a relaunch). A new transfer from the same sender drops
  the old partial one.
- When both `received` and `delivered`: the guest sends a signed `leave`
  and wipes; the host wipes on that leave (or at expiry). Either side
  leaving early (`end`, delete, shred) sends a leave if linked
  and wipes; the other refuses everything after it (`left`).
- The receiving app files a transcript once: it skips filing if a meeting
  with transcript id `shared-<session>-<sender>` already exists.

### Invariants (stage 2)

- Nothing is exchanged on a reconnect that wasn't consented to at join:
  same consent log, same terms, same epoch.
- No chunk is opened after a leave, for another epoch, after the
  transcript is complete, or with an expired pairing.
- The pairing is the only stored secret; it never leaves the device and is
  wiped at the end of the swap, on leave, delete, shred or expiry.
- Wire compatibility: a stage-1 app can't decode `resume` and drops the
  link; both people need this version (it was in Labs then, so acceptable).

### Limits of this stage (reviewed 2026-12-17)

- The 24-hour limit on an unfinished swap stays; revisit only if real use
  shows people meeting again days later.
- The host keeps listening until the guest's leave or expiry. A stop
  while the phones are apart is learned at the next meeting or at expiry.
- More than one unfinished swap at a time: the iPhone resumes the oldest
  after a relaunch; others wait until the next launch (or expire).
- Both people need this version (it was in Labs then).
- There was no "stop waiting" button on a waiting meeting at this stage;
  deleting the meeting stopped it. Planned then (and since built): a
  **Stop waiting** button that wipes the pairing and keeps the own transcript.

## Stage 3: up to six people (Agenda todo 2765)

Code: `SharedMeetingSession.swift` (consent v2, roster, messages,
`SharedMeetingChannel`), `SharedMeetingHub.swift` (host),
`SharedMeetingMember.swift` (guest), `SharedTranscript.swift` (`AGTX2`,
trimming), `SharedMeetingPairing.swift` (pairing v2, spools),
`SharedMeetingInvite.swift` (`AGJN2`), `SharedMeetingLink.swift`. Tests:
`SharedMeetingGroupTests` (an in-memory room routing guest ↔ host only:
admissions, late joiners, sensitivity, forgery, tamper, replay, dropped
links, host and guest relaunch, removal, stop, empty, six people, pinned
formats), `SharedMeetingLinkTests` (three people over loopback, one link
through a wiretap; a guest reconnecting through the per-epoch service),
`SharedMeetingSessionTests` (invite, consent). The iPhone side is
`SharedMeetingController`; the design and its decisions are in
`SHARED_MEETINGS_STAGE3_DESIGN.md`.

### Shape

The host's device is the hub. Guests link only to the host; the host
relays each guest's sealed copies to the others unchanged and keeps
(`SharedMeetingSpool`) what it couldn't deliver yet. Guests never link to
each other. Everything stays on the local network.

### Invite (`AGJN2`)

`AGJN2.` + base64url(JSON): stage 1's fields (`m` meeting, `h` host card,
`n` hostName, `k` nonce, `s` link secret, `b` Bonjour name, `e` expiry)
plus `c` capacity (≤ 6), `v` sensitivity (`normal` | `sensitive`), `a`
arrival (`qr` | `airdrop`; the design called it `h`, already the host
card). Link PSK salt `agenda-shared-meeting-link-v2`, PSK identity
`agenda-meet-2`. An `AGJN1` code decodes only to
`unsupportedVersion("AGJN1")` ("from an older Agenda"). One code admits
each person once (spent per proof, not per code), until it expires (15
min), is closed, or the meeting is full; `makeInvite` replaces it.

### Consent v2

Terms `transcripts-only-v2`: transcripts go to everyone on the roster,
including people admitted later, who may receive the whole meeting; audio
and board data never travel. Signed fields add `sensitivity`. A hello's
consent must be at least the invite's sensitivity; stricter raises the
meeting.

### Roster (purpose `roster`)

Signed by the host: meeting id, version (UInt32, rising), epoch,
sensitivity, members (host first: consent, arrival, `from` Unix ms or
none), `gone` (stopped or removed, never re-admitted), `empty` (nothing to
send). Verify: the host's signature, host first and only once, every
consent valid for its role and no stricter than the roster, no duplicates,
≤ 6, `gone` disjoint from members. A member accepts a newer roster only if
the version rises, the epoch doesn't drop, sensitivity doesn't drop and
`gone` only grows.

### Epochs

The host rotates the meeting key on every admission and every departure
or removal (not on `done`), and re-signs the roster. Members get the new
key in an `AGKE1` envelope inside `update` (or `welcome`). A joiner gets
only the current key; someone gone gets none. Chunks open under any epoch
the member holds, provided the sender is on the current roster. No
resealing on rekey.

### Messages

`hello` (card, proof, consent) · `welcome` (host consent, envelope,
roster) · `declined` · `update` (roster, envelope?) · `chunk` (`AGTX2`) ·
`depart` (`done` | `stopped` | `removed` | `ended`; signed by the member,
or by the host for `removed` / `ended`) · `empty` (signed: nothing to
send) · `resume` (signed: meeting, participant, epoch, roster version,
holdings, each `sender>recipient`, complete, transfer id, held pieces).

### Sealed chunk (`AGTX2`)

Stage 1's chunk plus `recipientID` (signed, in the header after
`senderID`). Key = HKDF-SHA256(epoch key, salt
`agenda-transcript-chunk-v2`, info lp(sender) ‖ lp(recipient)), so a copy
opens only for its recipient and can't be re-addressed. Replay: a new
transfer must use a sequence number above the last one taken from that
sender; within the current transfer, gaps may be filled and duplicates are
ignored. The floor stored across relaunches is the last *complete*
transfer's.

### Trimming (`from`)

`SharedTranscript.trimmed(from:)`: words before `from` dropped, times
shifted, `startedAt` moved, levels cut, speakers with no words left
dropped. The sender trims each copy for a member admitted "Only from
now"; the cut is in the host-signed roster, so the member can't widen it.

### Relay and finishing

- Each member seals its transcript once per other member (trimmed as the
  roster says) and sends all copies to the host. The host opens copies
  addressed to it, checks the signature of the rest and spools them, and
  forwards what each linked guest lacks (by the guest's `resume`
  holdings).
- On every link, each side opens with `resume`; the other sends only
  missing pieces. A guest that missed a rekey gets an `update` with the
  current envelope first (the host listens on each epoch a guest may still
  hold: `listeningEpochs`).
- A guest is finished when it holds a copy from every non-empty member and
  the host holds all of its copies; it sends `depart(done)` and wipes. The
  host is finished when every guest has departed `done` and it has
  received from every non-empty guest; it wipes the pairing and the spool.
- Removal: rotate, mark `gone`, drop spooled copies to and from them, tell
  them (`depart(removed)`) if linked; their later `resume` gets the same.
  End for everyone: `depart(ended)` to each linked guest, then wipe.

### Pairing record (`agenda-shared-pairing-2`)

Meeting id, role, own id and name, host card, `localRef`, created/expires
(24 h), roster, keys per epoch, `nextSeq`, `lastSeq` (complete-transfer
floors), `received`, `delivered`, `sentEmpty`, `relayed` (`s>r` pairs the
host passed on), `done`, `memberEpochs`. Stage 2 records fail to decode
and are deleted (`purgeExpired`, keychain read); a stage 2 swap still
waiting at the update is dropped, not finished.

Reconnect PSK per epoch: HKDF-SHA256(epoch key, salt
`agenda-shared-meeting-resume-v2`, info `message(.resume, [meeting id,
epoch])`); Bonjour name `agenda-` + hex(HKDF(epoch key, salt
`agenda-shared-meeting-resume-name-v2`, info meeting id ‖ epoch, 6
bytes)).

Spools: `MemorySharedMeetingSpool` and `FileSharedMeetingSpool(folder:)`
(one JSON per sealed chunk, named by a hash of `sender>recipient` plus
transfer and index; the iPhone uses `shared-relay/` in the meeting's
folder). They hold only ciphertext.

### Invariants (stage 3)

- Every member's consent (v2 terms) is on the host-signed roster before
  anything is sealed for or opened from them.
- A copy opens only for its recipient, only from someone on the current
  roster, never twice, never after the member left or was removed.
- Sensitivity never drops; every copy carries the roster's.
- Six people at most; the host is always first and never changes.
- No sending beyond the local network; no audio, no board data.

