import AgendaMeetingCore
import Foundation
import XCTest

final class MeetingHelperJobTests: XCTestCase {
    func testJobRoundTripsThroughJSON() throws {
        let job = MeetingHelperJob(
            meetingID: "m-1",
            audioPath: "/tmp/a.wav",
            title: "Weekly sync",
            startedAt: Date(timeIntervalSince1970: 1_800_000_000),
            durationSeconds: 61,
            attendees: ["Robin"],
            expectedSpeakers: 2,
            ownerLabel: "Sam",
            ownerProfile: MeetingVoiceProfile(name: "Sam", embedding: [3, 4], speechSeconds: 20, engine: "test", updatedAt: Date(timeIntervalSince1970: 1_800_000_000)),
            bookmarks: [MeetingBookmark(id: "b", time: 12)],
            outputPath: "/tmp/out.json",
            artifactsPath: "/tmp/art.json"
        )
        let data = try MeetingCloudRecord.encoder().encode(job)
        let decoded = try MeetingCloudRecord.decoder().decode(MeetingHelperJob.self, from: data)
        XCTAssertEqual(decoded, job)
    }

    func testWAVRepairRecoversAnUnfinalizedHeader() throws {
        // A 16 kHz mono 16-bit WAV whose sizes were never written (the app
        // was killed mid-recording), followed by one second of samples.
        var header = Data("RIFF".utf8) + le32(0) + Data("WAVEfmt ".utf8) + le32(16)
        header += le16(1) + le16(1) + le32(16_000) + le32(32_000) + le16(2) + le16(16)
        header += Data("data".utf8) + le32(0)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("repair-\(UUID().uuidString).wav")
        try (header + Data(count: 32_000)).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let seconds = try XCTUnwrap(MeetingWAVRepair.repair(url))
        XCTAssertEqual(seconds, 1.0, accuracy: 0.001)
        let fixed = try Data(contentsOf: url)
        XCTAssertEqual(fixed[40..<44].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }, 32_000)
    }

    private func le32(_ value: UInt32) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
    private func le16(_ value: UInt16) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
}

final class MeetingLiveSessionTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func session(_ id: String, device: String, start: TimeInterval = 0, beat: TimeInterval = 0, ended: TimeInterval? = nil) -> MeetingLiveSession {
        MeetingLiveSession(
            sessionID: id, title: "Weekly", startedAt: t0.addingTimeInterval(start),
            deviceID: device, deviceName: device, platform: "mac",
            heartbeatAt: t0.addingTimeInterval(beat), endedAt: ended.map { t0.addingTimeInterval($0) }
        )
    }

    func testJoinableShowsOtherDevicesLiveSessionsOnce() {
        let list = [
            session("A", device: "phone", start: 0, beat: 100),
            session("A", device: "ipad", start: 30, beat: 100),
            session("B", device: "phone", start: 10, beat: 0),          // stale: no heartbeat for 4 min
            session("C", device: "phone", start: 20, beat: 200, ended: 220),
            session("D", device: "mac", start: 40, beat: 200),           // this device's own
            session("E", device: "phone", start: 50, beat: 200),
            session("E", device: "mac", start: 55, beat: 200),           // already joined here
        ]
        let now = t0.addingTimeInterval(240)
        let joinable = MeetingLiveSessions.joinable(list, excludingDevice: "mac", now: now)
        XCTAssertEqual(joinable.map(\.sessionID), ["A"])
        XCTAssertEqual(joinable.first?.deviceID, "phone", "the earliest device's entry represents the session")
    }

    func testUpsertReplacesThisDevicesEntryAndPrunesOldOnes() {
        let old = session("Z", device: "phone", start: 0, beat: 0, ended: 10)
        let mine = session("A", device: "mac", start: 0, beat: 0)
        var list = MeetingLiveSessions.upsert(mine, into: [old], now: t0.addingTimeInterval(60))
        XCTAssertEqual(list.count, 2)
        var beat = mine
        beat.heartbeatAt = t0.addingTimeInterval(7 * 3600)
        list = MeetingLiveSessions.upsert(beat, into: list, now: t0.addingTimeInterval(7 * 3600))
        XCTAssertEqual(list.map(\.sessionID), ["A"], "the ended entry from 7 hours ago is gone")
        XCTAssertEqual(list.first?.heartbeatAt, beat.heartbeatAt)
    }

    func testNewerVoiceProfileWins() {
        let a = MeetingVoiceProfile(name: "Sam", embedding: [1, 0], speechSeconds: 20, engine: "e", updatedAt: t0)
        let b = MeetingVoiceProfile(name: "Sam", embedding: [0, 1], speechSeconds: 30, engine: "e", updatedAt: t0.addingTimeInterval(5))
        XCTAssertEqual(MeetingVoiceProfileRecord.newer(a, b), b)
        XCTAssertEqual(MeetingVoiceProfileRecord.newer(b, a), b)
        XCTAssertEqual(MeetingVoiceProfileRecord.newer(nil, a), a)
    }

    func testTranscriptWithoutSessionStillDecodes() throws {
        let json = """
        {"schemaVersion":1,"meetingID":"m","title":"t","startedAt":"2026-12-08T20:00:00Z","durationSeconds":1,
         "attendees":[],"speakers":[],"turns":[],"bookmarks":[],"notes":"",
         "engine":{"transcription":"x","locale":"en_US"},"warnings":[]}
        """
        let transcript = try MeetingCloudRecord.decoder().decode(MeetingTranscript.self, from: Data(json.utf8))
        XCTAssertNil(transcript.sessionID)
    }
}

final class MeetingLevelHistoryTests: XCTestCase {
    func testKeepsTheNewestLevelsClamped() {
        var history = MeetingLevelHistory(capacity: 3)
        XCTAssertEqual(history.levels, [0, 0, 0])
        for level in [0.2, 1.5, -1, 0.5] { history.push(level) }
        XCTAssertEqual(history.levels, [1, 0, 0.5])
        history.reset()
        XCTAssertEqual(history.levels, [0, 0, 0])
    }
}
