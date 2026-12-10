import CryptoKit
import Foundation
import XCTest

@testable import AgendaMeetingCore

/// The crypto-shredding trial's shadows: format, key loss, decryption
/// failures. Synthetic data, in-memory keys (the Keychain isn't touched).
final class MeetingShadowTests: XCTestCase {
    private var root: URL!
    private let store = MemoryMeetingKeyStore()

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("shadow-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func sha(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func member(_ name: String, _ data: Data) -> MeetingShadow.Member {
        MeetingShadow.Member(name: name, sha256: sha(data), size: data.count, source: .data(data))
    }

    private func fileMember(_ name: String, _ data: Data) throws -> MeetingShadow.Member {
        let url = root.appendingPathComponent(UUID().uuidString)
        try data.write(to: url)
        return MeetingShadow.Member(name: name, sha256: sha(data), size: data.count, source: .file(url))
    }

    private func blobFiles(_ shadow: MeetingShadow) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(
            at: shadow.folder.appendingPathComponent("blobs"), includingPropertiesForKeys: nil
        ).sorted { $0.path < $1.path }
    }

    /// Same vector as test_meeting_crypto_trial.test_digest_matches_the_shared_vector.
    func testDigestMatchesTheServer() {
        let members = [
            ("folder/audio.m4a", sha(Data("audio".utf8)), 5),
            ("field/transcript", sha(Data("hello".utf8)), 5),
        ]
        XCTAssertEqual(
            MeetingShadow.digest(members),
            "bfb22313a51cd584a5a6a7d5f455c2ac0969fc0835fd595c0a0c516d668d62c0"
        )
    }

    /// The iPhone's key names never collide with the Mac's (`m-…`,
    /// meeting_crypto_trial.key_name_for) for the same meeting.
    func testIPhoneKeyNamesAreDistinctFromTheMacs() {
        XCTAssertEqual(MeetingShadow.keyName(meetingID: "8F2A-11.x_y"), "p-8F2A-11.x_y")
        XCTAssertEqual(MeetingShadow.keyName(meetingID: "a b/c"), "p-a_b_c")
    }

    func testSealAndVerifyRoundTripIncludingMultiChunkAndEmptyMembers() throws {
        var big = Data(count: MeetingShadowFormat.chunkSize * 3 + 12345)
        big.withUnsafeMutableBytes { for i in 0..<$0.count { $0[i] = UInt8(truncatingIfNeeded: i * 31) } }
        let members = [
            member("field/transcript", Data("Alex: the zebra is on the roof".utf8)),
            try fileMember("folder/audio.m4a", big),
            member("field/notes_text", Data()),
        ]
        let key = try store.createKey(named: "m-p-1")
        let shadow = MeetingShadow(root: root, keyName: "m-p-1")
        let sealed = try shadow.seal(members, key: key)
        XCTAssertEqual(sealed, MeetingShadow.digest(members.map { ($0.name, $0.sha256, $0.size) }))
        XCTAssertEqual(try shadow.verify(key: key), sealed)
        XCTAssertEqual(shadow.check(store: store).result, "ok")
        // Nothing readable on disk: no plaintext, no member names.
        for file in try blobFiles(shadow) + [shadow.folder.appendingPathComponent("index.sealed")] {
            let bytes = try Data(contentsOf: file)
            XCTAssertNil(bytes.range(of: Data("zebra".utf8)))
            XCTAssertNil(bytes.range(of: Data("audio.m4a".utf8)))
        }
        // The big file really was split into chunks.
        var chunks = 0
        let audio = try shadow.index(key: key).first { $0.name == "folder/audio.m4a" }!
        try MeetingShadowFormat.open(
            shadow.folder.appendingPathComponent("blobs/\(audio.blob).sealed"), key: key,
            keyName: "m-p-1", blob: audio.blob
        ) { _ in chunks += 1 }
        XCTAssertEqual(chunks, 4)
    }

    func testResealingReusesUnchangedBlobsAndDropsOldOnes() throws {
        let key = try store.createKey(named: "m-p-1")
        let shadow = MeetingShadow(root: root, keyName: "m-p-1")
        let audio = try fileMember("folder/audio.m4a", Data(repeating: 7, count: 5000))
        try shadow.seal([audio, member("field/transcript", Data("v1".utf8))], key: key)
        let audioBlob = try shadow.index(key: key).first { $0.name == "folder/audio.m4a" }!.blob
        let edited = try shadow.seal([audio, member("field/transcript", Data("v2".utf8))], key: key)
        let index = try shadow.index(key: key)
        XCTAssertEqual(index.first { $0.name == "folder/audio.m4a" }!.blob, audioBlob)
        XCTAssertEqual(try blobFiles(shadow).count, 2)
        XCTAssertEqual(try shadow.verify(key: key), edited)
    }

    // MARK: Would-be losses

    func testLosingTheKeyIsReported() throws {
        let key = try store.createKey(named: "m-p-1")
        let shadow = MeetingShadow(root: root, keyName: "m-p-1")
        try shadow.seal([member("field/transcript", Data("x".utf8))], key: key)
        XCTAssertTrue(try store.deleteKey(named: "m-p-1"))
        XCTAssertEqual(shadow.check(store: store).result, "key_missing")
        // A different key (say, made again by mistake) doesn't open it.
        _ = try store.createKey(named: "m-p-1")
        XCTAssertEqual(shadow.check(store: store).result, "decrypt_failed")
    }

    func testTamperingTruncationAndSplicingFailToDecrypt() throws {
        let key = try store.createKey(named: "m-p-1")
        let shadow = MeetingShadow(root: root, keyName: "m-p-1")
        var big = Data(repeating: 1, count: MeetingShadowFormat.chunkSize + 10)
        big[5] = 9
        try shadow.seal([try fileMember("folder/a", big), member("field/b", Data("bee".utf8))], key: key)
        let index = try shadow.index(key: key)
        let a = shadow.folder.appendingPathComponent("blobs/\(index.first { $0.name == "folder/a" }!.blob).sealed")
        let b = shadow.folder.appendingPathComponent("blobs/\(index.first { $0.name == "field/b" }!.blob).sealed")
        let original = try Data(contentsOf: a)

        // One flipped bit.
        var flipped = original
        flipped[flipped.count - 20] ^= 1
        try flipped.write(to: a)
        XCTAssertEqual(shadow.check(store: store).result, "decrypt_failed")

        // The last chunk cut off (the first chunk alone, marked not-last).
        let firstRecordLength = 5 + MeetingShadowFormat.chunkSize + 28
        try original.prefix(MeetingShadowFormat.magic.count + firstRecordLength).write(to: a)
        XCTAssertEqual(shadow.check(store: store).result, "decrypt_failed")

        // Trailing bytes.
        try (original + Data([0])).write(to: a)
        XCTAssertEqual(shadow.check(store: store).result, "decrypt_failed")

        // Another member's blob in its place.
        try original.write(to: a)
        XCTAssertEqual(shadow.check(store: store).result, "ok")
        try FileManager.default.removeItem(at: a)
        try FileManager.default.copyItem(at: b, to: a)
        XCTAssertEqual(shadow.check(store: store).result, "decrypt_failed")
    }

    func testAnotherMeetingsShadowDoesNotOpenUnderThisName() throws {
        let key = try store.createKey(named: "m-p-1")
        let one = MeetingShadow(root: root, keyName: "m-p-1")
        try one.seal([member("field/t", Data("x".utf8))], key: key)
        // Same key bytes, other meeting name: the AAD binds the meeting.
        let otherRoot = root.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: otherRoot, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: one.folder, to: otherRoot.appendingPathComponent("m-p-2"))
        let two = MeetingShadow(root: otherRoot, keyName: "m-p-2")
        XCTAssertThrowsError(try two.verify(key: key)) { error in
            XCTAssertEqual((error as? MeetingShadowError)?.result, "decrypt_failed")
        }
    }

    func testMissingCiphertextIsReported() throws {
        let key = try store.createKey(named: "m-p-1")
        let shadow = MeetingShadow(root: root, keyName: "m-p-1")
        XCTAssertEqual(shadow.check(store: store).result, "ciphertext_missing")
        try shadow.seal([member("field/t", Data("x".utf8))], key: key)
        for blob in try blobFiles(shadow) { try FileManager.default.removeItem(at: blob) }
        XCTAssertEqual(shadow.check(store: store).result, "ciphertext_missing")
    }

    func testPlaintextThatChangedWhileSealingIsRefused() throws {
        let key = try store.createKey(named: "m-p-1")
        let shadow = MeetingShadow(root: root, keyName: "m-p-1")
        var stale = member("field/t", Data("new text".utf8))
        stale.sha256 = sha(Data("old text".utf8))
        XCTAssertThrowsError(try shadow.seal([stale], key: key)) { error in
            XCTAssertEqual((error as? MeetingShadowError)?.result, "changed")
        }
        XCTAssertFalse(shadow.exists)
    }

    func testDestroyRemovesTheShadow() throws {
        let key = try store.createKey(named: "m-p-1")
        let shadow = MeetingShadow(root: root, keyName: "m-p-1")
        try shadow.seal([member("field/t", Data("x".utf8))], key: key)
        try shadow.destroy()
        XCTAssertFalse(FileManager.default.fileExists(atPath: shadow.folder.path))
        try shadow.destroy()  // twice is fine
    }
}
