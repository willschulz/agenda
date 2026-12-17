import AgendaMeetingCore
import AgendaSyncCore
import Foundation
import UIKit

/// What this iPhone shares with the user's other devices about meetings:
/// that it is recording (so the Mac can join, and the other way round),
/// and the owner's voice profile.
///
/// Both travel as single records in the `AgendaMeetings` iCloud zone (see
/// `MeetingLiveSessions` and `MeetingVoiceProfileRecord`); nothing is ever
/// deleted.
@MainActor
final class MeetingDeviceLink: ObservableObject {
    /// Recordings running on other devices that this iPhone can join.
    @Published private(set) var joinable: [MeetingLiveSession] = []

    private static let deviceIDKey = "agenda.meetings.deviceID"
    let deviceID: String = {
        if let saved = UserDefaults.standard.string(forKey: deviceIDKey) { return saved }
        let made = UUID().uuidString
        UserDefaults.standard.set(made, forKey: deviceIDKey)
        return made
    }()

    // Created on first use: CKContainer traps in builds without the iCloud
    // entitlement (tests, unsigned simulator runs).
    private lazy var cloud = MeetingSessionCloud(containerIdentifier: agendaCloudContainerIdentifier)
    private var heartbeat: Timer?
    private var announced: MeetingLiveSession?
    private var watchTask: Task<Void, Never>?

    var isEnabled: Bool {
        // The preview board never syncs, and builds without the iCloud
        // entitlement (unsigned simulator runs) would trap in CKContainer.
        #if DEBUG
        AgendaCloudKit.isAvailable && !AgendaPreviewData.isEnabled
        #else
        AgendaCloudKit.isAvailable
        #endif
    }

    // MARK: Recording on this iPhone

    func recordingStarted(_ meeting: StoredMeeting) {
        #if DEBUG
        if Self.fakeJoinable != nil {
            // Fake sessions are never announced: no iCloud in the simulator.
            joinable = []
            return
        }
        #endif
        guard isEnabled, let sessionID = meeting.sessionID else { return }
        let entry = MeetingLiveSession(
            sessionID: sessionID,
            title: meeting.title,
            projectStableID: meeting.projectStableID,
            projectName: meeting.projectName,
            startedAt: meeting.startedAt,
            deviceID: deviceID,
            deviceName: UIDevice.current.name,
            platform: "iphone",
            mode: MeetingMode.from(expectedSpeakers: meeting.expectedSpeakers).rawValue,
            attendees: meeting.attendees
        )
        announced = entry
        joinable = []
        publish(entry)
        heartbeat?.invalidate()
        heartbeat = Timer.scheduledTimer(withTimeInterval: MeetingLiveSessions.heartbeatInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, var entry = self.announced else { return }
                entry.heartbeatAt = Date()
                self.announced = entry
                self.publish(entry)
            }
        }
    }

    func recordingStopped() {
        #if DEBUG
        if let fake = Self.fakeJoinable {
            joinable = watchers > 0 ? fake : []
            return
        }
        #endif
        heartbeat?.invalidate()
        heartbeat = nil
        guard var entry = announced else { return }
        announced = nil
        entry.heartbeatAt = Date()
        entry.endedAt = Date()
        publish(entry)
    }

    private func publish(_ entry: MeetingLiveSession) {
        let cloud = cloud
        Task {
            do {
                try await cloud.updateLiveSessions { MeetingLiveSessions.upsert(entry, into: $0) }
            } catch {
                NSLog("Agenda meetings: couldn't announce the recording: %@", error.localizedDescription)
            }
        }
    }

    // MARK: Recordings on other devices

    /// While the Meetings screen is open, look every 15 s for recordings
    /// to join.
    private var watchers = 0

    /// Looks for recordings on other devices to join every 15 s while
    /// anyone watches: the app while it's open, and the Meetings screen.
    func watch(_ on: Bool) {
        watchers = max(0, watchers + (on ? 1 : -1))
        #if DEBUG
        if let fake = Self.fakeJoinable {
            joinable = watchers > 0 ? fake : []
            return
        }
        #endif
        guard watchers > 0, isEnabled else {
            watchTask?.cancel()
            watchTask = nil
            joinable = []
            return
        }
        guard watchTask == nil else {
            // Already watching; look now (the Meetings screen just opened).
            Task { await refresh() }
            return
        }
        watchTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }

    func refresh() async {
        #if DEBUG
        if let fake = Self.fakeJoinable {
            joinable = fake
            return
        }
        #endif
        guard isEnabled, announced == nil else {
            // Recording here: nothing to join.
            setJoinable([])
            return
        }
        let list = (try? await cloud.liveSessions()) ?? []
        setJoinable(MeetingLiveSessions.joinable(list, excludingDevice: deviceID))
    }

    /// Publishes only real changes: this check runs every 15 s, also while
    /// recording, and each publish redraws the Meetings screen.
    private func setJoinable(_ sessions: [MeetingLiveSession]) {
        if joinable != sessions { joinable = sessions }
    }

    #if DEBUG
    /// Simulator UI tests have no iCloud: `-AgendaFakeJoinableSession YES`
    /// makes this iPhone see a Mac recording "Weekly sync" (a one-on-one
    /// with Alex) to join. `-AgendaFakeJoinableDevice`,
    /// `-AgendaFakeJoinableTitle` and `-AgendaFakeJoinableCount 2` (a second
    /// session, on an iPhone) change it for layout checks. Joining it never
    /// reaches CloudKit.
    static let fakeJoinable: [MeetingLiveSession]? = {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: "AgendaFakeJoinableSession") else { return nil }
        let started = Date().addingTimeInterval(-12 * 60)
        var sessions = [MeetingLiveSession(
            sessionID: "fake-session-1",
            title: defaults.string(forKey: "AgendaFakeJoinableTitle") ?? "Weekly sync",
            startedAt: started,
            deviceID: "fake-mac",
            deviceName: defaults.string(forKey: "AgendaFakeJoinableDevice") ?? "Studio Mac",
            platform: "mac",
            heartbeatAt: Date(),
            mode: MeetingMode.oneOnOne.rawValue,
            attendees: ["Alex"]
        )]
        if defaults.integer(forKey: "AgendaFakeJoinableCount") >= 2 {
            sessions.append(MeetingLiveSession(
                sessionID: "fake-session-2",
                title: "Design review",
                startedAt: started.addingTimeInterval(5 * 60),
                deviceID: "fake-iphone",
                deviceName: "Spare iPhone",
                platform: "iphone",
                heartbeatAt: Date(),
                mode: MeetingMode.group.rawValue,
                attendees: ["Priya", "Sam"]
            ))
        }
        return sessions
    }()
    #endif

    // MARK: Voice profile

    /// The newer of `local` and iCloud's profile, saved to iCloud if this
    /// one is newer. Returns nil when there's nothing to change locally.
    func syncVoiceProfile(_ local: MeetingVoiceProfile?) async -> MeetingVoiceProfile? {
        guard isEnabled else { return nil }
        do {
            let remote = try await cloud.voiceProfile()
            let keep = MeetingVoiceProfileRecord.newer(local, remote)
            if let keep, keep != remote {
                _ = try await cloud.saveVoiceProfile(keep)
            }
            return keep != local ? keep : nil
        } catch {
            NSLog("Agenda meetings: voice profile sync failed: %@", error.localizedDescription)
            return nil
        }
    }
}
