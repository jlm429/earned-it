import CloudKit
import XCTest
@testable import EarnedIt

@MainActor
final class DailySyncTests: XCTestCase {
    func testAssignmentIsDurableDuringSuspendedFetch() async throws {
        let transport = TestTransport(server: TestCloudServer(), account: "owner")
        let family = try TestFamily(transport: transport)
        let store = family.store
        let id = try store.saveChore(weekday: .monday, title: "Bins", mode: .alternating,
            memberIDs: [family.hanna.id, family.alek.id], schedulingMode: .asNeeded,
            firstAlternatingMemberID: family.hanna.id)
        try await store.connect()
        let gate = TestSuspensionGate()
        transport.beforeFetch = { transport.beforeFetch = nil; await gate.wait() }
        let refresh = Task { await store.refresh() }
        while !gate.isWaiting { await Task.yield() }
        try await store.makeAsNeededChoreAvailable(choreID: id)
        let reopened = try HouseholdStore(repository: family.repository, clock: { family.clock.now }, automaticSync: false)
        XCTAssertEqual(reopened.dailyList().first?.turnOwnerID, family.hanna.id)
        XCTAssertGreaterThan(reopened.pendingCount, 0)
        gate.resume()
        await refresh.value
        try await store.synchronize()
        XCTAssertEqual(store.dailyList().count, 1)
        XCTAssertEqual(store.pendingCount, 0)
    }

    func testChildQuotaKeepsChangesWithoutModalAndSuccessfulRetryClearsWarning() async throws {
        let server = TestCloudServer()
        let family = try TestFamily(transport: TestTransport(server: server, account: "owner"))
        let id = try family.chore()
        let invitation = try await family.store.createChildInvitation(memberID: family.hanna.id)
        let transport = TestTransport(server: server, account: "child")
        let child = try HouseholdStore(repository: HouseholdRepository(inMemory: true), transport: transport,
            clock: { family.clock.now }, automaticSync: false)
        try await child.redeemInvitation(invitation.qrPayload)
        try child.setCompletion(choreID: id, memberID: family.hanna.id, date: child.today, state: .done)
        server.failUploadAfter = 0
        server.uploadFailure = CKError(.quotaExceeded, userInfo: [NSLocalizedDescriptionKey: "Quota exceeded"])
        await child.refresh()
        XCTAssertNil(child.errorMessage)
        XCTAssertTrue(child.syncMessage.contains("iCloud storage"))
        XCTAssertEqual(child.pendingCount, 1)
        XCTAssertFalse(child.cloudIsReadOnly)
        server.failUploadAfter = nil
        await child.refresh()
        XCTAssertNil(child.errorMessage)
        XCTAssertEqual(child.pendingCount, 0)
        XCTAssertEqual(child.syncMessage, "Up to date")
        try await family.store.synchronize()
        XCTAssertEqual(family.store.dailyList().first?.state(for: family.hanna.id), .done)
    }

    func testStaleCompletionDoesNotFallThroughToReplacement() throws {
        let family = try TestFamily()
        let store = family.store
        let id = try store.saveChore(weekday: .monday, title: "Bins", mode: .particular,
            memberIDs: [family.hanna.id], schedulingMode: .asNeeded)
        try store.activateAsNeededChore(choreID: id)
        let original = try XCTUnwrap(store.dailyList().first?.occurrenceID)
        try store.withdrawAsNeededOccurrence(choreID: id, occurrenceID: original)
        try store.activateAsNeededChore(choreID: id)
        XCTAssertThrowsError(try store.setCompletion(choreID: id, occurrenceID: original,
            memberID: family.hanna.id, date: store.today, state: .done))
        XCTAssertEqual(store.dailyList().first?.asNeededStatus, .open)
    }
    private func eventually(_ predicate: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let limit = ContinuousClock.now + .seconds(5)
        while !predicate(), ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(predicate(), file: file, line: line)
    }

    func testPartialQuotaUsesLongestServerDelayAndRecoversAutomatically() async throws {
        let server = TestCloudServer()
        let transport = TestTransport(server: server, account: "owner")
        let family = try TestFamily(transport: transport)
        try await family.store.connect()
        let store = try HouseholdStore(repository: family.repository, transport: transport,
            clock: { family.clock.now }, syncTiming: .init(initialRetry: 0.01))
        let quota = CKError(.quotaExceeded, userInfo: [CKErrorRetryAfterKey: 0.1])
        let partial = CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: [
            "first": CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: ["item": quota]]),
            "second": CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 0.7])
        ]])
        XCTAssertEqual(CloudFailure(partial).retryAfter, 0.7)
        XCTAssertEqual(partial.userFacingDescription, CloudFailure.storageMessage)
        XCTAssertEqual(NSError(domain: "wrapper", code: 1, userInfo: [
            NSUnderlyingErrorKey: partial
        ]).userFacingDescription, CloudFailure.storageMessage)
        server.failUploadAfter = 1
        server.uploadFailure = partial
        try store.renameFamily("First")
        try store.renameFamily("Second")
        await store.refresh()
        XCTAssertEqual(store.syncFeedback.warning, CloudFailure.storageMessage)
        XCTAssertTrue(ChoreSyncStatus.isVisible(in: store))
        XCTAssertNil(store.errorMessage)
        let fetchCount = transport.fetchCalls
        let first = try XCTUnwrap(transport.uploadedIDs.last)
        server.failUploadAfter = nil
        try store.renameFamily("Third")
        await store.refresh()
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(transport.fetchCalls, fetchCount)
        XCTAssertEqual(store.pendingCount, 3)
        try await eventually { store.pendingCount == 0 && !store.isSyncing }
        XCTAssertEqual(transport.uploadedIDs.filter { $0 == first }.count, 1)
        XCTAssertEqual(store.household?.name, "Third")
        XCTAssertFalse(ChoreSyncStatus.isVisible(in: store))
        XCTAssertNil(store.errorMessage)
    }

    func testDelayedFeedbackDoesNotCancelUploadOrAcknowledgeANewerEdit() async throws {
        let transport = TestTransport(server: TestCloudServer(), account: "owner")
        let family = try TestFamily(transport: transport)
        let id = try family.chore()
        try await family.store.connect()
        let store = try HouseholdStore(repository: family.repository, transport: transport, clock: { family.clock.now },
            syncTiming: .init(indicator: .milliseconds(120), waiting: .milliseconds(280), delayed: .milliseconds(440)))
        let first = TestSuspensionGate()
        let second = TestSuspensionGate()
        transport.beforeUploadReturn = {
            transport.beforeUploadReturn = nil
            await first.wait()
        }
        try store.setCompletion(choreID: id, memberID: family.hanna.id, date: store.today, state: .done)
        XCTAssertFalse(ChoreSyncStatus.isVisible(in: store))
        let refresh = Task { await store.refresh() }
        try await eventually { first.isWaiting }
        try await eventually { store.syncFeedback.stage == .syncing }
        XCTAssertTrue(ChoreSyncStatus.isVisible(in: store))
        try await eventually { store.syncFeedback.stage == .waiting }
        XCTAssertEqual(store.syncFeedback.message(hasChanges: true), "Changes saved locally. Waiting to sync.")
        try store.setCompletion(choreID: id, memberID: family.hanna.id, date: store.today, state: .unmarked)
        try await eventually { store.syncFeedback.canRetry }
        XCTAssertEqual(store.syncFeedback.message(hasChanges: true), "Unable to sync. Changes saved on this device.")
        XCTAssertTrue(store.isSyncing)
        transport.beforeFetch = { transport.beforeFetch = nil; await second.wait() }
        first.resume()
        try await eventually { second.isWaiting }
        XCTAssertEqual(store.pendingCount, 1)
        XCTAssertEqual(store.dailyList().first?.state(for: family.hanna.id), .unmarked)
        XCTAssertTrue(store.syncFeedback.canRetry)
        second.resume()
        await refresh.value
        XCTAssertEqual(store.pendingCount, 0)
        XCTAssertEqual(store.dailyList().first?.state(for: family.hanna.id), .unmarked)
        XCTAssertFalse(ChoreSyncStatus.isVisible(in: store))
        XCTAssertEqual(Set(transport.uploadedIDs).count, transport.uploadedIDs.count)
    }

    func testOfflineRelaunchReloadsThePendingJournalAndRetriesWithoutAnotherEdit() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "test.store")
        let transport = TestTransport(server: TestCloudServer(), account: "owner")
        let clock = TestClock()
        let pendingID: UUID
        do {
            let family = try TestFamily(transport: transport, url: url)
            let id = try family.chore()
            try await family.store.connect()
            transport.fetchError = CKError(.networkUnavailable)
            try family.store.setCompletion(choreID: id, memberID: family.hanna.id, date: clock.now, state: .done)
            await family.store.refresh()
            XCTAssertNil(family.store.errorMessage)
            XCTAssertFalse(ChoreSyncStatus.isVisible(in: family.store))
            pendingID = try XCTUnwrap(family.repository.pending(householdID: family.store.household!.id).first?.id)
        }
        let reopened = try HouseholdStore(repository: HouseholdRepository(url: url), transport: transport,
            clock: { clock.now }, syncTiming: .init(initialRetry: 0.05))
        XCTAssertEqual(reopened.pendingCount, 1)
        XCTAssertEqual(reopened.dailyList().first?.completedMembers.count, 1)
        reopened.refreshDate()
        try await eventually { reopened.syncFeedback.retryAt != nil }
        transport.fetchError = nil
        try await eventually { reopened.pendingCount == 0 && !reopened.isSyncing }
        XCTAssertEqual(transport.uploadedIDs.filter { $0 == pendingID }.count, 1)
        XCTAssertNil(reopened.syncFeedback.retryAt)
    }

    func testChangedAccountDuringAcknowledgmentKeepsBatchAndBlocksNewWrites() async throws {
        let transport = TestTransport(server: TestCloudServer(), account: "owner")
        let family = try TestFamily(transport: transport)
        try await family.store.connect()
        try family.store.renameFamily("Pending")
        transport.beforeUploadReturn = { transport.account = "changed" }
        await family.store.refresh()
        XCTAssertEqual(family.store.pendingCount, 1)
        XCTAssertTrue(family.store.cloudIsReadOnly)
        XCTAssertThrowsError(try family.store.renameFamily("Blocked"))
        transport.beforeUploadReturn = nil
        transport.account = "owner"
        await family.store.refresh()
        XCTAssertEqual(family.store.pendingCount, 0)
        XCTAssertFalse(family.store.cloudIsReadOnly)
    }
}
