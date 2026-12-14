import CloudKit
import Foundation

/// What kind of trouble a CloudKit failure is, for deciding what (if
/// anything) to show. Being offline is a normal state, not an error: the
/// device keeps its changes and sends them when it can. Being signed out of
/// iCloud or out of iCloud storage needs the person to act, so those stay
/// visible. Everything else is a real failure.
public enum AgendaSyncIssue: Equatable, Sendable {
    /// No network, or the connection dropped. Quiet.
    case offline
    /// iCloud is busy, rate-limiting, or briefly down. Quiet unless it
    /// lasts (see `AgendaSyncIssueTracker`).
    case serviceUnavailable
    /// Not signed in to iCloud on this device.
    case notSignedIn
    /// iCloud is signed in but the account needs attention in Settings
    /// (for example, to re-enter its password), or iCloud is restricted.
    case accountNeedsAttention
    /// The iCloud account is out of storage.
    case storageFull
    /// The operation was cancelled (usually by the system). Ignored.
    case cancelled
    /// Anything else: a real failure that should stay visible.
    case failed

    /// Conditions that resolve on their own and need no message.
    public var isQuiet: Bool {
        switch self {
        case .offline, .serviceUnavailable, .cancelled:
            return true
        case .notSignedIn, .accountNeedsAttention, .storageFull, .failed:
            return false
        }
    }

    /// Ranking used when a partial failure mixes several kinds: the one
    /// that most needs the person's attention wins.
    var severity: Int {
        switch self {
        case .cancelled: return 0
        case .offline: return 1
        case .serviceUnavailable: return 2
        case .failed: return 3
        case .storageFull: return 4
        case .accountNeedsAttention: return 5
        case .notSignedIn: return 6
        }
    }

    /// Classify an error thrown by CloudKit, CKSyncEngine or URLSession.
    public static func classify(_ error: Error) -> AgendaSyncIssue {
        if let ckError = error as? CKError {
            return classify(ckError)
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            return offlineURLErrorCodes.contains(nsError.code)
                ? .offline : .failed
        }
        if error is CancellationError {
            return .cancelled
        }
        return .failed
    }

    private static func classify(_ error: CKError) -> AgendaSyncIssue {
        switch error.code {
        case .networkUnavailable, .networkFailure:
            return .offline
        case .serviceUnavailable, .zoneBusy, .requestRateLimited,
             .serverResponseLost:
            return .serviceUnavailable
        case .notAuthenticated:
            return .notSignedIn
        case .accountTemporarilyUnavailable, .managedAccountRestricted:
            return .accountNeedsAttention
        case .quotaExceeded:
            return .storageFull
        case .operationCancelled:
            return .cancelled
        case .partialFailure:
            let parts = (error.partialErrorsByItemID ?? [:]).values
                .map { classify($0) }
            return parts.max { $0.severity < $1.severity } ?? .failed
        default:
            return .failed
        }
    }

    private static let offlineURLErrorCodes: Set<Int> = [
        NSURLErrorNotConnectedToInternet,
        NSURLErrorNetworkConnectionLost,
        NSURLErrorTimedOut,
        NSURLErrorCannotFindHost,
        NSURLErrorCannotConnectToHost,
        NSURLErrorDNSLookupFailed,
        NSURLErrorDataNotAllowed,
        NSURLErrorInternationalRoamingOff,
        NSURLErrorCallIsActive,
    ]

    /// What an iCloud account status means for sync, or nil when sync can
    /// proceed (`.available`).
    public static func forAccountStatus(
        _ status: CKAccountStatus
    ) -> AgendaSyncIssue? {
        switch status {
        case .available:
            return nil
        case .noAccount:
            return .notSignedIn
        case .restricted, .temporarilyUnavailable:
            return .accountNeedsAttention
        case .couldNotDetermine:
            // Usually no network; the next check will tell.
            return .offline
        @unknown default:
            return .failed
        }
    }
}

/// The sync condition a device is in right now, and since when. Reports
/// from failed checks feed it; a successful check clears it.
public struct AgendaSyncIssueTracker: Equatable, Sendable {
    /// How long iCloud may be unavailable before it is worth mentioning.
    public static let serviceOutageNoticeAfter: TimeInterval = 15 * 60

    public private(set) var issue: AgendaSyncIssue?
    public private(set) var since: Date?

    public init() {}

    /// Record a failure. Cancellations and real failures don't change the
    /// condition: cancellations mean nothing, and real failures are
    /// reported separately as errors.
    public mutating func report(_ reported: AgendaSyncIssue, at now: Date) {
        switch reported {
        case .cancelled, .failed:
            return
        default:
            break
        }
        if issue != reported {
            issue = reported
            since = now
        }
    }

    /// A check succeeded: whatever was wrong is over.
    public mutating func clear() {
        issue = nil
        since = nil
    }

    /// The condition to show, if any. Offline is never alarming; iCloud
    /// being down is shown only once it has lasted a while.
    public func notice(at now: Date) -> AgendaSyncNotice? {
        guard let issue else { return nil }
        switch issue {
        case .offline:
            return .offline
        case .serviceUnavailable:
            guard let since,
                  now.timeIntervalSince(since) >= Self.serviceOutageNoticeAfter
            else { return nil }
            return .serviceDown
        case .notSignedIn:
            return .notSignedIn
        case .accountNeedsAttention:
            return .accountNeedsAttention
        case .storageFull:
            return .storageFull
        case .cancelled, .failed:
            return nil
        }
    }
}

/// What the person sees about the sync condition.
public enum AgendaSyncNotice: Equatable, Sendable {
    /// Quiet: changes wait on the device.
    case offline
    /// iCloud has been unavailable for a while.
    case serviceDown
    case notSignedIn
    case accountNeedsAttention
    case storageFull

    /// Needs the person's attention (shown like a warning). Offline is
    /// not.
    public var isProblem: Bool { self != .offline }

    public var message: String {
        switch self {
        case .offline:
            return "Offline. Changes will sync when you're back online."
        case .serviceDown:
            return "iCloud has been unavailable for a while. "
                + "Changes are kept here and will sync when it's back."
        case .notSignedIn:
            return "Not signed in to iCloud. Sign in from Settings "
                + "to sync with your Mac."
        case .accountNeedsAttention:
            return "iCloud needs attention. Check your Apple Account "
                + "in Settings to sync with your Mac."
        case .storageFull:
            return "iCloud storage is full. Changes are kept here "
                + "until there's space."
        }
    }
}
