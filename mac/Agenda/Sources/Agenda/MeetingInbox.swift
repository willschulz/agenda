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
/// iCloud space back. It never deletes records or the zone (see
/// `MeetingCloudRecord`).
@available(macOS 14.0, *)
actor MeetingInbox {
    private let database: CKDatabase
    private let localAPI: URL
    private let tokenURL: URL
    private var loop: Task<Void, Never>?
    private var running = false
    private(set) var lastMessage = "Not started"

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
                    guard let inbound = MeetingCloudRecord.inbound(record), inbound.needsFiling else {
                        continue
                    }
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
