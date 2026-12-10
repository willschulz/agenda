import AgendaMeetingCore
import CryptoKit
import Foundation

/// The Mac's side of the crypto-shredding trial (the server's
/// `meeting_crypto_trial.py` explains the trial).
///
/// Every 15 minutes it asks the local server what to do
/// (`GET /api/meeting-shred/trial/work`) and does it with the keys only
/// this app can reach: seal a meeting's raw content into its shadow under
/// the meeting's key (making the key only for meetings that started on this
/// Mac; an iPhone's key has to arrive through iCloud Keychain), check that
/// keys and shadows are there, decrypt everything once a day, and after a
/// meeting is shredded decrypt its shadow one last time, then destroy key
/// and shadow. It reports each result
/// (`POST /api/meeting-shred/trial/report`); the server decides what
/// counts as a would-be loss. Plaintext stays authoritative: nothing here
/// changes what the user sees.
///
/// Keys live in the Data Protection keychain. A build that can't use it
/// (ad-hoc, unsigned) says so once and does nothing else.
@available(macOS 14.0, *)
actor MeetingShadowWorker {
    static let interval: Duration = .seconds(15 * 60)

    private let api: MeetingShadowAPI
    private let store: MeetingKeyStore
    private let capability: KeychainMeetingKeyStore.Capability
    private let root: URL
    let device: String
    private var loop: Task<Void, Never>?
    private var reportedCapability = false

    init(
        api: MeetingShadowAPI,
        store: MeetingKeyStore,
        capability: KeychainMeetingKeyStore.Capability,
        root: URL,
        device: String
    ) {
        self.api = api
        self.store = store
        self.capability = capability
        self.root = root
        self.device = device
    }

    /// The app's worker: the Data Protection keychain (shared access group
    /// from Info.plist `AgendaMeetingKeyAccessGroup`, if set) and shadows
    /// under Application Support, kept out of Time Machine.
    static func live(localAPI: URL) -> MeetingShadowWorker {
        let group = Bundle.main.object(forInfoDictionaryKey: "AgendaMeetingKeyAccessGroup") as? String
        let store = KeychainMeetingKeyStore(accessGroup: group?.isEmpty == false ? group : nil)
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(AgendaRuntime.dataFolderName)
            .appendingPathComponent("ShredTrial")
            .appendingPathComponent("shadows", isDirectory: true)
        return MeetingShadowWorker(
            api: LocalMeetingShadowAPI(base: localAPI),
            store: store,
            capability: store.probe(),
            root: root,
            device: deviceID()
        )
    }

    /// A random id for this Mac, kept in the app's defaults.
    static func deviceID() -> String {
        let key = "MeetingShadowDeviceID"
        if let id = UserDefaults.standard.string(forKey: key) { return id }
        let id = "mac-" + UUID().uuidString.prefix(8).lowercased()
        UserDefaults.standard.set(id, forKey: key)
        return id
    }

    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            while !Task.isCancelled {
                await self?.pass()
                try? await Task.sleep(for: Self.interval)
            }
        }
    }

    func stop() {
        loop?.cancel()
        loop = nil
    }

    private func base(_ item: ShadowWorkItem) -> ShadowReport {
        ShadowReport(event: "", device: device, meeting_id: item.meeting_id)
    }

    /// One pass. Returns the reports it sent.
    @discardableResult
    func pass() async -> [ShadowReport] {
        var reports: [ShadowReport] = []
        if !reportedCapability {
            var report = ShadowReport(event: "capability", device: device)
            report.capability = capability.rawValue
            reports.append(report)
        }
        guard capability == .ok else {
            // Say so once, and only while the trial is on.
            guard !reportedCapability, await api.trialEnabled() else { return [] }
            if await send(reports) { reportedCapability = true }
            return reports
        }
        guard let work = await api.work(device: device) else { return [] }
        if work.items.isEmpty && !work.enabled {
            // The trial is off and there's nothing to clean up: say nothing,
            // write nothing (no folder, no report).
            return []
        }
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        excludeFromBackups(root)
        for item in work.items {
            let shadow = MeetingShadow(root: root, keyName: item.key_name)
            switch item.action {
            case "seal":
                reports.append(await seal(item, shadow))
            case "check_key":
                var report = base(item)
                report.event = "check"
                report.phase = "key"
                do {
                    if try store.key(named: item.key_name) == nil {
                        report.result = "key_missing"
                    } else {
                        report.result = shadow.exists ? "ok" : "ciphertext_missing"
                    }
                } catch {
                    report.result = "error"
                    report.detail = "\(error)"
                }
                reports.append(report)
            case "verify":
                let checked = shadow.check(store: store)
                var report = base(item)
                report.event = "check"
                report.phase = "verify"
                report.result = checked.result
                report.digest = checked.digest
                report.detail = checked.detail
                reports.append(report)
            case "final":
                let checked = shadow.check(store: store)
                var report = base(item)
                report.event = "final"
                report.result = checked.result
                report.digest = checked.digest
                report.detail = checked.detail
                // The key stays until the server has filed this report: it
                // then asks for "destroy". Destroying now would turn a lost
                // report into a false key_missing at the repeated check.
                reports.append(report)
            case "destroy", "discard":
                if let destroyed = destroy(item, shadow, reason: item.reason ?? "shredded") { reports.append(destroyed) }
            default:
                continue
            }
        }
        if await send(reports) { reportedCapability = true }
        return reports
    }

    private func seal(_ item: ShadowWorkItem, _ shadow: MeetingShadow) async -> ShadowReport {
        var report = base(item)
        do {
            var created = false
            let key: SymmetricKey
            if let existing = try store.key(named: item.key_name) {
                key = existing
            } else if item.create_key == true {
                key = try store.createKey(named: item.key_name)
                created = true
            } else {
                // Another device's key that hasn't arrived: never make one
                // here, that would hide exactly what the trial looks for.
                report.event = "seal_failed"
                report.result = "key_missing"
                return report
            }
            var members: [MeetingShadow.Member] = []
            for m in item.members ?? [] {
                let source: MeetingShadow.Member.Source
                if let path = m.path {
                    source = .file(URL(fileURLWithPath: path))
                } else if let data = await api.member(meetingID: item.meeting_id, name: m.name) {
                    source = .data(data)
                } else {
                    throw MeetingShadowError.changed(m.name)
                }
                members.append(MeetingShadow.Member(name: m.name, sha256: m.sha256, size: m.size, source: source))
            }
            let digest = try shadow.seal(members, key: key)
            report.event = "sealed"
            report.digest = digest
            report.key_created = created ? true : nil
        } catch let error as MeetingShadowError {
            report.event = "seal_failed"
            report.result = error.result
            report.detail = error.description
        } catch {
            report.event = "seal_failed"
            report.result = "error"
            report.detail = error.localizedDescription
        }
        return report
    }

    private func destroy(_ item: ShadowWorkItem, _ shadow: MeetingShadow, reason: String) -> ShadowReport? {
        do {
            try store.deleteKey(named: item.key_name)
            try shadow.destroy()
        } catch {
            NSLog("Agenda shred trial: destroying %@ failed: %@", item.key_name, "\(error)")
            return nil  // the server asks again next pass
        }
        var report = base(item)
        report.event = "destroyed"
        report.reason = reason
        return report
    }

    private func send(_ reports: [ShadowReport]) async -> Bool {
        guard !reports.isEmpty else { return true }
        return await api.report(reports)
    }

    private func excludeFromBackups(_ url: URL) {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var target = url
        try? target.setResourceValues(values)
    }
}

// MARK: - The server's trial endpoints

struct ShadowWorkMember: Decodable, Sendable {
    var name: String
    var sha256: String
    var size: Int
    var path: String?
}

struct ShadowWorkItem: Decodable, Sendable {
    var meeting_id: Int
    var key_name: String
    var key_origin: String?
    var action: String
    var digest: String?
    var members: [ShadowWorkMember]?
    var create_key: Bool?
    var reason: String?
}

struct ShadowWork: Decodable, Sendable {
    var enabled: Bool
    var items: [ShadowWorkItem]
}

struct ShadowReport: Codable, Equatable, Sendable {
    var event: String
    var device: String
    var platform: String = "mac"
    var meeting_id: Int?
    var external_id: String?
    var key_name: String?
    var phase: String?
    var result: String?
    var digest: String?
    var capability: String?
    var detail: String?
    var reason: String?
    var sent_at: String?
    var key_created: Bool?
}

protocol MeetingShadowAPI: Sendable {
    func work(device: String) async -> ShadowWork?
    func member(meetingID: Int, name: String) async -> Data?
    func report(_ reports: [ShadowReport]) async -> Bool
    func trialEnabled() async -> Bool
}

struct LocalMeetingShadowAPI: MeetingShadowAPI {
    let base: URL

    func work(device: String) async -> ShadowWork? {
        var components = URLComponents(
            url: base.appendingPathComponent("api/meeting-shred/trial/work"), resolvingAgainstBaseURL: false
        )!
        components.queryItems = [URLQueryItem(name: "device", value: device), URLQueryItem(name: "platform", value: "mac")]
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = 300  // hashing a new meeting's audio can take a moment
        guard
            let (data, response) = try? await URLSession.shared.data(for: request),
            (response as? HTTPURLResponse)?.statusCode == 200
        else { return nil }
        return try? JSONDecoder().decode(ShadowWork.self, from: data)
    }

    func member(meetingID: Int, name: String) async -> Data? {
        var components = URLComponents(
            url: base.appendingPathComponent("api/meeting-shred/trial/member"), resolvingAgainstBaseURL: false
        )!
        components.queryItems = [URLQueryItem(name: "meeting_id", value: String(meetingID)), URLQueryItem(name: "name", value: name)]
        guard
            let (data, response) = try? await URLSession.shared.data(from: components.url!),
            (response as? HTTPURLResponse)?.statusCode == 200
        else { return nil }
        return data
    }

    func trialEnabled() async -> Bool {
        struct State: Decodable { var enabled: Bool }
        guard
            let (data, response) = try? await URLSession.shared.data(from: base.appendingPathComponent("api/meeting-shred/trial")),
            (response as? HTTPURLResponse)?.statusCode == 200,
            let state = try? JSONDecoder().decode(State.self, from: data)
        else { return false }
        return state.enabled
    }

    func report(_ reports: [ShadowReport]) async -> Bool {
        var request = URLRequest(url: base.appendingPathComponent("api/meeting-shred/trial/report"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        guard let body = try? JSONEncoder().encode(["reports": reports]) else { return false }
        request.httpBody = body
        guard let (_, response) = try? await URLSession.shared.data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }
}

// MARK: - Meetings that come from the iPhone

/// The trial's checks on meetings recorded on iPhone, run by the meeting
/// inbox: opening the payload the iPhone sealed under its own key (which
/// has to have reached this Mac through iCloud Keychain), and passing on
/// the iPhone's checks of its own shadows.
@available(macOS 14.0, *)
enum MeetingShadowInbox {
    private static let store: KeychainMeetingKeyStore = {
        let group = Bundle.main.object(forInfoDictionaryKey: "AgendaMeetingKeyAccessGroup") as? String
        return KeychainMeetingKeyStore(accessGroup: group?.isEmpty == false ? group : nil)
    }()
    private static let usable: Bool = store.probe() == .ok

    /// Before filing: does the iPhone's sealed payload open here, to the
    /// same bytes as the readable one?
    static func importCheck(
        localAPI: URL, inbound: MeetingCloudRecord.Inbound, payload: Data,
        keys: MeetingKeyStore? = nil
    ) async {
        guard let sealed = inbound.shadowPayloadURL, let name = inbound.shadowKeyName else { return }
        guard keys != nil || usable else { return }
        let result = check(sealed: sealed, keyName: name, payload: payload, keys: keys ?? store)
        var report = ShadowReport(event: "import_check", device: MeetingShadowWorker.deviceID())
        report.external_id = inbound.meetingID
        report.key_name = name
        report.result = result.result
        report.detail = result.detail
        report.sent_at = inbound.requestedAt.map { ISO8601DateFormatter().string(from: $0) }
        _ = await LocalMeetingShadowAPI(base: localAPI).report([report])
    }

    static func check(sealed: URL, keyName: String, payload: Data, keys: MeetingKeyStore) -> (result: String, detail: String?) {
        do {
            guard let key = try keys.key(named: keyName) else { return ("key_missing", nil) }
            var opened = Data()
            try MeetingShadowFormat.open(sealed, key: key, keyName: keyName, blob: "payload") { opened.append($0) }
            return opened == payload ? ("ok", nil) : ("mismatch", "the sealed payload isn't the readable one")
        } catch let error as MeetingShadowError {
            return (error.result, error.description)
        } catch {
            return ("error", error.localizedDescription)
        }
    }

    struct PhoneCheck: Decodable {
        var at: String?
        var device: String
        var result: String
    }

    /// The iPhone's latest check of its own shadow of this meeting.
    static func forwardCheck(localAPI: URL, meetingID: String, json: String) async {
        guard let check = try? JSONDecoder().decode(PhoneCheck.self, from: Data(json.utf8)) else { return }
        var report = ShadowReport(event: "check", device: String(check.device.prefix(80)))
        report.platform = "iphone"
        report.external_id = meetingID
        report.phase = "iphone"
        report.result = check.result
        _ = await LocalMeetingShadowAPI(base: localAPI).report([report])
    }
}
