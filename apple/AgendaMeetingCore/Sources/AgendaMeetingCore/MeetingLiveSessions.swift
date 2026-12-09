import CloudKit
import Foundation

/// A recording in progress on one of the user's devices, announced so the
/// others can join it: recordings that join share `sessionID`, and Agenda
/// treats them as recordings of one meeting.
public struct MeetingLiveSession: Codable, Hashable, Sendable, Identifiable {
    public var sessionID: String
    public var title: String
    public var projectStableID: String?
    public var projectName: String?
    public var startedAt: Date
    /// A random ID per app install (not the device's name), so a device
    /// never offers to join its own recording.
    public var deviceID: String
    public var deviceName: String
    /// "mac" or "iphone".
    public var platform: String
    public var heartbeatAt: Date
    public var endedAt: Date?
    /// Who's talking, as set where the recording started: "justMe",
    /// "oneOnOne" or "group". A device joining uses the same. Nil from
    /// versions before it was shared.
    public var mode: String?
    /// The participants named where the recording started.
    public var attendees: [String]?

    public var id: String { "\(sessionID)/\(deviceID)" }

    public init(
        sessionID: String,
        title: String,
        projectStableID: String? = nil,
        projectName: String? = nil,
        startedAt: Date,
        deviceID: String,
        deviceName: String,
        platform: String,
        heartbeatAt: Date? = nil,
        endedAt: Date? = nil,
        mode: String? = nil,
        attendees: [String]? = nil
    ) {
        self.sessionID = sessionID
        self.title = title
        self.projectStableID = projectStableID
        self.projectName = projectName
        self.startedAt = startedAt
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.platform = platform
        self.heartbeatAt = heartbeatAt ?? startedAt
        self.endedAt = endedAt
        self.mode = mode
        self.attendees = attendees
    }
}

/// The list of live recordings, kept in one record so every device can
/// read it by ID (no iCloud query indexes) and so nothing is ever deleted:
/// entries leave the list when they're stale, the record stays.
public enum MeetingLiveSessions {
    /// A recorder refreshes its heartbeat about this often.
    public static let heartbeatInterval: TimeInterval = 60
    /// Without a heartbeat for this long, a recording is presumed over
    /// (the app quit or lost its connection).
    public static let staleAfter: TimeInterval = 3 * 60
    /// Ended or stale entries stay in the list this long, then go.
    public static let keepFor: TimeInterval = 6 * 60 * 60

    public static let recordType = "AgendaLiveRecordings"
    public static let sessionsKey = "sessionsJSON"
    public static var recordID: CKRecord.ID {
        CKRecord.ID(recordName: "live-recordings", zoneID: MeetingCloudRecord.zoneID)
    }

    /// Replaces this device's entry for the session (or adds it) and drops
    /// old entries.
    public static func upsert(
        _ session: MeetingLiveSession,
        into list: [MeetingLiveSession],
        now: Date = Date()
    ) -> [MeetingLiveSession] {
        var out = pruned(list, now: now).filter { $0.id != session.id }
        out.append(session)
        return out.sorted { $0.startedAt < $1.startedAt }
    }

    public static func pruned(_ list: [MeetingLiveSession], now: Date = Date()) -> [MeetingLiveSession] {
        list.filter { now.timeIntervalSince($0.endedAt ?? $0.heartbeatAt) < keepFor }
    }

    /// Recordings running on other devices right now, one per session
    /// (the earliest device's entry), newest first.
    public static func joinable(
        _ list: [MeetingLiveSession],
        excludingDevice deviceID: String,
        now: Date = Date()
    ) -> [MeetingLiveSession] {
        let ownSessions = Set(list.filter { $0.deviceID == deviceID }.map(\.sessionID))
        let live = list.filter {
            $0.endedAt == nil
                && $0.deviceID != deviceID
                && now.timeIntervalSince($0.heartbeatAt) < staleAfter
                && !ownSessions.contains($0.sessionID)
        }
        var bySession: [String: MeetingLiveSession] = [:]
        for session in live {
            if let existing = bySession[session.sessionID], existing.startedAt <= session.startedAt { continue }
            bySession[session.sessionID] = session
        }
        return bySession.values.sorted { $0.startedAt > $1.startedAt }
    }

    public static func decode(_ record: CKRecord) -> [MeetingLiveSession] {
        guard let text = record[sessionsKey] as? String, let data = text.data(using: .utf8) else { return [] }
        return (try? MeetingCloudRecord.decoder().decode([MeetingLiveSession].self, from: data)) ?? []
    }

    public static func encode(_ list: [MeetingLiveSession], into record: CKRecord) {
        let data = (try? MeetingCloudRecord.encoder().encode(list)) ?? Data("[]".utf8)
        record[sessionsKey] = String(decoding: data, as: UTF8.self) as CKRecordValue
    }
}

/// The owner's voice profile, shared between their devices so a profile
/// recorded on the iPhone also labels them on the Mac, and the other way
/// round. The newer profile wins.
public enum MeetingVoiceProfileRecord {
    public static let recordType = "AgendaVoiceProfile"
    public static let profileKey = "profileJSON"
    public static var recordID: CKRecord.ID {
        CKRecord.ID(recordName: "voice-profile", zoneID: MeetingCloudRecord.zoneID)
    }

    public static func decode(_ record: CKRecord) -> MeetingVoiceProfile? {
        guard let text = record[profileKey] as? String, let data = text.data(using: .utf8) else { return nil }
        return try? MeetingCloudRecord.decoder().decode(MeetingVoiceProfile.self, from: data)
    }

    public static func encode(_ profile: MeetingVoiceProfile, into record: CKRecord) {
        guard let data = try? MeetingCloudRecord.encoder().encode(profile) else { return }
        record[profileKey] = String(decoding: data, as: UTF8.self) as CKRecordValue
    }

    /// Which of two profiles to keep: the more recently updated one.
    public static func newer(_ a: MeetingVoiceProfile?, _ b: MeetingVoiceProfile?) -> MeetingVoiceProfile? {
        guard let a else { return b }
        guard let b else { return a }
        return b.updatedAt > a.updatedAt ? b : a
    }
}

/// Reads and writes the live-recordings and voice-profile records. Both
/// apps use it; it needs the iCloud entitlement, so callers create it only
/// in builds that have it.
public actor MeetingSessionCloud {
    private let database: CKDatabase
    private var zoneReady = false

    public init(containerIdentifier: String) {
        database = CKContainer(identifier: containerIdentifier).privateCloudDatabase
    }

    private func ensureZone() async throws {
        guard !zoneReady else { return }
        _ = try await database.modifyRecordZones(saving: [CKRecordZone(zoneID: MeetingCloudRecord.zoneID)], deleting: [])
        zoneReady = true
    }

    private func fetchOrNew(_ id: CKRecord.ID, type: String) async throws -> CKRecord {
        do {
            return try await database.record(for: id)
        } catch let error as CKError where error.code == .unknownItem || error.code == .zoneNotFound {
            return CKRecord(recordType: type, recordID: id)
        }
    }

    public func liveSessions() async throws -> [MeetingLiveSession] {
        do {
            return MeetingLiveSessions.decode(try await database.record(for: MeetingLiveSessions.recordID))
        } catch let error as CKError where error.code == .unknownItem || error.code == .zoneNotFound {
            return []
        }
    }

    /// Read-modify-write of the live list; retries when another device
    /// changed it in between.
    @discardableResult
    public func updateLiveSessions(
        _ mutate: @Sendable ([MeetingLiveSession]) -> [MeetingLiveSession]
    ) async throws -> [MeetingLiveSession] {
        try await ensureZone()
        for attempt in 0..<4 {
            let record = try await fetchOrNew(MeetingLiveSessions.recordID, type: MeetingLiveSessions.recordType)
            let list = mutate(MeetingLiveSessions.decode(record))
            MeetingLiveSessions.encode(list, into: record)
            do {
                let result = try await database.modifyRecords(
                    saving: [record], deleting: [], savePolicy: .ifServerRecordUnchanged
                )
                if case .failure(let error)? = result.saveResults[record.recordID] { throw error }
                return list
            } catch let error as CKError where error.code == .serverRecordChanged && attempt < 3 {
                continue
            }
        }
        return []
    }

    public func voiceProfile() async throws -> MeetingVoiceProfile? {
        do {
            return MeetingVoiceProfileRecord.decode(try await database.record(for: MeetingVoiceProfileRecord.recordID))
        } catch let error as CKError where error.code == .unknownItem || error.code == .zoneNotFound {
            return nil
        }
    }

    /// Saves the profile unless iCloud already holds a newer one, and
    /// returns the one to keep.
    public func saveVoiceProfile(_ profile: MeetingVoiceProfile) async throws -> MeetingVoiceProfile {
        try await ensureZone()
        let record = try await fetchOrNew(MeetingVoiceProfileRecord.recordID, type: MeetingVoiceProfileRecord.recordType)
        let keep = MeetingVoiceProfileRecord.newer(MeetingVoiceProfileRecord.decode(record), profile) ?? profile
        guard keep == profile else { return keep }
        MeetingVoiceProfileRecord.encode(profile, into: record)
        _ = try await database.modifyRecords(saving: [record], deleting: [], savePolicy: .changedKeys)
        return profile
    }
}
