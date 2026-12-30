import AgendaMeetingCore
import Foundation
import XCTest

final class MeetingCallAudioTests: XCTestCase {
    /// Words of `text`, 0.4 s apart from `start`, each 0.3 s long.
    private func words(_ text: String, from start: Double) -> [MeetingWord] {
        text.split(separator: " ").enumerated().map { i, w in
            MeetingWord(text: " " + w, start: start + Double(i) * 0.4, end: start + Double(i) * 0.4 + 0.3)
        }
    }

    // MARK: Timing

    func testClockAdjustmentIgnoresJitterButFixesLatencyAndDrift() {
        XCTAssertEqual(MeetingCallAudio.clockAdjustment(written: 16_000, expected: 16_100, tolerance: 800), 0)
        XCTAssertEqual(MeetingCallAudio.clockAdjustment(written: 16_000, expected: 15_500, tolerance: 800), 0)
        // Started 0.25 s after the microphone: pad.
        XCTAssertEqual(MeetingCallAudio.clockAdjustment(written: 0, expected: 4_000, tolerance: 800), 4_000)
        // Ran 0.1 s ahead (drift): skip.
        XCTAssertEqual(MeetingCallAudio.clockAdjustment(written: 17_600, expected: 16_000, tolerance: 800), -1_600)
    }

    func testMixAddsWithOffsetAndLimits() {
        let a: [Float] = [0.5, 0.5, 0.5]
        let b: [Float] = [0.25, 0.75]
        XCTAssertEqual(MeetingCallAudio.mix(a, b), [0.75, 1, 0.5])
        XCTAssertEqual(MeetingCallAudio.mix(a, b, offset: 2), [0.5, 0.5, 0.75, 0.75])
        XCTAssertEqual(MeetingCallAudio.mix(a, b, offset: -1), [0.25, 1, 0.5, 0.5])
        XCTAssertEqual(MeetingCallAudio.mix([], []), [])
        XCTAssertEqual(MeetingCallAudio.mix([-0.9], [-0.9]), [-1])
    }

    // MARK: Echo

    func testHeadphonesNothingIsEcho() {
        let mic = words("I think we should ship it on Friday", from: 0)
        let system = words("sounds good to me let us do that", from: 4)
        XCTAssertEqual(MeetingCallAudio.echoMask(mic: mic, system: system), Array(repeating: false, count: mic.count))
    }

    func testSpeakersEchoIsDroppedEvenWhenHeardSlightlyDifferently() {
        let remoteLine = "the subgroup estimates are noisy but the main effect holds"
        let system = words(remoteLine, from: 10)
        // The mic hears it 0.15 s later, and mishears two words.
        var echo = words(remoteLine, from: 10.15)
        echo[1] = MeetingWord(text: " sub", start: echo[1].start, end: echo[1].end)
        echo[6] = MeetingWord(text: " bat", start: echo[6].start, end: echo[6].end)
        // The user speaks after a pause.
        let own = words("then put them in the appendix", from: 16)
        let mask = MeetingCallAudio.echoMask(mic: echo + own, system: system, lag: 0.15)
        XCTAssertEqual(Array(mask.prefix(echo.count)), Array(repeating: true, count: echo.count))
        XCTAssertEqual(Array(mask.suffix(own.count)), Array(repeating: false, count: own.count))
    }

    func testEchoOfAReplyWithoutAPauseIsStillDropped() {
        // Found with real recognition of a synthetic call: the far end
        // answered 0.1 s after the owner stopped, so the microphone heard
        // one unbroken run (the owner's question, then the reply's echo,
        // then the owner again) where under half the words matched.
        let question = words("hi Robin can you hear me lets go over the budget for the spring study", from: 0)
        let reply = words("yes loud and clear the main effect holds but the subgroups are noisy", from: 6.1)
        let echo = words("yes loud and clear the main effect holds but the subgroups are noisy", from: 6.25)
        let after = words("agreed I will draft the summary tonight", from: echo.last!.end + 0.5)
        let mic = question + echo + after
        let mask = MeetingCallAudio.echoMask(mic: mic, system: reply, lag: 0.15)
        XCTAssertEqual(mask, question.map { _ in false } + echo.map { _ in true } + after.map { _ in false })
    }

    func testOwnersWordsTouchingTheEchoAreKept() {
        // Real recognizer times: the owner's last word before the reply
        // and first word after it overlap the Mac's speech by a little.
        let reply = words("yes loud and clear the main effect holds", from: 4.3)
        let echo = words("yes loud and clear the main effect holds", from: 4.45)
        let before = [MeetingWord(text: " study.", start: 3.9, end: 4.38)]
        let after = [MeetingWord(text: " Agreed.", start: echo.last!.end + 0.05, end: echo.last!.end + 0.6)]
        let mask = MeetingCallAudio.echoMask(mic: before + echo + after, system: reply, lag: 0.15)
        XCTAssertEqual(mask, [false] + echo.map { _ in true } + [false])
    }

    func testSpeechWhileTheMacIsQuietIsNeverEcho() {
        let system = words("the budget", from: 20)
        let mic = words("the budget is fine", from: 2)
        XCTAssertEqual(MeetingCallAudio.echoMask(mic: mic, system: system), [false, false, false, false])
    }

    func testOwnSentenceSharingAWordWithTheCallIsKept() {
        let system = words("so the deadline is Friday", from: 0)
        // The user's own sentence shares "Friday" at about the same time.
        let mic = words("wait which Friday do you mean", from: 1.2)
        let mask = MeetingCallAudio.echoMask(mic: mic, system: system)
        XCTAssertFalse(mask.contains(true))
    }

    func testLagLinesUpADelayedEcho() {
        let system = words("can everyone see my screen now", from: 5)
        let mic = words("can everyone see my screen now", from: 6.5)
        XCTAssertFalse(MeetingCallAudio.echoMask(mic: mic, system: system, lag: 0).contains(true))
        XCTAssertFalse(MeetingCallAudio.echoMask(mic: mic, system: system, lag: 1.5).contains(false))
    }

    func testEmptyStreams() {
        XCTAssertEqual(MeetingCallAudio.echoMask(mic: [], system: words("hello", from: 0)), [])
        XCTAssertEqual(MeetingCallAudio.echoMask(mic: words("hello there", from: 0), system: []), [false, false])
    }

    // MARK: Merging

    private func transcript(speakers: [MeetingSpeaker], turns: [MeetingTurn], words: [MeetingWord], diarization: String?) -> MeetingTranscript {
        var t = MeetingTranscript(
            meetingID: "m", title: "Call", startedAt: Date(timeIntervalSince1970: 1_800_000_000),
            durationSeconds: 30, speakers: speakers, turns: turns,
            engine: MeetingEngineInfo(transcription: "test", diarization: diarization, locale: "en_US")
        )
        t.words = words
        return t
    }

    func testMergeLabelsTheMacsAudioAsRemoteAndInterleavesTurns() {
        let local = transcript(
            speakers: [MeetingSpeaker(key: "owner", label: "Sam", isOwner: true, labelSource: "just-me")],
            turns: [
                MeetingTurn(id: "a", speakerKey: "owner", start: 0, end: 3, text: "Hi, can you hear me?"),
                MeetingTurn(id: "c", speakerKey: "owner", start: 8, end: 10, text: "Great."),
            ],
            words: words("hi can you hear me", from: 0),
            diarization: "none (just me)"
        )
        let remote = transcript(
            speakers: [MeetingSpeaker(key: "unknown", label: "Unknown speaker")],
            turns: [MeetingTurn(id: "b", speakerKey: "unknown", start: 4, end: 7, text: "Yes, loud and clear.")],
            words: words("yes loud and clear", from: 4),
            diarization: nil
        )
        let merged = MeetingCallAudio.merge(local: local, remote: remote, attendees: ["Robin"], oneOnOne: true)
        XCTAssertEqual(merged.turns.map(\.id), ["a", "b", "c"])
        XCTAssertEqual(merged.turns[1].speakerKey, "remote-unknown")
        XCTAssertEqual(merged.speakers.map(\.label), ["Sam", "Robin"])
        XCTAssertEqual(merged.speakers.filter(\.isOwner).map(\.key), ["owner"])
        XCTAssertEqual(merged.speaker("remote-unknown")?.labelSource, MeetingCallAudio.remoteLabelSource)
        XCTAssertEqual(merged.speaker("remote-unknown")?.speakingSeconds, 3)
        XCTAssertEqual(merged.words?.count, 9)
        XCTAssertEqual(merged.words?.map(\.start), merged.words?.map(\.start).sorted())
        XCTAssertEqual(merged.engine.diarization, "microphone: none (just me); this Mac's audio: none")
    }

    func testSeveralRemoteVoicesAreNumberedInOrderOfFirstTurn() {
        let local = transcript(speakers: [], turns: [], words: [], diarization: nil)
        let remote = transcript(
            speakers: [MeetingSpeaker(key: "S1", label: "Speaker 1"), MeetingSpeaker(key: "S2", label: "Speaker 2")],
            turns: [
                MeetingTurn(id: "x", speakerKey: "S2", start: 1, end: 2, text: "First."),
                MeetingTurn(id: "y", speakerKey: "S1", start: 3, end: 4, text: "Second."),
            ],
            words: [],
            diarization: "test"
        )
        let merged = MeetingCallAudio.merge(local: local, remote: remote, attendees: ["Robin", "Kim"])
        XCTAssertEqual(merged.speaker("remote-S2")?.label, "Remote 1")
        XCTAssertEqual(merged.speaker("remote-S1")?.label, "Remote 2")
    }

    func testRemoteLabel() {
        XCTAssertEqual(MeetingCallAudio.remoteLabel(index: 0, count: 1, attendees: ["Robin"], oneOnOne: true), "Robin")
        XCTAssertEqual(MeetingCallAudio.remoteLabel(index: 0, count: 1, attendees: ["Robin", "Kim"], oneOnOne: false), "Remote")
        XCTAssertEqual(MeetingCallAudio.remoteLabel(index: 0, count: 1, attendees: [], oneOnOne: true), "Remote")
        XCTAssertEqual(MeetingCallAudio.remoteLabel(index: 2, count: 3, attendees: [], oneOnOne: false), "Remote 3")
    }

    func testOlderJobsWithoutSystemAudioStillDecode() throws {
        let json = """
        {"meetingID":"m","audioPath":"/a.wav","title":"T","startedAt":"2027-01-15T08:00:00Z",
         "durationSeconds":1,"attendees":[],"ownerLabel":"Me","bookmarks":[],"notes":"",
         "localeIdentifier":"en_US","outputPath":"/o","artifactsPath":"/p","reuseArtifacts":false}
        """
        let job = try MeetingCloudRecord.decoder().decode(MeetingHelperJob.self, from: Data(json.utf8))
        XCTAssertNil(job.systemAudioPath)
        XCTAssertNil(job.systemArtifactsPath)
    }
}
