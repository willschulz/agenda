import Foundation

/// A saved voice embedding for the phone's owner.
///
/// It's a running mean of L2-normalized embeddings: enrolment clips plus,
/// optionally, the owner's cluster from meetings the user confirmed. More
/// samples make it steadier across rooms and microphones.
public struct MeetingVoiceProfile: Codable, Hashable, Sendable {
    public var name: String
    public var embedding: [Float]
    public var sampleCount: Int
    public var speechSeconds: Double
    public var engine: String
    public var updatedAt: Date

    public init(
        name: String,
        embedding: [Float],
        sampleCount: Int = 1,
        speechSeconds: Double,
        engine: String,
        updatedAt: Date = Date()
    ) {
        self.name = name
        self.embedding = MeetingVectorMath.normalized(embedding)
        self.sampleCount = sampleCount
        self.speechSeconds = speechSeconds
        self.engine = engine
        self.updatedAt = updatedAt
    }

    /// Folds another sample into the profile, weighted by speech seconds
    /// (capped so one long meeting doesn't swamp the enrolment).
    public mutating func absorb(
        _ embedding: [Float],
        speechSeconds seconds: Double,
        at date: Date = Date()
    ) {
        guard embedding.count == self.embedding.count, seconds > 0 else { return }
        let existingWeight = max(1, min(self.speechSeconds, 600))
        let newWeight = max(1, min(seconds, 120))
        let total = existingWeight + newWeight
        let incoming = MeetingVectorMath.normalized(embedding)
        var mixed = [Float](repeating: 0, count: incoming.count)
        for index in mixed.indices {
            mixed[index] = Float(
                (Double(self.embedding[index]) * existingWeight
                    + Double(incoming[index]) * newWeight) / total
            )
        }
        self.embedding = MeetingVectorMath.normalized(mixed)
        self.sampleCount += 1
        self.speechSeconds += seconds
        self.updatedAt = date
    }
}

public enum MeetingVectorMath {
    public static func normalized(_ vector: [Float]) -> [Float] {
        let norm = sqrt(vector.reduce(Float(0)) { $0 + $1 * $1 })
        guard norm > 0, norm.isFinite else { return vector }
        return vector.map { $0 / norm }
    }

    public static func cosine(_ a: [Float], _ b: [Float]) -> Double? {
        guard a.count == b.count, !a.isEmpty else { return nil }
        var dot: Double = 0
        var na: Double = 0
        var nb: Double = 0
        for index in a.indices {
            let x = Double(a[index])
            let y = Double(b[index])
            dot += x * y
            na += x * x
            nb += y * y
        }
        guard na > 0, nb > 0 else { return nil }
        return dot / (na.squareRoot() * nb.squareRoot())
    }
}

/// Turns anonymous diarizer clusters into named speakers.
public enum MeetingSpeakerLabeler {
    public struct Options: Sendable {
        /// Minimum cosine similarity for a cluster to count as the owner.
        /// WeSpeaker embeddings of the same person in different rooms
        /// typically score 0.5-0.8; different people mostly below 0.35.
        public var ownerThreshold: Double
        /// The owner's cluster must beat the runner-up by this margin
        /// (or by 0.03 when it clears `confidentThreshold`).
        public var ownerMargin: Double
        public var confidentThreshold: Double
        /// Clusters with less speech than this are labelled but never
        /// chosen as the owner.
        public var minOwnerSeconds: Double

        public init(
            ownerThreshold: Double = 0.40,
            ownerMargin: Double = 0.08,
            confidentThreshold: Double = 0.60,
            minOwnerSeconds: Double = 3
        ) {
            self.ownerThreshold = ownerThreshold
            self.ownerMargin = ownerMargin
            self.confidentThreshold = confidentThreshold
            self.minOwnerSeconds = minOwnerSeconds
        }

        public static let standard = Options()
    }

    public struct Result: Sendable, Equatable {
        public var speakers: [MeetingSpeaker]
        /// Why the owner was (or wasn't) identified, for the UI and the
        /// transcript's warnings.
        public var ownerNote: String?
    }

    /// Labels clusters.
    ///
    /// - The cluster closest to the owner's voice profile (if it's close
    ///   enough) becomes the owner.
    /// - The other clusters take the attendee names in order of talk time
    ///   (so a 1:1 with one named person needs no further input).
    /// - Anyone left is "Speaker N", numbered by first appearance.
    public static func label(
        diarization: MeetingDiarization,
        ownerProfile: MeetingVoiceProfile?,
        ownerLabel: String,
        attendees: [String],
        options: Options = .standard
    ) -> Result {
        let seconds = diarization.speakingSeconds
        let firstAppearance = diarization.segments
            .sorted { $0.start < $1.start }
            .reduce(into: [String]()) { order, segment in
                if !order.contains(segment.speakerKey) {
                    order.append(segment.speakerKey)
                }
            }
        var keys = firstAppearance
        for key in diarization.clusterEmbeddings.keys.sorted() where !keys.contains(key) {
            keys.append(key)
        }

        var similarities: [String: Double] = [:]
        if let profile = ownerProfile {
            for key in keys {
                if let embedding = diarization.clusterEmbeddings[key],
                   let similarity = MeetingVectorMath.cosine(profile.embedding, embedding) {
                    similarities[key] = similarity
                }
            }
        }

        var ownerKey: String?
        var ownerNote: String?
        if ownerProfile == nil {
            ownerNote = "No voice profile yet, so you weren't identified automatically."
        } else {
            let ranked = similarities
                .filter { (seconds[$0.key] ?? 0) >= options.minOwnerSeconds }
                .sorted { $0.value > $1.value }
            if let best = ranked.first {
                let runnerUp = ranked.dropFirst().first?.value ?? -1
                let clearsThreshold = best.value >= options.ownerThreshold
                let margin = best.value - runnerUp
                let clearsMargin = margin >= options.ownerMargin
                    || (best.value >= options.confidentThreshold && margin >= 0.03)
                if clearsThreshold && clearsMargin {
                    ownerKey = best.key
                } else if !clearsThreshold {
                    ownerNote = String(
                        format: "No voice was close enough to your profile (best match %.2f).",
                        best.value
                    )
                } else {
                    ownerNote = String(
                        format: "Two voices matched your profile about equally (%.2f vs %.2f); check who is who.",
                        best.value, runnerUp
                    )
                }
            } else {
                ownerNote = "Not enough speech to compare with your voice profile."
            }
        }

        let others = keys
            .filter { $0 != ownerKey }
            .sorted {
                let lhs = seconds[$0] ?? 0
                let rhs = seconds[$1] ?? 0
                return lhs == rhs
                    ? (firstAppearance.firstIndex(of: $0) ?? .max)
                        < (firstAppearance.firstIndex(of: $1) ?? .max)
                    : lhs > rhs
            }
        let names = attendees
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0.caseInsensitiveCompare(ownerLabel) != .orderedSame }
        var nameFor: [String: String] = [:]
        // Without an identified owner, any cluster could be the owner, so
        // handing out attendee names would be a guess. Leave "Speaker N" and
        // let the user name them in one tap.
        if ownerKey != nil {
            for (key, name) in zip(others, names) {
                nameFor[key] = name
            }
        }

        var speakers: [MeetingSpeaker] = []
        var number = 1
        for key in keys {
            let isOwner = key == ownerKey
            var label: String
            var source: String
            if isOwner {
                label = ownerLabel
                source = "voice-profile"
            } else if let name = nameFor[key] {
                label = name
                source = "attendee-list"
            } else {
                label = ""
                source = "default"
            }
            if label.isEmpty {
                // Skip numbers the owner would otherwise occupy so the
                // other person in a 1:1 is "Speaker 2", not "Speaker 1".
                if ownerKey != nil && number == 1 { number = 2 }
                label = "Speaker \(number)"
                number += 1
            }
            speakers.append(
                MeetingSpeaker(
                    key: key,
                    label: label,
                    isOwner: isOwner,
                    ownerSimilarity: similarities[key],
                    speakingSeconds: seconds[key] ?? 0,
                    labelSource: source
                )
            )
        }
        // Owner first, then by talk time: the order the UI lists them.
        speakers.sort {
            if $0.isOwner != $1.isOwner { return $0.isOwner }
            return $0.speakingSeconds > $1.speakingSeconds
        }
        return Result(speakers: speakers, ownerNote: ownerKey == nil ? ownerNote : nil)
    }

    /// The speaker key of a recording made alone ("Just me").
    public static let ownerOnlyKey = "owner"

    /// A recording with nobody else in it, such as dictated notes: every
    /// word is the owner's, with or without a voice profile, and no
    /// diarization is needed.
    public static func ownerOnly(
        words: [MeetingWord],
        ownerLabel: String
    ) -> (speakers: [MeetingSpeaker], turns: [MeetingTurn]) {
        let end = (words.map(\.end).max() ?? 0) + 1
        let start = min(0, words.map(\.start).min() ?? 0)
        let turns = MeetingAligner.turns(
            words: words,
            segments: [MeetingSpeakerSegment(speakerKey: ownerOnlyKey, start: start, end: end)]
        )
        let label = ownerLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let owner = MeetingSpeaker(
            key: ownerOnlyKey,
            label: label.isEmpty ? "Me" : label,
            isOwner: true,
            speakingSeconds: turns.reduce(0) { $0 + max(0, $1.end - $1.start) },
            labelSource: "just-me"
        )
        return ([owner], turns)
    }

    /// "Speaker N" for a key, numbered by position in `keys`.
    public static func defaultLabel(for key: String, among keys: [String]) -> String {
        let position = (keys.firstIndex(of: key) ?? keys.count) + 1
        return "Speaker \(position)"
    }
}
