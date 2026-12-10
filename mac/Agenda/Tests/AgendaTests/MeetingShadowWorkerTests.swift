import AgendaMeetingCore
import CryptoKit
import Foundation
import XCTest

@testable import Agenda

/// A scripted stand-in for the server's trial endpoints.
private final class FakeShadowAPI: MeetingShadowAPI, @unchecked Sendable {
    private let lock = NSLock()
    var items: [ShadowWorkItem] = []
    var enabled = true
    var members: [String: Data] = [:]
    private(set) var reports: [ShadowReport] = []

    func work(device: String) async -> ShadowWork? {
        lock.lock(); defer { lock.unlock() }
        return ShadowWork(enabled: enabled, items: items)
    }

    func member(meetingID: Int, name: String) async -> Data? {
        lock.lock(); defer { lock.unlock() }
        return members[name]
    }

    func report(_ reports: [ShadowReport]) async -> Bool {
        lock.lock(); defer { lock.unlock() }
        self.reports += reports
        return true
    }

    func trialEnabled() async -> Bool { enabled }
}

@available(macOS 14.0, *)
final class MeetingShadowWorkerTests: XCTestCase {
    private var root: URL!
    private let store = MemoryMeetingKeyStore()
    private let api = FakeShadowAPI()

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("shadow-worker-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func worker(_ capability: KeychainMeetingKeyStore.Capability = .ok) -> MeetingShadowWorker {
        MeetingShadowWorker(api: api, store: store, capability: capability,
                            root: root.appendingPathComponent("shadows"), device: "mac-test")
    }

    private func sha(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func sealItem(createKey: Bool) throws -> ShadowWorkItem {
        let transcript = Data("Alex: synthetic transcript".utf8)
        let audio = Data(repeating: 3, count: 4096)
        let audioURL = root.appendingPathComponent("audio.m4a")
        try audio.write(to: audioURL)
        api.members["field/transcript"] = transcript
        return ShadowWorkItem(
            meeting_id: 7, key_name: "m-p-7", key_origin: createKey ? "mac" : "iphone", action: "seal",
            digest: nil,
            members: [
                ShadowWorkMember(name: "field/transcript", sha256: sha(transcript), size: transcript.count, path: nil),
                ShadowWorkMember(name: "folder/audio.m4a", sha256: sha(audio), size: audio.count, path: audioURL.path),
            ],
            create_key: createKey, reason: nil
        )
    }

    private func item(_ action: String, reason: String? = nil) -> ShadowWorkItem {
        ShadowWorkItem(meeting_id: 7, key_name: "m-p-7", key_origin: "mac", action: action, digest: nil,
                       members: nil, create_key: nil, reason: reason)
    }

    func testSealsWithANewKeyThenChecksThenFinalCheckDestroys() async throws {
        let w = worker()
        api.items = [try sealItem(createKey: true)]
        var reports = await w.pass()
        XCTAssertEqual(reports.map(\.event), ["capability", "sealed"])
        XCTAssertEqual(reports[1].key_created, true)
        let sealed = try XCTUnwrap(reports[1].digest)
        XCTAssertNotNil(try store.key(named: "m-p-7"))

        api.items = [item("check_key"), item("verify")]
        reports = await w.pass()
        XCTAssertEqual(reports.map { $0.result ?? "" }, ["ok", "ok"])
        XCTAssertEqual(reports[1].digest, sealed)

        api.items = [item("final")]
        reports = await w.pass()
        XCTAssertEqual(reports.map(\.event), ["final"])
        XCTAssertEqual(reports[0].result, "ok")
        XCTAssertEqual(reports[0].digest, sealed)
        // Kept until the server has filed the final check and asks for it.
        XCTAssertNotNil(try store.key(named: "m-p-7"))
        api.items = [item("destroy")]
        reports = await w.pass()
        XCTAssertEqual(reports.map(\.event), ["destroyed"])
        XCTAssertNil(try store.key(named: "m-p-7"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("shadows/m-p-7").path))
    }

    func testAMissingKeyFromAnotherDeviceIsReportedNotMade() async throws {
        let w = worker()
        api.items = [try sealItem(createKey: false)]
        let reports = await w.pass()
        XCTAssertEqual(reports.last?.event, "seal_failed")
        XCTAssertEqual(reports.last?.result, "key_missing")
        XCTAssertNil(try store.key(named: "m-p-7"))
        // Once iCloud Keychain delivers it, the Mac seals with it.
        _ = try store.createKey(named: "m-p-7")
        let after = await w.pass()
        XCTAssertEqual(after.last?.event, "sealed")
    }

    func testKeyLossAndCorruptionAreReported() async throws {
        let w = worker()
        api.items = [try sealItem(createKey: true)]
        await w.pass()
        let blobs = root.appendingPathComponent("shadows/m-p-7/blobs")
        let blob = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: blobs, includingPropertiesForKeys: nil).first)
        var bytes = try Data(contentsOf: blob)
        bytes[bytes.count - 1] ^= 0xFF
        try bytes.write(to: blob)
        api.items = [item("verify")]
        let verified = await w.pass()
        XCTAssertEqual(verified.last?.result, "decrypt_failed")
        try store.deleteKey(named: "m-p-7")
        api.items = [item("check_key"), item("final")]
        let reports = await w.pass()
        XCTAssertEqual(reports.map { $0.result ?? "-" }, ["key_missing", "key_missing"])
        XCTAssertEqual(reports.last?.event, "final")
    }

    func testPlaintextThatMovedIsReportedAsChanged() async throws {
        let w = worker()
        var sealing = try sealItem(createKey: true)
        api.members["field/transcript"] = Data("edited meanwhile".utf8)
        sealing.digest = nil
        api.items = [sealing]
        let report = await w.pass().last
        XCTAssertEqual(report?.event, "seal_failed")
        XCTAssertEqual(report?.result, "changed")
    }

    func testDiscardWhenTheTrialIsOff() async throws {
        let w = worker()
        api.items = [try sealItem(createKey: true)]
        await w.pass()
        api.enabled = false
        api.items = [item("discard", reason: "trial off")]
        let reports = await w.pass()
        XCTAssertEqual(reports.last?.event, "destroyed")
        XCTAssertEqual(reports.last?.reason, "trial off")
        XCTAssertTrue(store.names.isEmpty)
    }

    func testNothingIsWrittenWhileTheTrialIsOffAndClean() async throws {
        let w = worker()
        api.enabled = false
        api.items = []
        let first = await w.pass()
        let second = await w.pass()
        XCTAssertEqual(first + second, [])
        XCTAssertTrue(api.reports.isEmpty)  // not even the capability report
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("shadows").path))
        // On for a while (capability reported), then off again: silent.
        api.enabled = true
        await w.pass()
        let sent = api.reports.count
        XCTAssertGreaterThan(sent, 0)
        api.enabled = false
        try? FileManager.default.removeItem(at: root.appendingPathComponent("shadows"))
        let off = await w.pass()
        XCTAssertEqual(off, [])
        XCTAssertEqual(api.reports.count, sent)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("shadows").path))
    }

    func testABuildWithoutKeychainOnlySaysSoWhileTheTrialIsOn() async throws {
        let w = worker(.noKeychain)
        api.enabled = false
        let off = await w.pass()
        XCTAssertEqual(off, [])
        api.enabled = true
        api.items = [try sealItem(createKey: true)]
        let reports = await w.pass()
        XCTAssertEqual(reports.map(\.event), ["capability"])
        XCTAssertEqual(reports.first?.capability, "no-keychain")
        let again = await w.pass()
        XCTAssertEqual(again, [])  // once
        XCTAssertTrue(store.names.isEmpty)
    }

    /// The inbox's check of a payload an iPhone sealed under its own key.
    func testOpeningAnIPhonesSealedPayload() throws {
        let payload = Data(#"{"markdown":"synthetic"}"#.utf8)
        let phoneKeys = MemoryMeetingKeyStore()
        let key = try phoneKeys.createKey(named: "m-p-1")
        let sealed = root.appendingPathComponent("payload.sealed")
        try MeetingShadowFormat.seal(payload, key: key, keyName: "m-p-1", blob: "payload", to: sealed)

        let macKeys = MemoryMeetingKeyStore()
        // Not synced yet.
        XCTAssertEqual(MeetingShadowInbox.check(sealed: sealed, keyName: "m-p-1", payload: payload, keys: macKeys).result,
                       "key_missing")
        // A key of the same name that isn't the iPhone's.
        _ = try macKeys.createKey(named: "m-p-1")
        XCTAssertEqual(MeetingShadowInbox.check(sealed: sealed, keyName: "m-p-1", payload: payload, keys: macKeys).result,
                       "decrypt_failed")
        // The iPhone's key arrived: opens, and must equal the readable payload.
        XCTAssertEqual(MeetingShadowInbox.check(sealed: sealed, keyName: "m-p-1", payload: payload, keys: phoneKeys).result, "ok")
        XCTAssertEqual(MeetingShadowInbox.check(sealed: sealed, keyName: "m-p-1", payload: Data("other".utf8), keys: phoneKeys).result,
                       "mismatch")
    }

    /// Against a real dev server (synthetic data only): set
    /// AGENDA_SHADOW_E2E_URL, e.g. http://127.0.0.1:8584, with the trial
    /// switched on. Skipped otherwise (and in CI).
    func testAgainstADevServer() async throws {
        guard let url = ProcessInfo.processInfo.environment["AGENDA_SHADOW_E2E_URL"].flatMap(URL.init(string:)) else {
            throw XCTSkip("AGENDA_SHADOW_E2E_URL not set")
        }
        let live = MeetingShadowWorker(api: LocalMeetingShadowAPI(base: url), store: store, capability: .ok,
                                       root: root.appendingPathComponent("shadows"), device: "mac-e2e")
        var all: [ShadowReport] = []
        for _ in 0..<6 { all += await live.pass() }
        let events = Set(all.map(\.event))
        print("e2e events:", all.map { "\($0.event)/\($0.result ?? "-")" })
        XCTAssertTrue(events.contains("sealed"), "\(all)")
        XCTAssertFalse(all.contains { $0.event == "seal_failed" }, "\(all)")
        // Shred one (option 1, as the server does it), then the final check.
        let target = try XCTUnwrap(all.first { $0.event == "sealed" }?.meeting_id)
        var shred = URLRequest(url: url.appendingPathComponent("api/meetings/\(target)/shred"))
        shred.httpMethod = "POST"
        shred.setValue("application/json", forHTTPHeaderField: "Content-Type")
        shred.httpBody = Data(#"{"confirm": true}"#.utf8)
        let (_, response) = try await URLSession.shared.data(for: shred)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        let after = await live.pass()
        print("e2e after shred:", after.map { "\($0.event)/\($0.result ?? "-")/\($0.meeting_id ?? 0)" })
        XCTAssertEqual(after.filter { $0.meeting_id == target }.map(\.event), ["final"])
        XCTAssertEqual(after.first { $0.event == "final" }?.result, "ok")
        let then = await live.pass()
        XCTAssertEqual(then.filter { $0.meeting_id == target }.map(\.event), ["destroyed"])
    }
}
