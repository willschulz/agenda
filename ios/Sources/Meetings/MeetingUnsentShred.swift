import AgendaMeetingCore
import Foundation

/// Meetings this iPhone never sent to the Mac (no project chosen) never
/// reach the Mac's shredding, so the iPhone deletes their raw content
/// itself: once a meeting is older than max(30 days, the Mac's days after
/// review), the same rule the Mac applies to meetings nobody reviewed.
///
/// It only acts on what the Mac shared (`MeetingCloudRecord.shredSetting`
/// on the settings record): an iPhone that has never heard the setting,
/// or heard it off, deletes nothing. A meeting that is recording, waiting
/// for or in processing, or has a project and is waiting to be sent is
/// never deleted. The list warns `warningDays` ahead, and a deadline is
/// never sooner than `noticeDays` after this iPhone heard shredding turned
/// on or its days shortened, so a warning is always shown for a few days.
enum MeetingUnsentShred {
    /// Mirrors `meeting_shred.UNREVIEWED_MIN_DAYS` on the Mac.
    static let minimumDays = 30
    static let noticeDays = 3
    static let warningDays = 7
    static let defaultsKey = "MeetingUnsentShredPolicy"

    /// What this iPhone last heard of the Mac's setting.
    struct Policy: Codable, Equatable {
        var enabled: Bool
        var daysAfterReview: Int
        /// When this iPhone heard shredding turned on (or its days
        /// shortened): no deadline falls sooner than `noticeDays` after.
        var noticeFrom: Date

        var keepDays: Int { max(MeetingUnsentShred.minimumDays, daysAfterReview) }
    }

    static func load(_ defaults: UserDefaults = .standard) -> Policy? {
        guard let data = defaults.data(forKey: defaultsKey) else { return nil }
        return try? JSONDecoder().decode(Policy.self, from: data)
    }

    static func store(_ policy: Policy, _ defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(policy) {
            defaults.set(data, forKey: defaultsKey)
        }
    }

    /// The policy after hearing `setting` from the Mac. Turning on, or
    /// shortening the days while on, restarts the notice.
    static func updated(_ old: Policy?, heard setting: MeetingCloudRecord.ShredSetting, now: Date) -> Policy {
        let wasOn = old?.enabled == true
        let shortened = wasOn && setting.daysAfterReview < (old?.daysAfterReview ?? 0)
        let restart = setting.enabled && (!wasOn || shortened)
        return Policy(
            enabled: setting.enabled,
            daysAfterReview: setting.daysAfterReview,
            noticeFrom: restart ? now : (old?.noticeFrom ?? now)
        )
    }

    static func heard(_ setting: MeetingCloudRecord.ShredSetting, now: Date = Date(), _ defaults: UserDefaults = .standard) {
        let old = load(defaults)
        let new = updated(old, heard: setting, now: now)
        if new != old { store(new, defaults) }
    }

    /// Whether this rule covers the meeting at all: never sent, not yet
    /// shredded, finished processing (or failed), not waiting to be sent,
    /// and not the meeting being worked on right now.
    static func covers(_ meeting: StoredMeeting, busyID: String? = nil) -> Bool {
        meeting.upload.revisionSent == 0
            && meeting.shreddedAt == nil
            && (meeting.phase == .ready || meeting.phase == .failed)
            && !meeting.needsSending
            && meeting.id != busyID
    }

    /// When the meeting's raw content goes, or nil if it doesn't.
    static func deadline(_ meeting: StoredMeeting, policy: Policy?, busyID: String? = nil) -> Date? {
        guard let policy, policy.enabled, covers(meeting, busyID: busyID) else { return nil }
        let byAge = meeting.startedAt.addingTimeInterval(Double(policy.keepDays) * 86_400)
        let byNotice = policy.noticeFrom.addingTimeInterval(Double(noticeDays) * 86_400)
        return max(byAge, byNotice)
    }

    static func isDue(_ meeting: StoredMeeting, policy: Policy?, now: Date, busyID: String? = nil) -> Bool {
        guard let deadline = deadline(meeting, policy: policy, busyID: busyID) else { return false }
        return deadline <= now
    }

    /// The list's warning, within `warningDays` of the deadline.
    static func warning(_ meeting: StoredMeeting, policy: Policy?, now: Date) -> String? {
        guard let deadline = deadline(meeting, policy: policy) else { return nil }
        let left = deadline.timeIntervalSince(now)
        guard left <= Double(warningDays) * 86_400 else { return nil }
        let days = Int((left / 86_400).rounded(.up))
        if days <= 1 { return "Deleted within a day unless sent to the Mac" }
        return "Deleted in \(days) days unless sent to the Mac"
    }
}

extension StoredMeeting {
    /// Shredded here because it was never sent (the Mac never had it).
    var shreddedUnsent: Bool { shreddedAt != nil && upload.revisionSent == 0 }
}
