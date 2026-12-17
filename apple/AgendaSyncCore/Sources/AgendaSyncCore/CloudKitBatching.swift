import CloudKit
import Foundation

/// CloudKit rejects a single fetch or modify request with more than 400 items
/// (`CKError.limitExceeded`, "BatchTooLarge"). After a long gap between
/// devices the needed set can exceed that, which used to fail the whole sync
/// cycle. Every multi-record request goes through these helpers.
public let agendaCloudKitMaxBatchSize = 400

public func agendaBatches<T>(
    _ items: [T],
    size: Int = agendaCloudKitMaxBatchSize
) -> [ArraySlice<T>] {
    precondition(size > 0)
    return stride(from: 0, to: items.count, by: size).map {
        items[$0..<min($0 + size, items.count)]
    }
}

/// How long to wait when CloudKit says to slow down. A first seed into an
/// empty database (thousands of records) gets `requestRateLimited` (HTTP
/// 429) with a retry-after hint; ignoring it and resending escalates the
/// throttle. A throttled batch is retried after the hint; batches that
/// already went through are kept.
public struct AgendaCloudKitThrottlePolicy: Sendable {
    /// Tries per batch, the first included.
    public var maxAttempts: Int
    /// Wait when CloudKit gives no retry-after hint (doubled per retry).
    public var fallbackDelay: TimeInterval
    /// A hint longer than this is not waited out here: the error is
    /// thrown so the caller can back off its next cycle instead.
    public var maxDelay: TimeInterval
    /// Total waiting allowed in one call before giving up.
    public var maxTotalWait: TimeInterval

    public init(
        maxAttempts: Int,
        fallbackDelay: TimeInterval,
        maxDelay: TimeInterval,
        maxTotalWait: TimeInterval
    ) {
        self.maxAttempts = maxAttempts
        self.fallbackDelay = fallbackDelay
        self.maxDelay = maxDelay
        self.maxTotalWait = maxTotalWait
    }

    public static let standard = AgendaCloudKitThrottlePolicy(
        maxAttempts: 5,
        fallbackDelay: 5,
        maxDelay: 60,
        maxTotalWait: 120
    )

    /// No retries: a throttle error is thrown at once.
    public static let none = AgendaCloudKitThrottlePolicy(
        maxAttempts: 1,
        fallbackDelay: 0,
        maxDelay: 0,
        maxTotalWait: 0
    )
}

/// True when CloudKit is asking the client to slow down or come back later
/// (directly, or for any item inside a partial failure).
public func agendaErrorIsThrottle(_ error: Error) -> Bool {
    guard let ckError = error as? CKError else { return false }
    switch ckError.code {
    case .requestRateLimited, .zoneBusy, .serviceUnavailable:
        return true
    case .partialFailure:
        return ckError.partialErrorsByItemID?.values.contains {
            agendaErrorIsThrottle($0)
        } ?? false
    default:
        return false
    }
}

/// CloudKit's retry-after hint in seconds (the longest one inside a
/// partial failure), or nil when it gave none.
public func agendaRetryAfterSeconds(_ error: Error) -> TimeInterval? {
    guard let ckError = error as? CKError else { return nil }
    var hints: [TimeInterval] = []
    if let own = ckError.retryAfterSeconds { hints.append(own) }
    if ckError.code == .partialFailure {
        hints += ckError.partialErrorsByItemID?.values
            .compactMap { agendaRetryAfterSeconds($0) } ?? []
    }
    return hints.max()
}

/// Runs `perform` over `items` in CloudKit-sized batches, honouring
/// throttling: a batch that throws a throttle error, or whose items come
/// back individually throttled, is retried (only the throttled part) after
/// CloudKit's retry-after hint. Completed batches are kept. When the
/// policy's limits run out, the throttle error is thrown.
public func agendaBatchedWithThrottleRetry<Item>(
    _ items: [Item],
    size: Int = agendaCloudKitMaxBatchSize,
    policy: AgendaCloudKitThrottlePolicy = .standard,
    id: (Item) -> CKRecord.ID,
    sleep: (TimeInterval) async throws -> Void = { seconds in
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    },
    perform: ([Item]) async throws -> [CKRecord.ID: Result<CKRecord, Error>]
) async throws -> [CKRecord.ID: Result<CKRecord, Error>] {
    var merged: [CKRecord.ID: Result<CKRecord, Error>] = [:]
    var waited: TimeInterval = 0

    func wait(after error: Error, attempt: Int) async throws {
        guard attempt < max(policy.maxAttempts, 1) else { throw error }
        let delay = agendaRetryAfterSeconds(error)
            ?? policy.fallbackDelay * pow(2, Double(attempt - 1))
        guard
            delay <= policy.maxDelay,
            waited + delay <= policy.maxTotalWait
        else { throw error }
        waited += delay
        try await sleep(delay)
    }

    for batch in agendaBatches(items, size: size) {
        var remaining = Array(batch)
        var attempt = 0
        while !remaining.isEmpty {
            attempt += 1
            let response: [CKRecord.ID: Result<CKRecord, Error>]
            do {
                response = try await perform(remaining)
            } catch where agendaErrorIsThrottle(error) {
                try await wait(after: error, attempt: attempt)
                continue
            }
            var throttled: [Item] = []
            var throttleError: Error?
            for item in remaining {
                let key = id(item)
                guard let result = response[key] else { continue }
                if case .failure(let error) = result,
                   agendaErrorIsThrottle(error) {
                    throttled.append(item)
                    if throttleError == nil
                        || (agendaRetryAfterSeconds(error) ?? 0)
                            > (throttleError.flatMap(agendaRetryAfterSeconds) ?? 0) {
                        throttleError = error
                    }
                } else {
                    merged[key] = result
                }
            }
            remaining = throttled
            if let throttleError {
                try await wait(after: throttleError, attempt: attempt)
            }
        }
    }
    return merged
}

extension CKDatabase {
    public func agendaRecords(
        for ids: [CKRecord.ID],
        throttle: AgendaCloudKitThrottlePolicy = .standard
    ) async throws -> [CKRecord.ID: Result<CKRecord, Error>] {
        try await agendaBatchedWithThrottleRetry(
            ids,
            policy: throttle,
            id: { $0 }
        ) { batch in
            try await records(for: batch)
        }
    }

    public func agendaSaveRecords(
        _ records: [CKRecord],
        savePolicy: CKModifyRecordsOperation.RecordSavePolicy,
        throttle: AgendaCloudKitThrottlePolicy = .standard
    ) async throws -> [CKRecord.ID: Result<CKRecord, Error>] {
        try await agendaBatchedWithThrottleRetry(
            records,
            policy: throttle,
            id: { $0.recordID }
        ) { batch in
            try await modifyRecords(
                saving: batch,
                deleting: [],
                savePolicy: savePolicy,
                atomically: false
            ).saveResults
        }
    }
}
