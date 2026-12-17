# Shared meetings: identities and meeting keys

Status: groundwork. The code in `MeetingIdentity.swift` and
`MeetingKeyEnvelope.swift` is a library with tests. No app uses it yet, and
nothing here changes how meetings are recorded, synced or shredded today.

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
- Not yet designed here: transport (QR, nearby, relay), how transcripts are
  exchanged and sealed, removing a participant's trust, and how shared keys
  are stored and shredded on each device.
