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
        try await eventually { gate.isWaiting }
        let expected = try XCTUnwrap(store.familyChores.first)
        let action = Task { try await store.makeAsNeededChoreAvailable(choreID: id, expected: expected) }
        try await eventually { store.pendingCount > 0 }
        let reopened = try HouseholdStore(repository: family.repository, clock: { family.clock.now }, automaticSync: false)
        XCTAssertEqual(reopened.dailyList().first?.turnOwnerID, family.hanna.id)
        XCTAssertGreaterThan(reopened.pendingCount, 0)
        gate.resume()
        try await action.value
        await refresh.value
        try await store.synchronize()
        XCTAssertEqual(store.dailyList().count, 1)
        XCTAssertEqual(store.pendingCount, 0)
    }

    func testActivityIncludesAcceptedSwapDuringQuotaFailureAndRetry() async throws {
        let server = TestCloudServer()
        let family = try TestFamily(transport: TestTransport(server: server, account: "owner"))
        let store = family.store
        try store.awardBonus(memberID: family.alek.id, text: "2", currencyCode: "USD", note: "", awardID: UUID())
        try store.selectProfile(family.alek.id)
        XCTAssertFalse(store.activity.isEmpty)
        XCTAssertFalse(store.activity.contains(where: \.isChoreActivity))
        try store.selectProfile(family.parent.id)
        let chore = try family.chore(.alternating, ids: [family.hanna.id, family.alek.id])
        try await store.connect()
        try store.selectProfile(family.hanna.id)
        try store.requestSwap(choreID: chore, recipientID: family.alek.id)
        try await store.synchronize()
        try store.selectProfile(family.alek.id)
        let request = try XCTUnwrap(store.activity.compactMap(\.swap).first)
        try store.decideSwap(requestFactID: request.id, kind: .accepted)
        server.failUploadAfter = 0
        server.uploadFailure = CKError(.quotaExceeded)
        await store.refresh()
        XCTAssertTrue(store.activity.contains { $0.isChoreActivity && $0.swap?.status == .accepted })
        XCTAssertTrue(ChoreSyncStatus.isVisible(in: store))
        XCTAssertTrue(store.syncFeedback.canRetry)
        server.failUploadAfter = nil
        await store.refresh()
        XCTAssertFalse(ChoreSyncStatus.isVisible(in: store))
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
        XCTAssertEqual(child.syncMessage, "Sync needs attention. Changes are kept.")
        XCTAssertEqual(child.syncFeedback.warning, CloudFailure.storageMessage)
        XCTAssertTrue(ChoreSyncStatus.isPinned(in: child))
        XCTAssertFalse(ChoreSyncStatus.isInline(in: child))
        XCTAssertEqual(child.pendingCount, 1)
        XCTAssertFalse(child.cloudIsReadOnly)
        let warning = child.syncFeedback.warning
        await child.refresh()
        XCTAssertNil(child.errorMessage)
        XCTAssertEqual(child.syncFeedback.warning, warning)
        XCTAssertEqual(child.pendingCount, 1)
        server.failUploadAfter = nil
        await child.refresh()
        XCTAssertNil(child.errorMessage)
        XCTAssertEqual(child.pendingCount, 0)
        XCTAssertEqual(child.syncMessage, "Up to date")
        XCTAssertFalse(ChoreSyncStatus.isVisible(in: child))
        try await family.store.synchronize()
        XCTAssertEqual(family.store.dailyList().first?.state(for: family.hanna.id), .done)
    }

    func testNestedSynchronizationClearsRecoveredQuotaFeedback() async throws {
        let server = TestCloudServer()
        let family = try TestFamily(transport: TestTransport(server: server, account: "owner"))
        let store = family.store
        try await store.connect()
        _ = try family.chore()
        server.failUploadAfter = 0
        server.uploadFailure = CKError(.quotaExceeded)
        await store.refresh()
        XCTAssertEqual(store.syncFeedback.warning, CloudFailure.storageMessage)
        XCTAssertNotNil(store.syncFeedback.retryAt)
        server.failUploadAfter = nil
        _ = try await store.createChildInvitation(memberID: family.hanna.id)
        XCTAssertNil(store.syncFeedback.warning)
        XCTAssertNil(store.syncFeedback.retryAt)
        XCTAssertFalse(ChoreSyncStatus.isVisible(in: store))
    }

    func testNestedRevocationSyncReleasesLongRetryBeforeNextEdit() async throws {
        let server = TestCloudServer()
        let transport = TestTransport(server: server, account: "owner")
        let family = try TestFamily(transport: transport)
        let id = try family.chore()
        let invitation = try await family.store.createChildInvitation(memberID: family.hanna.id)
        let store = try HouseholdStore(repository: family.repository, transport: transport,
            clock: { family.clock.now }, syncTiming: .init(initialRetry: 120))
        try store.setCompletion(choreID: id, memberID: family.hanna.id, date: store.today, state: .done)
        server.failUploadAfter = 0
        server.uploadFailure = CKError(.quotaExceeded)
        await store.refresh()
        XCTAssertNotNil(store.syncFeedback.retryAt)
        server.failUploadAfter = nil
        try await store.revokeInvitation(invitation.invitation)
        XCTAssertNil(store.syncFeedback.retryAt)
        XCTAssertEqual(store.pendingCount, 0)
        try store.setCompletion(choreID: id, memberID: family.alek.id, date: store.today, state: .done)
        XCTAssertEqual(store.syncFeedback.location, store.session.location)
        try await eventually { store.pendingCount == 0 && !store.isSyncing }
        XCTAssertEqual(store.dailyList().first?.completedMembers.count, 2)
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

    func testServerDelayPreservesOfflineEligibilityForSkipAndWithdrawal() async throws {
        for offline in [false, true] {
            let transport = TestTransport(server: TestCloudServer(), account: "owner")
            let family = try TestFamily(transport: transport)
            let store = family.store
            let children = [family.hanna.id, family.alek.id]
            let first = try store.saveChore(weekday: .monday, title: "Bins", mode: .alternating,
                memberIDs: children, schedulingMode: .asNeeded)
            let second = try store.saveChore(weekday: .monday, title: "Plants", mode: .alternating,
                memberIDs: children, schedulingMode: .asNeeded)
            try store.activateAsNeededChore(choreID: second)
            try await store.connect()
            let expected = try XCTUnwrap(store.assignment(for: first))
            let open = try XCTUnwrap(store.assignment(for: second)?.open)
            let failure = CKError(offline ? .networkUnavailable : .quotaExceeded,
                                  userInfo: [CKErrorRetryAfterKey: 60])
            transport.fetchError = offline ? failure : CKError(.partialFailure,
                userInfo: [CKPartialErrorsByItemIDKey: ["item": failure]])
            await store.refresh()
            let count = transport.fetchCalls
            do {
                try await store.skipNextAlternatingChildAfterRefreshing(expected: expected)
                XCTAssertTrue(offline)
            } catch {
                XCTAssertFalse(offline)
                XCTAssertEqual((error as? CKError)?.code, .partialFailure)
            }
            do {
                try await store.withdrawAsNeededOccurrenceAfterRefreshing(choreID: second, occurrenceID: open.id)
                XCTAssertTrue(offline)
            } catch {
                XCTAssertFalse(offline)
                XCTAssertEqual((error as? CKError)?.code, .partialFailure)
            }
            XCTAssertEqual(transport.fetchCalls, count)
            XCTAssertEqual(store.nextAlternatingOwner(choreID: first)?.id, offline ? family.alek.id : family.hanna.id)
            XCTAssertEqual(store.assignment(for: second)?.open?.id, offline ? nil : open.id)
        }
    }

    func testDelayedRefreshReportsUnrecordedSkipAndWithdrawalWithoutReplayingEither() async throws {
        for skip in [true, false] {
            let transport = TestTransport(server: TestCloudServer(), account: "owner")
            let family = try TestFamily(transport: transport)
            let id = try family.store.saveChore(weekday: .monday, title: "Bins", mode: .alternating,
                memberIDs: [family.hanna.id, family.alek.id], schedulingMode: .asNeeded,
                firstAlternatingMemberID: family.hanna.id)
            if !skip { try family.store.activateAsNeededChore(choreID: id) }
            try await family.store.connect()
            let store = try HouseholdStore(repository: family.repository, transport: transport,
                clock: { family.clock.now }, syncTiming: .init(indicator: .milliseconds(30), initialRetry: 0.2))
            let original = try XCTUnwrap(store.assignment(for: id))
            let uploads = transport.uploadedIDs
            let action: AsNeededConfigurationView.Action
            if skip {
                action = .skip(original)
            } else {
                action = .withdraw(try XCTUnwrap(store.dailyList().first))
            }
            let gate = TestSuspensionGate()
            transport.beforeFetch = { transport.beforeFetch = nil; await gate.wait() }
            transport.fetchError = CKError(.accountTemporarilyUnavailable)
            let task = Task { await action.perform(in: store) }
            try await eventually { gate.isWaiting && store.syncFeedback.stage == .syncing }
            gate.resume()
            let notice = await task.value
            XCTAssertTrue(notice?.contains(skip ? "skip Hanna" : "withdraw") == true)
            XCTAssertTrue(notice?.contains("Bins") == true)
            XCTAssertNil(store.errorMessage)
            XCTAssertTrue(ChoreSyncStatus.isVisible(in: store))
            XCTAssertNil(store.syncFeedback.warning)
            XCTAssertNotNil(store.syncFeedback.retryAt)
            XCTAssertEqual(store.pendingCount, 0)
            let calls = transport.fetchCalls
            transport.fetchError = nil
            try await eventually { transport.fetchCalls > calls && !ChoreSyncStatus.isVisible(in: store) }
            XCTAssertEqual(store.assignment(for: id)?.controlHead, original.controlHead)
            XCTAssertEqual(store.assignment(for: id)?.open?.id, original.open?.id)
            XCTAssertEqual(store.nextAlternatingOwner(choreID: id)?.id, family.hanna.id)
            XCTAssertEqual(transport.uploadedIDs, uploads)
        }
    }

    func testLocalResetAndRejoinClearsFetchOnlyQuotaDelay() async throws {
        let transport = TestTransport(server: TestCloudServer(), account: "owner")
        let family = try TestFamily(transport: transport)
        try await family.store.connect()
        let store = try HouseholdStore(repository: family.repository, transport: transport,
            clock: { family.clock.now })
        let location = try XCTUnwrap(store.session.location)
        transport.fetchError = CKError(.quotaExceeded, userInfo: [CKErrorRetryAfterKey: 600])
        await store.refresh()
        XCTAssertEqual(store.pendingCount, 0)
        XCTAssertNotNil(store.syncFeedback.warning)
        XCTAssertNotNil(store.syncFeedback.deferredError)
        XCTAssertNotNil(store.syncFeedback.retryAt)

        try store.resetLocalData()
        XCTAssertNil(store.syncFeedback.warning)
        XCTAssertNil(store.syncFeedback.deferredError)
        XCTAssertNil(store.syncFeedback.retryAt)
        XCTAssertNil(store.syncFeedback.location)
        transport.fetchError = nil
        try await store.joinExisting(location)
        let calls = transport.fetchCalls
        try await store.synchronize()
        XCTAssertGreaterThan(transport.fetchCalls, calls)
        XCTAssertFalse(ChoreSyncStatus.isVisible(in: store))
    }

    func testFetchOnlyRetrySurvivesRecoveryAndFailedPreflightButNotSuccessfulSync() async throws {
        let transport = TestTransport(server: TestCloudServer(), account: "owner")
        let family = try TestFamily(transport: transport)
        let issued = try await family.store.createChildInvitation(memberID: family.hanna.id)
        let store = try HouseholdStore(repository: family.repository, transport: transport,
            clock: { family.clock.now }, syncTiming: .init(initialRetry: 0.5))
        transport.fetchError = CKError(.accountTemporarilyUnavailable)
        await store.refresh()
        XCTAssertEqual(store.pendingCount, 0)
        let deadline = try XCTUnwrap(store.syncFeedback.retryAt)
        let calls = transport.fetchCalls
        transport.fetchError = nil
        _ = try await store.recoverInvitation(issued.invitation)
        transport.invitationValidationTimeFailures = 1
        transport.invitationValidationTimeError = CKError(.networkFailure)
        do {
            _ = try await store.createChildInvitation(memberID: family.alek.id)
            XCTFail("Expected preflight failure")
        } catch {
            XCTAssertEqual((error as? CKError)?.code, .networkFailure)
        }
        XCTAssertEqual(store.syncFeedback.retryAt, deadline)
        XCTAssertEqual(transport.fetchCalls, calls)
        try await eventually { transport.fetchCalls > calls && store.syncFeedback.retryAt == nil }
        XCTAssertGreaterThanOrEqual(ContinuousClock.now, deadline)
        XCTAssertEqual(transport.fetchCalls, calls + 1)

        transport.fetchError = CKError(.accountTemporarilyUnavailable)
        await store.refresh()
        XCTAssertEqual(store.pendingCount, 0)
        let obsolete = try XCTUnwrap(store.syncFeedback.retryAt)
        transport.fetchError = nil
        _ = try await store.createChildInvitation(memberID: family.alek.id)
        XCTAssertNil(store.syncFeedback.retryAt)
        let afterSuccess = transport.fetchCalls
        try await Task.sleep(until: obsolete + .milliseconds(150), clock: .continuous)
        XCTAssertEqual(transport.fetchCalls, afterSuccess)
        XCTAssertFalse(ChoreSyncStatus.isVisible(in: store))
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
        XCTAssertTrue(ChoreSyncStatus.isInline(in: store))
        XCTAssertFalse(ChoreSyncStatus.isPinned(in: store))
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

    func testTemporaryAccountStatusRetriesRoutineCompletionOnly() async throws {
        let transport = TestTransport(server: TestCloudServer(), account: "owner")
        let family = try TestFamily(transport: transport)
        let id = try family.chore()
        try await family.store.connect()
        let store = try HouseholdStore(repository: family.repository, transport: transport,
            clock: { family.clock.now }, syncTiming: .init(initialRetry: 0.05))
        try store.setCompletion(choreID: id, memberID: family.hanna.id, date: store.today, state: .done)
        transport.accountStatus = .temporarilyUnavailable
        await store.refresh()
        XCTAssertEqual(store.pendingCount, 1)
        XCTAssertNotNil(store.syncFeedback.retryAt)
        XCTAssertNil(store.syncFeedback.warning)
        XCTAssertThrowsError(try CloudKitHouseholdTransport.requireAvailableAccount(.temporarilyUnavailable)) {
            XCTAssertEqual($0 as? HouseholdError, .cloudUnavailable)
        }
        try CloudFailure.$isRoutineSync.withValue(true) {
            XCTAssertThrowsError(try CloudKitHouseholdTransport.requireAvailableAccount(.noAccount)) {
                XCTAssertEqual($0 as? HouseholdError, .cloudUnavailable)
            }
        }
        transport.accountStatus = .available
        try await eventually { store.pendingCount == 0 && !store.isSyncing }
        XCTAssertNil(store.syncFeedback.retryAt)
    }

    func testRoutineRetrySurvivesTemporaryAccountLossDuringRevalidation() async throws {
        for afterActivation in [false, true] {
            let transport = TestTransport(server: TestCloudServer(), account: "owner")
            let family = try TestFamily(transport: transport)
            let id = try family.chore()
            try await family.store.connect()
            let store = try HouseholdStore(repository: family.repository, transport: transport,
                clock: { family.clock.now }, syncTiming: .init(initialRetry: 0.05))
            try store.setCompletion(choreID: id, memberID: family.hanna.id, date: store.today, state: .done)
            let outage = {
                transport.accountStatus = .temporarilyUnavailable
                transport.afterFetch = nil
                transport.afterAccountLockActivationSubmission = nil
            }
            if afterActivation { transport.afterAccountLockActivationSubmission = outage }
            else { transport.afterFetch = outage }
            await store.refresh()
            XCTAssertEqual(transport.accountStatus, .temporarilyUnavailable)
            XCTAssertEqual(store.pendingCount, 1)
            XCTAssertNotNil(store.syncFeedback.retryAt)
            XCTAssertNil(store.syncFeedback.warning)
            XCTAssertFalse(store.cloudIsReadOnly)
            transport.accountStatus = .available
            try await eventually { store.pendingCount == 0 && !store.isSyncing }
            XCTAssertNil(store.syncFeedback.retryAt)
            XCTAssertEqual(store.dailyList().first?.state(for: family.hanna.id), .done)
        }
    }

    func testPendingFeedbackExcludesUploadedRejectedAndOtherHouseholdFacts() async throws {
        let family = try TestFamily(transport: TestTransport(server: TestCloudServer(), account: "owner"))
        let id = try family.chore()
        let store = family.store
        try await store.connect()
        XCTAssertFalse(store.hasPendingChanges)
        try store.setCompletion(choreID: id, memberID: family.hanna.id, date: store.today, state: .done)
        XCTAssertTrue(store.hasPendingChanges)
        XCTAssertFalse(try family.repository.hasPending(householdID: UUID()))
        let householdID = try XCTUnwrap(store.household?.id)
        let change = try XCTUnwrap(family.repository.pending(householdID: householdID).first)
        try family.repository.setRejections([change.id: "Review required"], householdID: householdID)
        XCTAssertFalse(store.hasPendingChanges)
        try family.repository.setRejections([:], householdID: householdID)
        XCTAssertTrue(store.hasPendingChanges)
        try await store.synchronize()
        XCTAssertFalse(store.hasPendingChanges)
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
            let household = try XCTUnwrap(family.store.household)
            pendingID = try XCTUnwrap(family.repository.pending(householdID: household.id).first?.id)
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

    func testAccountChangeDropsPreviousQuotaDelayForAutomaticAndManualRefresh() async throws {
        for automatic in [true, false] {
            let server = TestCloudServer()
            let transport = TestTransport(server: server, account: "owner")
            let family = try TestFamily(transport: transport)
            let id = try family.chore()
            try await family.store.connect()
            let store = try HouseholdStore(repository: family.repository, transport: transport,
                clock: { family.clock.now }, automaticSync: automatic)
            try store.setCompletion(choreID: id, memberID: family.hanna.id, date: store.today, state: .done)
            server.failUploadAfter = 0
            server.uploadFailure = CKError(.quotaExceeded, userInfo: [CKErrorRetryAfterKey: 600])
            await store.refresh()
            XCTAssertNotNil(store.syncFeedback.deferredError)
            XCTAssertEqual(store.syncFeedback.warning, CloudFailure.storageMessage)
            server.failUploadAfter = nil
            transport.account = "different"
            if automatic {
                store.cloudAccountDidChange()
                XCTAssertNil(store.syncFeedback.retryAt)
                XCTAssertNil(store.syncFeedback.warning)
                store.refreshDate()
                try await eventually { store.cloudIsReadOnly && !store.isSyncing }
            } else {
                await store.refresh()
            }
            XCTAssertTrue(store.cloudIsReadOnly)
            XCTAssertNil(store.syncFeedback.deferredError)
            XCTAssertNotEqual(store.syncFeedback.warning, CloudFailure.storageMessage)
            XCTAssertEqual(store.pendingCount, 1)
            transport.account = "owner"
            await store.refresh()
            XCTAssertEqual(store.pendingCount, 0)
            XCTAssertFalse(store.cloudIsReadOnly)
            XCTAssertEqual(store.dailyList().first?.state(for: family.hanna.id), .done)
        }
    }

    func testLateQuotaFailureCannotDelayQueuedAccountRevalidation() async throws {
        let transport = TestTransport(server: TestCloudServer(), account: "owner")
        let family = try TestFamily(transport: transport)
        try await family.store.connect()
        let store = try HouseholdStore(repository: family.repository, transport: transport, clock: { family.clock.now })
        let gate = TestSuspensionGate()
        transport.beforeFetch = {
            transport.beforeFetch = { transport.fetchError = nil; transport.beforeFetch = nil }
            await gate.wait()
        }
        transport.fetchError = CKError(.quotaExceeded, userInfo: [CKErrorRetryAfterKey: 600])
        let calls = transport.fetchCalls
        let first = Task { await store.refresh() }
        try await eventually { gate.isWaiting }
        store.cloudAccountDidChange()
        store.refreshDate()
        gate.resume()
        await first.value
        XCTAssertEqual(transport.fetchCalls, calls + 2)
        XCTAssertNil(store.syncFeedback.deferredError)
        XCTAssertNil(store.syncFeedback.retryAt)
        XCTAssertFalse(ChoreSyncStatus.isVisible(in: store))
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

    func testRetryBackoffResetsOnSuccessAndUsesTheServerFloor() throws {
        let feedback = SyncFeedback(timing: .init())
        for seconds in [3, 6, 12, 24, 48, 96, 192, 300, 300] {
            let before = ContinuousClock.now
            feedback.failed(CKError(.networkUnavailable))
            let deadline = try XCTUnwrap(feedback.retryAt)
            XCTAssertGreaterThanOrEqual(deadline, before + .seconds(seconds))
            XCTAssertLessThanOrEqual(deadline, ContinuousClock.now + .seconds(seconds))
        }
        let before = ContinuousClock.now
        feedback.failed(CKError(.serviceUnavailable, userInfo: [CKErrorRetryAfterKey: 600]))
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(feedback.retryAt), before + .seconds(600))
        feedback.reset()
        XCTAssertNil(feedback.deferredError)
        feedback.failed(CKError(.zoneBusy))
        XCTAssertLessThanOrEqual(try XCTUnwrap(feedback.retryAt), ContinuousClock.now + .seconds(3))
    }

    func testSlowStartupReconciliationAndAnEditShareOneAutomaticUpload() async throws {
        let transport = TestTransport(server: TestCloudServer(), account: "owner")
        let family = try TestFamily(transport: transport)
        let id = try family.chore()
        try await family.store.connect()
        let store = try HouseholdStore(repository: family.repository, transport: transport, clock: { family.clock.now },
            syncTiming: .init(indicator: .milliseconds(40), waiting: .milliseconds(100), delayed: .milliseconds(400)))
        let gate = TestSuspensionGate()
        transport.beforeFetch = { transport.beforeFetch = nil; await gate.wait() }
        let count = transport.uploadedIDs.count
        store.refreshDate()
        let startup = Task { try await store.reconcileAccountMembershipLockAutomatically() }
        try await eventually { gate.isWaiting }
        try store.setCompletion(choreID: id, memberID: family.hanna.id, date: store.today, state: .done)
        XCTAssertEqual(store.syncFeedback.location, store.session.location)
        try await eventually { store.syncFeedback.stage == .delayed }
        XCTAssertTrue(gate.isWaiting)
        XCTAssertTrue(ChoreSyncStatus.isVisible(in: store))
        XCTAssertTrue(store.syncFeedback.canRetry)
        XCTAssertEqual(store.syncFeedback.message(hasChanges: true), "Unable to sync. Changes saved on this device.")
        XCTAssertEqual(store.pendingCount, 1)
        XCTAssertEqual(transport.uploadedIDs.count, count)
        gate.resume()
        try await startup.value
        try await eventually { store.pendingCount == 0 && !store.isSyncing }
        XCTAssertEqual(transport.uploadedIDs.count, count + 1)
        XCTAssertFalse(ChoreSyncStatus.isVisible(in: store))
        XCTAssertNil(store.errorMessage)
    }
}
