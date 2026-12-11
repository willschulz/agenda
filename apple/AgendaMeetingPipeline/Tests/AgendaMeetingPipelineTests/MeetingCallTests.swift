import AgendaMeetingCore
@testable import AgendaMeetingPipeline
import AVFoundation
import XCTest

/// Recording a call as two streams (microphone + this Mac's audio): the
/// transcript assembly and the echo-lag measurement, on synthetic data. No
/// speech models or permissions are needed.
final class MeetingCallTests: XCTestCase {
    private func words(_ text: String, from start: Double) -> [MeetingWord] {
        text.split(separator: " ").enumerated().map { i, w in
            MeetingWord(text: " " + w, start: start + Double(i) * 0.4, end: start + Double(i) * 0.4 + 0.3)
        }
    }

    private func request(_ expectedSpeakers: Int?, attendees: [String] = ["Robin"]) -> MeetingProcessingRequest {
        MeetingProcessingRequest(
            meetingID: "m", audioURL: URL(fileURLWithPath: "/dev/null"), title: "Call",
            startedAt: Date(timeIntervalSince1970: 1_800_000_000), durationSeconds: 30,
            attendees: attendees, expectedSpeakers: expectedSpeakers, ownerLabel: "Sam"
        )
    }

    private func artifacts(_ words: [MeetingWord]) -> MeetingProcessingArtifacts {
        MeetingProcessingArtifacts(words: words, transcriptionEngine: "test", locale: "en_US")
    }

    func testHeadphonesCallIsOwnerAndOneRemoteVoice() {
        let mic = words("hi Robin can you hear me", from: 0)
        let system = words("yes loud and clear", from: 3)
        let (transcript, echoed) = MeetingProcessor.assembleCall(
            request(2), local: artifacts(mic), remote: artifacts(system)
        )
        XCTAssertEqual(echoed, 0)
        XCTAssertEqual(transcript.speakers.map(\.label), ["Sam", "Robin"])
        XCTAssertEqual(transcript.turns.count, 2)
        XCTAssertTrue(transcript.speaker(transcript.turns[0].speakerKey)?.isOwner ?? false)
        XCTAssertEqual(transcript.turns[1].speakerKey, MeetingCallAudio.remoteKeyPrefix + MeetingAligner.unknownSpeakerKey)
        XCTAssertTrue(transcript.turns[1].text.contains("loud and clear"))
        XCTAssertFalse(transcript.warnings.contains { $0.contains("No speech") })
    }

    func testSpeakersEchoIsNotGivenToTheOwner() {
        let system = words("the main effect holds but the subgroups are noisy", from: 2)
        let echo = words("the main effect holds but the subgroups are noisy", from: 2.2)
        let own = words("then lead with the main figure", from: 8)
        let (transcript, echoed) = MeetingProcessor.assembleCall(
            request(nil, attendees: []), local: artifacts(echo + own), remote: artifacts(system), echoLag: 0.2
        )
        XCTAssertEqual(echoed, echo.count)
        let ownerText = transcript.turns
            .filter { transcript.speaker($0.speakerKey)?.isOwner == true }
            .map(\.text).joined(separator: " ")
        XCTAssertFalse(ownerText.contains("subgroups"))
        XCTAssertTrue(ownerText.contains("main figure"))
        XCTAssertEqual(transcript.speakers.first { !$0.isOwner }?.label, "Remote")
    }

    func testGroupCallLeavesRoomVoicesUnnamedAndKeepsTheAttendees() {
        // Two people in the room (the owner and a colleague), separated by
        // the speaker models; the attendees are on the far end.
        let mine = words("shall we start with the budget", from: 0)
        let colleague = words("yes I have the numbers here", from: 4)
        let remote = words("great go ahead", from: 8)
        var local = artifacts(mine + colleague)
        local.diarization = MeetingDiarization(
            segments: [
                MeetingSpeakerSegment(speakerKey: "S1", start: 0, end: 3),
                MeetingSpeakerSegment(speakerKey: "S2", start: 4, end: 7),
            ],
            clusterEmbeddings: ["S1": [1, 0, 0], "S2": [0, 1, 0]],
            engine: MeetingDiarizer.engineName
        )
        var call = request(nil, attendees: ["Robin", "Kim"])
        call.ownerProfile = MeetingVoiceProfile(
            name: "Sam", embedding: [1, 0, 0], speechSeconds: 20, engine: MeetingDiarizer.engineName
        )
        let (transcript, _) = MeetingProcessor.assembleCall(call, local: local, remote: artifacts(remote))
        let labels = transcript.speakers.map(\.label)
        XCTAssertTrue(labels.contains("Sam"), "\(labels)")
        XCTAssertFalse(labels.contains("Robin"), "a room voice was given a remote attendee's name: \(labels)")
        XCTAssertFalse(labels.contains("Kim"), "\(labels)")
        XCTAssertTrue(labels.contains("Remote"), "\(labels)")
        XCTAssertEqual(transcript.attendees, ["Robin", "Kim"])
    }

    func testSilentCallStillWarnsWhenNothingAtAll() {
        let (transcript, _) = MeetingProcessor.assembleCall(request(2), local: artifacts([]), remote: artifacts([]))
        XCTAssertTrue(transcript.warnings.contains("No speech was recognized in the recording."))
    }

    // MARK: Echo lag from the recordings

    /// A 16 kHz mono WAV with noise bursts at `bursts` (start, length) in
    /// seconds, at `gain`, over a faint noise floor.
    private func wav(seconds: Double, bursts: [(Double, Double)], gain: Float, delay: Double = 0) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("call-\(UUID().uuidString).wav")
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM), AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let count = Int(seconds * 16_000)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(count)))
        buffer.frameLength = AVAudioFrameCount(count)
        let data = try XCTUnwrap(buffer.floatChannelData?[0])
        var generator = SystemRandomNumberGenerator()
        for i in 0..<count { data[i] = Float.random(in: -0.001...0.001, using: &generator) }
        for (start, length) in bursts {
            let a = Int((start + delay) * 16_000)
            let b = min(count, Int((start + delay + length) * 16_000))
            guard a < b else { continue }
            for i in a..<b { data[i] += gain * Float.random(in: -1...1, using: &generator) }
        }
        try file.write(from: buffer)
        return url
    }

    private let farEnd: [(Double, Double)] = [
        (0.5, 1.2), (2.3, 0.4), (3.1, 2.0), (6.0, 0.7), (7.4, 1.6), (9.8, 0.5),
        (11.0, 2.4), (14.2, 0.9), (15.8, 1.1), (18.0, 0.3), (19.1, 2.2), (22.5, 1.0),
    ]

    func testEchoLagIsMeasuredWhenTheMicHearsTheSpeakers() throws {
        let system = try wav(seconds: 25, bursts: farEnd, gain: 0.5)
        let mic = try wav(seconds: 25, bursts: farEnd, gain: 0.08, delay: 0.15)
        defer { [system, mic].forEach { try? FileManager.default.removeItem(at: $0) } }
        let offset = try XCTUnwrap(MeetingAudioAligner.offset(
            reference: MeetingAudioAligner.levels(fileURL: mic),
            other: MeetingAudioAligner.levels(fileURL: system),
            prior: 0.1, window: 1
        ))
        XCTAssertEqual(offset.seconds, 0.15, accuracy: 0.02)
        XCTAssertGreaterThan(offset.score, 0.5)
    }

    func testNoConfidentLagWithHeadphones() throws {
        let own: [(Double, Double)] = [(1.0, 0.8), (4.6, 1.5), (8.7, 0.9), (12.9, 1.3), (16.1, 0.6), (20.0, 2.0), (23.6, 0.8)]
        let system = try wav(seconds: 25, bursts: farEnd, gain: 0.5)
        let mic = try wav(seconds: 25, bursts: own, gain: 0.3)
        defer { [system, mic].forEach { try? FileManager.default.removeItem(at: $0) } }
        let offset = MeetingAudioAligner.offset(
            reference: try MeetingAudioAligner.levels(fileURL: mic),
            other: try MeetingAudioAligner.levels(fileURL: system),
            prior: 0.1, window: 1
        )
        // Overlapping bursts by chance score about 0.4; the helper needs 0.5.
        XCTAssertLessThan(offset?.score ?? 0, 0.5)
    }
}
