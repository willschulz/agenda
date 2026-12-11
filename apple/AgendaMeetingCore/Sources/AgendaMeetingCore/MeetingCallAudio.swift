import Foundation

// Recording a call on the Mac: the microphone (the user, and anyone in the
// room) plus this Mac's own audio output (everyone on the far end of the
// call). The two streams are recorded to separate WAVs on one timeline and
// transcribed separately; this file holds the pure pieces that put them
// back together:
//
// - keeping the second stream on the microphone's timeline while it is
//   written (`clockAdjustment`);
// - finding words the microphone only heard because the call was playing
//   on the speakers (`echoMask`), so they aren't transcribed twice and
//   attributed to the user;
// - merging the two transcripts, with the Mac's audio labelled as remote
//   speakers (`merge`);
// - mixing the two streams into the one audio file filed with the meeting
//   (`mix`).
//
// The two streams are not two readings of the same speech, which is what
// `MeetingCombiner` settles; each is the only good source for its own side
// of the call, so here words are kept from both and only echoes are dropped.

public enum MeetingCallAudio {
    /// Speaker keys from the Mac's audio get this prefix, so they never
    /// collide with the microphone's.
    public static let remoteKeyPrefix = "remote-"
    /// `labelSource` of the remote speakers.
    public static let remoteLabelSource = "system-audio"

    // MARK: Timing

    /// Frames to add (positive: pad with silence) or skip (negative: drop
    /// from the next audio) so that a stream that has written `written`
    /// frames is back at `expected`, the frame the reference clock says it
    /// should be at. Differences within `tolerance` are left alone, so
    /// normal buffer jitter never edits the audio; only startup latency,
    /// dropped buffers, pauses and slow drift do.
    public static func clockAdjustment(written: Int, expected: Int, tolerance: Int) -> Int {
        let difference = expected - written
        return abs(difference) > max(0, tolerance) ? difference : 0
    }

    /// Mixes two mono streams sample by sample, `b` starting `offset`
    /// samples into `a` (negative: before it), limited to -1...1. The
    /// result is as long as needed to hold both.
    public static func mix(_ a: [Float], _ b: [Float], offset: Int = 0, gainA: Float = 1, gainB: Float = 1) -> [Float] {
        let start = min(0, offset)
        let end = max(a.count, offset + b.count)
        guard end > start else { return [] }
        var out = [Float](repeating: 0, count: end - start)
        for (i, sample) in a.enumerated() { out[i - start] += sample * gainA }
        for (i, sample) in b.enumerated() { out[i + offset - start] += sample * gainB }
        for i in out.indices { out[i] = min(1, max(-1, out[i])) }
        return out
    }

    // MARK: Echo

    public struct EchoOptions: Sendable {
        /// How far apart (after `lag`) the same word may be on the two
        /// streams and still count as the microphone hearing the speakers.
        public var window: Double
        /// Microphone words closer than this belong to one run of speech.
        public var runGap: Double
        /// A microphone word counts as said while the Mac played speech
        /// when a word of the Mac's audio is this close to it (after `lag`).
        public var activityMargin: Double = 0.3
        /// A run is echo when at least this share of its words matched.
        public var runShare: Double

        public init(window: Double = 0.8, runGap: Double = 0.6, runShare: Double = 0.5) {
            self.window = window
            self.runGap = runGap
            self.runShare = runShare
        }

        public static let standard = EchoOptions()
    }

    /// For each microphone word, whether it is the call playing on the
    /// speakers rather than someone in the room: the same word heard on the
    /// Mac's audio at nearly the same time. `lag` is how much later the
    /// microphone hears the speakers than the Mac plays them (output and
    /// room delay), measured from the recordings when it can be.
    ///
    /// Judged per run of speech, not per word, because the recognizer
    /// hears an echo a little differently from the clean stream: a run that
    /// mostly matches is dropped whole, and a lone matching word inside
    /// the user's own speech ("yes", "right") is kept. A run ends at a
    /// pause on the microphone and also where the Mac's audio starts or
    /// stops speaking, because in a real conversation the far end often
    /// answers without a pause: the owner's sentence and the echo of the
    /// reply must not be judged as one run. Speech while the Mac's audio
    /// is quiet is never echo.
    public static func echoMask(
        mic: [MeetingWord],
        system: [MeetingWord],
        lag: Double = 0,
        options: EchoOptions = .standard
    ) -> [Bool] {
        guard !mic.isEmpty else { return [] }
        guard !system.isEmpty else { return Array(repeating: false, count: mic.count) }
        // System words by token, with their start times sorted.
        var times: [String: [Double]] = [:]
        for word in system {
            let token = MeetingCombiner.token(word.text)
            guard !token.isEmpty else { continue }
            times[token, default: []].append(word.start)
        }
        for key in times.keys { times[key]!.sort() }

        let tokens = mic.map { MeetingCombiner.token($0.text) }
        let matched: [Bool] = zip(mic, tokens).map { word, token in
            guard !token.isEmpty, let starts = times[token] else { return false }
            let target = word.start - lag
            // Nearest system start to `target`.
            var low = 0
            var high = starts.count
            while low < high {
                let mid = (low + high) / 2
                if starts[mid] < target { low = mid + 1 } else { high = mid }
            }
            let candidates = [low - 1, low].filter { starts.indices.contains($0) }
            return candidates.contains { abs(starts[$0] - target) <= options.window }
        }

        // Stretches when the Mac's audio was speaking, merged, on the
        // microphone's timeline.
        var spans: [(start: Double, end: Double)] = []
        for word in system.sorted(by: { $0.start < $1.start }) {
            let start = word.start + lag - options.activityMargin
            let end = max(word.end, word.start) + lag + options.activityMargin
            if let last = spans.last, start <= last.end {
                spans[spans.count - 1].end = max(last.end, end)
            } else {
                spans.append((start, end))
            }
        }
        let active: [Bool] = mic.map { word in
            let end = max(word.end, word.start)
            var low = 0
            var high = spans.count
            while low < high {
                let mid = (low + high) / 2
                if spans[mid].end < word.start { low = mid + 1 } else { high = mid }
            }
            return low < spans.count && spans[low].start <= end
        }

        var mask = [Bool](repeating: false, count: mic.count)
        var runStart = 0
        func closeRun(_ end: Int) {
            guard active[runStart] else { return }
            let indices = (runStart..<end).filter { !tokens[$0].isEmpty }
            guard !indices.isEmpty else { return }
            let hits = indices.filter { matched[$0] }.count
            let share = Double(hits) / Double(indices.count)
            // One word alone is too little to call a run the user's own.
            let isEcho = indices.count == 1 ? hits == 1 : (hits >= 2 && share >= options.runShare)
            // From its first to its last matching word: the recognizer's
            // word times are loose at the edges of speech, so the owner's
            // last word before the reply (or first after it) can land in
            // the run; it never matches, so it is kept.
            if isEcho, let first = indices.first(where: { matched[$0] }), let last = indices.last(where: { matched[$0] }) {
                for i in first...last { mask[i] = true }
            }
        }
        for i in 1..<mic.count where mic[i].start - mic[i - 1].end > options.runGap || active[i] != active[i - 1] {
            closeRun(i)
            runStart = i
        }
        closeRun(mic.count)
        return mask
    }

    // MARK: Merging

    /// The label for remote speaker `index` (0-based) of `count`: a single
    /// remote voice in a one-on-one takes the one attendee's name; others
    /// are "Remote" or "Remote 1", "Remote 2", ...
    public static func remoteLabel(index: Int, count: Int, attendees: [String], oneOnOne: Bool) -> String {
        if count == 1 {
            if oneOnOne, attendees.count == 1, let name = attendees.first?.trimmingCharacters(in: .whitespaces), !name.isEmpty {
                return name
            }
            return "Remote"
        }
        return "Remote \(index + 1)"
    }

    /// One transcript from the microphone's (`local`, already assembled
    /// without its echo words) and the Mac audio's (`remote`). Remote
    /// speakers get `remoteKeyPrefix` keys and remote labels, never the
    /// owner flag; turns and words from both go on one timeline.
    public static func merge(
        local: MeetingTranscript,
        remote: MeetingTranscript,
        attendees: [String] = [],
        oneOnOne: Bool = false
    ) -> MeetingTranscript {
        var merged = local
        // Remote speakers in order of first appearance.
        var order: [String] = []
        for turn in remote.turns.sorted(by: { $0.start < $1.start }) where !order.contains(turn.speakerKey) {
            order.append(turn.speakerKey)
        }
        let remoteSpeakers: [MeetingSpeaker] = order.enumerated().map { index, key in
            var speaker = remote.speaker(key) ?? MeetingSpeaker(key: key, label: "")
            speaker.key = remoteKeyPrefix + key
            speaker.label = remoteLabel(index: index, count: order.count, attendees: attendees, oneOnOne: oneOnOne)
            speaker.isOwner = false
            speaker.ownerSimilarity = nil
            speaker.labelSource = remoteLabelSource
            return speaker
        }
        let remoteTurns = remote.turns.map { turn -> MeetingTurn in
            var turn = turn
            turn.speakerKey = remoteKeyPrefix + turn.speakerKey
            return turn
        }
        merged.speakers = local.speakers + remoteSpeakers
        merged.turns = (local.turns + remoteTurns).sorted {
            $0.start == $1.start ? $0.end < $1.end : $0.start < $1.start
        }
        if local.words != nil || remote.words != nil {
            merged.words = ((local.words ?? []) + (remote.words ?? [])).sorted { $0.start < $1.start }
        }
        merged.durationSeconds = max(local.durationSeconds, remote.durationSeconds)
        for warning in remote.warnings where !merged.warnings.contains(warning) {
            merged.warnings.append(warning)
        }
        let localEngine = local.engine.diarization ?? "none"
        let remoteEngine = remote.engine.diarization ?? "none"
        merged.engine.diarization = "microphone: \(localEngine); this Mac's audio: \(remoteEngine)"
        let used = Set(merged.turns.map(\.speakerKey))
        merged.speakers.removeAll { !used.contains($0.key) && !$0.isOwner }
        merged.refreshSpeakingSeconds()
        return merged
    }
}
