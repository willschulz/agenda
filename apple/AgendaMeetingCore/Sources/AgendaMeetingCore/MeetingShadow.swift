import CryptoKit
import Foundation
import Security

/// Shadow copies of a meeting's raw content, sealed under a per-meeting
/// key, for the crypto-shredding trial.
///
/// Crypto-shredding keeps each meeting's raw content (audio, transcripts,
/// notes) encrypted under its own key; destroying the key shreds every
/// copy at once, including those in iCloud and backups. Until it has proved
/// itself in a trial, plaintext stays authoritative and these shadows run
/// beside it: sealed, re-checked, checked once more when the meeting is
/// shredded, then destroyed with their key. Nothing reads a meeting from
/// its shadow.
///
/// Layout of a shadow (one folder per meeting, named by its key name):
///
///     index.sealed          sealed JSON: [{name, sha256, size, blob}]
///     blobs/<uuid>.sealed   one sealed file per member
///
/// Sealed file format `AGSH1`: the 6 bytes `AGSH1\n`, then one record per
/// plaintext chunk of at most 1 MiB: `[flag: UInt8][length: UInt32 BE]
/// [AES-GCM sealed box: 12-byte nonce ‖ ciphertext ‖ 16-byte tag]`. The
/// flag is 1 on the last chunk (an empty file is one empty last chunk),
/// and the additional authenticated data is `agenda-shadow-v1`, the key
/// name, the blob id, the chunk index (UInt64 BE) and the flag, each
/// length-prefixed. So truncation, reordering, moving a blob to another
/// member or meeting, and trailing bytes all fail to open. It is plain
/// AES-256-GCM, which any AES-GCM implementation can read.
public enum MeetingShadowError: Error, Equatable, CustomStringConvertible {
    /// The meeting's key isn't in the key store.
    case keyMissing
    /// The shadow (or one of its blobs) isn't on disk.
    case ciphertextMissing(String)
    /// A sealed file didn't authenticate or isn't in the format.
    case decryptFailed(String)
    /// It decrypted, but not to what the index says.
    case mismatch(String)
    /// The plaintext changed while it was being sealed (try again later).
    case changed(String)
    case keychain(OSStatus)
    case io(String)

    /// The result word the server's trial ledger files it under.
    public var result: String {
        switch self {
        case .keyMissing: return "key_missing"
        case .ciphertextMissing: return "ciphertext_missing"
        case .decryptFailed: return "decrypt_failed"
        case .mismatch: return "mismatch"
        case .changed: return "changed"
        case .keychain, .io: return "error"
        }
    }

    public var description: String {
        switch self {
        case .keyMissing: return "key missing"
        case .ciphertextMissing(let what): return "ciphertext missing: \(what)"
        case .decryptFailed(let what): return "decryption failed: \(what)"
        case .mismatch(let what): return "mismatch: \(what)"
        case .changed(let what): return "plaintext changed while sealing: \(what)"
        case .keychain(let status): return "keychain error \(status)"
        case .io(let what): return what
        }
    }
}

// MARK: - Keys

/// Where per-meeting keys live.
public protocol MeetingKeyStore: AnyObject {
    func key(named name: String) throws -> SymmetricKey?
    /// The key, made now if there isn't one yet.
    func createKey(named name: String) throws -> SymmetricKey
    /// Removes the key; returns whether there was one.
    @discardableResult func deleteKey(named name: String) throws -> Bool
}

/// Keys in memory (tests).
public final class MemoryMeetingKeyStore: MeetingKeyStore, @unchecked Sendable {
    private var keys: [String: Data] = [:]
    private let lock = NSLock()

    public init() {}

    public func key(named name: String) throws -> SymmetricKey? {
        lock.lock(); defer { lock.unlock() }
        return keys[name].map { SymmetricKey(data: $0) }
    }

    public func createKey(named name: String) throws -> SymmetricKey {
        lock.lock(); defer { lock.unlock() }
        if let data = keys[name] { return SymmetricKey(data: data) }
        let key = SymmetricKey(size: .bits256)
        keys[name] = key.withUnsafeBytes { Data($0) }
        return key
    }

    @discardableResult
    public func deleteKey(named name: String) throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        return keys.removeValue(forKey: name) != nil
    }

    public var names: [String] {
        lock.lock(); defer { lock.unlock() }
        return keys.keys.sorted()
    }
}

/// Keys in the Data Protection keychain: generic passwords under the
/// service `Agenda meeting key`, one account per meeting, readable after
/// the first unlock, and synchronizable (iCloud Keychain carries them to
/// the user's other devices that share `accessGroup`). Never in a file.
///
/// An app without an application identifier (ad-hoc and unsigned builds,
/// `swift test`) can't use the Data Protection keychain; `probe()` says so
/// and the trial then skips that device rather than fall back to the
/// file-based login keychain.
public final class KeychainMeetingKeyStore: MeetingKeyStore, @unchecked Sendable {
    public static let service = "Agenda meeting key"
    public let accessGroup: String?
    public let synchronizable: Bool

    public init(accessGroup: String? = nil, synchronizable: Bool = true) {
        self.accessGroup = accessGroup
        self.synchronizable = synchronizable
    }

    public enum Capability: String, Sendable {
        case ok
        case noKeychain = "no-keychain"
        case error
    }

    /// Whether this process can use the Data Protection keychain at all
    /// (looks up an account that never exists; reads nothing).
    public func probe() -> Capability {
        var query = base(name: "probe-\(UUID().uuidString)", forLookup: true)
        query[kSecReturnData as String] = false
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        switch status {
        case errSecSuccess, errSecItemNotFound: return .ok
        case errSecMissingEntitlement, errSecNoSuchKeychain, errSecInteractionNotAllowed: return .noKeychain
        default: return .error
        }
    }

    private func base(name: String, forLookup: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: name,
            kSecUseDataProtectionKeychain as String: true,
        ]
        if forLookup {
            query[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny
        } else {
            query[kSecAttrSynchronizable as String] = synchronizable
        }
        if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        return query
    }

    public func key(named name: String) throws -> SymmetricKey? {
        var query = base(name: name, forLookup: true)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        switch status {
        case errSecSuccess:
            guard let data = out as? Data, data.count == 32 else { throw MeetingShadowError.keychain(errSecDecode) }
            return SymmetricKey(data: data)
        case errSecItemNotFound:
            return nil
        default:
            throw MeetingShadowError.keychain(status)
        }
    }

    public func createKey(named name: String) throws -> SymmetricKey {
        if let existing = try key(named: name) { return existing }
        let key = SymmetricKey(size: .bits256)
        var item = base(name: name, forLookup: false)
        item[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        item[kSecAttrLabel as String] = "Agenda meeting key"
        let status = SecItemAdd(item as CFDictionary, nil)
        switch status {
        case errSecSuccess:
            return key
        case errSecDuplicateItem:
            // Another device's copy arrived in between: use that one.
            if let existing = try self.key(named: name) { return existing }
            throw MeetingShadowError.keychain(status)
        default:
            throw MeetingShadowError.keychain(status)
        }
    }

    @discardableResult
    public func deleteKey(named name: String) throws -> Bool {
        let status = SecItemDelete(base(name: name, forLookup: true) as CFDictionary)
        switch status {
        case errSecSuccess: return true
        case errSecItemNotFound: return false
        default: throw MeetingShadowError.keychain(status)
        }
    }
}

// MARK: - The sealed file format

public enum MeetingShadowFormat {
    public static let magic = Data("AGSH1\n".utf8)
    public static let chunkSize = 1 << 20
    static let context = Data("agenda-shadow-v1".utf8)

    static func aad(keyName: String, blob: String, index: UInt64, last: Bool) -> Data {
        var out = Data()
        for part in [context, Data(keyName.utf8), Data(blob.utf8)] {
            var length = UInt32(part.count).bigEndian
            out.append(Data(bytes: &length, count: 4))
            out.append(part)
        }
        var big = index.bigEndian
        out.append(Data(bytes: &big, count: 8))
        out.append(last ? 1 : 0)
        return out
    }

    /// Seals what `read` returns (chunks of at most `chunkSize`; nil or
    /// empty at the end) into `destination`. Returns the plaintext's
    /// SHA-256 (hex) and size.
    public static func seal(
        key: SymmetricKey, keyName: String, blob: String, to destination: URL,
        read: () throws -> Data?
    ) throws -> (sha256: String, size: Int) {
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        guard let out = try? FileHandle(forWritingTo: destination) else {
            throw MeetingShadowError.io("can't write \(destination.lastPathComponent)")
        }
        defer { try? out.close() }
        try out.write(contentsOf: magic)
        var hasher = SHA256()
        var size = 0
        var index: UInt64 = 0
        var current = try read() ?? Data()
        while true {
            let next = current.isEmpty ? Data() : (try read() ?? Data())
            let last = next.isEmpty
            hasher.update(data: current)
            size += current.count
            let box = try AES.GCM.seal(current, using: key, authenticating: aad(keyName: keyName, blob: blob, index: index, last: last))
            guard let combined = box.combined else { throw MeetingShadowError.io("sealing failed") }
            var length = UInt32(combined.count).bigEndian
            var record = Data([last ? 1 : 0])
            record.append(Data(bytes: &length, count: 4))
            record.append(combined)
            try out.write(contentsOf: record)
            if last { break }
            current = next
            index += 1
        }
        try out.synchronize()
        return (hex(hasher.finalize()), size)
    }

    public static func seal(
        _ data: Data, key: SymmetricKey, keyName: String, blob: String, to destination: URL
    ) throws -> (sha256: String, size: Int) {
        var offset = 0
        return try seal(key: key, keyName: keyName, blob: blob, to: destination) {
            guard offset < data.count else { return nil }
            let end = min(offset + chunkSize, data.count)
            defer { offset = end }
            return data.subdata(in: offset..<end)
        }
    }

    public static func seal(
        file source: URL, key: SymmetricKey, keyName: String, blob: String, to destination: URL
    ) throws -> (sha256: String, size: Int) {
        guard let input = try? FileHandle(forReadingFrom: source) else {
            throw MeetingShadowError.changed("\(source.lastPathComponent) is gone")
        }
        defer { try? input.close() }
        return try seal(key: key, keyName: keyName, blob: blob, to: destination) {
            try input.read(upToCount: chunkSize)
        }
    }

    /// Opens a sealed file, handing each plaintext chunk to `sink`. Returns
    /// the plaintext's SHA-256 (hex) and size.
    @discardableResult
    public static func open(
        _ source: URL, key: SymmetricKey, keyName: String, blob: String,
        sink: (Data) throws -> Void = { _ in }
    ) throws -> (sha256: String, size: Int) {
        guard FileManager.default.fileExists(atPath: source.path) else {
            throw MeetingShadowError.ciphertextMissing(blob)
        }
        guard let input = try? FileHandle(forReadingFrom: source) else {
            throw MeetingShadowError.io("can't read \(blob)")
        }
        defer { try? input.close() }
        func read(_ count: Int) throws -> Data {
            let data = try input.read(upToCount: count) ?? Data()
            guard data.count == count else { throw MeetingShadowError.decryptFailed("\(blob): truncated") }
            return data
        }
        guard try read(magic.count) == magic else { throw MeetingShadowError.decryptFailed("\(blob): not AGSH1") }
        var hasher = SHA256()
        var size = 0
        var index: UInt64 = 0
        while true {
            let header = try read(5)
            let last = header[header.startIndex] == 1
            let length = header.dropFirst().reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            guard length >= 28, length <= UInt32(chunkSize + 28) else {
                throw MeetingShadowError.decryptFailed("\(blob): bad record length")
            }
            let combined = try read(Int(length))
            let plain: Data
            do {
                let box = try AES.GCM.SealedBox(combined: combined)
                plain = try AES.GCM.open(box, using: key, authenticating: aad(keyName: keyName, blob: blob, index: index, last: last))
            } catch {
                throw MeetingShadowError.decryptFailed("\(blob): chunk \(index) did not authenticate")
            }
            hasher.update(data: plain)
            size += plain.count
            try sink(plain)
            if last { break }
            index += 1
        }
        if let extra = try input.read(upToCount: 1), !extra.isEmpty {
            throw MeetingShadowError.decryptFailed("\(blob): data after the last chunk")
        }
        return (hex(hasher.finalize()), size)
    }

    static func hex<D: Digest>(_ digest: D) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - A meeting's shadow

public final class MeetingShadow {
    public struct Entry: Codable, Equatable, Sendable {
        public var name: String
        public var sha256: String
        public var size: Int
        public var blob: String
    }

    /// One piece of raw content to seal, with the hash the server computed.
    public struct Member: Sendable {
        public enum Source: Sendable {
            case file(URL)
            case data(Data)
        }

        public var name: String
        public var sha256: String
        public var size: Int
        public var source: Source

        public init(name: String, sha256: String, size: Int, source: Source) {
            self.name = name
            self.sha256 = sha256
            self.size = size
            self.source = source
        }
    }

    public let folder: URL
    public let keyName: String
    private var indexURL: URL { folder.appendingPathComponent("index.sealed") }
    private var blobs: URL { folder.appendingPathComponent("blobs", isDirectory: true) }

    public init(root: URL, keyName: String) {
        self.keyName = keyName
        self.folder = root.appendingPathComponent(keyName, isDirectory: true)
    }

    public var exists: Bool { FileManager.default.fileExists(atPath: indexURL.path) }

    /// The name of the key the iPhone makes for one of its meetings: `p-`
    /// and the meeting id with anything but letters, digits, `.`, `_` and
    /// `-` replaced by `_`, at most 120 characters of it. The Mac names the
    /// keys it makes `m-…` (meeting_crypto_trial.key_name_for), so if the
    /// Mac never hears that a meeting's key came from the iPhone and makes
    /// its own, the two are separate keychain items, not one overwriting
    /// the other through iCloud Keychain.
    public static func keyName(meetingID: String) -> String {
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-")
        return "p-" + String(String(meetingID.map { allowed.contains($0) ? $0 : "_" }).prefix(120))
    }

    /// SHA-256 over the sorted lines `name<TAB>sha256<TAB>size<LF>`: the
    /// same digest the server computes for the plaintext
    /// (meeting_crypto_trial.digest).
    public static func digest<S: Sequence>(_ members: S) -> String where S.Element == (String, String, Int) {
        let lines = members.map { "\($0.0)\t\($0.1)\t\($0.2)\n" }.sorted()
        return MeetingShadowFormat.hex(SHA256.hash(data: Data(lines.joined().utf8)))
    }

    public static func digest(_ entries: [Entry]) -> String {
        digest(entries.map { ($0.name, $0.sha256, $0.size) })
    }

    /// The sealed index (needs the key).
    public func index(key: SymmetricKey) throws -> [Entry] {
        guard exists else { throw MeetingShadowError.ciphertextMissing("index") }
        var data = Data()
        try MeetingShadowFormat.open(indexURL, key: key, keyName: keyName, blob: "index") { data.append($0) }
        do {
            return try JSONDecoder().decode([Entry].self, from: data)
        } catch {
            throw MeetingShadowError.decryptFailed("index: not a member list")
        }
    }

    /// Seals `members`, reusing blobs whose plaintext hasn't changed, and
    /// returns the shadow's digest. Throws `.changed` if a member's
    /// plaintext isn't what the server hashed (it moved on; try later).
    @discardableResult
    public func seal(_ members: [Member], key: SymmetricKey) throws -> String {
        let fm = FileManager.default
        try fm.createDirectory(at: blobs, withIntermediateDirectories: true)
        var previous: [String: Entry] = [:]
        if exists, let old = try? index(key: key) {
            for entry in old { previous[entry.name] = entry }
        }
        var entries: [Entry] = []
        for member in members {
            if let old = previous[member.name], old.sha256 == member.sha256, old.size == member.size,
               fm.fileExists(atPath: blobURL(old.blob).path) {
                entries.append(old)
                continue
            }
            let blob = UUID().uuidString.lowercased()
            let target = blobURL(blob)
            let sealed: (sha256: String, size: Int)
            do {
                switch member.source {
                case .file(let url):
                    sealed = try MeetingShadowFormat.seal(file: url, key: key, keyName: keyName, blob: blob, to: target)
                case .data(let data):
                    sealed = try MeetingShadowFormat.seal(data, key: key, keyName: keyName, blob: blob, to: target)
                }
            } catch {
                try? fm.removeItem(at: target)
                throw error
            }
            guard sealed.sha256 == member.sha256, sealed.size == member.size else {
                try? fm.removeItem(at: target)
                throw MeetingShadowError.changed(member.name)
            }
            entries.append(Entry(name: member.name, sha256: sealed.sha256, size: sealed.size, blob: blob))
        }
        let json = try JSONEncoder().encode(entries)
        let temp = folder.appendingPathComponent("index.sealed.tmp")
        try MeetingShadowFormat.seal(json, key: key, keyName: keyName, blob: "index", to: temp)
        guard rename(temp.path, indexURL.path) == 0 else {
            throw MeetingShadowError.io("can't replace the index (errno \(errno))")
        }
        // Blobs no index points at any more.
        let keep = Set(entries.map { "\($0.blob).sealed" })
        for file in (try? fm.contentsOfDirectory(at: blobs, includingPropertiesForKeys: nil)) ?? []
        where !keep.contains(file.lastPathComponent) {
            try? fm.removeItem(at: file)
        }
        return Self.digest(entries)
    }

    /// Decrypts every member and checks it against the index. Returns the
    /// digest of what it holds.
    @discardableResult
    public func verify(key: SymmetricKey) throws -> String {
        let entries = try index(key: key)
        for entry in entries {
            let opened = try MeetingShadowFormat.open(blobURL(entry.blob), key: key, keyName: keyName, blob: entry.blob)
            guard opened.sha256 == entry.sha256, opened.size == entry.size else {
                throw MeetingShadowError.mismatch(entry.name)
            }
        }
        return Self.digest(entries)
    }

    /// Looks the key up in `store` and verifies; the result word and digest
    /// for the server.
    public func check(store: MeetingKeyStore) -> (result: String, digest: String?, detail: String?) {
        do {
            guard let key = try store.key(named: keyName) else { return ("key_missing", nil, nil) }
            return ("ok", try verify(key: key), nil)
        } catch let error as MeetingShadowError {
            return (error.result, nil, error.description)
        } catch {
            return ("error", nil, error.localizedDescription)
        }
    }

    public func destroy() throws {
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        try FileManager.default.removeItem(at: folder)
    }

    private func blobURL(_ blob: String) -> URL {
        blobs.appendingPathComponent("\(blob).sealed")
    }
}
