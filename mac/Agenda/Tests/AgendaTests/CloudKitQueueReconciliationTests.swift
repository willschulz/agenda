import AgendaSyncCore
import CloudKit
import Foundation
import XCTest
@testable import Agenda

@available(macOS 14.0, *)
private actor MockAgendaCloudDatabase: AgendaCloudDatabaseAccess {
    var fetched: AgendaRecordResults = [:]
    var failMissingSaves = false
    var zoneMissing = false
    var savedRecordNames: [String] = []
    var fetchError: Error?
    var saveMissingError: Error?

    func records(for ids: [CKRecord.ID]) async throws -> AgendaRecordResults {
        if let fetchError { throw fetchError }
        return Dictionary(
            uniqueKeysWithValues: ids.compactMap { id in
                fetched[id].map { (id, $0) }
            }
        )
    }

    func saveZone() async throws {
        savedRecordNames.append("zone:\(AgendaCloudRecord.zoneID.zoneName)")
    }

    func save(_ record: CKRecord) async throws -> CKRecord {
        savedRecordNames.append(record.recordID.recordName)
        return record
    }

    func saveMissing(_ records: [CKRecord]) async throws -> AgendaRecordResults {
        if let saveMissingError { throw saveMissingError }
        return Dictionary(
            uniqueKeysWithValues: records.map { record in
                if zoneMissing {
                    return (
                        record.recordID,
                        .failure(NSError(
                            domain: CKError.errorDomain,
                            code: CKError.Code.zoneNotFound.rawValue
                        ))
                    )
                }
                savedRecordNames.append(record.recordID.recordName)
                if failMissingSaves {
                    return (
                        record.recordID,
                        .failure(URLError(.networkConnectionLost))
                    )
                }
                return (record.recordID, .success(record))
            }
        )
    }

    func setFetchError(_ error: Error?) {
        fetchError = error
    }

    func setSaveMissingError(_ error: Error?) {
        saveMissingError = error
    }

    func setZoneMissing(_ missing: Bool) {
        zoneMissing = missing
    }

    func setFetched(_ record: CKRecord, for id: CKRecord.ID) {
        fetched[id] = .success(record)
    }

    func setFailure(_ error: Error, for id: CKRecord.ID) {
        fetched[id] = .failure(error)
    }

    func savedNames() -> [String] {
        savedRecordNames
    }
}

@available(macOS 14.0, *)
private actor MockPendingRecordDiscarder: AgendaPendingRecordDiscarding {
    private(set) var discarded: [CKRecord.ID] = []

    func discardPendingRecordIDs(_ recordIDs: [CKRecord.ID]) async {
        discarded.append(contentsOf: recordIDs)
    }
}

@available(macOS 14.0, *)
@MainActor
final class CloudKitQueueReconciliationTests: XCTestCase {
    private var temporaryDirectories: [URL] = []

    override func tearDownWithError() throws {
        for directory in temporaryDirectories {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: directory.path
            )
            try? FileManager.default.removeItem(at: directory)
        }
        temporaryDirectories = []
    }

    func testBoardOrderPublishesReplaceableFixedRecord() async throws {
        let fixture = try makeFixture()
        let snapshot = AgendaBoardOrderSnapshot(
            generatedAt: "2026-08-14T03:30:00+00:00",
            rows: ["in_development": ["project-a", "project-b"]]
        )

        await fixture.coordinator.publishBoardOrder(snapshot)

        let savedNames = await fixture.database.savedNames()
        XCTAssertEqual(
            savedNames,
            [AgendaCloudRecord.boardOrderID.recordName]
        )
    }

    func testBoardOrderSkipsUnchangedAndOlderSnapshots() async throws {
        let fixture = try makeFixture()
        let current = AgendaBoardOrderSnapshot(
            generatedAt: "2026-08-14T12:00:00+00:00",
            rows: ["in_development": ["project-a"]]
        )
        await fixture.database.setFetched(
            try AgendaCloudRecord.boardOrder(current),
            for: AgendaCloudRecord.boardOrderID
        )

        await fixture.coordinator.publishBoardOrder(
            AgendaBoardOrderSnapshot(
                generatedAt: "2026-08-14T12:01:00+00:00",
                rows: current.rows
            )
        )
        await fixture.coordinator.publishBoardOrder(
            AgendaBoardOrderSnapshot(
                generatedAt: "2026-08-14T11:59:00+00:00",
                rows: ["in_development": ["project-b"]]
            )
        )

        let savedNames = await fixture.database.savedNames()
        XCTAssertTrue(savedNames.isEmpty)
    }

    func testTombstoneIsSavedBeforeItCanBeManifested() async throws {
        let fixture = try makeFixture()
        let tombstone = AgendaTombstoneRecord(
            entityKind: .todo,
            stableID: "deleted-todo",
            revision: 2,
            deletedAt: "2026-08-14T12:00:00+00:00"
        )
        let record = try AgendaCloudRecord.tombstone(tombstone)
        await fixture.database.setFailure(
            cloudError(.unknownItem),
            for: record.recordID
        )

        try await fixture.coordinator.publishTombstonesDirectly(
            [tombstone],
            into: fixture.store,
            engine: fixture.engine
        )

        let savedNames = await fixture.database.savedNames()
        XCTAssertEqual(savedNames, [record.recordID.recordName])
    }

    func testPhysicalTombstoneDeletionInvalidatesPublishedCache() async throws {
        let fixture = try makeFixture()
        let tombstone = AgendaTombstoneRecord(
            entityKind: .todo,
            stableID: "deleted-todo",
            revision: 2,
            deletedAt: "2026-08-14T12:00:00+00:00"
        )
        let record = try AgendaCloudRecord.tombstone(tombstone)
        await fixture.store.recordSavesSucceeded([record])
        let initiallyUnpublished = await fixture.store
            .unpublishedTombstoneRecords([tombstone])
        XCTAssertTrue(initiallyUnpublished.isEmpty)

        await fixture.store.applyFetchedCycle(
            AgendaCloudFetchCycle(
                records: [],
                physicalDeletions: [record.recordID],
                zoneDeleted: false
            )
        )

        let unpublished = await fixture.store.unpublishedTombstoneRecords([
            tombstone,
        ])
        XCTAssertEqual(unpublished.map(\.recordID), [record.recordID])
    }

    func testZoneDeletionRequiresRecreationAndInvalidatesCaches() async throws {
        let fixture = try makeFixture()
        let tombstone = AgendaTombstoneRecord(
            entityKind: .todo,
            stableID: "deleted-todo",
            revision: 2,
            deletedAt: "2026-08-14T12:00:00+00:00"
        )
        let record = try AgendaCloudRecord.tombstone(tombstone)
        await fixture.store.recordSavesSucceeded([record])

        await fixture.store.applyFetchedCycle(
            AgendaCloudFetchCycle(
                records: [],
                physicalDeletions: [],
                zoneDeleted: true
            )
        )

        let needsRecreation = await fixture.store.needsZoneRecreation()
        XCTAssertTrue(needsRecreation)
        let unpublished = await fixture.store.unpublishedTombstoneRecords([
            tombstone,
        ])
        XCTAssertEqual(unpublished.map(\.recordID), [record.recordID])
        try await fixture.coordinator.recreateZoneIfNeeded(
            store: fixture.store
        )
        let recreated = await fixture.store.needsZoneRecreation()
        XCTAssertFalse(recreated)
        let savedNames = await fixture.database.savedNames()
        XCTAssertEqual(
            savedNames,
            ["zone:\(AgendaCloudRecord.zoneID.zoneName)"]
        )
    }

    func testFreshDatabaseGetsZoneBeforeFirstRecordSave() async throws {
        // A new private database (first Production launch) has no zone; the
        // first cycle must create it before any direct publish.
        let fixture = try makeFixture()
        let tombstone = AgendaTombstoneRecord(
            entityKind: .todo,
            stableID: "deleted-todo",
            revision: 2,
            deletedAt: "2026-08-14T12:00:00+00:00"
        )
        let record = try AgendaCloudRecord.tombstone(tombstone)
        await fixture.database.setFailure(
            cloudError(.unknownItem),
            for: record.recordID
        )
        let needsZone = await fixture.store.needsZoneRecreation()
        XCTAssertTrue(needsZone)

        try await fixture.coordinator.recreateZoneIfNeeded(
            store: fixture.store
        )
        try await fixture.coordinator.publishTombstonesDirectly(
            [tombstone],
            into: fixture.store,
            engine: fixture.engine
        )

        let savedNames = await fixture.database.savedNames()
        XCTAssertEqual(
            savedNames,
            [
                "zone:\(AgendaCloudRecord.zoneID.zoneName)",
                record.recordID.recordName,
            ]
        )
    }

    func testTombstoneZoneNotFoundDefersToNextCycle() async throws {
        let fixture = try makeFixture()
        await fixture.store.markZoneRecreated()
        let tombstone = AgendaTombstoneRecord(
            entityKind: .todo,
            stableID: "deleted-todo",
            revision: 2,
            deletedAt: "2026-08-14T12:00:00+00:00"
        )
        let record = try AgendaCloudRecord.tombstone(tombstone)
        await fixture.database.setFailure(
            cloudError(.zoneNotFound),
            for: record.recordID
        )

        // Used to throw and stop the cycle before the manifest and engine.
        try await fixture.coordinator.publishTombstonesDirectly(
            [tombstone],
            into: fixture.store,
            engine: fixture.engine
        )

        let needsZone = await fixture.store.needsZoneRecreation()
        XCTAssertTrue(needsZone)
        let unpublished = await fixture.store.unpublishedTombstoneRecords([
            tombstone,
        ])
        XCTAssertEqual(unpublished.map(\.recordID), [record.recordID])
        try await fixture.coordinator.recreateZoneIfNeeded(
            store: fixture.store
        )
        let savedNames = await fixture.database.savedNames()
        XCTAssertEqual(
            savedNames,
            ["zone:\(AgendaCloudRecord.zoneID.zoneName)"]
        )
    }

    func testResultsPublishInOneBatchAndDeferOnMissingZone() async throws {
        let fixture = try makeFixture()
        await fixture.store.markZoneRecreated()
        let results = (1...3).map { index in
            AgendaMutationResultRecord(
                schemaVersion: 2,
                mutationID: "mutation-\(index)",
                mutationFingerprint: "fingerprint-\(index)",
                deviceID: "device-1",
                entityID: "todo-\(index)",
                outcome: .accept,
                reason: "accepted",
                canonicalRevision: 1,
                canonicalStructureRevision: 0
            )
        }
        await fixture.database.setZoneMissing(true)

        await fixture.coordinator.publishResultsDirectly(
            results,
            into: fixture.store,
            engine: fixture.engine
        )

        let needsZone = await fixture.store.needsZoneRecreation()
        XCTAssertTrue(needsZone)
        let stillUnpublished = await fixture.store.unpublishedResultRecords(
            results
        )
        XCTAssertEqual(stillUnpublished.count, 3)

        await fixture.database.setZoneMissing(false)
        await fixture.coordinator.publishResultsDirectly(
            results,
            into: fixture.store,
            engine: fixture.engine
        )
        let published = await fixture.store.unpublishedResultRecords(results)
        XCTAssertTrue(published.isEmpty)
        let savedNames = await fixture.database.savedNames()
        XCTAssertEqual(
            Set(savedNames),
            Set(results.map(\.recordName))
        )
    }

    func testSemanticReplayAcknowledgesDurableRecord() async throws {
        let fixture = try makeFixture()
        try await fixture.store.persistPendingRecords([fixture.record])
        await fixture.database.setFetched(
            fixture.record,
            for: fixture.record.recordID
        )

        try await fixture.coordinator.publishChangedCanonicalsDirectly(
            [fixture.canonical],
            results: [],
            into: fixture.store,
            engine: fixture.engine
        )

        let pending = try await fixture.store.pendingCanonicalRecords()
        XCTAssertTrue(pending.isEmpty)
    }

    func testMissingRecordPublishesAndAcknowledges() async throws {
        let fixture = try makeFixture()
        try await fixture.store.persistPendingRecords([fixture.record])
        await fixture.database.setFailure(
            cloudError(.unknownItem),
            for: fixture.record.recordID
        )

        try await fixture.coordinator.publishChangedCanonicalsDirectly(
            [fixture.canonical],
            results: [],
            into: fixture.store,
            engine: fixture.engine
        )

        let pending = try await fixture.store.pendingCanonicalRecords()
        let savedNames = await fixture.database.savedNames()
        XCTAssertTrue(pending.isEmpty)
        XCTAssertEqual(savedNames, [fixture.record.recordID.recordName])
    }

    func testObsoleteRecordIsRemovedWithoutServerWrite() async throws {
        let fixture = try makeFixture()
        try await fixture.store.persistPendingRecords([fixture.record])

        try await fixture.coordinator.publishChangedCanonicalsDirectly(
            [],
            results: [],
            into: fixture.store,
            engine: fixture.engine
        )

        let pending = try await fixture.store.pendingCanonicalRecords()
        let savedNames = await fixture.database.savedNames()
        XCTAssertTrue(pending.isEmpty)
        XCTAssertTrue(savedNames.isEmpty)
    }

    func testSemanticMismatchIsDurablyQuarantined() async throws {
        let fixture = try makeFixture()
        try await fixture.store.persistPendingRecords([fixture.record])
        let server = try AgendaCloudRecord.canonical(
            canonical(id: "todo-1", revision: 1, text: "server")
        )
        await fixture.database.setFetched(server, for: fixture.record.recordID)

        try await fixture.coordinator.publishChangedCanonicalsDirectly(
            [fixture.canonical],
            results: [],
            into: fixture.store,
            engine: fixture.engine
        )

        let pending = try await fixture.store.pendingCanonicalRecords()
        let quarantined = await fixture.store.isCanonicalQuarantined(
            fixture.record.recordID.recordName
        )
        XCTAssertTrue(pending.isEmpty)
        XCTAssertTrue(quarantined)
        let data = try Data(
            contentsOf: fixture.directory.appendingPathComponent(
                "canonical-quarantine.json"
            )
        )
        let entries = try JSONDecoder().decode(
            [String: AgendaCanonicalQuarantineEntry].self,
            from: data
        )
        XCTAssertEqual(entries.count, 1)
        XCTAssertNotEqual(
            entries.values.first?.localPayloadSHA256,
            entries.values.first?.serverPayloadSHA256
        )
    }

    func testUpdatedAtOnlyDriftIsAcknowledgedNotQuarantined() async throws {
        let fixture = try makeFixture()
        try await fixture.store.persistPendingRecords([fixture.record])
        let server = try AgendaCloudRecord.canonical(
            canonical(
                id: "todo-1",
                revision: 1,
                text: "local",
                updatedAt: "2026-08-11T16:22:24+00:00"
            )
        )
        let local = canonical(
            id: "todo-1",
            revision: 1,
            text: "local",
            updatedAt: "2026-09-22T15:51:03+00:00"
        )
        await fixture.database.setFetched(server, for: fixture.record.recordID)

        try await fixture.coordinator.publishChangedCanonicalsDirectly(
            [local],
            results: [],
            into: fixture.store,
            engine: fixture.engine
        )

        let pending = try await fixture.store.pendingCanonicalRecords()
        let quarantined = await fixture.store.isCanonicalQuarantined(
            fixture.record.recordID.recordName
        )
        let savedNames = await fixture.database.savedNames()
        XCTAssertTrue(pending.isEmpty)
        XCTAssertFalse(quarantined)
        XCTAssertTrue(savedNames.isEmpty)
    }

    func testSemanticEqualityIgnoresOnlyVolatilePayloadKeys() {
        let base = canonical(
            id: "todo-1", revision: 2, text: "same", updatedAt: "2026-08-01"
        )
        XCTAssertTrue(agendaCanonicalsSemanticallyEqual(
            base,
            canonical(
                id: "todo-1", revision: 2, text: "same",
                updatedAt: "2026-10-01"
            )
        ))
        XCTAssertFalse(agendaCanonicalsSemanticallyEqual(
            base,
            canonical(
                id: "todo-1", revision: 2, text: "changed",
                updatedAt: "2026-10-01"
            )
        ))
        XCTAssertFalse(agendaCanonicalsSemanticallyEqual(
            base,
            canonical(
                id: "todo-1", revision: 3, text: "same",
                updatedAt: "2026-08-01"
            )
        ))
        XCTAssertFalse(agendaCanonicalsSemanticallyEqual(
            AgendaCanonicalRecordV2(
                entityKind: .todo, stableID: "todo-1", revision: 2,
                payloadJSON: "not json"
            ),
            AgendaCanonicalRecordV2(
                entityKind: .todo, stableID: "todo-1", revision: 2,
                payloadJSON: "not json either"
            )
        ))
    }

    // MARK: Todo numbers (an additive payload key)

    func testSemanticEqualityTreatsNumberAsAdditive() {
        let before = canonical(id: "todo-1", revision: 2, text: "same")
        let numbered = canonical(id: "todo-1", revision: 2, text: "same", number: 42)
        XCTAssertTrue(agendaCanonicalsSemanticallyEqual(before, numbered))
        XCTAssertTrue(agendaCanonicalsSemanticallyEqual(numbered, before))
        XCTAssertTrue(agendaCanonicalsSemanticallyEqual(
            numbered,
            canonical(id: "todo-1", revision: 2, text: "same", number: 42)
        ))
        // Both carry it: it must match.
        XCTAssertFalse(agendaCanonicalsSemanticallyEqual(
            numbered,
            canonical(id: "todo-1", revision: 2, text: "same", number: 43)
        ))
        // A real change still differs, number or not.
        XCTAssertFalse(agendaCanonicalsSemanticallyEqual(
            before,
            canonical(id: "todo-1", revision: 2, text: "changed", number: 42)
        ))
    }

    // MARK: Planned days (scheduled_date, an additive payload key)

    func testSemanticEqualityTreatsScheduledDateAsAdditive() {
        let before = canonical(id: "todo-1", revision: 2, text: "same")
        let unplanned = canonical(id: "todo-1", revision: 2, text: "same", scheduledDate: .some(nil))
        let planned = canonical(id: "todo-1", revision: 2, text: "same", scheduledDate: "2026-12-22")
        // A copy published before the key existed, against either export.
        XCTAssertTrue(agendaCanonicalsSemanticallyEqual(before, unplanned))
        XCTAssertTrue(agendaCanonicalsSemanticallyEqual(before, planned))
        XCTAssertTrue(agendaCanonicalsSemanticallyEqual(planned, before))
        // Both carry it: it must match, null included.
        XCTAssertFalse(agendaCanonicalsSemanticallyEqual(unplanned, planned))
        XCTAssertFalse(agendaCanonicalsSemanticallyEqual(
            planned,
            canonical(id: "todo-1", revision: 2, text: "same", scheduledDate: "2026-12-23")
        ))
        XCTAssertTrue(agendaCanonicalsSemanticallyEqual(
            planned,
            canonical(id: "todo-1", revision: 2, text: "same", scheduledDate: "2026-12-22")
        ))
        // A real change still differs.
        XCTAssertFalse(agendaCanonicalsSemanticallyEqual(
            before,
            canonical(id: "todo-1", revision: 2, text: "changed", scheduledDate: "2026-12-22")
        ))
    }

    /// The first launch of a Mac that exports planned days: canonicals in
    /// iCloud lack the key (some todos already had a day, set while it was
    /// Mac-only). None may be quarantined or saved again.
    func testCanonicalsPublishedBeforeScheduledDatesAreAcknowledged() async throws {
        let fixture = try makeFixture()
        var locals: [AgendaCanonicalRecordV2] = []
        for index in 1...20 {
            let id = "todo-\(index)"
            let server = try AgendaCloudRecord.canonical(
                canonical(id: id, revision: 3, text: "text \(index)", number: index)
            )
            await fixture.database.setFetched(server, for: server.recordID)
            locals.append(canonical(
                id: id, revision: 3, text: "text \(index)", number: index,
                scheduledDate: index.isMultiple(of: 2) ? "2026-12-22" : .some(nil)
            ))
        }

        try await fixture.coordinator.publishChangedCanonicalsDirectly(
            locals,
            results: [],
            into: fixture.store,
            engine: fixture.engine
        )

        for local in locals {
            let quarantined = await fixture.store.isCanonicalQuarantined(
                try AgendaCloudRecord.canonical(local).recordID.recordName
            )
            XCTAssertFalse(quarantined)
        }
        let savedNames = await fixture.database.savedNames()
        XCTAssertTrue(savedNames.isEmpty)
    }

    /// The first launch of a Mac that exports numbers: every canonical in
    /// iCloud was published without one, at the same revision (so the same
    /// record name). None may be quarantined or saved again.
    func testCanonicalsPublishedBeforeNumbersAreAcknowledgedNotQuarantined() async throws {
        let fixture = try makeFixture()
        var locals: [AgendaCanonicalRecordV2] = []
        for index in 1...40 {
            let id = "todo-\(index)"
            let server = try AgendaCloudRecord.canonical(
                canonical(id: id, revision: 3, text: "text \(index)")
            )
            await fixture.database.setFetched(server, for: server.recordID)
            locals.append(
                canonical(id: id, revision: 3, text: "text \(index)", number: index)
            )
        }

        try await fixture.coordinator.publishChangedCanonicalsDirectly(
            locals,
            results: [],
            into: fixture.store,
            engine: fixture.engine
        )

        for local in locals {
            let quarantined = await fixture.store.isCanonicalQuarantined(
                try AgendaCloudRecord.canonical(local).recordID.recordName
            )
            XCTAssertFalse(quarantined)
        }
        let savedNames = await fixture.database.savedNames()
        XCTAssertTrue(savedNames.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: fixture.directory.appendingPathComponent(
                "canonical-quarantine.json"
            ).path
        ))
        // A second pass in the same session has nothing left to do.
        try await fixture.coordinator.publishChangedCanonicalsDirectly(
            locals,
            results: [],
            into: fixture.store,
            engine: fixture.engine
        )
        let savedAgain = await fixture.database.savedNames()
        XCTAssertTrue(savedAgain.isEmpty)
    }

    /// A change queued by the previous build (no number) and not yet in
    /// iCloud: the new export adds the number. That's not a changed body;
    /// it publishes, with the number.
    func testQueuedBodyWithoutNumberPublishesInsteadOfQuarantine() async throws {
        let fixture = try makeFixture()
        try await fixture.store.persistPendingRecords([fixture.record])
        await fixture.database.setFailure(
            cloudError(.unknownItem),
            for: fixture.record.recordID
        )
        let local = canonical(id: "todo-1", revision: 1, text: "local", number: 7)

        try await fixture.coordinator.publishChangedCanonicalsDirectly(
            [local],
            results: [],
            into: fixture.store,
            engine: fixture.engine
        )

        let pending = try await fixture.store.pendingCanonicalRecords()
        let quarantined = await fixture.store.isCanonicalQuarantined(
            fixture.record.recordID.recordName
        )
        let savedNames = await fixture.database.savedNames()
        XCTAssertTrue(pending.isEmpty)
        XCTAssertFalse(quarantined)
        XCTAssertEqual(savedNames, [fixture.record.recordID.recordName])
    }

    func testDifferentNumbersAtOneRevisionAreStillQuarantined() async throws {
        let fixture = try makeFixture()
        let server = try AgendaCloudRecord.canonical(
            canonical(id: "todo-1", revision: 1, text: "local", number: 7)
        )
        await fixture.database.setFetched(server, for: server.recordID)

        try await fixture.coordinator.publishChangedCanonicalsDirectly(
            [canonical(id: "todo-1", revision: 1, text: "local", number: 8)],
            results: [],
            into: fixture.store,
            engine: fixture.engine
        )

        let quarantined = await fixture.store.isCanonicalQuarantined(
            server.recordID.recordName
        )
        XCTAssertTrue(quarantined)
    }

    func testManifestOmitsUnresolvedQuarantinedCanonical() async throws {
        let fixture = try makeFixture()
        try await fixture.store.quarantineCanonical(
            local: fixture.record,
            server: fixture.record,
            reason: "review-test"
        )

        await fixture.coordinator.publishCanonicalManifest(
            [fixture.canonical],
            tombstones: [],
            results: [],
            store: fixture.store
        )

        let savedNames = await fixture.database.savedNames()
        XCTAssertEqual(
            savedNames,
            [AgendaCloudRecord.canonicalManifestID.recordName]
        )
    }

    func testInboundCanonicalFetchPreservesDurableBodyForReconciliation() async throws {
        let fixture = try makeFixture()
        try await fixture.store.persistPendingRecords([fixture.record])
        let conflicting = try AgendaCloudRecord.canonical(
            canonical(id: "todo-1", revision: 1, text: "server")
        )

        await fixture.store.applyFetchedCycle(
            AgendaCloudFetchCycle(
                records: [conflicting],
                physicalDeletions: [],
                zoneDeleted: false
            )
        )

        let pending = try await fixture.store.pendingCanonicalRecords()
        let unpublished = try await fixture.store.unpublishedCanonicalRecords([
            fixture.canonical,
        ])
        XCTAssertEqual(pending.map(\.recordID), [fixture.record.recordID])
        XCTAssertEqual(unpublished.map(\.recordID), [fixture.record.recordID])
    }

    func testChangedDurableBodyIsQuarantinedWithoutReplacement() async throws {
        let fixture = try makeFixture()
        let queued = try AgendaCloudRecord.canonical(
            canonical(id: "todo-1", revision: 1, text: "queued-old-body")
        )
        try await fixture.store.persistPendingRecords([queued])
        let server = try AgendaCloudRecord.canonical(
            canonical(id: "todo-1", revision: 1, text: "server-third-body")
        )
        await fixture.database.setFetched(
            server,
            for: fixture.record.recordID
        )

        try await fixture.coordinator.publishChangedCanonicalsDirectly(
            [fixture.canonical],
            results: [],
            into: fixture.store,
            engine: fixture.engine
        )

        let pending = try await fixture.store.pendingCanonicalRecords()
        XCTAssertTrue(pending.isEmpty)
        let data = try Data(
            contentsOf: fixture.directory.appendingPathComponent(
                "canonical-quarantine.json"
            )
        )
        let entries = try JSONDecoder().decode(
            [String: AgendaCanonicalQuarantineEntry].self,
            from: data
        )
        XCTAssertEqual(
            entries.values.first?.reason,
            "durable_body_current_export_mismatch"
        )
        XCTAssertEqual(
            AgendaCloudRecord.unarchiveRecord(
                try XCTUnwrap(entries.values.first?.localRecord)
            ).flatMap { try? AgendaCloudRecord.decodeCanonical($0) },
            try AgendaCloudRecord.decodeCanonical(queued)
        )
        XCTAssertEqual(
            AgendaCloudRecord.unarchiveRecord(
                try XCTUnwrap(entries.values.first?.serverRecord)
            ).flatMap { try? AgendaCloudRecord.decodeCanonical($0) },
            try AgendaCloudRecord.decodeCanonical(server)
        )
        XCTAssertEqual(
            AgendaCloudRecord.unarchiveRecord(
                try XCTUnwrap(entries.values.first?.currentExportRecord)
            ).flatMap { try? AgendaCloudRecord.decodeCanonical($0) },
            fixture.canonical
        )
    }

    func testRestartFinishesPreviouslyQuarantinedCleanup() async throws {
        let fixture = try makeFixture()
        let server = try AgendaCloudRecord.canonical(
            canonical(id: "todo-1", revision: 1, text: "server")
        )
        try await fixture.store.persistPendingRecords([fixture.record])
        try await fixture.store.quarantineCanonical(
            local: fixture.record,
            server: server,
            reason: "same_record_id_semantic_mismatch"
        )

        let restartedStore = MacAgendaCloudStore(
            localAPI: URL(string: "http://127.0.0.1:1")!,
            cloudDirectory: fixture.directory
        )
        try await fixture.coordinator.publishChangedCanonicalsDirectly(
            [fixture.canonical],
            results: [],
            into: restartedStore,
            engine: fixture.engine
        )

        let pending = try await restartedStore.pendingCanonicalRecords()
        XCTAssertTrue(pending.isEmpty)
    }

    func testTransientFailurePreservesOriginalDurableBody() async throws {
        let fixture = try makeFixture()
        try await fixture.store.persistPendingRecords([fixture.record])
        let before = try Data(
            contentsOf: fixture.directory.appendingPathComponent(
                "pending-records.json"
            )
        )
        await fixture.database.setFailure(
            cloudError(.networkFailure),
            for: fixture.record.recordID
        )

        try await fixture.coordinator.publishChangedCanonicalsDirectly(
            [fixture.canonical],
            results: [],
            into: fixture.store,
            engine: fixture.engine
        )

        let after = try Data(
            contentsOf: fixture.directory.appendingPathComponent(
                "pending-records.json"
            )
        )
        XCTAssertEqual(before, after)
        let pending = try await fixture.store.pendingCanonicalRecords()
        XCTAssertEqual(pending.count, 1)
    }

    func testPartialFailureAcknowledgesOnlySuccessfulRecord() async throws {
        let fixture = try makeFixture()
        let secondCanonical = canonical(
            id: "todo-2",
            revision: 1,
            text: "second"
        )
        let secondRecord = try AgendaCloudRecord.canonical(secondCanonical)
        try await fixture.store.persistPendingRecords([
            fixture.record,
            secondRecord,
        ])
        await fixture.database.setFetched(
            fixture.record,
            for: fixture.record.recordID
        )
        await fixture.database.setFailure(
            cloudError(.networkFailure),
            for: secondRecord.recordID
        )

        try await fixture.coordinator.publishChangedCanonicalsDirectly(
            [fixture.canonical, secondCanonical],
            results: [],
            into: fixture.store,
            engine: fixture.engine
        )

        let pending = try await fixture.store.pendingCanonicalRecords()
        XCTAssertEqual(pending.map(\.recordID.recordName), [
            secondRecord.recordID.recordName,
        ])
    }

    func testPendingRewriteFailureIsSurfacedAndPreservesBody() async throws {
        let fixture = try makeFixture()
        try await fixture.store.persistPendingRecords([fixture.record])
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o500],
            ofItemAtPath: fixture.directory.path
        )
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: fixture.directory.path
            )
        }

        do {
            try await fixture.store.removePendingRecordsAtomically([
                fixture.record.recordID,
            ])
            XCTFail("Expected the atomic pending rewrite to fail")
        } catch {
            XCTAssertFalse(error.localizedDescription.isEmpty)
        }

        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: fixture.directory.path
        )
        let pending = try await fixture.store.pendingCanonicalRecords()
        XCTAssertEqual(pending.map(\.recordID.recordName), [
            fixture.record.recordID.recordName,
        ])
    }

    func testUnreadableDurableQueueIsNotReportedAsEmpty() async throws {
        let fixture = try makeFixture()
        try Data("not-json".utf8).write(
            to: fixture.directory.appendingPathComponent(
                "pending-records.json"
            )
        )

        do {
            _ = try await fixture.store.loadPendingRecords()
            XCTFail("Expected corrupt durable queue to throw")
        } catch {
            XCTAssertFalse(error.localizedDescription.isEmpty)
        }
    }

    func testStagingCannotOverwriteQueueCorruptedAfterStartup() async throws {
        let fixture = try makeFixture()
        let pendingURL = fixture.directory.appendingPathComponent(
            "pending-records.json"
        )
        let corrupt = Data("not-json".utf8)
        try corrupt.write(to: pendingURL)

        do {
            try await fixture.store.persistPendingRecords([fixture.record])
            XCTFail("Expected corrupt durable queue to block staging")
        } catch {
            XCTAssertEqual(try Data(contentsOf: pendingURL), corrupt)
        }
    }

    func testRestartAfterAcknowledgementIsIdempotent() async throws {
        let fixture = try makeFixture()
        try await fixture.store.persistPendingRecords([fixture.record])
        await fixture.database.setFetched(
            fixture.record,
            for: fixture.record.recordID
        )
        try await fixture.coordinator.publishChangedCanonicalsDirectly(
            [fixture.canonical],
            results: [],
            into: fixture.store,
            engine: fixture.engine
        )

        let restartedStore = MacAgendaCloudStore(
            localAPI: URL(string: "http://127.0.0.1:1")!,
            cloudDirectory: fixture.directory
        )
        let restartedEngine = MockPendingRecordDiscarder()
        try await fixture.coordinator.publishChangedCanonicalsDirectly(
            [fixture.canonical],
            results: [],
            into: restartedStore,
            engine: restartedEngine
        )

        let pending = try await restartedStore.pendingCanonicalRecords()
        XCTAssertTrue(pending.isEmpty)
    }

    private func rateLimited(_ seconds: Double) -> CKError {
        CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: seconds])
    }

    /// Agenda todo 1403: a throttled tombstone fetch is not fatal; the
    /// coordinator records how long to stay quiet.
    func testThrottledTombstonePublishDefersInsteadOfThrowing() async throws {
        let fixture = try makeFixture()
        let tombstone = AgendaTombstoneRecord(
            entityKind: .todo,
            stableID: "deleted-todo",
            revision: 2,
            deletedAt: "2026-08-14T12:00:00+00:00"
        )
        await fixture.database.setFetchError(rateLimited(56))

        try await fixture.coordinator.publishTombstonesDirectly(
            [tombstone],
            into: fixture.store,
            engine: fixture.engine
        )

        XCTAssertTrue(fixture.coordinator.isThrottled)
        let until = try XCTUnwrap(fixture.coordinator.throttledUntil)
        XCTAssertGreaterThan(until.timeIntervalSinceNow, 50)
        let savedNames = await fixture.database.savedNames()
        XCTAssertTrue(savedNames.isEmpty)
    }

    /// A first seed cut short by throttling leaves the manifest alone (the
    /// iPhone would otherwise look for records that aren't there); once
    /// the canonical is on the server, the manifest is published.
    func testManifestWaitsUntilItsRecordsAreOnServer() async throws {
        let fixture = try makeFixture()
        await fixture.database.setFailure(
            cloudError(.unknownItem),
            for: fixture.record.recordID
        )
        await fixture.database.setSaveMissingError(rateLimited(7))

        try await fixture.coordinator.publishChangedCanonicalsDirectly(
            [fixture.canonical],
            results: [],
            into: fixture.store,
            engine: fixture.engine
        )
        XCTAssertTrue(fixture.coordinator.isThrottled)
        await fixture.coordinator.publishCanonicalManifest(
            [fixture.canonical],
            tombstones: [],
            results: [],
            store: fixture.store
        )
        var savedNames = await fixture.database.savedNames()
        XCTAssertTrue(savedNames.isEmpty)

        await fixture.database.setSaveMissingError(nil)
        try await fixture.coordinator.publishChangedCanonicalsDirectly(
            [fixture.canonical],
            results: [],
            into: fixture.store,
            engine: fixture.engine
        )
        await fixture.coordinator.publishCanonicalManifest(
            [fixture.canonical],
            tombstones: [],
            results: [],
            store: fixture.store
        )
        savedNames = await fixture.database.savedNames()
        XCTAssertEqual(savedNames, [
            fixture.record.recordID.recordName,
            AgendaCloudRecord.canonicalManifestID.recordName,
        ])
    }

    func testManifestWaitsForUnpublishedTombstone() async throws {
        let fixture = try makeFixture()
        let tombstone = AgendaTombstoneRecord(
            entityKind: .todo,
            stableID: "todo-1",
            revision: 2,
            deletedAt: "2026-08-14T12:00:00+00:00"
        )
        await fixture.store.recordSavesSucceeded([fixture.record])

        await fixture.coordinator.publishCanonicalManifest(
            [fixture.canonical],
            tombstones: [tombstone],
            results: [],
            store: fixture.store
        )
        var savedNames = await fixture.database.savedNames()
        XCTAssertTrue(savedNames.isEmpty)

        await fixture.store.recordSavesSucceeded([
            try AgendaCloudRecord.tombstone(tombstone),
        ])
        await fixture.coordinator.publishCanonicalManifest(
            [fixture.canonical],
            tombstones: [tombstone],
            results: [],
            store: fixture.store
        )
        savedNames = await fixture.database.savedNames()
        XCTAssertEqual(
            savedNames,
            [AgendaCloudRecord.canonicalManifestID.recordName]
        )
    }

    private func makeFixture() throws -> (
        directory: URL,
        canonical: AgendaCanonicalRecordV2,
        record: CKRecord,
        store: MacAgendaCloudStore,
        engine: MockPendingRecordDiscarder,
        database: MockAgendaCloudDatabase,
        coordinator: CloudKitCoordinator
    ) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        temporaryDirectories.append(directory)
        let canonical = canonical(id: "todo-1", revision: 1, text: "local")
        let record = try AgendaCloudRecord.canonical(canonical)
        let store = MacAgendaCloudStore(
            localAPI: URL(string: "http://127.0.0.1:1")!,
            cloudDirectory: directory
        )
        let engine = MockPendingRecordDiscarder()
        let database = MockAgendaCloudDatabase()
        return (
            directory,
            canonical,
            record,
            store,
            engine,
            database,
            CloudKitCoordinator(database: database)
        )
    }

    private func canonical(
        id: String,
        revision: Int,
        text: String,
        updatedAt: String? = nil,
        number: Int? = nil,
        scheduledDate: String?? = nil
    ) -> AgendaCanonicalRecordV2 {
        let stamp = updatedAt.map { #","updated_at":"\#($0)""# } ?? ""
        let numbered = number.map { #","number":\#($0)"# } ?? ""
        let planned = scheduledDate.map { day in
            #","scheduled_date":"# + (day.map { "\"\($0)\"" } ?? "null")
        } ?? ""
        return AgendaCanonicalRecordV2(
            entityKind: .todo,
            stableID: id,
            revision: revision,
            payloadJSON: #"{"id":"\#(id)","revision":\#(revision),"text":"\#(text)"\#(stamp)\#(numbered)\#(planned)}"#
        )
    }

    private func cloudError(_ code: CKError.Code) -> Error {
        NSError(
            domain: CKError.errorDomain,
            code: code.rawValue,
            userInfo: nil
        )
    }
}
