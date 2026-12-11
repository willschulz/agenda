import CloudKit
import Foundation

/// How a meeting travels from iPhone to Mac through the user's private
/// iCloud database.
///
/// Meetings live in their own zone, apart from the board's sync zone, and
/// use their own record type. The board sync engines on both devices see
/// these records (CKSyncEngine fetches every zone) and ignore the unknown
/// type. Two rules keep it that way:
///
/// - Never delete a meeting record or the meetings zone. The board engines
///   treat physical deletions and zone deletions as alarms and quarantine
///   the fetch cycle.
/// - To free iCloud space after filing, the Mac clears the audio asset
///   field (a modification), not the record.
/// - When the Mac shreds a meeting's raw content, it clears both assets
///   and sets `shreddedAt` (again a modification): the record stays as a
///   tombstone, and devices delete their own copies when they see it.
public enum MeetingCloudRecord {
    /// `AGENDA_MEETINGS_ZONE` points the meetings code at another zone, so
    /// a signed test build can try shredding without touching real records.
    public static let zoneName = ProcessInfo.processInfo.environment["AGENDA_MEETINGS_ZONE"]
        .flatMap { $0.isEmpty ? nil : $0 } ?? "AgendaMeetings"
    public static let recordType = "AgendaMeeting"
    public static let schemaVersion = 1

    public static var zoneID: CKRecordZone.ID {
        CKRecordZone.ID(zoneName: zoneName)
    }

    // MARK: Settings the Mac shares with the iPhone

    /// One small record in the zone, written by the Mac and never deleted:
    /// whether the crypto-shredding trial is on (the iPhone can't see the
    /// Mac's settings otherwise). No record means off. It is only written
    /// once the trial has been switched on, so a database whose schema
    /// lacks this record type is never asked to store one while it is off.
    public static let settingsRecordType = "AgendaMeetingSettings"
    public static let shredTrialKey = "shredTrial"
    public static var settingsRecordID: CKRecord.ID {
        CKRecord.ID(recordName: "settings", zoneID: zoneID)
    }

    public static func shredTrialEnabled(_ record: CKRecord?) -> Bool {
        (record?[shredTrialKey] as? Int) == 1
    }

    /// The Mac's shredding setting (`meeting_shred_settings`), on the same
    /// record: whether shredding is on and the days after review. The
    /// iPhone uses it to delete meetings it never sent (they never reach
    /// the Mac's own shredding). Written only once shredding has been on;
    /// a record without these fields means the iPhone hasn't heard.
    public static let shredEnabledKey = "shredEnabled"
    public static let shredDaysAfterReviewKey = "shredDaysAfterReview"

    public struct ShredSetting: Codable, Equatable, Sendable {
        public var enabled: Bool
        public var daysAfterReview: Int

        public init(enabled: Bool, daysAfterReview: Int) {
            self.enabled = enabled
            self.daysAfterReview = daysAfterReview
        }
    }

    /// The shredding setting on a settings record, or nil when the Mac
    /// hasn't shared one.
    public static func shredSetting(_ record: CKRecord?) -> ShredSetting? {
        guard
            let enabled = record?[shredEnabledKey] as? Int,
            let days = record?[shredDaysAfterReviewKey] as? Int
        else { return nil }
        return ShredSetting(enabled: enabled == 1, daysAfterReview: max(0, days))
    }

    public static func setShredSetting(_ record: CKRecord, _ setting: ShredSetting) {
        record[shredEnabledKey] = (setting.enabled ? 1 : 0) as CKRecordValue
        record[shredDaysAfterReviewKey] = setting.daysAfterReview as CKRecordValue
    }

    public static func recordID(meetingID: String) -> CKRecord.ID {
        CKRecord.ID(recordName: "meeting-\(meetingID)", zoneID: zoneID)
    }

    // Written by the iPhone.
    public static let schemaVersionKey = "schemaVersion"
    public static let meetingIDKey = "meetingID"
    public static let projectStableIDKey = "projectStableID"
    public static let titleKey = "title"
    public static let startedAtKey = "startedAt"
    public static let durationKey = "durationSeconds"
    /// Bumped each time the iPhone sends an edited version.
    public static let revisionKey = "revision"
    public static let requestedAtKey = "requestedAt"
    /// JSON `MeetingPayload` as a CKAsset (a long transcript can approach
    /// the 1 MB record limit, so it never goes in a field).
    public static let payloadKey = "payload"
    public static let audioKey = "audio"
    public static let audioExtensionKey = "audioExtension"

    // Written by the Mac.
    public static let filedRevisionKey = "filedRevision"
    public static let filedAtKey = "filedAt"
    public static let filedPathKey = "filedPath"
    public static let fileErrorKey = "fileError"
    public static let audioFiledKey = "audioFiled"
    /// When the Mac shredded the meeting's raw content (transcript and
    /// audio assets cleared). Set once; never cleared.
    public static let shreddedAtKey = "shreddedAt"
    // Crypto-shredding trial (MeetingShadow). Written by the iPhone when it
    // shares a keychain access group with the Mac: the payload sealed
    // under the meeting's key, and that key's name. The readable payload
    // and audio stay until the trial ends; these ride along so the Mac can
    // check that the iPhone's key reached it and opens what was sealed.
    public static let shadowPayloadKey = "shadowPayload"
    public static let shadowKeyNameKey = "shadowKeyName"
    /// The iPhone's latest check of its own shadow, as JSON
    /// `{"at", "device", "result"}`; the Mac forwards it to the trial log.
    public static let shadowCheckKey = "shadowCheck"
    /// The plain fields: enough to read filing status without downloading
    /// the assets.
    public static let statusKeys: [CKRecord.FieldKey] = [
        meetingIDKey, revisionKey, filedRevisionKey, filedAtKey, filedPathKey, fileErrorKey,
        audioFiledKey, shreddedAtKey,
    ]

    /// What the payload asset holds.
    public struct Payload: Codable, Sendable, Equatable {
        public var transcript: MeetingTranscript
        public var markdown: String

        public init(transcript: MeetingTranscript, markdown: String) {
            self.transcript = transcript
            self.markdown = markdown
        }
    }

    public static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    public static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    /// Fills `record` (new, or fetched from the server for an update) with
    /// the iPhone-side fields. `payloadURL` and `audioURL` must stay on
    /// disk until the save finishes.
    public static func populate(
        _ record: CKRecord,
        transcript: MeetingTranscript,
        revision: Int,
        payloadURL: URL,
        audioURL: URL?,
        requestedAt: Date = Date()
    ) {
        record[schemaVersionKey] = schemaVersion as CKRecordValue
        record[meetingIDKey] = transcript.meetingID as CKRecordValue
        record[projectStableIDKey] = transcript.projectStableID as CKRecordValue?
        record[titleKey] = transcript.title as CKRecordValue
        record[startedAtKey] = transcript.startedAt as CKRecordValue
        record[durationKey] = transcript.durationSeconds as CKRecordValue
        record[revisionKey] = revision as CKRecordValue
        record[requestedAtKey] = requestedAt as CKRecordValue
        record[payloadKey] = CKAsset(fileURL: payloadURL)
        if let audioURL {
            record[audioKey] = CKAsset(fileURL: audioURL)
            record[audioExtensionKey] = audioURL.pathExtension as CKRecordValue
        }
    }

    /// The Mac's view of a fetched record.
    public struct Inbound: Sendable {
        public var recordID: CKRecord.ID
        public var meetingID: String
        public var projectStableID: String?
        public var revision: Int
        public var filedRevision: Int
        public var payloadURL: URL?
        public var audioURL: URL?
        public var audioExtension: String
        public var audioFiled: Bool
        public var shreddedAt: Date?
        public var shadowPayloadURL: URL? = nil
        public var shadowKeyName: String? = nil
        public var shadowCheck: String? = nil
        public var requestedAt: Date? = nil

        public var needsFiling: Bool { revision > filedRevision }

        /// Shredded, yet carrying content again: a device that missed the
        /// shred sent it back without a newer revision (a retried upload,
        /// say), so the Mac's filing never sees it. Strip it again.
        public var needsRestrip: Bool {
            shreddedAt != nil && !needsFiling
                && (payloadURL != nil || audioURL != nil || shadowPayloadURL != nil)
        }
    }

    public static func inbound(_ record: CKRecord) -> Inbound? {
        guard
            record.recordType == recordType,
            let meetingID = record[meetingIDKey] as? String,
            (record[schemaVersionKey] as? Int ?? 0) <= schemaVersion
        else { return nil }
        return Inbound(
            recordID: record.recordID,
            meetingID: meetingID,
            projectStableID: record[projectStableIDKey] as? String,
            revision: record[revisionKey] as? Int ?? 1,
            filedRevision: record[filedRevisionKey] as? Int ?? 0,
            payloadURL: (record[payloadKey] as? CKAsset)?.fileURL,
            audioURL: (record[audioKey] as? CKAsset)?.fileURL,
            audioExtension: record[audioExtensionKey] as? String ?? "m4a",
            audioFiled: record[audioFiledKey] as? Int == 1,
            shreddedAt: record[shreddedAtKey] as? Date,
            shadowPayloadURL: (record[shadowPayloadKey] as? CKAsset)?.fileURL,
            shadowKeyName: record[shadowKeyNameKey] as? String,
            shadowCheck: record[shadowCheckKey] as? String,
            requestedAt: record[requestedAtKey] as? Date
        )
    }

    /// Attaches the sealed payload (crypto-shredding trial). `sealedURL`
    /// must stay on disk until the save finishes.
    public static func setShadow(_ record: CKRecord, sealedURL: URL, keyName: String) {
        record[shadowPayloadKey] = CKAsset(fileURL: sealedURL)
        record[shadowKeyNameKey] = keyName as CKRecordValue
    }

    /// Strips a record whose meeting was shredded on the Mac: clears the
    /// transcript and audio assets and stamps `shreddedAt` (kept if already
    /// set). Save it with `.changedKeys`.
    public static func markShredded(_ record: CKRecord, at date: Date = Date()) {
        record[payloadKey] = nil
        record[audioKey] = nil
        if record[shadowKeyNameKey] != nil {
            // Only a record known to carry a shadow (fully fetched): writing
            // a field the Production schema doesn't have yet would fail the
            // whole strip. A record fetched with the plain fields keeps its
            // sealed copy, which the key's destruction makes unreadable.
            record[shadowPayloadKey] = nil
        }
        record[audioFiledKey] = 1 as CKRecordValue
        record[fileErrorKey] = nil
        if record[shreddedAtKey] == nil {
            record[shreddedAtKey] = date as CKRecordValue
        }
    }

    /// Marks a record filed (Mac side). Clears the audio asset when the
    /// audio was copied, to give the iCloud space back.
    public static func markFiled(
        _ record: CKRecord,
        revision: Int,
        path: String,
        audioCopied: Bool,
        at date: Date = Date()
    ) {
        record[filedRevisionKey] = revision as CKRecordValue
        record[filedAtKey] = date as CKRecordValue
        record[filedPathKey] = path as CKRecordValue
        record[fileErrorKey] = nil
        if audioCopied {
            record[audioFiledKey] = 1 as CKRecordValue
            record[audioKey] = nil
        }
    }

    public static func markFailed(_ record: CKRecord, error: String) {
        record[fileErrorKey] = String(error.prefix(500)) as CKRecordValue
    }

    /// The iPhone's view of filing status.
    public struct FilingStatus: Sendable, Equatable {
        public var filedRevision: Int
        public var filedAt: Date?
        public var filedPath: String?
        public var error: String?
        public var audioFiled: Bool
        public var shreddedAt: Date? = nil
    }

    public static func filingStatus(_ record: CKRecord) -> FilingStatus {
        FilingStatus(
            filedRevision: record[filedRevisionKey] as? Int ?? 0,
            filedAt: record[filedAtKey] as? Date,
            filedPath: record[filedPathKey] as? String,
            error: record[fileErrorKey] as? String,
            audioFiled: record[audioFiledKey] as? Int == 1,
            shreddedAt: record[shreddedAtKey] as? Date
        )
    }
}
