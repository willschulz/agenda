import CryptoKit
import Foundation

/// What one participant's device shares with the others in a shared
/// meeting: the words it recognized with their times, which of its speakers
/// said each word, and how loud the room was (a level envelope, for lining
/// recordings up). Never audio, never board data: no project, notes,
/// attendees, bookmarks or title. Other speakers keep only neutral labels
/// ("Speaker 2"), so names the sender typed don't travel.
public struct SharedTranscript: Codable, Equatable, Sendable {
    public static let currentFormat = "agenda-shared-transcript-1"

    public struct Speaker: Codable, Equatable, Sendable {
        public var key: String
        public var label: String
        /// The sender's own voice (named after the sender).
        public var isSender: Bool
    }

    public var format: String
    public var meetingID: String
    public var senderID: String
    public var senderName: String
    public var startedAt: Date
    public var durationSeconds: Double
    public var words: [MeetingWord]
    /// Speaker key per word (same count as `words`).
    public var wordSpeakers: [String]
    public var speakers: [Speaker]
    public var separated: Bool
    /// Level envelope, one signed byte (whole dB, -127...0) per frame.
    public var levels: Data
    public var levelRate: Double

    /// The shareable part of `transcript`. `levels` are dB at `levelRate`
    /// frames a second (from the recording, before it's discarded).
    public init(transcript: MeetingTranscript, meetingID: String, senderID: String, senderName: String,
                levels: [Float] = [], levelRate: Double = 100) {
        format = Self.currentFormat
        self.meetingID = meetingID
        self.senderID = senderID
        self.senderName = senderName
        startedAt = transcript.startedAt
        durationSeconds = transcript.durationSeconds
        let (w, s) = Self.wordsWithSpeakers(transcript)
        words = w
        wordSpeakers = s
        // The sender's voice: the one this device's voice profile matched,
        // else the one it heard clearly loudest (the phone sits in front
        // of its owner).
        let senderKey = transcript.speakers.first(where: \.isOwner)?.key
            ?? Self.loudest(words: w, speakers: s, levels: levels, rate: levelRate)
        var number = 0
        speakers = transcript.speakers.map { speaker in
            if speaker.key == senderKey { return Speaker(key: speaker.key, label: senderName, isSender: true) }
            number += 1
            return Speaker(key: speaker.key, label: "Speaker \(number + 1)", isSender: false)
        }
        separated = transcript.speakers.count > 1
        self.levels = Data(levels.map { UInt8(bitPattern: Int8(max(-127, min(0, $0.rounded())))) })
        self.levelRate = levelRate
    }

    public var levelValues: [Float] { levels.map { Float(Int8(bitPattern: $0)) } }

    /// This recording as another device for `MeetingCombiner`. The sender's
    /// voice keeps the sender's name but isn't the receiver's owner.
    public func combineInput(device: String) -> MeetingCombineInput {
        MeetingCombineInput(
            recordingID: "shared-" + senderID, device: device, startedAt: startedAt,
            words: words, wordSpeakers: wordSpeakers, speakers: meetingSpeakers,
            separated: separated, timed: true, levels: levelValues, levelRate: levelRate)
    }

    var meetingSpeakers: [MeetingSpeaker] {
        speakers.map {
            MeetingSpeaker(key: $0.key, label: $0.label, isOwner: false,
                           labelSource: $0.isSender ? "participant" : "default")
        }
    }

    /// A transcript the receiver can file beside its own recording of the
    /// same session (one turn per run of words by one speaker).
    public func meetingTranscript(sessionID: String, title: String, locale: String) -> MeetingTranscript {
        // Runs of words by one speaker, joined the way the recognizer's own
        // turns are (some recognizers emit bare tokens, some " token").
        var runs: [(key: String, words: [MeetingWord])] = []
        for (index, word) in words.enumerated() {
            if let last = runs.last, last.key == wordSpeakers[index] {
                runs[runs.count - 1].words.append(word)
            } else {
                runs.append((wordSpeakers[index], [word]))
            }
        }
        let turns = runs.map { run in
            MeetingTurn(speakerKey: run.key, start: run.words.first!.start, end: run.words.last!.end,
                        text: MeetingAligner.joined(run.words))
        }
        var transcript = MeetingTranscript(
            meetingID: "shared-\(sessionID)-\(senderID)", title: title, startedAt: startedAt,
            durationSeconds: durationSeconds, speakers: meetingSpeakers, turns: turns,
            engine: MeetingEngineInfo(transcription: "shared by \(senderName)", locale: locale),
            sessionID: sessionID, recordedOn: "shared")
        transcript.words = words
        transcript.refreshSpeakingSeconds()
        return transcript
    }

    /// The speaker whose words were loudest on average, if at least 3 dB
    /// louder than every other speaker with 5 or more words.
    static func loudest(words: [MeetingWord], speakers: [String], levels: [Float], rate: Double) -> String? {
        guard !levels.isEmpty, rate > 0 else { return nil }
        var totals: [String: (Double, Int)] = [:]
        for (word, key) in zip(words, speakers) {
            let a = max(0, Int(word.start * rate)), b = min(levels.count, max(a + 1, Int(word.end * rate)))
            guard a < b else { continue }
            let mean = levels[a..<b].reduce(0, +) / Float(b - a)
            totals[key, default: (0, 0)].0 += Double(mean)
            totals[key, default: (0, 0)].1 += 1
        }
        let ranked = totals.filter { $0.value.1 >= 5 }.mapValues { $0.0 / Double($0.1) }.sorted { $0.value > $1.value }
        guard let top = ranked.first, ranked.count >= 2, top.value - ranked[1].value >= 3 else { return nil }
        return top.key
    }

    /// Words with a speaker each: the recognizer's timed words assigned to
    /// the turn holding their middle (else the nearest turn), or each
    /// turn's text spread over the turn when no timed words were kept.
    static func wordsWithSpeakers(_ transcript: MeetingTranscript) -> ([MeetingWord], [String]) {
        let turns = transcript.turns
        guard !turns.isEmpty else { return ([], []) }
        if let timed = transcript.words, !timed.isEmpty {
            let speakers = timed.map { word -> String in
                let mid = (word.start + word.end) / 2
                if let inside = turns.first(where: { $0.start <= mid && mid <= $0.end }) { return inside.speakerKey }
                return turns.min { abs(($0.start + $0.end) / 2 - mid) < abs(($1.start + $1.end) / 2 - mid) }!.speakerKey
            }
            return (timed, speakers)
        }
        var words: [MeetingWord] = []
        var speakers: [String] = []
        for turn in turns {
            let parts = turn.text.split(whereSeparator: \.isWhitespace)
            guard !parts.isEmpty else { continue }
            let step = max(0.01, (turn.end - turn.start) / Double(parts.count))
            for (i, part) in parts.enumerated() {
                let start = turn.start + Double(i) * step
                words.append(MeetingWord(text: " " + part, start: start, end: start + step))
                speakers.append(turn.speakerKey)
            }
        }
        return (words, speakers)
    }
}

/// One sealed piece of a `SharedTranscript` (`AGTX1`), as it crosses the
/// network. ChaCha20-Poly1305 under a per-sender key derived from the
/// meeting key of `epoch`; the header is the authenticated data and, with
/// the ciphertext, is signed by the sender's identity.
public struct SharedTranscriptChunk: Codable, Equatable, Sendable {
    public static let currentFormat = "AGTX1"
    /// Plaintext bytes per chunk.
    public static let pieceSize = 192 * 1024
    public static let maxChunks: UInt32 = 64

    public let format: String
    public let meetingID: String
    public let epoch: UInt32
    public let senderID: String
    /// Strictly increasing per sender across the meeting (replay guard).
    public let seq: UInt64
    /// One id per shared transcript; `index` of `count` within it.
    public let transfer: String
    public let index: UInt32
    public let count: UInt32
    public let sealed: Data
    public let signature: Data

    var headerFields: [Data] {
        [Data(format.utf8), Data(meetingID.utf8), MeetingTrust.uint32(epoch), Data(senderID.utf8),
         MeetingTrust.uint64(seq), Data(transfer.utf8), MeetingTrust.uint32(index), MeetingTrust.uint32(count)]
    }

    var header: Data { MeetingTrust.message(purpose: .transcriptChunk, fields: headerFields) }

    static func key(_ meetingKey: SymmetricKey, senderID: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: meetingKey, salt: Data("agenda-transcript-chunk-v1".utf8),
                               info: Data(senderID.utf8), outputByteCount: 32)
    }

    init(format: String = currentFormat, meetingID: String, epoch: UInt32, senderID: String, seq: UInt64,
         transfer: String, index: UInt32, count: UInt32, sealed: Data, signature: Data) {
        self.format = format
        self.meetingID = meetingID
        self.epoch = epoch
        self.senderID = senderID
        self.seq = seq
        self.transfer = transfer
        self.index = index
        self.count = count
        self.sealed = sealed
        self.signature = signature
    }

    static func seal(piece: Data, grant: MeetingKeyGrant, sender: MeetingIdentity, seq: UInt64,
                     transfer: String, index: UInt32, count: UInt32) throws -> SharedTranscriptChunk {
        let blank = SharedTranscriptChunk(meetingID: grant.meetingID, epoch: grant.epoch, senderID: sender.id,
                                          seq: seq, transfer: transfer, index: index, count: count,
                                          sealed: Data(), signature: Data())
        let box = try ChaChaPoly.seal(piece, using: key(grant.key, senderID: sender.id), authenticating: blank.header)
        let signature = try sender.sign(purpose: .transcriptChunk, fields: blank.headerFields + [box.combined])
        return SharedTranscriptChunk(meetingID: blank.meetingID, epoch: blank.epoch, senderID: blank.senderID,
                                     seq: seq, transfer: transfer, index: index, count: count,
                                     sealed: box.combined, signature: signature)
    }

    func verify(from sender: MeetingParticipantCard) -> Bool {
        MeetingTrust.verify(signature: signature, purpose: .transcriptChunk, fields: headerFields + [sealed],
                            signingKey: sender.signingKey)
    }

    func open(with meetingKey: SymmetricKey) throws -> Data {
        do {
            let box = try ChaChaPoly.SealedBox(combined: sealed)
            return try ChaChaPoly.open(box, using: Self.key(meetingKey, senderID: senderID), authenticating: header)
        } catch {
            throw MeetingTrustError.decryptFailed
        }
    }
}

extension MeetingTrust {
    static func uint64(_ value: UInt64) -> Data {
        var big = value.bigEndian
        return Data(bytes: &big, count: 8)
    }
}
