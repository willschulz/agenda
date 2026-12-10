import AgendaMeetingCore
import Foundation

/// The iPhone's part of the crypto-shredding trial (the Mac's
/// `MeetingShadowWorker` and the server's `meeting_crypto_trial.py`
/// describe the trial).
///
/// When this app shares a keychain access group with the Mac app
/// (Info.plist `AgendaMeetingKeyAccessGroup`, matching a
/// `keychain-access-groups` entitlement in both apps), each meeting the
/// iPhone sends gets its own key here, synchronized to the Mac through
/// iCloud Keychain, and its payload sealed under it rides along to iCloud
/// beside the readable one. The Mac checks that the key reached it and
/// that the sealed copy opens; the iPhone checks its own copy about once
/// a day. Plaintext stays authoritative either way.
///
/// It runs only while the Mac has the trial switched on: the Mac shares
/// its switch through a settings record in the meetings zone
/// (`MeetingCloudRecord.settingsRecordID`), which the iPhone reads with
/// each filing-status refresh; no record (the default) means off. It also
/// runs only in a build that writes to CloudKit's Development schema
/// (Info.plist `AgendaCloudKitEnvironment`), since the Production schema
/// may not have the `shadowPayload`, `shadowKeyName` and `shadowCheck`
/// fields yet; and if a send with the shadow fails anyway, the meeting is
/// sent without it. Otherwise (or without the access group) it is
/// dormant: nothing is sealed, no key is made, no field is written.
///
/// The iPhone never destroys a key: the Mac does, after its check at
/// shred time, and the deletion reaches the iPhone through iCloud
/// Keychain. The iPhone only deletes its own sealed copy when it learns
/// the meeting was shredded.
enum MeetingShadowPhone {
    static let accessGroup: String? = {
        let value = Bundle.main.object(forInfoDictionaryKey: "AgendaMeetingKeyAccessGroup") as? String
        return value?.isEmpty == false ? value : nil
    }()

    /// The key store, when this build can use the shared group.
    static let store: KeychainMeetingKeyStore? = {
        guard let accessGroup else { return nil }
        let store = KeychainMeetingKeyStore(accessGroup: accessGroup)
        return store.probe() == .ok ? store : nil
    }()

    /// Whether the Mac has the trial on, as last read from iCloud.
    static let trialDefaultsKey = "MeetingShredTrialOn"
    static var trialOn: Bool { UserDefaults.standard.bool(forKey: trialDefaultsKey) }
    static func setTrialOn(_ on: Bool) { UserDefaults.standard.set(on, forKey: trialDefaultsKey) }

    /// This build's CloudKit environment is Development (set per build
    /// configuration in project.yml).
    static let writesDevelopmentSchema: Bool =
        (Bundle.main.object(forInfoDictionaryKey: "AgendaCloudKitEnvironment") as? String) == "Development"

    static var isActive: Bool { trialOn && writesDevelopmentSchema && store != nil }

    /// `Application Support/MeetingShadows`, kept out of device backups.
    static var root: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let url = base.appendingPathComponent("MeetingShadows", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var excluded = url
        try? excluded.setResourceValues(values)
        return url
    }

    static var deviceID: String {
        let key = "MeetingShadowDeviceID"
        if let id = UserDefaults.standard.string(forKey: key) { return id }
        let id = "iphone-" + UUID().uuidString.prefix(8).lowercased()
        UserDefaults.standard.set(id, forKey: key)
        return id
    }

    struct Sealed {
        var url: URL
        var keyName: String
        var sha256: String
    }

    private static func sealedURL(keyName: String) -> URL {
        root.appendingPathComponent(keyName, isDirectory: true).appendingPathComponent("payload.sealed")
    }

    /// Seals the payload about to be sent under the meeting's key (made on
    /// first use). Nil when dormant or if sealing fails (the readable copy
    /// is sent regardless).
    static func sealPayload(meetingID: String, payloadURL: URL) -> Sealed? {
        guard isActive, let store else { return nil }
        let keyName = MeetingShadow.keyName(meetingID: meetingID)
        let target = sealedURL(keyName: keyName)
        do {
            let key = try store.createKey(named: keyName)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            let temp = target.appendingPathExtension("tmp")
            let sealed = try MeetingShadowFormat.seal(file: payloadURL, key: key, keyName: keyName, blob: "payload", to: temp)
            _ = try? FileManager.default.removeItem(at: target)
            try FileManager.default.moveItem(at: temp, to: target)
            return Sealed(url: target, keyName: keyName, sha256: sealed.sha256)
        } catch {
            NSLog("Agenda shred trial: sealing %@ failed: %@", meetingID, "\(error)")
            return nil
        }
    }

    /// Opens this iPhone's sealed copy: `ok`, `key_missing`,
    /// `ciphertext_missing`, `decrypt_failed`, `mismatch` (not the payload
    /// that was sealed) or `error`.
    static func check(keyName: String, expectedSHA: String?) -> String {
        guard let store else { return "error" }
        do {
            guard let key = try store.key(named: keyName) else { return "key_missing" }
            let opened = try MeetingShadowFormat.open(sealedURL(keyName: keyName), key: key, keyName: keyName, blob: "payload")
            if let expectedSHA, opened.sha256 != expectedSHA { return "mismatch" }
            return "ok"
        } catch let error as MeetingShadowError {
            return error.result
        } catch {
            return "error"
        }
    }

    /// The check as the record field `shadowCheck`.
    static func checkJSON(result: String, at date: Date = Date()) -> String {
        let body = ["at": ISO8601DateFormatter().string(from: date), "device": deviceID, "result": result]
        let data = (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    /// The meeting was shredded: delete the sealed copy (not the key).
    static func deleteLocal(keyName: String) {
        try? FileManager.default.removeItem(at: root.appendingPathComponent(keyName, isDirectory: true))
    }
}
