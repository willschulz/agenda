# Shared meetings: identities and meeting keys

Status: stage 1. Two people in the same room can share a meeting from
their iPhones (Labs switch, off by default; see
`docs/features/shared_meetings.md`). Identities and key envelopes below are
the stage 0 groundwork; "Stage 1" at the end describes the QR code, the
local link and the sealed transcripts. Nothing changes how a meeting that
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
   same person, you're connected to who you think you are. After that,
   your Agenda remembers them.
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
x. Purposes: `card`, `key-envelope`, `join`. A signature for one purpose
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
- Not yet designed here: relays (beyond the room), remembered
  participants and removing their trust, and how shared keys are stored and
  shredded on each device (stage 1 keeps meeting keys in memory only).

## Stage 1: two people by QR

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
   combines like any other device's recording.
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
else the one it heard at least 3 dB louder than the rest; it is named
after the sender. Other speakers are renamed `Speaker N`, so names the
sender typed don't travel. The receiver uses it as a `MeetingCombineInput`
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
