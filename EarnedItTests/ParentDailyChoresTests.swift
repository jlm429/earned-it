import XCTest
@testable import EarnedIt

@MainActor
extension HouseholdStore {
    var outstandingPreview: [OutstandingChore] {
        Array(outstandingQuery?.result().preview ?? [])
    }
}

@MainActor
final class ParentDailyChoresTests: XCTestCase {
    func testMergedLegacyAssignmentsStayIndependentlyCompletable() throws {
        let family = try TestFamily()
        let id = try family.store.saveChore(weekday: .monday, title: "Bins", mode: .particular,
            memberIDs: [family.hanna.id], schedulingMode: .asNeeded)
        let revision = try XCTUnwrap(family.store.assignment(for: id)?.revision)
        let last = try XCTUnwrap(family.store.snapshot.orderedFacts.last)
        let days = [family.store.day, family.store.tomorrow]
        let facts = days.enumerated().map { index, day in
            HouseholdFact(id: UUID(), householdID: last.householdID, sequence: last.sequence + Int64(index + 1),
                authorDeviceID: UUID(), authorMemberID: family.parent.id,
                body: .occurrence(ChoreOccurrenceDisposition(choreID: id, revisionID: revision.id, day: day,
                    state: .available, alternatingSkipBehavior: nil, recordedByMemberID: family.parent.id)))
        }
        try family.repository.commit(facts: facts, uploaded: true)
        family.move(to: "2026-09-08T16:00:00Z")
        let store = try HouseholdStore(repository: family.repository, clock: { family.clock.now }, automaticSync: false)
        func groups() -> AsNeededGroups {
            store.asNeededGroups(projection: ChoreProjection(snapshot: store.snapshot, today: store.day))
        }
        let open = groups().open
        XCTAssertEqual(open.map(\.id), facts.map(\.id))
        XCTAssertEqual(open.map(\.day), days)
        XCTAssertTrue(groups().available.isEmpty)
        XCTAssertEqual(store.familyChores.map(\.id), [id])
        XCTAssertThrowsError(try store.withdrawAsNeededOccurrence(choreID: id, occurrenceID: facts[0].id))
        try store.completeOutstanding(XCTUnwrap(open.last?.openContributions.first))
        XCTAssertEqual(groups().open.map(\.id), [facts[0].id])
        XCTAssertTrue(groups().available.isEmpty)
        try store.completeOutstanding(XCTUnwrap(open.first?.openContributions.first))
        XCTAssertTrue(groups().open.isEmpty)
        XCTAssertEqual(groups().available.map(\.id), [id])
    }

    func testExcusedRemainingChildCanFinishOpenAssignmentWithoutOutstandingCredit() throws {
        let family = try TestFamily()
        let store = family.store
        let id = try store.saveChore(weekday: .monday, title: "Bins", mode: .all,
                                     memberIDs: [], schedulingMode: .asNeeded)
        try store.activateAsNeededChore(choreID: id)
        try store.setCompletion(choreID: id, memberID: family.hanna.id, date: store.today, state: .done)
        let stale = try XCTUnwrap(store.outstandingPreview.first)
        try store.setExcused(memberID: family.alek.id, date: store.today, excused: true)
        XCTAssertTrue(store.outstandingPreview.isEmpty)
        XCTAssertThrowsError(try store.completeOutstanding(stale))
        let groups = store.asNeededGroups(projection: ChoreProjection(snapshot: store.snapshot, today: store.day))
        let row = try XCTUnwrap(groups.open.first)
        XCTAssertEqual(row.openContributions.map(\.member.id), [family.alek.id])
        let item = try XCTUnwrap(row.openContributions.first)
        XCTAssertEqual(item.status, "Excused")
        try store.completeOutstanding(item)
        XCTAssertNil(store.assignment(for: id)?.open)
        XCTAssertNil(store.dailyList().first?.creditState(for: family.alek.id))
        XCTAssertThrowsError(try store.completeOutstanding(item))
    }

    func testArchivedOnlyAssigneeLeavesChoreEditableOutsideAvailable() throws {
        let family = try TestFamily()
        let store = family.store
        let id = try store.saveChore(weekday: .monday, title: "Bins", mode: .particular,
            memberIDs: [family.hanna.id], schedulingMode: .asNeeded)
        try store.archiveMember(family.hanna.id)
        family.move(to: "2026-09-08T16:00:00Z")
        let groups = store.asNeededGroups(projection: ChoreProjection(snapshot: store.snapshot, today: store.day))
        XCTAssertTrue(groups.available.isEmpty)
        XCTAssertTrue(store.familyChores.isEmpty)
        XCTAssertEqual(groups.unavailable.map(\.choreID), [id])
        XCTAssertEqual(store.managementRevision(for: id)?.id, groups.unavailable.first?.id)
        _ = try store.saveChore(choreID: id, weekday: .monday, title: "Bins", mode: .particular,
            memberIDs: [family.alek.id], schedulingMode: .asNeeded)
        family.move(to: "2026-09-09T16:00:00Z")
        XCTAssertEqual(store.familyChores.first?.members.map(\.id), [family.alek.id])
    }

    func testDeletedAlternatingChoreShares104MondaysWithSurvivingChore() async throws {
        let family = try TestFamily()
        let store = family.store
        let deleted = try store.saveChore(weekday: .monday, title: "Bins", mode: .alternating,
            memberIDs: [family.hanna.id, family.alek.id], firstAlternatingMemberID: family.hanna.id)
        let surviving = try family.chore(.particular, ids: [family.alek.id])
        let start = store.day
        let mondays = (0..<104).map { start.adding(days: $0 * 7, calendar: store.calendar) }
        family.clock.now = start.adding(days: 103 * 7 + 1, calendar: store.calendar).date(in: store.calendar)
        store.refreshDate()
        try store.deleteChore(deleted)

        let query = try XCTUnwrap(store.outstandingQuery)
        let items = await query.load().items
        XCTAssertEqual(items.map(\.chore.day), mondays)
        XCTAssertTrue(items.allSatisfy { $0.chore.choreID == surviving && $0.member.id == family.alek.id })
        let projection = ChoreProjection(snapshot: store.snapshot, today: store.day)
        let scoped = ChoreRules.dailyList(day: start, projection: projection, restrictedTo: [surviving])
        XCTAssertEqual(scoped.map(\.choreID), [surviving])
        let history = try XCTUnwrap(store.choreDays(ending: start).first)
        let locked = try XCTUnwrap(history.chores.first { $0.choreID == deleted })
        XCTAssertTrue(locked.deletionLocked)
        XCTAssertEqual(locked.turnOwnerID, family.hanna.id)
        try store.completeOutstanding(XCTUnwrap(items.first))
        XCTAssertEqual(store.outstandingPreview.map(\.chore.day), Array(mondays.dropFirst().prefix(3)))
    }

    func testFullHistoryKeepsAlternatingOwnersAcross104WeeksAndRefreshes() async throws {
        let family = try TestFamily()
        let store = family.store
        let id = try store.saveChore(weekday: .monday, title: "Bins", mode: .alternating,
            memberIDs: [family.hanna.id, family.alek.id], firstAlternatingMemberID: family.hanna.id)
        let start = store.day
        try store.markOccurrenceNotNeeded(choreID: id, date: store.today, alternatingSkipBehavior: .keepTurn)
        family.clock.now = start.adding(days: 103 * 7, calendar: store.calendar).date(in: store.calendar)
        store.refreshDate()
        let query = try XCTUnwrap(store.outstandingQuery)
        let items = await query.load().items
        XCTAssertEqual(items.map(\.chore.day), (1...103).map { start.adding(days: $0 * 7, calendar: store.calendar) })
        XCTAssertEqual(items.map(\.member.id), (1...103).map { $0.isMultiple(of: 2) ? family.alek.id : family.hanna.id })
        try store.completeOutstanding(XCTUnwrap(items.first))
        try store.completeOutstanding(XCTUnwrap(items.last))
        XCTAssertEqual(store.outstandingQuery?.result().items.map(\.id), items.dropFirst().dropLast().map(\.id))
    }

    func testQuickListRanksDistinctAssignmentsAcrossThirtyHouseholdDates() throws {
        let family = try TestFamily()
        let store = family.store
        func add(_ title: String) throws -> UUID {
            try store.saveChore(weekday: .monday, title: title, mode: .particular,
                                memberIDs: [family.hanna.id], schedulingMode: .asNeeded)
        }
        func assignAndComplete(_ id: UUID) throws {
            try store.activateAsNeededChore(choreID: id)
            try store.setCompletion(choreID: id, memberID: family.hanna.id, date: store.today, state: .done)
        }
        let oldest = try add("Zippers")
        let recent = try add("Laundry")
        let today = try add("Plants")
        let ties = try [add("Bins"), add("Bins")].sorted { $0.uuidString < $1.uuidString }
        XCTAssertEqual(store.familyChores.map(\.id), ties + [recent, today, oldest])
        try assignAndComplete(oldest)
        try assignAndComplete(oldest)
        family.move(to: "2026-09-08T04:01:00Z")
        try assignAndComplete(recent)
        // Still October 7 in New York. September 8 is included, September 7 has aged out.
        family.move(to: "2026-10-08T03:59:00Z")
        try assignAndComplete(today)
        try store.activateAsNeededChore(choreID: today)
        XCTAssertEqual(store.familyChores.prefix(3).map(\.id), [today, recent, ties[0]])
        XCTAssertEqual(store.familyChores.last?.id, oldest)
        family.move(to: "2026-10-08T04:01:00Z")
        XCTAssertEqual(store.familyChores.map(\.id), [today] + ties + [recent, oldest])
    }

    func testQuickListCountsAnAssignmentOnceAfterWithdrawalAndIgnoresSkips() throws {
        let family = try TestFamily()
        let store = family.store
        let bins = try store.saveChore(weekday: .monday, title: "Bins", mode: .all,
                                       memberIDs: [], schedulingMode: .asNeeded)
        let yard = try store.saveChore(weekday: .monday, title: "Yard", mode: .alternating,
            memberIDs: [family.hanna.id, family.alek.id], schedulingMode: .asNeeded,
            firstAlternatingMemberID: family.hanna.id)
        try store.skipNextAlternatingChild(choreID: yard)
        XCTAssertEqual(store.familyChores.map(\.id), [bins, yard])
        try store.activateAsNeededChore(choreID: yard)
        let open = try XCTUnwrap(store.assignment(for: yard)?.open)
        try store.withdrawAsNeededOccurrence(choreID: yard, occurrenceID: open.id)
        XCTAssertEqual(store.familyChores.map(\.id), [yard, bins])
        XCTAssertEqual(store.familyChores.first?.members.map(\.id), [family.alek.id])
        try store.activateAsNeededChore(choreID: bins)
        XCTAssertEqual(store.familyChores.map(\.id), [bins, yard])
    }

    func testQuickListCountsAcceptedOpenOnceDespiteStalePeerAndPartialCompletion() throws {
        let family = try TestFamily()
        let store = family.store
        let bins = try store.saveChore(weekday: .monday, title: "Bins", mode: .all,
                                       memberIDs: [], schedulingMode: .asNeeded)
        let yard = try store.saveChore(weekday: .monday, title: "Yard", mode: .all,
                                       memberIDs: [], schedulingMode: .asNeeded)
        try store.activateAsNeededChore(choreID: bins)
        try store.activateAsNeededChore(choreID: yard)
        let fact = try XCTUnwrap(store.snapshot.orderedFacts.last)
        guard case .asNeededOccurrence(let open) = fact.body else { return XCTFail("Missing assignment") }
        let peer = HouseholdFact(id: UUID(), householdID: fact.householdID, sequence: fact.sequence + 1,
            authorDeviceID: UUID(), authorMemberID: family.parent.id, body: .asNeededOccurrence(AsNeededOccurrence(
                id: UUID(), choreID: yard, revisionID: open.revisionID, day: open.day,
                eligibleMemberIDs: open.eligibleMemberIDs, requiredMemberIDs: open.requiredMemberIDs,
                assignedMemberID: nil, expectedControlHeadID: nil, recordedByMemberID: family.parent.id)))
        try family.repository.commit(facts: [peer], uploaded: true)
        let merged = try HouseholdStore(repository: family.repository, clock: { family.clock.now }, automaticSync: false)
        try merged.setCompletion(choreID: yard, memberID: family.hanna.id, date: merged.today, state: .done)
        XCTAssertEqual(merged.familyChores.map(\.id), [bins, yard])
        var accepted = merged.snapshot.asNeededProjection(choreID: yard, through: merged.day)
        XCTAssertEqual(accepted.openOccurrence?.id, open.id)
        accepted.occurrences.append(try XCTUnwrap(accepted.openOccurrence))
        XCTAssertEqual(accepted.assignmentCount(from: merged.day, through: merged.day), 1)
        try merged.setCompletion(choreID: yard, memberID: family.alek.id, date: merged.today, state: .done)
        let groups = merged.asNeededGroups(projection: ChoreProjection(snapshot: merged.snapshot, today: merged.day))
        XCTAssertEqual(groups.open.map(\.choreID), [bins])
        XCTAssertEqual(groups.available.map(\.id), [yard])
        XCTAssertEqual(merged.familyChores.map(\.id), [bins, yard])
    }

    func testOutstandingAcrossWeeksRefillsAfterCompletionAndExcludesStaleRows() async throws {
        let family = try TestFamily()
        let store = family.store
        _ = try family.chore(.particular, ids: [family.hanna.id])
        family.move(to: "2026-10-05T16:00:00Z")
        let query = try XCTUnwrap(store.outstandingQuery)
        let items = await query.load().items
        XCTAssertEqual(items.map(\.chore.day.rawValue),
                       ["2026-09-07", "2026-09-14", "2026-09-21", "2026-09-28", "2026-10-05"])
        XCTAssertEqual(items.map(\.status), ["Overdue", "Overdue", "Overdue", "Overdue", "Outstanding"])
        let first = try XCTUnwrap(items.first)
        try store.completeOutstanding(first)
        XCTAssertThrowsError(try store.completeOutstanding(first))
        XCTAssertEqual(store.outstandingPreview.map(\.id), items.dropFirst().prefix(3).map(\.id))
        XCTAssertEqual(store.outstandingQuery?.result().items.count, 4)
    }

    func testOlderLosingOpenDoesNotReappearInHistoryOrAllowance() throws {
        let family = try TestFamily()
        let store = family.store
        let id = try store.saveChore(weekday: .monday, title: "Bins", mode: .alternating,
            memberIDs: [family.hanna.id, family.alek.id], schedulingMode: .asNeeded,
            firstAlternatingMemberID: family.hanna.id)
        let monday = store.today
        try store.activateAsNeededChore(choreID: id)
        let local = try XCTUnwrap(store.snapshot.orderedFacts.last)
        guard case let .asNeededOccurrence(open) = local.body else { return XCTFail("Missing open") }
        try store.completeOutstanding(XCTUnwrap(store.outstandingPreview.first))
        let completion = try XCTUnwrap(store.snapshot.orderedFacts.last)
        family.move(to: "2026-09-15T03:30:00Z")
        // A concurrent device opened the next Monday before the offline open arrived.
        let peer = HouseholdFact(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
            householdID: local.householdID, sequence: local.sequence, authorDeviceID: UUID(),
            authorMemberID: family.parent.id, body: .asNeededOccurrence(AsNeededOccurrence(
                id: UUID(), choreID: id, revisionID: open.revisionID, day: store.day,
                eligibleMemberIDs: open.eligibleMemberIDs, requiredMemberIDs: open.requiredMemberIDs,
                assignedMemberID: open.assignedMemberID, expectedControlHeadID: nil,
                recordedByMemberID: family.parent.id)))
        try family.repository.commit(facts: [peer], uploaded: true)
        let reopened = try HouseholdStore(repository: family.repository,
            clock: { family.clock.now }, automaticSync: false)
        XCTAssertEqual(reopened.dailyList().count, 1)
        XCTAssertTrue(reopened.dailyList(on: monday).isEmpty)
        let activity = FamilyActivityRules.activity(snapshot: reopened.snapshot, today: reopened.day)
        XCTAssertTrue(activity.contains { $0.id == peer.id })
        XCTAssertFalse(activity.contains { $0.id == local.id || $0.id == completion.id })
        XCTAssertTrue(reopened.allowanceWeek(for: family.hanna.id, containing: monday).items.isEmpty)
    }

    func testLosingMondayOpenCannotMoveInterveningScheduledTuesday() throws {
        let family = try TestFamily()
        let store = family.store
        let children = [family.hanna.id, family.alek.id]
        let id = try store.saveChore(weekday: .monday, title: "Bins", mode: .alternating,
            memberIDs: children, schedulingMode: .asNeeded)
        let monday = store.today
        try store.activateAsNeededChore(choreID: id)
        let local = try XCTUnwrap(store.snapshot.orderedFacts.last)
        guard case .asNeededOccurrence(let open) = local.body else { return XCTFail("Missing open") }
        try store.completeOutstanding(XCTUnwrap(store.outstandingPreview.first))
        _ = try store.saveChore(choreID: id, weekday: .tuesday, title: "Bins", mode: .alternating,
                                memberIDs: children)
        family.move(to: "2026-09-08T16:00:00Z")
        let tuesday = store.today
        _ = try store.saveChore(choreID: id, weekday: .wednesday, title: "Bins", mode: .alternating,
                                memberIDs: children, schedulingMode: .asNeeded)
        family.move(to: "2026-09-09T16:00:00Z")
        let revision = try XCTUnwrap(store.snapshot.configuration(choreID: id, on: store.day))
        let peer = HouseholdFact(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
            householdID: local.householdID, sequence: local.sequence, authorDeviceID: UUID(),
            authorMemberID: family.parent.id, body: .asNeededOccurrence(AsNeededOccurrence(
                id: UUID(), choreID: id, revisionID: revision.id, day: store.day,
                eligibleMemberIDs: open.eligibleMemberIDs, requiredMemberIDs: [family.alek.id],
                assignedMemberID: family.alek.id, expectedControlHeadID: nil,
                recordedByMemberID: family.parent.id)))
        try family.repository.commit(facts: [peer], uploaded: true)
        let merged = try HouseholdStore(repository: family.repository, clock: { family.clock.now }, automaticSync: false)
        XCTAssertTrue(merged.dailyList(on: monday).isEmpty)
        XCTAssertEqual(merged.dailyList().first?.turnOwnerID, family.alek.id)
        let row = try XCTUnwrap(merged.dailyList(on: tuesday).first)
        XCTAssertEqual(row.turnOwnerID, family.hanna.id)
        let projection = ChoreProjection(snapshot: merged.snapshot, today: merged.day)
        XCTAssertEqual(PuntRules.originalOwner(scope: PuntRules.scope(for: row), projection: projection), family.hanna.id)
        XCTAssertEqual(ChoreRules.rotationOwner(choreID: id, on: row.day, snapshot: merged.snapshot)?.id, family.hanna.id)
        XCTAssertEqual(merged.allowanceWeek(for: family.hanna.id).items.count, 1)
    }

    func testDeletionLocksEarlierScheduledAndAsNeededRowsWithoutErasingHistory() throws {
        let family = try TestFamily()
        let store = family.store
        let monday = store.today
        let scheduled = try family.chore(.particular, ids: [family.hanna.id])
        let id = try store.saveChore(weekday: .monday, title: "Bins", mode: .particular,
            memberIDs: [family.hanna.id], schedulingMode: .asNeeded)
        try store.activateAsNeededChore(choreID: id)
        family.move(to: "2026-09-08T16:00:00Z")
        let stale = store.outstandingPreview
        XCTAssertEqual(stale.count, 2)
        try store.deleteChore(scheduled)
        try store.deleteChore(id)
        let count = store.snapshot.orderedFacts.count
        XCTAssertTrue(store.outstandingPreview.isEmpty)
        let rows = store.choreDays(ending: store.day).flatMap(\.chores)
        XCTAssertEqual(rows.count, 2)
        for row in rows {
            XCTAssertEqual(row.state(for: family.hanna.id), .missed)
            XCTAssertFalse(PermissionService.canSetState(actor: family.parent, target: family.hanna.id,
                                                        chore: row, state: .done))
            XCTAssertThrowsError(try store.setCompletion(choreID: row.choreID, occurrenceID: row.occurrenceID,
                memberID: family.hanna.id, date: monday, state: .done))
        }
        for item in stale { XCTAssertThrowsError(try store.completeOutstanding(item)) }
        XCTAssertEqual(store.snapshot.orderedFacts.count, count)
    }

    func testRepeatedMissedAssignmentsKeepActivationOrderDuringCorrection() throws {
        let family = try TestFamily()
        let store = family.store
        let id = try store.saveChore(weekday: .monday, title: "Bins", mode: .particular,
            memberIDs: [family.hanna.id], schedulingMode: .asNeeded)
        let monday = store.today
        try store.activateAsNeededChore(choreID: id)
        let first = try XCTUnwrap(store.outstandingPreview.first)
        XCTAssertEqual(first.chore.displayTitle, "Bins")
        try store.completeOutstanding(first)
        try store.activateAsNeededChore(choreID: id)
        let second = try XCTUnwrap(store.assignment(for: id)?.open)
        family.move(to: "2026-09-08T16:00:00Z")
        try store.setCompletion(choreID: id, occurrenceID: first.chore.occurrenceID,
                                memberID: family.hanna.id, date: monday, state: .missed)
        let missed = store.outstandingPreview
        XCTAssertEqual(missed.map(\.chore.occurrenceID), [first.chore.occurrenceID, second.id])
        XCTAssertEqual(missed.map(\.chore.displayTitle), ["Bins · Assignment 1", "Bins · Assignment 2"])
        XCTAssertEqual(store.familyChores.first?.displayTitle, "Bins · Assignment 2")
        try store.completeOutstanding(XCTUnwrap(missed.first))
        XCTAssertEqual(store.assignment(for: id)?.open?.id, second.id)
        XCTAssertEqual(store.outstandingPreview.map(\.chore.displayTitle), ["Bins · Assignment 2"])
        XCTAssertEqual(store.dailyList(on: monday).map(\.displayTitle), missed.map(\.chore.displayTitle))
    }

    func testOpenAssignmentKeepsItsRevisionUntilCompleted() throws {
        let family = try TestFamily()
        let store = family.store
        let id = try store.saveChore(weekday: .monday, title: "Bins", mode: .particular,
            memberIDs: [family.hanna.id], schedulingMode: .asNeeded)
        try store.activateAsNeededChore(choreID: id)
        _ = try store.saveChore(choreID: id, weekday: .monday, title: "Laundry", mode: .all,
                                memberIDs: [], schedulingMode: .asNeeded)
        family.move(to: "2026-09-08T16:00:00Z")
        let assigned = try XCTUnwrap(store.familyChores.first)
        XCTAssertEqual(assigned.revision.title, "Bins")
        XCTAssertEqual(assigned.revision.mode, .particular)
        try store.completeOutstanding(XCTUnwrap(store.outstandingPreview.first))
        XCTAssertEqual(store.familyChores.first?.revision.title, "Laundry")
        XCTAssertEqual(store.familyChores.first?.revision.mode, .all)
    }

    func testDuplicateSharedCompletionPreservesNextAssignmentInEitherFactOrder() throws {
        let family = try TestFamily()
        let store = family.store
        let id = try store.saveChore(weekday: .monday, title: "Bins", mode: .alternating,
            memberIDs: [family.hanna.id, family.alek.id], schedulingMode: .asNeeded,
            firstAlternatingMemberID: family.hanna.id)
        try store.activateAsNeededChore(choreID: id)
        try store.completeOutstanding(XCTUnwrap(store.outstandingPreview.first))
        let done = try XCTUnwrap(store.snapshot.orderedFacts.last)
        try store.activateAsNeededChore(choreID: id)
        for uuid in ["00000000-0000-0000-0000-000000000001", "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF"] {
            let peer = HouseholdFact(id: try XCTUnwrap(UUID(uuidString: uuid)), householdID: done.householdID,
                sequence: done.sequence, authorDeviceID: UUID(), authorMemberID: family.parent.id, body: done.body)
            let merged = HouseholdSnapshot(facts: store.snapshot.orderedFacts + [peer])
            let projection = merged.asNeededProjection(choreID: id, through: store.day)
            XCTAssertEqual(projection.occurrences.count, 2)
            XCTAssertEqual(projection.openOccurrence?.assignedMemberID, family.alek.id)
            XCTAssertTrue(merged.assignmentReviews(through: store.day).isEmpty)
            let events = FamilyActivityRules.activity(snapshot: merged, today: store.day)
            XCTAssertEqual(events.filter { $0.id == peer.id || $0.id == done.id }.count, 1)
        }
    }

    func testAnyOneContributionsPreserveEitherNextAssignmentAndHistoricalCorrection() throws {
        for legacy in [false, true] {
            let family = try TestFamily()
            let id = try family.store.saveChore(weekday: .monday, title: "Bins", mode: .anyOne,
                memberIDs: [family.hanna.id, family.alek.id], schedulingMode: .asNeeded)
            let revision = try XCTUnwrap(family.store.assignment(for: id)?.revision)
            if legacy {
                let previous = try XCTUnwrap(family.store.snapshot.orderedFacts.last)
                let fact = HouseholdFact(id: UUID(), householdID: previous.householdID,
                    sequence: previous.sequence + 1, authorDeviceID: previous.authorDeviceID,
                    authorMemberID: family.parent.id, body: .occurrence(ChoreOccurrenceDisposition(
                        choreID: id, revisionID: revision.id, day: family.store.day, state: .available,
                        alternatingSkipBehavior: nil, recordedByMemberID: family.parent.id)))
                try family.repository.commit(facts: [fact], uploaded: true)
            } else {
                try family.store.activateAsNeededChore(choreID: id)
            }
            let store = try HouseholdStore(repository: family.repository, clock: { family.clock.now }, automaticSync: false)
            let original = try XCTUnwrap(store.assignment(for: id)?.open)
            try store.setCompletion(choreID: id, occurrenceID: original.id, memberID: family.hanna.id,
                                    date: store.today, state: .done)
            let done = try XCTUnwrap(store.snapshot.orderedFacts.last)
            try store.activateAsNeededChore(choreID: id)
            let next = try XCTUnwrap(store.assignment(for: id)?.open)
            let beforeCorrection = store.snapshot.orderedFacts
            try store.setCompletion(choreID: id, occurrenceID: original.id, memberID: family.hanna.id,
                                    date: store.today, state: .missed)
            let other = AsNeededOccurrenceCompletion(occurrenceID: original.id, choreID: id,
                revisionID: revision.id, memberID: family.alek.id, day: store.day, state: .done,
                eligibleMemberIDs: original.eligibleMemberIDs, mode: .anyOne, recordedByMemberID: family.parent.id)
            for uuid in ["00000000-0000-0000-0000-000000000001", "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF"] {
                let peer = HouseholdFact(id: try XCTUnwrap(UUID(uuidString: uuid)), householdID: done.householdID,
                    sequence: done.sequence, authorDeviceID: UUID(), authorMemberID: family.parent.id,
                    body: legacy ? .completion(other.datedCompletion) : .asNeededOccurrenceCompletion(other))
                for corrected in [false, true] {
                    let facts = corrected ? store.snapshot.orderedFacts : beforeCorrection
                    let merged = HouseholdSnapshot(facts: facts + [peer])
                    let accepted = merged.asNeededProjection(choreID: id, through: store.day)
                    XCTAssertEqual(accepted.openOccurrence?.id, next.id)
                    let first = try XCTUnwrap(accepted.occurrences.first)
                    XCTAssertEqual(first.status, .completed)
                    XCTAssertEqual(first.contributions[family.hanna.id]?.state, corrected ? .missed : .done)
                    XCTAssertEqual(first.contributions[family.alek.id]?.state, .done)
                    XCTAssertTrue(merged.assignmentReviews(through: store.day).isEmpty)
                }
            }
        }
    }

    func testAnyOneReopensOnlyAfterTheLastContributionIsUndone() throws {
        let family = try TestFamily()
        let store = family.store
        let id = try store.saveChore(weekday: .monday, title: "Bins", mode: .anyOne,
            memberIDs: [family.hanna.id, family.alek.id], schedulingMode: .asNeeded)
        try store.activateAsNeededChore(choreID: id)
        let original = try XCTUnwrap(store.assignment(for: id)?.open)
        func mark(_ child: FamilyMember, _ state: DailyStateKind) throws {
            try store.setCompletion(choreID: id, occurrenceID: original.id, memberID: child.id,
                                    date: store.today, state: state)
        }
        try mark(family.hanna, .done)
        try mark(family.alek, .done)
        try mark(family.hanna, .unmarked)
        XCTAssertNil(store.assignment(for: id)?.open)
        XCTAssertEqual(store.dailyList().first?.completedMembers.map(\.id), [family.alek.id])
        try mark(family.alek, .unmarked)
        XCTAssertEqual(store.assignment(for: id)?.open?.id, original.id)
        try mark(family.hanna, .done)
        try store.activateAsNeededChore(choreID: id)
        XCTAssertEqual(store.dailyList().count, 2)
    }

    func testOppositeCompletionOrdersPreserveTheNextAllChildAssignment() throws {
        let family = try TestFamily()
        let store = family.store
        let id = try store.saveChore(weekday: .monday, title: "Bins", mode: .all,
                                     memberIDs: [], schedulingMode: .asNeeded)
        try store.activateAsNeededChore(choreID: id)
        try store.setCompletion(choreID: id, memberID: family.alek.id, date: store.today, state: .done)
        let first = try XCTUnwrap(store.snapshot.orderedFacts.last)
        try store.setCompletion(choreID: id, memberID: family.hanna.id, date: store.today, state: .done)
        let last = try XCTUnwrap(store.snapshot.orderedFacts.last)
        try store.activateAsNeededChore(choreID: id)
        let next = try XCTUnwrap(store.familyChores.first?.open)
        let device = UUID()
        let peer = [
            HouseholdFact(id: try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000001")),
                householdID: first.householdID, sequence: first.sequence, authorDeviceID: device,
                authorMemberID: family.parent.id, body: last.body),
            HouseholdFact(id: try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000002")),
                householdID: first.householdID, sequence: last.sequence, authorDeviceID: device,
                authorMemberID: family.parent.id, body: first.body)
        ]
        let merged = HouseholdSnapshot(facts: store.snapshot.orderedFacts + peer)
        let accepted = merged.asNeededProjection(choreID: id, through: store.day)
        XCTAssertEqual(accepted.openOccurrence?.id, next.id)
        XCTAssertEqual(accepted.occurrences.filter { $0.status == .completed }.count, 1)
        XCTAssertEqual(accepted.occurrences.first?.contributions.count, 2)
        XCTAssertTrue(merged.assignmentReviews(through: store.day).isEmpty)
    }

    func testManagementRetainsOpenWorkAndSeparatesUpcomingAssignments() throws {
        let family = try TestFamily()
        let store = family.store
        let id = try store.saveChore(weekday: .monday, title: "Bins", mode: .particular,
            memberIDs: [family.hanna.id], schedulingMode: .asNeeded)
        try store.activateAsNeededChore(choreID: id)
        let open = try XCTUnwrap(store.familyChores.first?.open)
        try store.setExcused(memberID: family.hanna.id, date: store.today, excused: true)
        _ = try store.saveChore(choreID: id, weekday: .tuesday, title: "Laundry", mode: .all, memberIDs: [])
        let scheduled = try family.chore()
        _ = try store.saveChore(choreID: scheduled, weekday: .monday, title: "Plants", mode: .all,
                                memberIDs: [], schedulingMode: .asNeeded)
        func titles() -> [String] {
            store.managedAsNeededChores(projection: ChoreProjection(snapshot: store.snapshot, today: store.day))
                .map(\.title)
        }
        XCTAssertEqual(titles(), ["Bins", "Plants"])
        let groups = store.asNeededGroups(projection: ChoreProjection(snapshot: store.snapshot, today: store.day))
        XCTAssertEqual(groups.open.map(\.choreID), [id])
        XCTAssertTrue(groups.available.isEmpty)
        XCTAssertEqual(groups.upcoming.map(\.choreID), [scheduled])
        XCTAssertEqual(store.managementRevision(for: id)?.title, "Laundry")
        XCTAssertEqual(store.managementRevision(for: scheduled)?.title, "Plants")
        XCTAssertNil(store.assignment(for: scheduled))
        family.move(to: "2026-09-08T16:00:00Z")
        XCTAssertEqual(titles(), ["Bins", "Plants"])
        XCTAssertEqual(store.assignment(for: id)?.open?.id, open.id)
        XCTAssertEqual(store.managementRevision(for: id)?.title, "Laundry")
        let history = try XCTUnwrap(store.choreDays(ending: open.day).first)
        XCTAssertFalse(history.outstanding.contains { $0.chore.occurrenceID == open.id })
        XCTAssertTrue(history.chores.contains { $0.occurrenceID == open.id })
        try store.withdrawAsNeededOccurrence(choreID: id, occurrenceID: open.id)
        XCTAssertEqual(titles(), ["Plants"])
    }

    func testPriorWeekOwnerAndAllowanceUseTheHouseholdDayAndStayIndependent() throws {
        let family = try TestFamily()
        let store = family.store
        try store.saveAllowance(memberID: family.hanna.id, text: "10", currencyCode: "USD",
                                locale: Locale(identifier: "en_US"))
        let id = try store.saveChore(weekday: .monday, title: "Table", mode: .alternating,
            memberIDs: [family.hanna.id, family.alek.id], firstAlternatingMemberID: family.hanna.id)
        let monday = store.today
        family.move(to: "2026-09-15T03:30:00Z")
        let preview = store.outstandingPreview
        XCTAssertEqual(preview.map(\.chore.day.rawValue), ["2026-09-07", "2026-09-14"])
        let current = try XCTUnwrap(preview.last)
        XCTAssertEqual(current.chore.day.rawValue, "2026-09-14")
        XCTAssertEqual(current.member.id, family.alek.id)
        XCTAssertFalse(current.missed)
        let prior = try XCTUnwrap(store.choreDays(ending: store.day.adding(days: -7, calendar: store.calendar))
            .first?.outstanding.first)
        XCTAssertEqual(prior.chore.choreID, id)
        XCTAssertEqual(prior.member.id, family.hanna.id)
        XCTAssertTrue(prior.missed)
        XCTAssertNotEqual(prior.id, current.id)
        XCTAssertFalse(store.allowanceWeek(for: family.hanna.id, containing: monday).earned)
        try store.completeOutstanding(prior)
        let week = store.allowanceWeek(for: family.hanna.id, containing: monday)
        XCTAssertTrue(week.earned)
        XCTAssertEqual(week.accountedCount, 1)
        XCTAssertEqual(week.amount?.minorUnits, 1000)
        XCTAssertEqual(store.outstandingPreview.first?.id, current.id)
        let count = store.snapshot.orderedFacts.count
        XCTAssertThrowsError(try store.completeOutstanding(prior))
        try store.setCompletion(choreID: id, memberID: family.hanna.id, date: monday, state: .done)
        XCTAssertEqual(store.snapshot.orderedFacts.count, count)
        family.move(to: "2026-09-21T16:00:00Z")
        XCTAssertEqual(store.dailyList().first?.turnOwnerID, family.hanna.id)
    }

    func testLateAsNeededCompletionPreservesSettledScheduledOwnerAndCredit() throws {
        for scheduledFirst in [true, false] {
            let family = try TestFamily()
            let store = family.store
            let children = [family.hanna.id, family.alek.id]
            let id = try store.saveChore(weekday: .monday, title: "Bins", mode: .alternating,
                memberIDs: children, schedulingMode: .asNeeded, firstAlternatingMemberID: family.hanna.id)
            try store.activateAsNeededChore(choreID: id)
            let monday = store.day
            _ = try store.saveChore(choreID: id, weekday: .tuesday, title: "Bins", mode: .alternating,
                                    memberIDs: children, schedulingMode: .scheduled)
            family.move(to: "2026-09-08T16:00:00Z")
            let missed = try XCTUnwrap(store.outstandingPreview.first { $0.chore.day == monday })
            let scheduled = try XCTUnwrap(store.outstandingPreview.first { $0.chore.day == store.day })
            XCTAssertEqual(scheduled.member.id, family.hanna.id)
            if scheduledFirst { try store.completeOutstanding(scheduled) }
            try store.completeOutstanding(missed)
            let owner = scheduledFirst ? family.hanna.id : family.alek.id
            XCTAssertEqual(store.dailyList().first?.turnOwnerID, owner)
            if !scheduledFirst {
                try store.completeOutstanding(XCTUnwrap(store.outstandingPreview.first))
            }
            let reopened = try HouseholdStore(repository: family.repository, clock: { family.clock.now },
                                               automaticSync: false)
            let tuesday = try XCTUnwrap(reopened.dailyList().first)
            XCTAssertEqual(tuesday.turnOwnerID, owner)
            XCTAssertEqual(tuesday.state(for: owner), .done)
            XCTAssertTrue(tuesday.historicalContributions.isEmpty)
            XCTAssertTrue(reopened.outstandingPreview.isEmpty)
            XCTAssertEqual(reopened.allowanceWeek(for: family.hanna.id).accountedCount, scheduledFirst ? 2 : 1)
            XCTAssertEqual(reopened.allowanceWeek(for: family.alek.id).accountedCount, scheduledFirst ? 0 : 1)
            let next = reopened.day.adding(days: 7, calendar: reopened.calendar).date(in: reopened.calendar)
            XCTAssertEqual(reopened.dailyList(on: next).first?.turnOwnerID,
                           scheduledFirst ? family.alek.id : family.hanna.id)
        }
    }

    func testLateCreditPreservesAcceptedSwapWithoutRevivingReleasedRepayment() throws {
        for released in [false, true] {
            let family = try TestFamily()
            let store = family.store
            let children = [family.hanna.id, family.alek.id]
            let id = try store.saveChore(weekday: .monday, title: "Bins", mode: .alternating,
                memberIDs: children, schedulingMode: .asNeeded)
            try store.activateAsNeededChore(choreID: id)
            let monday = try XCTUnwrap(store.outstandingPreview.first)
            _ = try store.saveChore(choreID: id, weekday: .tuesday, title: "Bins", mode: .alternating,
                                    memberIDs: children)
            family.move(to: "2026-09-08T16:00:00Z")
            let source = store.day
            try store.selectProfile(family.hanna.id)
            try store.requestSwap(choreID: id, recipientID: family.alek.id)
            let request = try XCTUnwrap(store.swaps.first)
            try store.selectProfile(family.alek.id)
            try store.decideSwap(requestFactID: request.id, kind: .accepted)
            try store.selectProfile(family.parent.id)
            XCTAssertEqual(store.swaps.first?.status, .accepted)
            if released {
                try store.markOccurrenceNotNeeded(choreID: id, date: store.today, alternatingSkipBehavior: .advanceRotation)
                try store.restoreScheduledRequirement(choreID: id, date: store.today)
                XCTAssertEqual(store.swaps.first?.status, .released)
            }
            try store.completeOutstanding(monday)
            let repayment = request.request.repaymentDay
            XCTAssertEqual(store.swaps.first?.status, released ? .released : .accepted)
            XCTAssertEqual(ChoreRules.rotationOwner(choreID: id, on: source, snapshot: store.snapshot)?.id,
                           family.hanna.id)
            XCTAssertEqual(store.dailyList().first?.turnOwnerID, family.alek.id)
            XCTAssertEqual(ChoreRules.rotationOwner(choreID: id, on: repayment, snapshot: store.snapshot)?.id,
                           family.alek.id)
            XCTAssertEqual(store.dailyList(on: repayment.date(in: store.calendar)).first?.turnOwnerID,
                           released ? family.alek.id : family.hanna.id)
            XCTAssertEqual(store.allowanceWeek(for: family.hanna.id).accountedCount, 1)
        }
    }

    func testLateCreditRespectsScheduledSkipUntilRestoration() throws {
        for behavior in AlternatingSkipBehavior.allCases {
            for restored in [false, true] {
                let family = try TestFamily()
                let store = family.store
                let children = [family.hanna.id, family.alek.id]
                let id = try store.saveChore(weekday: .monday, title: "Bins", mode: .alternating,
                    memberIDs: children, schedulingMode: .asNeeded)
                try store.activateAsNeededChore(choreID: id)
                let monday = try XCTUnwrap(store.outstandingPreview.first)
                _ = try store.saveChore(choreID: id, weekday: .tuesday, title: "Bins", mode: .alternating,
                                        memberIDs: children)
                family.move(to: "2026-09-08T16:00:00Z")
                try store.markOccurrenceNotNeeded(choreID: id, date: store.today, alternatingSkipBehavior: behavior)
                if restored { try store.restoreScheduledRequirement(choreID: id, date: store.today) }
                try store.completeOutstanding(monday)
                let tuesday = try XCTUnwrap(store.dailyList().first)
                XCTAssertEqual(tuesday.isNotNeeded, !restored)
                XCTAssertEqual(tuesday.turnOwnerID, restored ? family.alek.id : family.hanna.id)
                family.move(to: "2026-09-15T16:00:00Z")
                let advances = !restored && behavior == .advanceRotation
                XCTAssertEqual(store.dailyList().first?.turnOwnerID, advances ? family.alek.id : family.hanna.id)
            }
        }
    }

    func testLateCreditPreservesActivationTurnsAndMissedWeeksBeforeSettlement() throws {
        for consumedOnActivation in [true, false] {
            let family = try TestFamily()
            let children = [family.hanna.id, family.alek.id]
            let monday = family.store.day
            let id = try family.store.saveChore(weekday: .monday, title: "Bins", mode: .alternating,
                memberIDs: children, schedulingMode: .asNeeded, firstAlternatingMemberID: family.hanna.id)
            if consumedOnActivation {
                let revision = try XCTUnwrap(family.store.assignment(for: id)?.revision)
                let previous = try XCTUnwrap(family.store.snapshot.orderedFacts.last)
                let activation = HouseholdFact(id: UUID(), householdID: previous.householdID,
                    sequence: previous.sequence + 1, authorDeviceID: previous.authorDeviceID,
                    authorMemberID: family.parent.id, body: .occurrence(ChoreOccurrenceDisposition(
                        choreID: id, revisionID: revision.id, day: monday, state: .available,
                        alternatingSkipBehavior: nil, recordedByMemberID: family.parent.id)))
                try family.repository.commit(facts: [activation], uploaded: true)
            } else {
                try family.store.activateAsNeededChore(choreID: id)
            }
            let store = try HouseholdStore(repository: family.repository, clock: { family.clock.now },
                                           automaticSync: false)
            _ = try store.saveChore(choreID: id, weekday: .tuesday, title: "Bins", mode: .alternating,
                                    memberIDs: children, schedulingMode: .scheduled)
            family.clock.set("2026-09-08T16:00:00Z")
            store.refreshDate()
            let firstTuesday = store.today
            if !consumedOnActivation {
                family.clock.set("2026-09-15T16:00:00Z")
                store.refreshDate()
            }
            let scheduled = try XCTUnwrap(store.outstandingPreview.first { $0.chore.day == store.day })
            XCTAssertEqual(scheduled.member.id, family.alek.id)
            try store.completeOutstanding(scheduled)
            try store.completeOutstanding(XCTUnwrap(store.choreDays(ending: monday).first?.outstanding.first))
            let first = try XCTUnwrap(store.dailyList(on: firstTuesday).first)
            XCTAssertEqual(first.turnOwnerID, consumedOnActivation ? family.alek.id : family.hanna.id)
            if !consumedOnActivation { XCTAssertEqual(first.state(for: family.hanna.id), .missed) }
            let settled = try XCTUnwrap(store.dailyList().first)
            XCTAssertEqual(settled.turnOwnerID, family.alek.id)
            XCTAssertEqual(settled.state(for: family.alek.id), .done)
            XCTAssertEqual(store.allowanceWeek(for: family.alek.id).accountedCount, 1)
            let next = store.day.adding(days: 7, calendar: store.calendar).date(in: store.calendar)
            XCTAssertEqual(store.dailyList(on: next).first?.turnOwnerID, family.hanna.id)
        }
    }

    func testRestoringConsumedTurnPreservesConcurrentOpenOrSkip() throws {
        for skip in [false, true] {
            let family = try TestFamily()
            let store = family.store
            let id = try store.saveChore(weekday: .monday, title: "Bins", mode: .alternating,
                memberIDs: [family.hanna.id, family.alek.id], schedulingMode: .asNeeded,
                firstAlternatingMemberID: family.hanna.id)
            let monday = store.today
            try store.activateAsNeededChore(choreID: id)
            let first = try XCTUnwrap(store.assignment(for: id)?.open)
            try store.completeOutstanding(XCTUnwrap(store.outstandingPreview.first))
            let closure = try XCTUnwrap(store.assignment(for: id)?.controlHead)
            family.move(to: "2026-09-08T16:00:00Z")
            try store.setCompletion(choreID: id, occurrenceID: first.id, memberID: family.hanna.id,
                                    date: monday, state: .missed)
            let shared = store.snapshot.orderedFacts
            try store.completeOutstanding(XCTUnwrap(store.outstandingPreview.first))
            let restored = try XCTUnwrap(store.snapshot.orderedFacts.last)
            XCTAssertEqual(store.assignment(for: id)?.controlHead, closure)
            if skip { try store.skipNextAlternatingChild(choreID: id) }
            else { try store.activateAsNeededChore(choreID: id) }
            let action = try XCTUnwrap(store.snapshot.orderedFacts.last)
            for head in [closure, restored.id] {
                let body: HouseholdFactBody
                if skip {
                    body = .asNeededTurnAdvance(AsNeededTurnAdvance(choreID: id, revisionID: first.revisionID,
                        expectedMemberID: family.alek.id, day: store.day, expectedControlHeadID: head,
                        recordedByMemberID: family.parent.id))
                } else {
                    body = .asNeededOccurrence(AsNeededOccurrence(id: UUID(), choreID: id,
                        revisionID: first.revisionID, day: store.day, eligibleMemberIDs: first.eligibleMemberIDs,
                        requiredMemberIDs: [family.alek.id], assignedMemberID: family.alek.id,
                        expectedControlHeadID: head, recordedByMemberID: family.parent.id))
                }
                let peer = HouseholdFact(id: action.id, householdID: action.householdID, sequence: action.sequence,
                    authorDeviceID: UUID(), authorMemberID: family.parent.id, body: body)
                let merged = HouseholdSnapshot(facts: shared + [peer, restored])
                let accepted = merged.asNeededProjection(choreID: id, through: store.day)
                XCTAssertEqual(accepted.controlHeadID, peer.id)
                XCTAssertEqual(accepted.completedCount(on: first.day), 1)
                XCTAssertEqual(accepted.turnAdvances.count, skip ? 1 : 0)
                XCTAssertEqual(accepted.openOccurrence?.assignedMemberID, skip ? nil : family.alek.id)
            }
        }
    }

    func testAvailableAssignmentIsRevalidatedAfterSkippingATurn() async throws {
        let family = try TestFamily()
        let store = family.store
        let id = try store.saveChore(weekday: .monday, title: "Bins", mode: .alternating,
            memberIDs: [family.hanna.id, family.alek.id], schedulingMode: .asNeeded,
            firstAlternatingMemberID: family.hanna.id)
        func available() throws -> AsNeededAssignment {
            let projection = ChoreProjection(snapshot: store.snapshot, today: store.day)
            return try XCTUnwrap(store.asNeededGroups(projection: projection).available.first)
        }
        let first = try available()
        XCTAssertEqual(first.members.map(\.id), [family.hanna.id])
        try await store.skipNextAlternatingChildAfterRefreshing(expected: first)
        do {
            try await store.makeAsNeededChoreAvailable(choreID: id, expected: first)
            XCTFail("A skipped assignment should be stale")
        } catch { XCTAssertEqual(error as? HouseholdError, .unavailableDay) }
        let next = try available()
        XCTAssertEqual(next.members.map(\.id), [family.alek.id])
        try await store.makeAsNeededChoreAvailable(choreID: id, expected: next)
        XCTAssertEqual(store.dailyList().first?.turnOwnerID, family.alek.id)
    }

    func testAssignmentAndHistoricalCorrectionNeverConsumeTheNextTurnTwice() async throws {
        let family = try TestFamily()
        let store = family.store
        let id = try store.saveChore(weekday: .monday, title: "Bins", mode: .alternating,
            memberIDs: [family.hanna.id, family.alek.id], schedulingMode: .asNeeded,
            firstAlternatingMemberID: family.hanna.id)
        let first = try XCTUnwrap(store.familyChores.first)
        XCTAssertEqual(first.members.map(\.id), [family.hanna.id])
        try await store.makeAsNeededChoreAvailable(choreID: id, expected: first)
        family.move(to: "2026-09-08T16:00:00Z")
        let missed = try XCTUnwrap(store.outstandingPreview.first)
        XCTAssertTrue(missed.missed)
        XCTAssertEqual(missed.member.id, family.hanna.id)
        try store.completeOutstanding(missed)
        let next = try XCTUnwrap(store.familyChores.first)
        XCTAssertEqual(next.members.map(\.id), [family.alek.id])
        try await store.makeAsNeededChoreAvailable(choreID: id, expected: next)
        XCTAssertThrowsError(try store.completeOutstanding(missed))
        do {
            try await store.makeAsNeededChoreAvailable(choreID: id, expected: first)
            XCTFail("Stale assignment should fail")
        } catch { XCTAssertEqual(error as? HouseholdError, .unavailableDay) }
        XCTAssertEqual(store.dailyList().first?.turnOwnerID, family.alek.id)
        XCTAssertEqual(store.snapshot.asNeededProjection(choreID: id, through: store.day).occurrences.count, 2)
        XCTAssertEqual(store.allowanceWeek(for: family.hanna.id).accountedCount, 1)
        try store.selectProfile(family.alek.id)
        XCTAssertTrue(store.outstandingPreview.isEmpty)
        XCTAssertTrue(store.familyChores.isEmpty)
        XCTAssertThrowsError(try store.completeOutstanding(missed))
    }

    func testPreviewIncludesRecentMissEvenWithManyNewChoresAndFiltersNeutralRows() throws {
        let family = try TestFamily()
        let store = family.store
        _ = try family.chore()
        try store.setExcused(memberID: family.hanna.id, date: store.today, excused: true)
        let skipped = try family.chore()
        try store.markOccurrenceNotNeeded(choreID: skipped, date: store.today)
        family.move(to: "2026-09-08T16:00:00Z")
        for name in ["Lunch", "Bins", "Dishes", "Plants"] {
            _ = try store.saveChore(weekday: .tuesday, title: name, mode: .all, memberIDs: [])
        }
        let preview = store.outstandingPreview
        XCTAssertEqual(preview.count, 3)
        XCTAssertEqual(preview.filter(\.missed).map(\.member.id), [family.alek.id])
        XCTAssertEqual(store.choreDays(ending: store.day).flatMap(\.outstanding).count, 9)
    }

    func testTwoOfflineParentsOpenAndCompleteOneTurnAndRetainTheLosingContribution() async throws {
        let server = TestCloudServer()
        let family = try TestFamily(transport: TestTransport(server: server, account: "owner"))
        let owner = family.store
        let id = try owner.saveChore(weekday: .monday, title: "Bins", mode: .alternating,
            memberIDs: [family.hanna.id, family.alek.id], schedulingMode: .asNeeded,
            firstAlternatingMemberID: family.hanna.id)
        try await owner.connect()
        let location = try XCTUnwrap(owner.session.location)
        let repository = try HouseholdRepository(inMemory: true)
        let other = try HouseholdStore(repository: repository,
            transport: TestTransport(server: server, account: "other"), clock: { family.clock.now }, automaticSync: false)
        try await other.join(url: XCTUnwrap(URL(string: "https://test.invalid/\(location.zoneName)")))
        try other.requestProfiles([family.parent.id], deviceName: "Test tablet")
        try await other.synchronize()
        try await owner.synchronize()
        try owner.approve(XCTUnwrap(owner.pendingRequests.first), memberIDs: [family.parent.id])
        try await owner.synchronize()
        try await other.synchronize()
        try other.selectProfile(family.parent.id)
        for store in [owner, other] {
            let expected = try XCTUnwrap(store.familyChores.first)
            try await store.makeAsNeededChoreAvailable(choreID: id, expected: expected)
            try store.completeOutstanding(XCTUnwrap(store.outstandingPreview.first))
        }
        try await owner.synchronize()
        try await other.synchronize()
        try await owner.synchronize()
        XCTAssertEqual(owner.snapshot, other.snapshot)
        for store in [owner, other] {
            XCTAssertEqual(store.dailyList().count, 1)
            XCTAssertEqual(store.allowanceWeek(for: family.hanna.id).accountedCount, 1)
            XCTAssertEqual(store.nextAlternatingOwner(choreID: id)?.id, family.alek.id)
            XCTAssertEqual(store.assignmentReview?.contributions, [family.hanna.displayName])
            XCTAssertEqual(store.pendingCount, 0)
        }
        let reopened = try HouseholdStore(repository: repository, clock: { family.clock.now }, automaticSync: false)
        XCTAssertEqual(reopened.snapshot.assignmentReviews(through: reopened.day).count, 1)
        XCTAssertEqual(reopened.dailyList(), owner.dailyList())
        let conflictID = try XCTUnwrap(owner.assignmentReview?.id)
        try owner.deleteChore(id)
        XCTAssertNil(owner.assignmentReview)
        try await owner.synchronize()
        try await other.synchronize()
        for store in [owner, other] {
            XCTAssertTrue(store.snapshot.orderedFacts.contains { $0.id == conflictID })
            XCTAssertTrue(store.snapshot.assignmentReviews(through: store.day).isEmpty)
            XCTAssertNil(store.assignmentReview)
        }
    }
}
