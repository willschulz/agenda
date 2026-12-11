import CloudKit
import XCTest
@testable import AgendaMeetingCore

final class MeetingAlignerTests: XCTestCase {
    private func words(_ spec: [(String, Double, Double)]) -> [MeetingWord] {
        spec.map { MeetingWord(text: $0.0, start: $0.1, end: $0.2) }
    }

    func testWordsFollowOverlappingSegments() {
        let w = words([
            (" Hi", 0.0, 0.3), (" Alex.", 0.3, 0.8),
            (" Hey", 1.2, 1.5), (" Sam.", 1.5, 2.0),
        ])
        let segments = [
            MeetingSpeakerSegment(speakerKey: "A", start: 0, end: 1.0),
            MeetingSpeakerSegment(speakerKey: "B", start: 1.1, end: 2.2),
        ]
        let turns = MeetingAligner.turns(words: w, segments: segments)
        XCTAssertEqual(turns.map(\.speakerKey), ["A", "B"])
        XCTAssertEqual(turns.map(\.text), ["Hi Alex.", "Hey Sam."])
        XCTAssertEqual(turns[1].start, 1.2)
    }

    func testWordInGapTakesNearestSegment() {
        let w = words([(" one", 0, 0.4), (" two", 1.05, 1.3), (" three", 2.0, 2.4)])
        let segments = [
            MeetingSpeakerSegment(speakerKey: "A", start: 0, end: 0.5),
            MeetingSpeakerSegment(speakerKey: "B", start: 1.5, end: 2.5),
        ]
        // "two" is 0.55 s after A ends and 0.2 s before B starts: B.
        XCTAssertEqual(
            MeetingAligner.assignSpeakers(words: w, segments: segments),
            ["A", "B", "B"]
        )
    }

    func testNoSegmentsGivesUnknownSpeaker() {
        let w = words([(" a", 0, 1), (" b", 1, 2)])
        let turns = MeetingAligner.turns(words: w, segments: [])
        XCTAssertEqual(turns.count, 1)
        XCTAssertEqual(turns[0].speakerKey, MeetingAligner.unknownSpeakerKey)
    }

    func testShortBlipBetweenSameSpeakerIsSmoothed() {
        let w = words([
            (" I", 0, 0.2), (" think", 0.2, 0.5), (" so", 0.5, 0.6),
            (" and", 0.6, 0.8), (" then", 0.8, 1.0),
        ])
        let segments = [
            MeetingSpeakerSegment(speakerKey: "A", start: 0, end: 0.52),
            MeetingSpeakerSegment(speakerKey: "B", start: 0.52, end: 0.62),
            MeetingSpeakerSegment(speakerKey: "A", start: 0.62, end: 1.2),
        ]
        let turns = MeetingAligner.turns(words: w, segments: segments)
        XCTAssertEqual(turns.count, 1)
        XCTAssertEqual(turns[0].text, "I think so and then")
    }

    func testSpeakerChangeInMidSentenceMovesToTheSentenceEnd() {
        // Shapes seen in a real meeting: the next speaker's segment starts
        // while the previous one is finishing a sentence.
        let w = words([
            (" not", 0.0, 0.1), (" going", 0.1, 0.3), (" to", 0.3, 0.4), (" post", 0.4, 0.6),
            (" it", 0.6, 0.8), (" online.", 0.8, 1.2),
            (" Yeah,", 1.3, 1.8), (" I", 1.8, 1.9), (" agree.", 1.9, 2.3),
        ])
        let segments = [
            MeetingSpeakerSegment(speakerKey: "A", start: 0, end: 0.66),
            MeetingSpeakerSegment(speakerKey: "B", start: 0.5, end: 2.5),
        ]
        let turns = MeetingAligner.turns(words: w, segments: segments)
        XCTAssertEqual(turns.map(\.text), ["not going to post it online.", "Yeah, I agree."])
        XCTAssertEqual(turns.map(\.speakerKey), ["A", "B"])
    }

    func testStretchedLastWordStaysWithItsSentence() {
        // "study." is timed over the pause after it, into the reply.
        let w = words([
            (" dirt", 0.0, 0.9), (" simple,", 0.9, 1.5), (" um,", 1.5, 2.1), (" study.", 2.1, 3.6),
            (" Yeah,", 3.7, 4.4), (" more", 4.4, 4.6), (" data.", 4.6, 5.0),
        ])
        let segments = [
            MeetingSpeakerSegment(speakerKey: "A", start: 0, end: 2.3),
            MeetingSpeakerSegment(speakerKey: "B", start: 3.85, end: 5.2),
        ]
        let turns = MeetingAligner.turns(words: w, segments: segments)
        XCTAssertEqual(turns.map(\.text), ["dirt simple, um, study.", "Yeah, more data."])
    }

    func testRealTurnChangesAreKept() {
        // A clean change after a sentence end, and a reply that starts
        // mid-sentence but well clear of the previous speaker, stay put.
        let w = words([
            (" Ready?", 0.0, 0.5), (" Yes.", 0.75, 1.2),
            (" So", 1.4, 1.6), (" we", 1.6, 1.8),
            (" Wait,", 3.0, 3.3), (" no.", 3.3, 3.6),
        ])
        let segments = [
            MeetingSpeakerSegment(speakerKey: "A", start: 0, end: 0.6),
            MeetingSpeakerSegment(speakerKey: "B", start: 0.7, end: 1.25),
            MeetingSpeakerSegment(speakerKey: "A", start: 1.3, end: 1.9),
            MeetingSpeakerSegment(speakerKey: "B", start: 2.9, end: 3.8),
        ]
        XCTAssertEqual(
            MeetingAligner.turns(words: w, segments: segments).map(\.speakerKey),
            ["A", "B", "A", "B"]
        )
    }

    func testLongPauseStartsNewParagraph() {
        let w = words([(" first.", 0, 1), (" second.", 10, 11)])
        let segments = [MeetingSpeakerSegment(speakerKey: "A", start: 0, end: 12)]
        XCTAssertEqual(MeetingAligner.turns(words: w, segments: segments).count, 2)
    }

    func testBareTokensGetSpacesButPunctuationAttaches() {
        let w = words([("Hello", 0, 0.2), (",", 0.2, 0.2), ("it", 0.3, 0.4), ("'s", 0.4, 0.5), ("fine", 0.5, 0.7), (".", 0.7, 0.7)])
        XCTAssertEqual(MeetingAligner.joined(w), "Hello, it's fine.")
    }

    func testMergeAdjacentTurns() {
        let turns = [
            MeetingTurn(speakerKey: "A", start: 0, end: 1, text: "one"),
            MeetingTurn(speakerKey: "A", start: 1.5, end: 2, text: "two"),
            MeetingTurn(speakerKey: "B", start: 2.5, end: 3, text: "three"),
        ]
        let merged = MeetingAligner.mergeAdjacentTurns(turns)
        XCTAssertEqual(merged.map(\.text), ["one two", "three"])
    }
}

final class MeetingSpeakerLabelerTests: XCTestCase {
    private let me: [Float] = [1, 0, 0, 0]
    private let other: [Float] = [0, 1, 0, 0]

    private func diarization(
        _ embeddings: [String: [Float]],
        segments: [(String, Double, Double)]
    ) -> MeetingDiarization {
        MeetingDiarization(
            segments: segments.map { MeetingSpeakerSegment(speakerKey: $0.0, start: $0.1, end: $0.2) },
            clusterEmbeddings: embeddings,
            engine: "test"
        )
    }

    func testOwnerFoundAndOtherGetsAttendeeName() {
        let d = diarization(
            ["S1": [0.1, 0.95, 0, 0], "S2": [0.9, 0.2, 0.1, 0]],
            segments: [("S1", 0, 30), ("S2", 30, 50)]
        )
        let profile = MeetingVoiceProfile(name: "Me", embedding: me, speechSeconds: 20, engine: "t")
        let result = MeetingSpeakerLabeler.label(
            diarization: d, ownerProfile: profile, ownerLabel: "Sam", attendees: ["Alex"]
        )
        XCTAssertNil(result.ownerNote)
        XCTAssertEqual(result.speakers.first?.key, "S2")
        XCTAssertEqual(result.speakers.first?.label, "Sam")
        XCTAssertTrue(result.speakers.first!.isOwner)
        XCTAssertEqual(result.speakers.last?.label, "Alex")
        XCTAssertEqual(result.speakers.last?.labelSource, "attendee-list")
    }

    func testJustMeGivesEveryWordToTheOwnerWithoutAProfile() {
        let words = [
            MeetingWord(text: " Remember", start: 0.4, end: 0.9),
            MeetingWord(text: " the", start: 0.9, end: 1.0),
            MeetingWord(text: " budget.", start: 1.0, end: 1.6),
            MeetingWord(text: " Then", start: 9.0, end: 9.3),
            MeetingWord(text: " call", start: 9.3, end: 9.6),
            MeetingWord(text: " Robin.", start: 9.6, end: 10.1),
        ]
        let solo = MeetingSpeakerLabeler.ownerOnly(words: words, ownerLabel: "Sam")
        XCTAssertEqual(solo.speakers.count, 1)
        XCTAssertEqual(solo.speakers[0].label, "Sam")
        XCTAssertTrue(solo.speakers[0].isOwner)
        XCTAssertEqual(solo.speakers[0].labelSource, "just-me")
        // A long pause still starts a new paragraph, all of it the owner's.
        XCTAssertEqual(solo.turns.count, 2)
        XCTAssertEqual(Set(solo.turns.map(\.speakerKey)), [MeetingSpeakerLabeler.ownerOnlyKey])
        XCTAssertEqual(solo.turns.map(\.text), ["Remember the budget.", "Then call Robin."])
        XCTAssertEqual(solo.speakers[0].speakingSeconds, 1.2 + 1.1, accuracy: 0.001)
    }

    func testJustMeWithNoWordsOrNameStillHasTheOwner() {
        let solo = MeetingSpeakerLabeler.ownerOnly(words: [], ownerLabel: "  ")
        XCTAssertEqual(solo.speakers.map(\.label), ["Me"])
        XCTAssertTrue(solo.turns.isEmpty)
    }

    func testNoConfidentMatchLeavesGenericLabels() {
        let d = diarization(
            ["S1": [0, 1, 0, 0], "S2": [0, 0, 1, 0]],
            segments: [("S1", 0, 30), ("S2", 30, 50)]
        )
        let profile = MeetingVoiceProfile(name: "Me", embedding: me, speechSeconds: 20, engine: "t")
        let result = MeetingSpeakerLabeler.label(
            diarization: d, ownerProfile: profile, ownerLabel: "Sam", attendees: ["Alex"]
        )
        XCTAssertFalse(result.speakers.contains { $0.isOwner })
        XCTAssertEqual(Set(result.speakers.map(\.label)), ["Speaker 1", "Speaker 2"])
        XCTAssertNotNil(result.ownerNote)
    }

    func testAmbiguousMatchIsNotGuessed() {
        let d = diarization(
            ["S1": [0.7, 0.71, 0, 0], "S2": [0.71, 0.7, 0, 0]],
            segments: [("S1", 0, 30), ("S2", 30, 50)]
        )
        let profile = MeetingVoiceProfile(name: "Me", embedding: me, speechSeconds: 20, engine: "t")
        let result = MeetingSpeakerLabeler.label(
            diarization: d, ownerProfile: profile, ownerLabel: "Sam", attendees: []
        )
        XCTAssertFalse(result.speakers.contains { $0.isOwner })
        XCTAssertTrue(result.ownerNote?.contains("equally") ?? false)
    }

    func testOtherSpeakerIsSpeakerTwoWhenUnnamed() {
        let d = diarization(
            ["S1": other, "S2": me],
            segments: [("S1", 0, 10), ("S2", 10, 50)]
        )
        let profile = MeetingVoiceProfile(name: "Me", embedding: me, speechSeconds: 20, engine: "t")
        let result = MeetingSpeakerLabeler.label(
            diarization: d, ownerProfile: profile, ownerLabel: "Me", attendees: []
        )
        XCTAssertEqual(result.speakers.map(\.label), ["Me", "Speaker 2"])
    }

    func testVoiceProfileAbsorbMovesTowardSample() {
        var profile = MeetingVoiceProfile(name: "Me", embedding: [1, 0], speechSeconds: 20, engine: "t")
        profile.absorb([0, 1], speechSeconds: 20)
        XCTAssertEqual(profile.sampleCount, 2)
        XCTAssertEqual(Double(profile.embedding[0]), 0.7071, accuracy: 0.01)
        XCTAssertEqual(Double(profile.embedding[1]), 0.7071, accuracy: 0.01)
    }
}

final class MeetingTranscriptEditingTests: XCTestCase {
    private func sample() -> MeetingTranscript {
        MeetingTranscript(
            meetingID: "m1",
            title: "Sync",
            startedAt: Date(timeIntervalSince1970: 0),
            durationSeconds: 60,
            speakers: [
                MeetingSpeaker(key: "A", label: "Sam", isOwner: true, speakingSeconds: 2, labelSource: "voice-profile"),
                MeetingSpeaker(key: "B", label: "Alex", speakingSeconds: 1, labelSource: "attendee-list"),
            ],
            turns: [
                MeetingTurn(id: "t1", speakerKey: "A", start: 0, end: 2, text: "hello"),
                MeetingTurn(id: "t2", speakerKey: "B", start: 2, end: 3, text: "hi"),
            ],
            engine: MeetingEngineInfo(transcription: "test", locale: "en_US")
        )
    }

    func testSwapLabels() {
        var t = sample()
        t.swapSpeakerLabels("A", "B")
        XCTAssertEqual(t.speaker("A")?.label, "Alex")
        XCTAssertFalse(t.speaker("A")!.isOwner)
        XCTAssertEqual(t.speaker("B")?.label, "Sam")
        XCTAssertTrue(t.speaker("B")!.isOwner)
    }

    func testMergeSpeakerJoinsTurns() {
        var t = sample()
        t.mergeSpeaker("B", into: "A")
        XCTAssertEqual(t.speakers.count, 1)
        XCTAssertEqual(t.turns.count, 1)
        XCTAssertEqual(t.turns[0].text, "hello hi")
        XCTAssertEqual(t.speaker("A")?.speakingSeconds, 3)
    }

    func testReassignTurn() {
        var t = sample()
        let key = t.addSpeaker(label: "Guest")
        t.reassignTurn("t2", to: key)
        XCTAssertEqual(t.turns[1].speakerKey, key)
        XCTAssertTrue(t.turns[1].speakerEdited)
        XCTAssertEqual(t.speaker(key)?.speakingSeconds, 1)
    }

    func testMarkdownContainsSpeakersAndBookmarks() {
        var t = sample()
        t.bookmarks = [MeetingBookmark(time: 1.5, label: "decision")]
        t.notes = "Follow up on budget."
        let md = MeetingMarkdown.render(t, timeZone: TimeZone(identifier: "UTC")!)
        XCTAssertTrue(md.hasPrefix("# Sync\n"))
        XCTAssertTrue(md.contains("**[00:00] Sam:** hello"))
        XCTAssertTrue(md.contains("**[00:02] Alex:** hi"))
        XCTAssertTrue(md.contains("★ [00:01] decision"))
        XCTAssertTrue(md.contains("## Notes\n\nFollow up on budget."))
        XCTAssertTrue(md.contains("1970-01-01 00:00"))
    }

    func testTimestampsAndSlugs() {
        XCTAssertEqual(MeetingMarkdown.timestamp(65), "01:05")
        XCTAssertEqual(MeetingMarkdown.timestamp(3725), "1:02:05")
        XCTAssertEqual(MeetingMarkdown.durationText(3900), "1 h 5 min")
        XCTAssertEqual(MeetingMarkdown.slug("Weekly sync: Q3 plan!"), "weekly-sync-q3-plan")
        XCTAssertEqual(MeetingMarkdown.slug("—"), "meeting")
    }

    func testTranscriptJSONRoundTrip() throws {
        let t = sample()
        let payload = MeetingCloudRecord.Payload(transcript: t, markdown: "x")
        let data = try MeetingCloudRecord.encoder().encode(payload)
        let decoded = try MeetingCloudRecord.decoder().decode(MeetingCloudRecord.Payload.self, from: data)
        XCTAssertEqual(decoded, payload)
    }
}

final class MeetingCloudRecordTests: XCTestCase {
    func testPopulateAndReadBack() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let payloadURL = dir.appendingPathComponent("payload.json")
        let audioURL = dir.appendingPathComponent("audio.m4a")
        try Data("{}".utf8).write(to: payloadURL)
        try Data([0]).write(to: audioURL)

        let transcript = MeetingTranscript(
            meetingID: "abc",
            title: "T",
            startedAt: Date(timeIntervalSince1970: 100),
            durationSeconds: 5,
            projectStableID: "P-1",
            engine: MeetingEngineInfo(transcription: "t", locale: "en_US")
        )
        let record = CKRecord(
            recordType: MeetingCloudRecord.recordType,
            recordID: MeetingCloudRecord.recordID(meetingID: "abc")
        )
        MeetingCloudRecord.populate(record, transcript: transcript, revision: 2, payloadURL: payloadURL, audioURL: audioURL)
        let inbound = try XCTUnwrap(MeetingCloudRecord.inbound(record))
        XCTAssertEqual(inbound.meetingID, "abc")
        XCTAssertEqual(inbound.projectStableID, "P-1")
        XCTAssertEqual(inbound.revision, 2)
        XCTAssertTrue(inbound.needsFiling)
        XCTAssertEqual(inbound.audioExtension, "m4a")
        XCTAssertEqual(record.recordID.zoneID.zoneName, "AgendaMeetings")

        MeetingCloudRecord.markFiled(record, revision: 2, path: "/x", audioCopied: true)
        let after = try XCTUnwrap(MeetingCloudRecord.inbound(record))
        XCTAssertFalse(after.needsFiling)
        XCTAssertNil(after.audioURL)
        XCTAssertTrue(after.audioFiled)
        XCTAssertEqual(MeetingCloudRecord.filingStatus(record).filedPath, "/x")
    }

    func testIgnoresOtherRecordTypes() {
        let record = CKRecord(recordType: "Project")
        XCTAssertNil(MeetingCloudRecord.inbound(record))
    }

    func testMarkShreddedClearsAssetsAndKeepsTheFirstDate() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let payloadURL = dir.appendingPathComponent("payload.json")
        try Data("{}".utf8).write(to: payloadURL)
        let record = CKRecord(
            recordType: MeetingCloudRecord.recordType,
            recordID: MeetingCloudRecord.recordID(meetingID: "abc")
        )
        record[MeetingCloudRecord.meetingIDKey] = "abc" as CKRecordValue
        record[MeetingCloudRecord.payloadKey] = CKAsset(fileURL: payloadURL)
        let first = Date(timeIntervalSince1970: 1_000)
        MeetingCloudRecord.markShredded(record, at: first)
        XCTAssertNil(record[MeetingCloudRecord.payloadKey])
        XCTAssertNil(record[MeetingCloudRecord.audioKey])
        XCTAssertEqual(MeetingCloudRecord.filingStatus(record).shreddedAt, first)
        XCTAssertEqual(MeetingCloudRecord.inbound(record)?.shreddedAt, first)
        MeetingCloudRecord.markShredded(record, at: Date())
        XCTAssertEqual(MeetingCloudRecord.filingStatus(record).shreddedAt, first)
    }

    /// A shredded record sent back with content at a revision the Mac
    /// already filed is never filed again, so it must be stripped directly.
    func testShreddedRecordWithContentAtAFiledRevisionNeedsRestrip() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let payloadURL = dir.appendingPathComponent("payload.json")
        try Data("{}".utf8).write(to: payloadURL)
        let record = CKRecord(
            recordType: MeetingCloudRecord.recordType,
            recordID: MeetingCloudRecord.recordID(meetingID: "abc")
        )
        record[MeetingCloudRecord.meetingIDKey] = "abc" as CKRecordValue
        record[MeetingCloudRecord.revisionKey] = 2 as CKRecordValue
        record[MeetingCloudRecord.filedRevisionKey] = 2 as CKRecordValue
        record[MeetingCloudRecord.shreddedAtKey] = Date() as CKRecordValue
        // Stripped tombstone: nothing to do.
        XCTAssertFalse(try XCTUnwrap(MeetingCloudRecord.inbound(record)).needsRestrip)
        // Content back at the filed revision: strip again.
        record[MeetingCloudRecord.payloadKey] = CKAsset(fileURL: payloadURL)
        XCTAssertTrue(try XCTUnwrap(MeetingCloudRecord.inbound(record)).needsRestrip)
        // At a newer revision, filing handles it (the server refuses, the Mac strips).
        record[MeetingCloudRecord.revisionKey] = 3 as CKRecordValue
        XCTAssertFalse(try XCTUnwrap(MeetingCloudRecord.inbound(record)).needsRestrip)
        // Never shredded: content is normal.
        record[MeetingCloudRecord.revisionKey] = 2 as CKRecordValue
        record[MeetingCloudRecord.shreddedAtKey] = nil
        XCTAssertFalse(try XCTUnwrap(MeetingCloudRecord.inbound(record)).needsRestrip)
    }

    func testTheTrialSwitchRecordDefaultsToOff() {
        XCTAssertFalse(MeetingCloudRecord.shredTrialEnabled(nil))
        let record = CKRecord(recordType: MeetingCloudRecord.settingsRecordType,
                              recordID: MeetingCloudRecord.settingsRecordID)
        XCTAssertFalse(MeetingCloudRecord.shredTrialEnabled(record))
        record[MeetingCloudRecord.shredTrialKey] = 1 as CKRecordValue
        XCTAssertTrue(MeetingCloudRecord.shredTrialEnabled(record))
        record[MeetingCloudRecord.shredTrialKey] = 0 as CKRecordValue
        XCTAssertFalse(MeetingCloudRecord.shredTrialEnabled(record))
        // Not a meeting: the Mac's inbox skips it.
        XCTAssertNil(MeetingCloudRecord.inbound(record))
    }

    func testTheShredSettingTravelsOnTheSettingsRecord() {
        XCTAssertNil(MeetingCloudRecord.shredSetting(nil))
        let record = CKRecord(recordType: MeetingCloudRecord.settingsRecordType,
                              recordID: MeetingCloudRecord.settingsRecordID)
        // A record the trial wrote, without the shred fields: not heard.
        record[MeetingCloudRecord.shredTrialKey] = 1 as CKRecordValue
        XCTAssertNil(MeetingCloudRecord.shredSetting(record))
        MeetingCloudRecord.setShredSetting(record, .init(enabled: true, daysAfterReview: 60))
        XCTAssertEqual(MeetingCloudRecord.shredSetting(record), .init(enabled: true, daysAfterReview: 60))
        MeetingCloudRecord.setShredSetting(record, .init(enabled: false, daysAfterReview: 7))
        XCTAssertEqual(MeetingCloudRecord.shredSetting(record), .init(enabled: false, daysAfterReview: 7))
        // The trial switch is untouched.
        XCTAssertTrue(MeetingCloudRecord.shredTrialEnabled(record))
    }

    func testShadowFieldsTravelAndAreStrippedAtShred() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let sealedURL = dir.appendingPathComponent("payload.sealed")
        try Data("sealed".utf8).write(to: sealedURL)
        let record = CKRecord(
            recordType: MeetingCloudRecord.recordType,
            recordID: MeetingCloudRecord.recordID(meetingID: "abc")
        )
        record[MeetingCloudRecord.meetingIDKey] = "abc" as CKRecordValue
        MeetingCloudRecord.setShadow(record, sealedURL: sealedURL, keyName: "m-abc")
        record[MeetingCloudRecord.shadowCheckKey] = #"{"result":"ok"}"# as CKRecordValue
        let inbound = try XCTUnwrap(MeetingCloudRecord.inbound(record))
        XCTAssertEqual(inbound.shadowPayloadURL, sealedURL)
        XCTAssertEqual(inbound.shadowKeyName, "m-abc")
        XCTAssertEqual(inbound.shadowCheck, #"{"result":"ok"}"#)
        MeetingCloudRecord.markShredded(record)
        XCTAssertNil(record[MeetingCloudRecord.shadowPayloadKey])
        XCTAssertTrue(record.changedKeys().contains(MeetingCloudRecord.shadowPayloadKey))
    }

    /// The Mac strips a record fetched with only the plain fields (so the
    /// assets aren't downloaded); clearing an asset it never fetched must
    /// still be sent to the server as a change.
    func testShreddingAPartlyFetchedRecordSendsTheClearedAssets() {
        let record = CKRecord(
            recordType: MeetingCloudRecord.recordType,
            recordID: MeetingCloudRecord.recordID(meetingID: "abc")
        )
        MeetingCloudRecord.markShredded(record)
        let changed = Set(record.changedKeys())
        XCTAssertTrue(changed.isSuperset(of: [
            MeetingCloudRecord.payloadKey, MeetingCloudRecord.audioKey, MeetingCloudRecord.shreddedAtKey,
        ]), "changed keys: \(changed)")
        // No shadow on it (the trial isn't on): the shadow field isn't written.
        XCTAssertFalse(changed.contains(MeetingCloudRecord.shadowPayloadKey))
    }
}

final class MeetingAlignerBoundaryTests: XCTestCase {
    // Timings taken from a real SpeechTranscriber + FluidAudio run on a
    // synthetic dialogue: the reply's first word is stretched back over the
    // silence and the next speaker's segment starts late.
    func testStretchedFirstWordGoesToNextSpeaker() {
        let words = [
            MeetingWord(text: " them.", start: 23.82, end: 24.12),
            MeetingWord(text: " Okay,", start: 24.24, end: 25.56),
            MeetingWord(text: " then", start: 25.56, end: 26.22),
            MeetingWord(text: " let's", start: 26.22, end: 26.70),
        ]
        let segments = [
            MeetingSpeakerSegment(speakerKey: "S2", start: 19.47, end: 24.40),
            MeetingSpeakerSegment(speakerKey: "S1", start: 26.04, end: 31.44),
        ]
        XCTAssertEqual(
            MeetingAligner.assignSpeakers(words: words, segments: segments),
            ["S2", "S1", "S1", "S1"]
        )
    }

    func testShortGapWordAfterSentenceGoesToNextSpeaker() {
        let words = [
            MeetingWord(text: " colors.", start: 35.16, end: 35.46),
            MeetingWord(text: " Great.", start: 35.52, end: 36.72),
            MeetingWord(text: " The", start: 36.78, end: 37.44),
        ]
        let segments = [
            MeetingSpeakerSegment(speakerKey: "S2", start: 33.36, end: 36.01),
            MeetingSpeakerSegment(speakerKey: "S1", start: 37.28, end: 39.02),
        ]
        XCTAssertEqual(
            MeetingAligner.assignSpeakers(words: words, segments: segments),
            ["S2", "S1", "S1"]
        )
    }

    func testMidSentenceGapWordStaysWithSpeaker() {
        let words = [
            MeetingWord(text: " and", start: 10.0, end: 10.2),
            MeetingWord(text: " um", start: 10.6, end: 10.8),
            MeetingWord(text: " so", start: 11.3, end: 11.5),
        ]
        let segments = [
            MeetingSpeakerSegment(speakerKey: "A", start: 8, end: 10.3),
            MeetingSpeakerSegment(speakerKey: "B", start: 11.2, end: 14),
        ]
        XCTAssertEqual(
            MeetingAligner.assignSpeakers(words: words, segments: segments),
            ["A", "A", "B"]
        )
    }
}
