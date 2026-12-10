import XCTest
@testable import AgendaMeetingCore

final class MeetingSentenceRecheckTests: XCTestCase {
    private func words(_ spec: [(String, Double, Double)]) -> [MeetingWord] {
        spec.map { MeetingWord(text: $0.0, start: $0.1, end: $0.2) }
    }

    // Two made-up voices, and something a little off each.
    private let voiceA: [Float] = [1, 0, 0, 0]
    private let voiceB: [Float] = [0, 1, 0, 0]
    private func near(_ voice: [Float], _ noise: Float = 0.2) -> [Float] {
        zip(voice, [noise, noise, noise, 0]).map { $0 + $1 }
    }

    /// A long turn by A with B's short reply folded into the same diarizer
    /// segment, then A again.
    private func foldedReply() -> (words: [MeetingWord], segments: [MeetingSpeakerSegment]) {
        let w = words([
            (" We", 0.0, 0.3), (" doubled", 0.3, 0.8), (" the", 0.8, 0.9), (" sample", 0.9, 1.4),
            (" this", 1.4, 1.6), (" year.", 1.6, 2.2),
            (" By", 2.4, 2.6), (" how", 2.6, 2.8), (" much?", 2.8, 3.2),
            (" Almost", 3.5, 3.9), (" tenfold,", 3.9, 4.5), (" if", 4.5, 4.6), (" you", 4.6, 4.7),
            (" count", 4.7, 5.0), (" both", 5.0, 5.2), (" waves.", 5.2, 5.8),
        ])
        return (w, [MeetingSpeakerSegment(speakerKey: "A", start: 0, end: 6)])
    }

    func testUnitsSplitAtSentenceEndsPausesAndSpeakerChanges() {
        let w = words([
            (" One", 0, 0.3), (" two.", 0.3, 0.6),
            (" Three", 0.7, 1.0), (" four", 1.5, 1.8),
            (" five", 1.8, 2.0), (" six", 2.0, 2.3),
        ])
        let units = MeetingSentenceRecheck.units(words: w, speakers: ["A", "A", "A", "A", "B", "B"])
        XCTAssertEqual(units.map(\.words), [0..<2, 2..<3, 3..<4, 4..<6])
        XCTAssertEqual(units.map(\.speakerKey), ["A", "A", "A", "B"])
    }

    func testStretchedFirstWordIsJudgedByItsEnd() {
        let w = words([(" Okay.", 0, 2.0)])
        let units = MeetingSentenceRecheck.units(words: w, speakers: ["A"])
        XCTAssertEqual(units[0].start, 1.2, accuracy: 1e-9)
    }

    func testShortTurnThatSoundsLikeTheOtherSpeakerMoves() {
        let (w, segments) = foldedReply()
        let speakers = MeetingAligner.wordSpeakers(words: w, segments: segments + [
            MeetingSpeakerSegment(speakerKey: "B", start: 7, end: 9),
        ])
        var units = MeetingSentenceRecheck.units(words: w, speakers: speakers)
        XCTAssertEqual(units.map(\.words), [0..<6, 6..<9, 9..<16])
        // B speaks elsewhere in the meeting, long enough to define the voice.
        units.append(.init(words: 16..<17, start: 7, end: 9, speakerKey: "B"))
        let keys = MeetingSentenceRecheck.decide(
            units: units,
            embeddings: [near(voiceA), near(voiceB), near(voiceA), voiceB]
        )
        XCTAssertEqual(keys, ["A", "B", "A", "B"])

        let repainted = MeetingSentenceRecheck.repaint(segments: segments, units: units, keys: keys)
        let turns = MeetingAligner.turns(words: w, segments: repainted)
        XCTAssertEqual(turns.map(\.speakerKey), ["A", "B", "A"])
        XCTAssertEqual(turns.map(\.text), [
            "We doubled the sample this year.", "By how much?", "Almost tenfold, if you count both waves.",
        ])
    }

    func testUnclearOrLongUnitsStay() {
        let units: [MeetingSentenceRecheck.Unit] = [
            .init(words: 0..<1, start: 0, end: 3, speakerKey: "A"),
            // Halfway between the voices: not clearly B's.
            .init(words: 1..<2, start: 3.2, end: 4, speakerKey: "A"),
            // Sounds like B but is long: the diarizer is trusted there.
            .init(words: 2..<3, start: 4.2, end: 12, speakerKey: "A"),
            .init(words: 3..<4, start: 13, end: 16, speakerKey: "B"),
            // Too short to embed.
            .init(words: 4..<5, start: 16.2, end: 16.4, speakerKey: "B"),
        ]
        let keys = MeetingSentenceRecheck.decide(
            units: units,
            embeddings: [voiceA, [0.7, 0.68, 0, 0], near(voiceB), voiceB, nil]
        )
        XCTAssertEqual(keys, ["A", "A", "A", "B", "B"])
    }

    func testOneSpeakerMeansNothingMoves() {
        let units: [MeetingSentenceRecheck.Unit] = [
            .init(words: 0..<1, start: 0, end: 3, speakerKey: "A"),
            .init(words: 1..<2, start: 3.2, end: 4, speakerKey: "A"),
        ]
        XCTAssertEqual(
            MeetingSentenceRecheck.decide(units: units, embeddings: [voiceA, voiceB]),
            ["A", "A"]
        )
    }

    func testRepaintCarvesTheUnitOutOfOverlappingSegments() {
        let segments = [
            MeetingSpeakerSegment(speakerKey: "A", start: 0, end: 5),
            MeetingSpeakerSegment(speakerKey: "B", start: 6, end: 8),
        ]
        let units: [MeetingSentenceRecheck.Unit] = [.init(words: 0..<1, start: 2, end: 3, speakerKey: "A")]
        let painted = MeetingSentenceRecheck.repaint(segments: segments, units: units, keys: ["B"])
        XCTAssertEqual(painted, [
            MeetingSpeakerSegment(speakerKey: "A", start: 0, end: 2),
            MeetingSpeakerSegment(speakerKey: "B", start: 2, end: 3),
            MeetingSpeakerSegment(speakerKey: "A", start: 3, end: 5),
            MeetingSpeakerSegment(speakerKey: "B", start: 6, end: 8),
        ])
    }
}
