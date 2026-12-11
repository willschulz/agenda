import AgendaMeetingCore
import AgendaSyncCore
import CloudKit
import Foundation

/// Files meetings recorded on iPhone.
///
/// Agenda for iPhone saves each meeting (transcript, and optionally the
/// audio) as a record in the private iCloud zone `AgendaMeetings`, apart
/// from the board's sync zone. This inbox fetches that zone's changes about
/// once a minute, hands each new or edited meeting to the local server
/// (`POST /api/meetings/import`, which stores the meeting in Agenda and
/// writes its folder), then marks the record filed so the iPhone can show where it
/// went. After the audio is copied, it clears the audio asset to give the
/// iCloud space back. When Agenda shreds a meeting's raw content, the
/// inbox strips the record too: both assets cleared, `shreddedAt` set, the
/// record kept as a tombstone. It never deletes records or the zone (see
/// `MeetingCloudRecord`).
@available(macOS 14.0, *)
actor MeetingInbox {
    private let database: CKDatabase
    private let localAPI: URL
    private let tokenURL: URL
    private var loop: Task<Void, Never>?
    private var running = false
    private(set) var lastMessage = "Not started"
    /// The iPhone shadow checks already passed on (crypto-shredding trial).
    private var forwardedChecks: [String: String] = [:]
    /// When sharing the trial switch last failed (retried hourly, not every pass).
    private var trialShareFailedAt: Date?
    private var shredShareFailedAt: Date?

    init(localAPI: URL, containerIdentifier: String = agendaCloudContainerIdentifier) {
        self.database = CKContainer(identifier: containerIdentifier).privateCloudDatabase
        self.localAPI = localAPI
        let support = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        )[0]
        .appendingPathComponent(AgendaRuntime.isSandbox ? "Agenda Sandbox" : "Agenda")
        .appendingPathComponent("CloudKit")
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        self.tokenURL = support.appendingPathComponent("meetings-change-token.data")
    }

    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            while !Task.isCancelled {
                await self?.pass()
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    func stop() {
        loop?.cancel()
        loop = nil
    }

    /// One fetch-and-file pass. Safe to call at any time.
    func pass() async {
        guard !running else { return }
        running = true
        defer { running = false }
        var token = loadToken()
        var allFiled = true
        var filedCount = 0
        do {
            while true {
                let changes: (
                    modificationResultsByID: [CKRecord.ID: Result<CKDatabase.RecordZoneChange.Modification, any Error>],
                    deletions: [CKDatabase.RecordZoneChange.Deletion],
                    changeToken: CKServerChangeToken,
                    moreComing: Bool
                )
                do {
                    changes = try await database.recordZoneChanges(
                        inZoneWith: MeetingCloudRecord.zoneID,
                        since: token
                    )
                } catch let error as CKError where error.code == .changeTokenExpired {
                    token = nil
                    continue
                }
                for (_, result) in changes.modificationResultsByID {
                    guard case .success(let modification) = result else { continue }
                    let record = modification.record
                    if let inbound = MeetingCloudRecord.inbound(record), let check = inbound.shadowCheck,
                       forwardedChecks[inbound.meetingID] != check {
                        // Crypto-shredding trial: the iPhone's check of its
                        // shadow, passed on once per change (a record that
                        // won't file comes round again every pass).
                        await MeetingShadowInbox.forwardCheck(localAPI: localAPI, meetingID: inbound.meetingID, json: check)
                        forwardedChecks[inbound.meetingID] = check
                    }
                    guard let inbound = MeetingCloudRecord.inbound(record) else { continue }
                    if inbound.needsRestrip {
                        if !(await restrip(record)) { allFiled = false }
                        continue
                    }
                    guard inbound.needsFiling else { continue }
                    if await file(record: record, inbound: inbound) {
                        filedCount += 1
                    } else {
                        allFiled = false
                    }
                }
                // Only advance past meetings that were filed; otherwise the
                // next pass sees them again.
                if allFiled {
                    token = changes.changeToken
                    saveToken(token)
                }
                if !changes.moreComing || !allFiled { break }
            }
            await stripShredded()
            await shareTrialSwitch()
            await shareShredSetting()
            if filedCount > 0 {
                // A meeting from the iPhone may have been recorded on this
                // Mac (or another device) too.
                await MeetingRecorderController.shared.checkCombines()
            }
            lastMessage = filedCount > 0
                ? "Filed \(filedCount) meeting(s)"
                : (allFiled ? "Up to date" : "Some meetings could not be filed yet")
        } catch let error as CKError where error.code == .zoneNotFound {
            lastMessage = "No meetings yet"
        } catch {
            lastMessage = "Meeting inbox: \(error.localizedDescription)"
            NSLog("Agenda meetings: fetch failed: %@", error.localizedDescription)
        }
    }

    private func file(record: CKRecord, inbound: MeetingCloudRecord.Inbound) async -> Bool {
        guard
            let payloadURL = inbound.payloadURL,
            let payloadData = try? Data(contentsOf: payloadURL),
            let payload = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any],
            let transcript = payload["transcript"] as? [String: Any],
            let markdown = payload["markdown"] as? String
        else {
            await markFailed(record, error: "The Mac couldn't read this meeting's transcript.")
            return false
        }
        // Crypto-shredding trial: open the copy the iPhone sealed, before
        // filing (so the server knows the key is the iPhone's).
        await MeetingShadowInbox.importCheck(localAPI: localAPI, inbound: inbound, payload: payloadData)
        var body: [String: Any] = [
            "meeting_id": inbound.meetingID,
            "revision": inbound.revision,
            "markdown": markdown,
            "transcript": transcript,
        ]
        if let project = inbound.projectStableID { body["project_stable_id"] = project }
        if let audioURL = inbound.audioURL, !inbound.audioFiled {
            body["audio_path"] = audioURL.path
            body["audio_ext"] = inbound.audioExtension
        }
        var request = URLRequest(url: localAPI.appendingPathComponent("api/meetings/import"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 120
        do {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { return false }
            guard (200..<300).contains(http.statusCode) else {
                let detail = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["detail"]
                let message = "The Mac couldn't file this meeting (HTTP \(http.statusCode)): \(detail.map { "\($0)" } ?? "")"
                // 4xx/5xx from our own server won't fix itself on retry,
                // except storage that may come back (an unmounted share).
                await markFailed(record, error: message)
                return false
            }
            let result = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            let folder = result["folder"] as? String ?? ""
            let files = result["files"] as? [String] ?? []
            let audioCopied = files.contains { $0.hasPrefix("audio.") }
            MeetingCloudRecord.markFiled(
                record,
                revision: inbound.revision,
                path: folder,
                audioCopied: audioCopied
            )
            if result["shredded"] as? Bool == true {
                // Agenda shredded this meeting already (an old device sent
                // it again): strip what it brought back.
                MeetingCloudRecord.markShredded(record)
            }
            _ = try await database.modifyRecords(
                saving: [record],
                deleting: [],
                savePolicy: .changedKeys
            )
            NSLog("Agenda meetings: filed %@ into %@", inbound.meetingID, folder)
            return true
        } catch {
            // The local server may be restarting; try again next pass.
            NSLog("Agenda meetings: filing %@ failed: %@", inbound.meetingID, error.localizedDescription)
            return false
        }
    }

    // MARK: The trial switch, for the iPhone

    private static let sharedTrialKey = "MeetingShredTrialShared"

    /// Tells the iPhone whether the crypto-shredding trial is on, through a
    /// settings record in the meetings zone (it can't see this Mac's
    /// settings otherwise). Written only when the switch differs from what
    /// was last shared; never written while the trial has never been on, so
    /// with the trial off nothing new reaches iCloud. Never deleted.
    private func shareTrialSwitch() async {
        struct State: Decodable { var enabled: Bool }
        guard
            let (data, response) = try? await URLSession.shared.data(
                from: localAPI.appendingPathComponent("api/meeting-shred/trial")
            ),
            (response as? HTTPURLResponse)?.statusCode == 200,
            let on = (try? JSONDecoder().decode(State.self, from: data))?.enabled
        else { return }  // unknown: leave what the iPhone has
        let defaults = UserDefaults.standard
        let shared = defaults.object(forKey: Self.sharedTrialKey) as? Bool
        if shared == on { return }
        if let failed = trialShareFailedAt, Date().timeIntervalSince(failed) < 3600 { return }
        let recordID = MeetingCloudRecord.settingsRecordID
        do {
            var record: CKRecord?
            do {
                record = try await database.record(for: recordID)
            } catch let error as CKError where error.code == .unknownItem {
                record = nil
            }
            if !on && !MeetingCloudRecord.shredTrialEnabled(record) {
                // Off, and the iPhone doesn't think otherwise: nothing to write.
                defaults.set(false, forKey: Self.sharedTrialKey)
                return
            }
            let target = record ?? CKRecord(recordType: MeetingCloudRecord.settingsRecordType, recordID: recordID)
            target[MeetingCloudRecord.shredTrialKey] = (on ? 1 : 0) as CKRecordValue
            let saved = try await database.modifyRecords(saving: [target], deleting: [], savePolicy: .changedKeys)
            if case .failure(let error)? = saved.saveResults[recordID] { throw error }
            defaults.set(on, forKey: Self.sharedTrialKey)
            trialShareFailedAt = nil
            NSLog("Agenda meetings: told the iPhone the shredding trial is %@", on ? "on" : "off")
        } catch {
            trialShareFailedAt = Date()
            NSLog("Agenda meetings: sharing the trial switch failed: %@", error.localizedDescription)
        }
    }

    // MARK: The shredding setting, for the iPhone

    private static let sharedShredKey = "MeetingShredSettingShared"

    /// Tells the iPhone whether shredding is on and after how many days,
    /// on the same settings record, so it can delete meetings it never
    /// sent (they never reach this Mac's shredding). Written only when the
    /// setting differs from what was last shared, and never while
    /// shredding has never been on. Kept apart from the trial switch so a
    /// failure of one doesn't hold up the other.
    private func shareShredSetting() async {
        struct State: Decodable { var enabled: Bool; var days_after_review: Int }
        guard
            let (data, response) = try? await URLSession.shared.data(
                from: localAPI.appendingPathComponent("api/meeting-shred/settings")
            ),
            (response as? HTTPURLResponse)?.statusCode == 200,
            let state = try? JSONDecoder().decode(State.self, from: data)
        else { return }  // unknown: leave what the iPhone has
        let setting = MeetingCloudRecord.ShredSetting(enabled: state.enabled, daysAfterReview: state.days_after_review)
        let token = "\(setting.enabled ? 1 : 0):\(setting.daysAfterReview)"
        let defaults = UserDefaults.standard
        if defaults.string(forKey: Self.sharedShredKey) == token { return }
        if let failed = shredShareFailedAt, Date().timeIntervalSince(failed) < 3600 { return }
        let recordID = MeetingCloudRecord.settingsRecordID
        do {
            var record: CKRecord?
            do {
                record = try await database.record(for: recordID)
            } catch let error as CKError where error.code == .unknownItem {
                record = nil
            }
            if !setting.enabled && MeetingCloudRecord.shredSetting(record)?.enabled != true {
                // Off, and the iPhone doesn't think otherwise: nothing to write.
                defaults.set(token, forKey: Self.sharedShredKey)
                return
            }
            let target = record ?? CKRecord(recordType: MeetingCloudRecord.settingsRecordType, recordID: recordID)
            MeetingCloudRecord.setShredSetting(target, setting)
            let saved = try await database.modifyRecords(saving: [target], deleting: [], savePolicy: .changedKeys)
            if case .failure(let error)? = saved.saveResults[recordID] { throw error }
            defaults.set(token, forKey: Self.sharedShredKey)
            shredShareFailedAt = nil
            NSLog("Agenda meetings: told the iPhone shredding is %@ (%d days)", setting.enabled ? "on" : "off", setting.daysAfterReview)
        } catch {
            shredShareFailedAt = Date()
            NSLog("Agenda meetings: sharing the shredding setting failed: %@", error.localizedDescription)
        }
    }

    // MARK: Shredded meetings

    private struct CloudPending: Decodable {
        struct Item: Decodable { var record_meeting_id: String }
        var meetings: [Item]
    }

    /// Strips the iCloud copies of meetings Agenda has shredded: fetches
    /// each record's plain fields only (no asset download), clears the
    /// assets, stamps `shreddedAt`, and reports back. A record that no
    /// longer exists counts as done. Failures wait for the next pass.
    private func stripShredded() async {
        guard
            let (data, response) = try? await URLSession.shared.data(
                from: localAPI.appendingPathComponent("api/meeting-shred/cloud-pending")
            ),
            (response as? HTTPURLResponse)?.statusCode == 200,
            let pending = try? JSONDecoder().decode(CloudPending.self, from: data),
            !pending.meetings.isEmpty
        else { return }
        var done: [String] = []
        for item in pending.meetings {
            let recordID = MeetingCloudRecord.recordID(meetingID: item.record_meeting_id)
            do {
                let fetched = try await database.records(for: [recordID], desiredKeys: MeetingCloudRecord.statusKeys)
                switch fetched[recordID] {
                case .success(let record):
                    MeetingCloudRecord.markShredded(record)
                    let saved = try await database.modifyRecords(saving: [record], deleting: [], savePolicy: .changedKeys)
                    if case .failure(let error)? = saved.saveResults[recordID] { throw error }
                    done.append(item.record_meeting_id)
                case .failure(let error as CKError) where error.code == .unknownItem:
                    done.append(item.record_meeting_id)
                case .failure(let error):
                    throw error
                case nil:
                    continue
                }
            } catch let error as CKError where error.code == .unknownItem {
                done.append(item.record_meeting_id)
            } catch {
                NSLog("Agenda meetings: stripping %@ failed: %@", item.record_meeting_id, error.localizedDescription)
            }
        }
        guard !done.isEmpty else { return }
        var request = URLRequest(url: localAPI.appendingPathComponent("api/meeting-shred/cloud-done"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["record_meeting_ids": done])
        _ = try? await URLSession.shared.data(for: request)
        NSLog("Agenda meetings: stripped %d shredded meeting(s) in iCloud", done.count)
    }

    /// Strips a shredded record that came back with content at a revision
    /// already filed (see `MeetingCloudRecord.Inbound.needsRestrip`).
    private func restrip(_ record: CKRecord) async -> Bool {
        MeetingCloudRecord.markShredded(record)
        do {
            let saved = try await database.modifyRecords(saving: [record], deleting: [], savePolicy: .changedKeys)
            if case .failure(let error)? = saved.saveResults[record.recordID] { throw error }
            NSLog("Agenda meetings: stripped %@ again (content came back after the shred)", record.recordID.recordName)
            return true
        } catch {
            NSLog("Agenda meetings: re-stripping %@ failed: %@", record.recordID.recordName, error.localizedDescription)
            return false
        }
    }

    private func markFailed(_ record: CKRecord, error: String) async {
        guard (record[MeetingCloudRecord.fileErrorKey] as? String) != error else { return }
        MeetingCloudRecord.markFailed(record, error: error)
        _ = try? await database.modifyRecords(saving: [record], deleting: [], savePolicy: .changedKeys)
        NSLog("Agenda meetings: %@", error)
    }

    private func loadToken() -> CKServerChangeToken? {
        guard let data = try? Data(contentsOf: tokenURL) else { return nil }
        return try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: data)
    }

    private func saveToken(_ token: CKServerChangeToken?) {
        guard
            let token,
            let data = try? NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: true)
        else { return }
        try? data.write(to: tokenURL, options: .atomic)
    }
}
