import CryptoKit
import Foundation

/// What one participant's device shares with the others in a shared
/// meeting: the words it recognized with their times, which of its speakers
/// said each word, and how loud the room was (a level envelope, for lining
/// recordings up). Never audio, never board data: no project, notes,
/// attendees, bookmarks or title. Other speakers keep only neutral labels
/// ("Speaker 2"), so names the sender typed don't travel.
public struct SharedTranscript: Codable, Equatable, Sendable {
    public static let currentFormat = "agenda-shared-transcript-2"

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
    /// The meeting's sensitivity when this was sealed (the strictest any
    /// participant chose). Receivers mark their copy with it.
    public var sensitivity: SharedMeetingSensitivity

    /// The shareable part of `transcript`. `levels` are dB at `levelRate`
    /// frames a second (from the recording, before it's discarded).
    public init(transcript: MeetingTranscript, meetingID: String, senderID: String, senderName: String,
                levels: [Float] = [], levelRate: Double = 100, sensitivity: SharedMeetingSensitivity = .normal) {
        format = Self.currentFormat
        self.meetingID = meetingID
        self.senderID = senderID
        self.senderName = senderName
        startedAt = transcript.startedAt
        durationSeconds = transcript.durationSeconds
        let (w, s) = Self.wordsWithSpeakers(transcript)
        words = w
        wordSpeakers = s
        // The sender's voice: only the one this device's voice profile
        // matched. Guessing (say, the loudest voice) put words under the
        // wrong name on every receiver when someone else sat closer, so an
        // unmatched sender is named nowhere and appears as "Speaker N".
        let senderKey = transcript.speakers.first(where: \.isOwner)?.key
        var number = 0
        speakers = transcript.speakers.map { speaker in
            if speaker.key == senderKey { return Speaker(key: speaker.key, label: senderName, isSender: true) }
            number += 1
            return Speaker(key: speaker.key, label: "Speaker \(number + 1)", isSender: false)
        }
        separated = transcript.speakers.count > 1
        self.levels = Data(levels.map { UInt8(bitPattern: Int8(max(-127, min(0, $0.rounded())))) })
        self.levelRate = levelRate
        self.sensitivity = sensitivity
    }

    /// The part a recipient admitted "only from now" receives: words that
    /// start at or after `from`, with times, level envelope and start
    /// moved to begin there. Speakers with no words left are dropped. The
    /// whole transcript when `from` is nil or before it started.
    public func trimmed(from: Date?) -> SharedTranscript {
        guard let from else { return self }
        let offset = from.timeIntervalSince(startedAt)
        guard offset > 0 else { return self }
        var copy = self
        var keptWords: [MeetingWord] = []
        var keptSpeakers: [String] = []
        for (word, speaker) in zip(words, wordSpeakers) where word.start >= offset {
            keptWords.append(MeetingWord(text: word.text, start: word.start - offset, end: word.end - offset))
            keptSpeakers.append(speaker)
        }
        copy.words = keptWords
        copy.wordSpeakers = keptSpeakers
        let present = Set(keptSpeakers)
        copy.speakers = speakers.filter { present.contains($0.key) }
        copy.startedAt = from
        copy.durationSeconds = max(0, durationSeconds - offset)
        let drop = min(levels.count, max(0, Int((offset * levelRate).rounded())))
        copy.levels = levels.subdata(in: drop..<levels.count)
        return copy
    }

    public var levelValues: [Float] { levels.map { Float(Int8(bitPattern: $0)) } }

    /// Whether the sender's own voice is named in this transcript (its
    /// voice profile matched a speaker). If not, receivers see the sender
    /// only as "Speaker N", and the sender's phone says so.
    public var namesSender: Bool { speakers.contains(where: \.isSender) }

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
        transcript.sharedBy = senderName
        if sensitivity == .sensitive { transcript.sharedSensitivity = sensitivity.rawValue }
        transcript.words = words
        transcript.refreshSpeakingSeconds()
        return transcript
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

/// One sealed piece of one recipient's copy of a `SharedTranscript`
/// (`AGTX2`), as it crosses the network, possibly relayed by the host.
/// ChaCha20-Poly1305 under a key derived from the meeting key of `epoch`,
/// the sender and the recipient; the header (which names both) is the
/// authenticated data and, with the ciphertext, is signed by the sender.
/// A relay can't change it or pass it off as someone else's, and a
/// recipient refuses a copy addressed to anyone else.
public struct SharedTranscriptChunk: Codable, Equatable, Sendable {
    public static let currentFormat = "AGTX2"
    /// Plaintext bytes per chunk.
    public static let pieceSize = 192 * 1024
    public static let maxChunks: UInt32 = 64

    public let format: String
    public let meetingID: String
    public let epoch: UInt32
    public let senderID: String
    public let recipientID: String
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
         Data(recipientID.utf8), MeetingTrust.uint64(seq), Data(transfer.utf8), MeetingTrust.uint32(index), MeetingTrust.uint32(count)]
    }

    var header: Data { MeetingTrust.message(purpose: .transcriptChunk, fields: headerFields) }

    static func key(_ meetingKey: SymmetricKey, senderID: String, recipientID: String) -> SymmetricKey {
        var info = Data()
        MeetingTrust.appendLengthPrefixed(Data(senderID.utf8), to: &info)
        MeetingTrust.appendLengthPrefixed(Data(recipientID.utf8), to: &info)
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: meetingKey, salt: Data("agenda-transcript-chunk-v2".utf8),
                                      info: info, outputByteCount: 32)
    }

    init(format: String = currentFormat, meetingID: String, epoch: UInt32, senderID: String, recipientID: String,
         seq: UInt64,
         transfer: String, index: UInt32, count: UInt32, sealed: Data, signature: Data) {
        self.format = format
        self.meetingID = meetingID
        self.epoch = epoch
        self.senderID = senderID
        self.recipientID = recipientID
        self.seq = seq
        self.transfer = transfer
        self.index = index
        self.count = count
        self.sealed = sealed
        self.signature = signature
    }

    static func seal(piece: Data, grant: MeetingKeyGrant, sender: MeetingIdentity, recipient: String, seq: UInt64,
                     transfer: String, index: UInt32, count: UInt32) throws -> SharedTranscriptChunk {
        let blank = SharedTranscriptChunk(meetingID: grant.meetingID, epoch: grant.epoch, senderID: sender.id,
                                          recipientID: recipient, seq: seq, transfer: transfer, index: index,
                                          count: count, sealed: Data(), signature: Data())
        let box = try ChaChaPoly.seal(piece, using: key(grant.key, senderID: sender.id, recipientID: recipient),
                                      authenticating: blank.header)
        let signature = try sender.sign(purpose: .transcriptChunk, fields: blank.headerFields + [box.combined])
        return SharedTranscriptChunk(meetingID: blank.meetingID, epoch: blank.epoch, senderID: blank.senderID,
                                     recipientID: recipient, seq: seq, transfer: transfer, index: index, count: count,
                                     sealed: box.combined, signature: signature)
    }

    func verify(from sender: MeetingParticipantCard) -> Bool {
        MeetingTrust.verify(signature: signature, purpose: .transcriptChunk, fields: headerFields + [sealed],
                            signingKey: sender.signingKey)
    }

    func open(with meetingKey: SymmetricKey) throws -> Data {
        do {
            let box = try ChaChaPoly.SealedBox(combined: sealed)
            return try ChaChaPoly.open(box, using: Self.key(meetingKey, senderID: senderID, recipientID: recipientID),
                                       authenticating: header)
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
