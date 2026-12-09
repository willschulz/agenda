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
