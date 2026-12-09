import XCTest
@testable import AgendaMeetingCore

final class MeetingCombinerTests: XCTestCase {
    // Two people, one line each, then one line each again; words 0.4 s apart.
    private let script: [(speaker: Int, text: String)] = [
        (0, "thanks for making time today we should go through the survey results"),
        (1, "sure the main effect holds up but the subgroup estimates are noisy"),
        (0, "then keep the subgroups in the appendix and lead with the main figure"),
        (1, "agreed I can redo the figure this week with the new colors"),
    ]

    /// Words for one device, on its own timeline (`delay` seconds after the
    /// combined origin), with `edit` changing what it heard.
    private func device(
        _ id: String,
        keys: [String],
        delay: Double,
        edit: (Int, Int, String) -> String? = { _, _, w in w },
        loudSpeaker: Int?,
        startedAt: Date
    ) -> MeetingCombineInput {
        var words: [MeetingWord] = []
        var owners: [String] = []
        var levels = [Float](repeating: -60, count: 0)
        var t = 0.5
        var spans: [(Int, Double, Double)] = []
        for (line, item) in script.enumerated() {
            let start = t
            for (i, w) in item.text.split(separator: " ").enumerated() {
                if let heard = edit(line, i, String(w)) {
                    for part in heard.split(separator: " ") {
                        words.append(MeetingWord(text: " " + part, start: t - delay, end: t - delay + 0.3))
                        owners.append(keys[item.speaker])
                    }
                }
                t += 0.4
            }
            spans.append((item.speaker, start, t))
            t += 1.0
        }
        let frames = Int((t - delay + 1) * 100)
        levels = [Float](repeating: -60, count: frames)
        for (speaker, a, b) in spans {
            let level: Float = loudSpeaker == nil ? -30 : (speaker == loudSpeaker ? -20 : -38)
            for f in max(0, Int((a - delay) * 100))..<min(frames, Int((b - delay) * 100)) { levels[f] = level }
        }
        let start = words.drop(while: { $0.start < 0 })
        let kept = Array(start)
        let keptOwners = Array(owners.suffix(kept.count))
        return MeetingCombineInput(
            recordingID: id,
            device: id,
            startedAt: startedAt,
            words: kept,
            wordSpeakers: keptOwners,
            speakers: keys.enumerated().map { MeetingSpeaker(key: $0.element, label: "Speaker \($0.offset + 1)") },
            separated: true,
            levels: levels
        )
    }

    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func testOffsetPutsWordsOnOneTimelineAndAgreementIsHigh() {
        let phone = device("iPhone", keys: ["S1", "S2"], delay: 0, loudSpeaker: 0, startedAt: t0)
        let mac = device("Mac", keys: ["M1", "M2"], delay: 1.7, loudSpeaker: 1, startedAt: t0.addingTimeInterval(1))
        let combined = MeetingCombiner.combine([phone, mac], title: "Sync", offsets: [0, 1.7], offsetSources: ["reference", "audio"])
        XCTAssertEqual(combined.passages, [])
        XCTAssertGreaterThan(combined.agreement, 0.95)
        XCTAssertEqual(combined.turns.count, 4)
        // Speakers matched across devices by the words they share.
        let s1 = combined.speakers.first { $0.key == "S1" }
        XCTAssertEqual(s1?.keysByRecording["Mac"], "M1")
        XCTAssertEqual(s1?.nearestDevice, "iPhone")
        XCTAssertEqual(combined.speakers.first { $0.key == "S2" }?.nearestDevice, "Mac")
    }

    func testWhatOnlyOneDeviceHeardFillsTheGap() {
        // The phone missed "the subgroup estimates" entirely.
        let phone = device("iPhone", keys: ["S1", "S2"], delay: 0, edit: { line, i, w in
            line == 1 && (7...9).contains(i) ? nil : w
        }, loudSpeaker: nil, startedAt: t0)
        let mac = device("Mac", keys: ["M1", "M2"], delay: 0, loudSpeaker: nil, startedAt: t0)
        let combined = MeetingCombiner.combine([phone, mac], title: "Sync", offsets: [0, 0])
        XCTAssertEqual(combined.passages.count, 1)
        XCTAssertEqual(combined.passages[0].status, .settled)
        XCTAssertEqual(combined.passages[0].chosen, "the subgroup estimates")
        XCTAssertTrue(combined.turns[1].text.contains("but the subgroup estimates are noisy"), combined.turns[1].text)
    }

    func testTheDeviceNearerTheSpeakerSettlesADisagreement() {
        // Speaker 2 sits by the Mac; the phone mishears one of their words.
        let phone = device("iPhone", keys: ["S1", "S2"], delay: 0, edit: { line, i, w in
            line == 3 && i == 5 ? "video" : w
        }, loudSpeaker: 0, startedAt: t0)
        let mac = device("Mac", keys: ["M1", "M2"], delay: 0, loudSpeaker: 1, startedAt: t0)
        let combined = MeetingCombiner.combine([phone, mac], title: "Sync", offsets: [0, 0])
        XCTAssertEqual(combined.passages.count, 1)
        let passage = combined.passages[0]
        XCTAssertEqual(passage.status, .settled)
        XCTAssertEqual(passage.chosen, "figure")
        XCTAssertTrue(passage.reason.contains("Mac is nearer"), passage.reason)
        XCTAssertEqual(Set(passage.readings.map(\.text)), ["video", "figure"])
        XCTAssertTrue(combined.turns[3].text.contains("redo the figure this week"))
        XCTAssertFalse(combined.turns[3].text.contains("video"))
    }

    func testADisagreementNeitherSettlesStaysOpenWithBothReadings() {
        let phone = device("iPhone", keys: ["S1", "S2"], delay: 0, edit: { line, i, w in
            line == 1 && i == 3 ? "male" : w
        }, loudSpeaker: nil, startedAt: t0)
        let mac = device("Mac", keys: ["M1", "M2"], delay: 0, edit: { line, i, w in
            line == 1 && i == 3 ? "mean" : w
        }, loudSpeaker: nil, startedAt: t0)
        let combined = MeetingCombiner.combine([phone, mac], title: "Sync", offsets: [0, 0])
        XCTAssertEqual(combined.openPassages.count, 1)
        let open = combined.openPassages[0]
        XCTAssertEqual(open.readings.map(\.text), ["male", "mean"])
        XCTAssertEqual(open.speakerKey, "S2")
        let markdown = MeetingCombinedMarkdown.render(combined)
        XCTAssertTrue(markdown.contains("⟦iPhone: male | Mac: mean⟧"), markdown)
        XCTAssertTrue(markdown.contains("## Open questions"))
    }

    func testTheOwnersNameComesFromTheirOwnDevice() {
        var phone = device("iPhone", keys: ["S1", "S2"], delay: 0, loudSpeaker: 0, startedAt: t0)
        phone.speakers[0] = MeetingSpeaker(key: "S1", label: "Sam", isOwner: true, labelSource: "owner")
        var mac = device("Mac", keys: ["M1", "M2"], delay: 0, loudSpeaker: 1, startedAt: t0)
        mac.speakers[1] = MeetingSpeaker(key: "M2", label: "Robin", isOwner: true, labelSource: "owner")
        let combined = MeetingCombiner.combine([phone, mac], title: "Sync", offsets: [0, 0])
        XCTAssertEqual(combined.speakers.map(\.label).sorted(), ["Robin", "Sam"])
    }

    func testCombinedRoundTripsThroughJSON() throws {
        let phone = device("iPhone", keys: ["S1", "S2"], delay: 0, edit: { line, i, w in
            line == 1 && i == 3 ? "male" : w
        }, loudSpeaker: nil, startedAt: t0)
        let mac = device("Mac", keys: ["M1", "M2"], delay: 0, loudSpeaker: nil, startedAt: t0)
        let combined = MeetingCombiner.combine([phone, mac], title: "Sync", offsets: [0, 0])
        let data = try MeetingCloudRecord.encoder().encode(combined)
        XCTAssertEqual(try MeetingCloudRecord.decoder().decode(MeetingCombined.self, from: data), combined)
    }
}
