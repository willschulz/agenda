import Foundation

/// Settings > "Sync with iPhone and iPad".
///
/// Only an iCloud-entitled build (the official app) can sync, and even then
/// it syncs only when this switch is on. It is off for a new install. A Mac
/// that has synced before (its `CloudKit` folder holds sync state from an
/// earlier version, which synced automatically) starts with it on, so an
/// update doesn't silently stop that Mac's iPhone from syncing. The choice
/// is written once, the first time it's needed, and never recomputed.
///
/// Turning it off only stops syncing. Nothing in iCloud or on this Mac is
/// deleted or reset.
enum CloudSyncPreference {
    static let key = "AgendaSyncWithiPhone"

    /// Files that only exist once this Mac has synced: the board's sync
    /// engine state and the meetings inbox's change token.
    static let syncStateFiles = ["engine-state.json", "meetings-change-token.data"]

    /// `~/Library/Application Support/Agenda/CloudKit`.
    static var defaultCloudDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Agenda", isDirectory: true)
            .appendingPathComponent("CloudKit", isDirectory: true)
    }

    static func hasSyncedBefore(cloudDirectory: URL) -> Bool {
        syncStateFiles.contains {
            FileManager.default.fileExists(
                atPath: cloudDirectory.appendingPathComponent($0).path
            )
        }
    }

    /// The saved choice, or (first time) the default, saved.
    static func resolve(
        defaults: UserDefaults = .standard,
        cloudDirectory: URL = defaultCloudDirectory
    ) -> Bool {
        if let saved = defaults.object(forKey: key) as? Bool {
            return saved
        }
        let initial = hasSyncedBefore(cloudDirectory: cloudDirectory)
        defaults.set(initial, forKey: key)
        return initial
    }

    static func save(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: key)
    }
}
