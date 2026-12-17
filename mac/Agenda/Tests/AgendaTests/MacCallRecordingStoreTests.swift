import Foundation
import XCTest

@testable import Agenda

/// A call recorded with "Also record this Mac's audio": both streams live
/// in the recording's one working folder (which the server shreds, keeps
/// out of Time Machine and seals for the crypto-shredding trial by the
/// recording's id), and both WAVs go once the meeting is filed.
final class MacCallRecordingStoreTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("agenda-call-store-\(UUID().uuidString)", isDirectory: true)
        MacRecordingStore.rootOverride = root
    }

    override func tearDownWithError() throws {
        MacRecordingStore.rootOverride = nil
        try? FileManager.default.removeItem(at: root)
    }

    func testEveryFileOfACallIsInTheRecordingsOwnFolder() {
        let id = UUID().uuidString
        let folder = MacRecordingStore.folder(id).standardizedFileURL
        let urls = [
            MacRecordingStore.audioURL(id),
            MacRecordingStore.systemAudioURL(id),
            MacRecordingStore.systemArtifactsURL(id),
            MacRecordingStore.compressedURL(id),
            MacRecordingStore.payloadURL(id),
            MacRecordingStore.artifactsURL(id),
            MacRecordingStore.jobURL(id),
            MacRecordingStore.metaURL(id),
        ]
        for url in urls {
            XCTAssertEqual(url.deletingLastPathComponent().standardizedFileURL, folder, url.lastPathComponent)
        }
        // The server finds it as <recordings dir>/<external id>
        // (meeting_shred.raw_content): "Meetings" beside the database.
        XCTAssertEqual(folder.lastPathComponent, id)
        XCTAssertEqual(root.lastPathComponent, folder.deletingLastPathComponent().lastPathComponent)
    }

    func testFilingRemovesBothStreamsAndTheCompressedCopy() throws {
        let id = UUID().uuidString
        let audio = [
            MacRecordingStore.audioURL(id),
            MacRecordingStore.systemAudioURL(id),
            MacRecordingStore.compressedURL(id),
        ]
        XCTAssertEqual(Set(audio.map(\.lastPathComponent)), Set(MacRecordingStore.audioFileNames))
        for url in audio { try Data("audio".utf8).write(to: url) }
        try Data("{}".utf8).write(to: MacRecordingStore.systemArtifactsURL(id))

        MacRecordingStore.removeWorkingAudio(id)

        for url in audio {
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), url.lastPathComponent)
        }
        // The recognized words stay until Agenda shreds the meeting (the
        // whole folder goes then).
        XCTAssertTrue(FileManager.default.fileExists(atPath: MacRecordingStore.systemArtifactsURL(id).path))
    }

    func testRemovingAfterAShredDoesNotRecreateTheFolder() {
        let id = UUID().uuidString
        MacRecordingStore.removeWorkingAudio(id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(id).path))
    }
}
