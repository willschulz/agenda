import Foundation

@testable import AgendaMeetingCore

/// A synthetic two-person meeting, recorded on two phones: each phone sits
/// in front of its owner, so it hears its owner loudly and the other person
/// faintly, and knows only its owner's name.
enum SharedMeetingFixtures {
    static let script: [(speaker: Int, text: String)] = [
        (0, "thanks for making time today we should go through the survey results"),
        (1, "sure the main effect holds up but the subgroup estimates are noisy"),
        (0, "then keep the subgroups in the appendix and lead with the main figure"),
        (1, "agreed I can redo the figure this week with the new colors"),
    ]
    static let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    /// The recording made by person `owner` (0 = host, 1 = guest): a
    /// transcript with timed words and the owner's own voice named, plus
    /// its level envelope at 100 frames a second.
    static func recording(owner: Int, ownerName: String, delay: Double = 0) -> (MeetingTranscript, [Float]) {
        let keys = owner == 0 ? ["H1", "H2"] : ["G2", "G1"]
        var words: [MeetingWord] = []
        var turns: [MeetingTurn] = []
        var spans: [(Int, Double, Double)] = []
        var t = 0.5
        for item in script {
            let start = t
            var text = ""
            for w in item.text.split(separator: " ") {
                words.append(MeetingWord(text: " " + w, start: t - delay, end: t - delay + 0.3))
                text += " " + w
                t += 0.4
            }
            turns.append(MeetingTurn(speakerKey: keys[item.speaker], start: start - delay, end: t - delay,
                                     text: text.trimmingCharacters(in: .whitespaces)))
            spans.append((item.speaker, start - delay, t - delay))
            t += 1.0
        }
        let frames = Int((t - delay + 1) * 100)
        var levels = [Float](repeating: -60, count: frames)
        for (speaker, a, b) in spans {
            let level: Float = speaker == owner ? -20 : -38
            let lo = max(0, Int(a * 100)), hi = min(frames, Int(b * 100))
            if lo < hi { for f in lo..<hi { levels[f] = level } }
        }
        let speakers = keys.enumerated().map { index, key in
            index == owner
                ? MeetingSpeaker(key: key, label: ownerName, isOwner: true, labelSource: "voice-profile")
                : MeetingSpeaker(key: key, label: "Speaker 2", labelSource: "default")
        }
        var transcript = MeetingTranscript(
            meetingID: "local-\(owner)", title: "Private title \(owner)", startedAt: t0.addingTimeInterval(delay),
            durationSeconds: t - delay, projectStableID: "private-project", projectName: "Private project",
            attendees: ["Someone typed"], speakers: speakers, turns: turns,
            bookmarks: [MeetingBookmark(time: 1, label: "private bookmark")], notes: "private notes",
            engine: MeetingEngineInfo(transcription: "test", locale: "en_US"), recordedOn: "iphone")
        transcript.words = words
        return (transcript, levels)
    }

    /// Three people, six turns each way round the table, about 16 s.
    static let threeScript: [(speaker: Int, text: String)] = [
        (0, "welcome both of you we have three things to cover today"),
        (1, "first the pilot numbers came back better than expected"),
        (2, "good then the second item is the budget for next term"),
        (0, "we can move some money from travel into the panel"),
        (1, "that works if the panel starts before the spring break"),
        (2, "last item who writes the summary for the group this week"),
    ]

    /// Person `owner`'s recording (0 = host) of the three-person meeting:
    /// its owner named and loud, the other two quieter and unnamed.
    static func threeVoices(owner: Int, ownerName: String, delay: Double = 0) -> (MeetingTranscript, [Float]) {
        let keys = (0..<3).map { "P\(owner)-\($0)" }
        var words: [MeetingWord] = []
        var turns: [MeetingTurn] = []
        var spans: [(Int, Double, Double)] = []
        var t = 0.5
        for item in threeScript {
            let start = t
            var text = ""
            for w in item.text.split(separator: " ") {
                words.append(MeetingWord(text: " " + w, start: t - delay, end: t - delay + 0.3))
                text += " " + w
                t += 0.4
            }
            turns.append(MeetingTurn(speakerKey: keys[item.speaker], start: start - delay, end: t - delay,
                                     text: text.trimmingCharacters(in: .whitespaces)))
            spans.append((item.speaker, start - delay, t - delay))
            t += 1.0
        }
        let frames = Int((t - delay + 1) * 100)
        var levels = [Float](repeating: -60, count: frames)
        for (speaker, a, b) in spans {
            let level: Float = speaker == owner ? -20 : -36 - Float(speaker)
            let lo = max(0, Int(a * 100)), hi = min(frames, Int(b * 100))
            if lo < hi { for f in lo..<hi { levels[f] = level } }
        }
        var number = 1
        let speakers = (0..<3).map { index -> MeetingSpeaker in
            if index == owner {
                return MeetingSpeaker(key: keys[index], label: ownerName, isOwner: true, labelSource: "voice-profile")
            }
            number += 1
            return MeetingSpeaker(key: keys[index], label: "Speaker \(number)", labelSource: "default")
        }
        var transcript = MeetingTranscript(
            meetingID: "local-\(owner)", title: "Private title \(owner)", startedAt: t0.addingTimeInterval(delay),
            durationSeconds: t - delay, projectStableID: "private-project", projectName: "Private project",
            attendees: ["Someone typed"], speakers: speakers, turns: turns, notes: "private notes",
            engine: MeetingEngineInfo(transcription: "test", locale: "en_US"), recordedOn: "iphone")
        transcript.words = words
        return (transcript, levels)
    }
}
