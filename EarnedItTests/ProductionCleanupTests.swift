import XCTest
import CloudKit
@testable import EarnedIt

@MainActor
final class ProductionCleanupTests: XCTestCase {
    func testAsNeededAlternatingNextOwnerCompletionSkipAndEligibility() throws {
        let family = try TestFamily()
        let nora = try family.store.saveMember(name: "Nora", role: .child, avatar: .star)
        let chore = try family.store.saveChore(
            weekday: .monday, title: "Empty Dishwasher", mode: .alternating,
            memberIDs: [family.hanna.id, family.alek.id, nora.id], schedulingMode: .asNeeded
        )
        let revision = try XCTUnwrap(family.store.snapshot.configuration(choreID: chore, on: family.store.day))
        let order = revision.memberIDs

        XCTAssertTrue(family.store.dailyList().allSatisfy { $0.id != chore })
        XCTAssertEqual(family.store.nextAlternatingOwner(choreID: chore)?.id, order[0])
        try family.store.skipNextAlternatingChild(choreID: chore)
        XCTAssertEqual(family.store.nextAlternatingOwner(choreID: chore)?.id, order[1])
        try family.store.activateAsNeededChore(choreID: chore)

        let active = try XCTUnwrap(family.store.dailyList().first { $0.choreID == chore })
        XCTAssertEqual(active.turnOwnerID, order[1])
        XCTAssertEqual(active.eligibleMembers.map(\.id), [order[1]])
        XCTAssertEqual(active.requiredMembers.map(\.id), [order[1]])
        XCTAssertEqual(active.turnLabel(for: family.parent), "\(active.turnOwner!.displayName)’s turn")
        XCTAssertEqual(active.turnLabel(for: active.turnOwner!), "Your turn")
        for child in [family.hanna, family.alek, nora] {
            let visible = ChoreRules.visibleList([active], to: child)
            XCTAssertEqual(visible.isEmpty, child.id != order[1])
        }

        try family.store.setCompletion(choreID: chore, memberID: order[1],
                                       date: family.clock.now, state: .done)
        family.move(to: "2026-09-08T16:00:00Z")
        XCTAssertEqual(family.store.nextAlternatingOwner(choreID: chore)?.id, order[2])

        try family.store.skipNextAlternatingChild(choreID: chore)
        XCTAssertEqual(family.store.nextAlternatingOwner(choreID: chore)?.id, order[0])
        try family.store.skipNextAlternatingChild(choreID: chore)
        XCTAssertEqual(family.store.nextAlternatingOwner(choreID: chore)?.id, order[1])
    }

    func testScheduledToAsNeededEditPreservesNextAlternatingChild() throws {
        let family = try TestFamily()
        let nora = try family.store.saveMember(name: "Nora", role: .child, avatar: .star)
        let chore = try family.store.saveChore(
            weekday: .monday, title: "Empty Dishwasher", mode: .alternating,
            memberIDs: [family.hanna.id, family.alek.id, nora.id]
        )
        let original = try XCTUnwrap(family.store.snapshot.configuration(choreID: chore, on: family.store.day))
        let order = original.memberIDs
        XCTAssertEqual(family.store.dailyList().first { $0.choreID == chore }?.turnOwnerID, order[0])

        try family.store.saveChore(
            choreID: chore, weekday: .monday, title: original.title,
            mode: .alternating, memberIDs: order, schedulingMode: .asNeeded
        )
        XCTAssertEqual(family.store.dailyList().first { $0.choreID == chore }?.turnOwnerID, order[0])

        family.move(to: "2026-09-08T16:00:00Z")
        XCTAssertEqual(family.store.nextAlternatingOwner(choreID: chore)?.id, order[1])
        try family.store.activateAsNeededChore(choreID: chore)
        XCTAssertEqual(family.store.dailyList().first { $0.choreID == chore }?.turnOwnerID, order[1])
    }

    func testAsNeededToScheduledEditPreservesNextAlternatingChild() throws {
        let family = try TestFamily()
        let nora = try family.store.saveMember(name: "Nora", role: .child, avatar: .star)
        let chore = try family.store.saveChore(
            weekday: .monday, title: "Empty Dishwasher", mode: .alternating,
            memberIDs: [family.hanna.id, family.alek.id, nora.id], schedulingMode: .asNeeded
        )
        let original = try XCTUnwrap(family.store.snapshot.configuration(choreID: chore, on: family.store.day))
        let order = original.memberIDs
        try family.store.activateAsNeededChore(choreID: chore)
        try family.store.setCompletion(choreID: chore, memberID: order[0],
                                       date: family.clock.now, state: .done)

        try family.store.saveChore(
            choreID: chore, weekday: .tuesday, title: original.title,
            mode: .alternating, memberIDs: order, schedulingMode: .scheduled
        )
        XCTAssertEqual(family.store.dailyList().first { $0.choreID == chore }?.turnOwnerID, order[0])

        family.move(to: "2026-09-08T16:00:00Z")
        XCTAssertEqual(family.store.dailyList().first { $0.choreID == chore }?.turnOwnerID, order[1])
    }

    func testReenteringAlternatingHonorsNewFirstChildSelection() throws {
        let family = try TestFamily()
        let nora = try family.store.saveMember(name: "Nora", role: .child, avatar: .star)
        let participants = [family.hanna.id, family.alek.id, nora.id]
        let chore = try family.store.saveChore(
            weekday: .monday, title: "Empty Dishwasher", mode: .alternating,
            memberIDs: participants, schedulingMode: .asNeeded,
            firstAlternatingMemberID: family.hanna.id
        )
        try family.store.activateAsNeededChore(choreID: chore)
        XCTAssertEqual(family.store.dailyList().first { $0.choreID == chore }?.turnOwnerID, family.hanna.id)
        try family.complete(chore, as: family.hanna)
        try family.store.selectProfile(family.parent.id)
        try family.store.saveChore(
            choreID: chore, weekday: .monday, title: "Empty Dishwasher",
            mode: .all, memberIDs: [], schedulingMode: .asNeeded
        )

        family.move(to: "2026-09-08T16:00:00Z")
        try family.store.saveChore(
            choreID: chore, weekday: .monday, title: "Empty Dishwasher",
            mode: .alternating, memberIDs: participants, schedulingMode: .asNeeded,
            firstAlternatingMemberID: family.hanna.id
        )

        family.move(to: "2026-09-09T16:00:00Z")
        XCTAssertEqual(family.store.nextAlternatingOwner(choreID: chore)?.id, family.hanna.id)
        try family.store.activateAsNeededChore(choreID: chore)
        XCTAssertEqual(family.store.dailyList().first { $0.choreID == chore }?.turnOwnerID, family.hanna.id)
    }

    func testIncompleteActivationDoesNotConsumeTurnAfterMergedOfflineActivation() throws {
        let family = try TestFamily()
        let nora = try family.store.saveMember(name: "Nora", role: .child, avatar: .star)
        let chore = try family.store.saveChore(
            weekday: .monday, title: "Empty Dishwasher", mode: .alternating,
            memberIDs: [family.hanna.id, family.alek.id, nora.id], schedulingMode: .asNeeded
        )
        let revision = try XCTUnwrap(family.store.snapshot.configuration(choreID: chore, on: family.store.day))
        try family.store.activateAsNeededChore(choreID: chore)
        let firstOwner = try XCTUnwrap(family.store.dailyList().first { $0.choreID == chore }?.turnOwnerID)
        let facts = try family.repository.facts(householdID: revision.householdID)
        let secondDay = CivilDay(rawValue: "2026-09-08")!
        let mergedActivation = HouseholdFact(
            id: UUID(), householdID: revision.householdID,
            sequence: try XCTUnwrap(facts.map(\.sequence).max()) + 1,
            authorDeviceID: UUID(), authorMemberID: family.parent.id,
            body: .occurrence(ChoreOccurrenceDisposition(
                choreID: chore, revisionID: revision.id, day: secondDay,
                state: .available, alternatingSkipBehavior: nil,
                recordedByMemberID: family.parent.id, assignedMemberID: firstOwner
            ))
        )
        try family.repository.commit(facts: [mergedActivation], uploaded: true)
        let merged = try HouseholdStore(repository: family.repository,
                                        clock: { family.clock.now }, automaticSync: false)
        let secondDate = ISO8601DateFormatter().date(from: "2026-09-08T16:00:00Z")!
        XCTAssertFalse(merged.dailyList(on: secondDate).contains { $0.choreID == chore })
        XCTAssertEqual(firstOwner, revision.memberIDs[0])
        let thirdDay = CivilDay(rawValue: "2026-09-09")!
        XCTAssertEqual(ChoreRules.nextAlternatingOwner(choreID: chore, on: thirdDay,
                                                       snapshot: merged.snapshot)?.id, firstOwner)
    }

    func testSkipConvergesAndExcludesArchivedChildInSavedOrder() throws {
        let family = try TestFamily()
        let nora = try family.store.saveMember(name: "Nora", role: .child, avatar: .star)
        let chore = try family.store.saveChore(
            weekday: .monday, title: "Empty Dishwasher", mode: .alternating,
            memberIDs: [family.hanna.id, family.alek.id, nora.id], schedulingMode: .asNeeded
        )
        let revision = try XCTUnwrap(family.store.snapshot.configuration(choreID: chore, on: family.store.day))
        try family.store.skipNextAlternatingChild(choreID: chore)
        try family.store.archiveMember(revision.memberIDs[1])
        family.move(to: "2026-09-08T16:00:00Z")

        let expected = revision.memberIDs[2]
        XCTAssertEqual(family.store.nextAlternatingOwner(choreID: chore)?.id, expected)
        let facts = try family.repository.facts(householdID: revision.householdID)
        let first = HouseholdSnapshot(facts: facts)
        let second = HouseholdSnapshot(facts: facts.reversed())
        XCTAssertEqual(ChoreRules.nextAlternatingOwner(choreID: chore, on: family.store.day, snapshot: first)?.id,
                       expected)
        XCTAssertEqual(ChoreRules.nextAlternatingOwner(choreID: chore, on: family.store.day, snapshot: second)?.id,
                       expected)
    }

    func testConcurrentDuplicateSkipConsumesOnlyExpectedChildOnce() throws {
        let family = try TestFamily()
        let nora = try family.store.saveMember(name: "Nora", role: .child, avatar: .star)
        let chore = try family.store.saveChore(
            weekday: .monday, title: "Empty Dishwasher", mode: .alternating,
            memberIDs: [family.hanna.id, family.alek.id, nora.id], schedulingMode: .asNeeded
        )
        let revision = try XCTUnwrap(family.store.snapshot.configuration(choreID: chore, on: family.store.day))
        let base = try family.repository.facts(householdID: revision.householdID)
        let sequence = try XCTUnwrap(base.map(\.sequence).max()) + 1
        let duplicateFacts = [
            UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
            UUID(uuidString: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF")!
        ].map { id in
            HouseholdFact(
                id: id, householdID: revision.householdID, sequence: sequence,
                authorDeviceID: UUID(), authorMemberID: family.parent.id,
                body: .alternatingTurnAdvance(AlternatingTurnAdvance(
                    choreID: chore, revisionID: revision.id,
                    expectedMemberID: revision.memberIDs[0], day: family.store.day,
                    recordedByMemberID: family.parent.id
                ))
            )
        }
        let snapshot = HouseholdSnapshot(facts: base + duplicateFacts.reversed())

        XCTAssertEqual(ChoreRules.nextAlternatingOwner(choreID: chore, on: family.store.day,
                                                       snapshot: snapshot)?.id,
                       revision.memberIDs[1])
    }

    func testLateOfflineSkipCannotChangeActiveAssignmentOrCompletion() throws {
        let family = try TestFamily()
        let nora = try family.store.saveMember(name: "Nora", role: .child, avatar: .star)
        let chore = try family.store.saveChore(
            weekday: .monday, title: "Empty Dishwasher", mode: .alternating,
            memberIDs: [family.hanna.id, family.alek.id, nora.id], schedulingMode: .asNeeded
        )
        let revision = try XCTUnwrap(family.store.snapshot.configuration(choreID: chore, on: family.store.day))
        let firstOwner = try XCTUnwrap(family.store.nextAlternatingOwner(choreID: chore))
        try family.store.activateAsNeededChore(choreID: chore)
        XCTAssertEqual(family.store.snapshot.asNeededProjection(
            choreID: chore, through: family.store.day
        ).openOccurrence?.assignedMemberID, firstOwner.id)

        let facts = try family.repository.facts(householdID: revision.householdID)
        let staleSkip = HouseholdFact(
            id: UUID(), householdID: revision.householdID,
            sequence: try XCTUnwrap(facts.map(\.sequence).max()) + 1,
            authorDeviceID: UUID(), authorMemberID: family.parent.id,
            body: .alternatingTurnAdvance(AlternatingTurnAdvance(
                choreID: chore, revisionID: revision.id, expectedMemberID: firstOwner.id,
                day: family.store.day, recordedByMemberID: family.parent.id
            ))
        )
        try family.repository.commit(facts: [staleSkip], uploaded: true)
        let merged = try HouseholdStore(repository: family.repository,
                                        clock: { family.clock.now }, automaticSync: false)

        XCTAssertEqual(merged.dailyList().first { $0.choreID == chore }?.turnOwnerID, firstOwner.id)
        try merged.setCompletion(choreID: chore, memberID: firstOwner.id,
                                 date: family.clock.now, state: .done)
        let tomorrow = ISO8601DateFormatter().date(from: "2026-09-08T16:00:00Z")!
        XCTAssertEqual(ChoreRules.nextAlternatingOwner(choreID: chore, on: CivilDay(tomorrow, calendar: merged.calendar),
                                                        snapshot: merged.snapshot)?.id, revision.memberIDs[1])
    }

    func testStaleDisplacedCompletionCannotRollBackAsNeededTurn() throws {
        let family = try TestFamily()
        let nora = try family.store.saveMember(name: "Nora", role: .child, avatar: .star)
        let chore = try family.store.saveChore(
            weekday: .monday, title: "Empty Dishwasher", mode: .alternating,
            memberIDs: [family.hanna.id, family.alek.id, nora.id], schedulingMode: .asNeeded
        )
        let winning = try XCTUnwrap(family.store.snapshot.configuration(choreID: chore, on: family.store.day))
        try family.store.activateAsNeededChore(choreID: chore)
        let owner = try XCTUnwrap(family.store.dailyList().first { $0.choreID == chore }?.turnOwnerID)
        try family.store.setCompletion(choreID: chore, memberID: owner, date: family.clock.now, state: .done)

        let displaced = ChoreRevision(
            id: UUID(), householdID: winning.householdID, choreID: chore, weekday: winning.weekday,
            effectiveDay: CivilDay(rawValue: "2026-09-06")!, title: winning.title,
            notes: winning.notes, category: winning.category, mode: winning.mode,
            memberIDs: winning.memberIDs, isArchived: false, schedulingMode: .asNeeded
        )
        let facts = try family.repository.facts(householdID: winning.householdID)
        let sequence = try XCTUnwrap(facts.map(\.sequence).max())
        let staleFacts = [
            HouseholdFact(
                id: UUID(), householdID: winning.householdID, sequence: sequence + 1,
                authorDeviceID: UUID(), authorMemberID: family.parent.id, body: .chore(displaced)
            ),
            HouseholdFact(
                id: UUID(), householdID: winning.householdID, sequence: sequence + 2,
                authorDeviceID: UUID(), authorMemberID: family.parent.id,
                body: .completion(DatedCompletion(
                    choreID: chore, revisionID: displaced.id, memberID: owner, day: family.store.day,
                    state: .unmarked, eligibleMemberIDs: winning.memberIDs, mode: .alternating,
                    recordedByMemberID: family.parent.id
                ))
            )
        ]
        try family.repository.commit(facts: staleFacts, uploaded: true)
        family.move(to: "2026-09-08T16:00:00Z")
        let merged = try HouseholdStore(repository: family.repository,
                                        clock: { family.clock.now }, automaticSync: false)

        XCTAssertEqual(merged.nextAlternatingOwner(choreID: chore)?.id, winning.memberIDs[1])
    }

    func testParentChosenFirstAlternatingChildPersistsFullEligibleOrder() throws {
        let family = try TestFamily()
        let nora = try family.store.saveMember(name: "Nora", role: .child, avatar: .star)
        let archived = try family.store.saveMember(name: "Archived", role: .child, avatar: .cat)
        try family.store.archiveMember(archived.id)
        let selected = [family.hanna.id, family.alek.id, nora.id]
        let baseOrder = family.store.orderedEligibleChildren(
            choreID: UUID(), selectedMemberIDs: Set(selected)
        ).map(\.id)
        let first = baseOrder[1]

        let scheduled = try family.store.saveChore(
            weekday: .monday, title: "Set Table", mode: .alternating,
            memberIDs: selected, firstAlternatingMemberID: first
        )
        let asNeeded = try family.store.saveChore(
            weekday: .monday, title: "Empty Dishwasher", mode: .alternating,
            memberIDs: selected, schedulingMode: .asNeeded, firstAlternatingMemberID: first
        )
        let expected = [baseOrder[1], baseOrder[2], baseOrder[0]]
        let scheduledRevision = try XCTUnwrap(family.store.snapshot.configuration(
            choreID: scheduled, on: family.store.day
        ))
        let asNeededRevision = try XCTUnwrap(family.store.snapshot.configuration(
            choreID: asNeeded, on: family.store.day
        ))

        XCTAssertEqual(scheduledRevision.memberIDs, expected)
        XCTAssertEqual(asNeededRevision.memberIDs, expected)
        XCTAssertEqual(family.store.dailyList().first { $0.choreID == scheduled }?.turnOwnerID, first)
        XCTAssertEqual(family.store.nextAlternatingOwner(choreID: asNeeded)?.id, first)
        XCTAssertFalse(scheduledRevision.memberIDs.contains(archived.id))
        XCTAssertThrowsError(try family.store.saveChore(
            weekday: .monday, title: "Invalid Start", mode: .alternating,
            memberIDs: selected, firstAlternatingMemberID: archived.id
        ))
    }

    func testAlternatingEditNormalizesArchivedSavedFirstChild() throws {
        let family = try TestFamily()
        let nora = try family.store.saveMember(name: "Nora", role: .child, avatar: .star)
        let chore = try family.store.saveChore(
            weekday: .monday, title: "Set Table", mode: .alternating,
            memberIDs: [family.hanna.id, family.alek.id, nora.id]
        )
        let original = try XCTUnwrap(family.store.snapshot.configuration(choreID: chore, on: family.store.day))
        let archivedFirst = try XCTUnwrap(original.memberIDs.first)
        try family.store.archiveMember(archivedFirst)
        let remaining = original.memberIDs.filter { $0 != archivedFirst }

        try family.store.saveChore(
            choreID: chore, weekday: .monday, title: "Set Table Carefully",
            mode: .alternating, memberIDs: remaining,
            firstAlternatingMemberID: archivedFirst
        )

        let edited = try XCTUnwrap(family.store.snapshot.configuration(choreID: chore, on: family.store.tomorrow))
        XCTAssertEqual(edited.title, "Set Table Carefully")
        XCTAssertEqual(edited.memberIDs, remaining)
        XCTAssertEqual(family.store.snapshot.configuration(choreID: chore, on: family.store.day)?.id, original.id)
        XCTAssertEqual(family.store.dailyList().first { $0.choreID == chore }?.turnOwnerID, archivedFirst)
    }

    func testConvertingExistingChoreToAlternatingRequiresChosenFirstChild() throws {
        let family = try TestFamily()
        let nora = try family.store.saveMember(name: "Nora", role: .child, avatar: .star)
        let chore = try family.store.saveChore(
            weekday: .monday, title: "Set Table", mode: .all, memberIDs: []
        )
        let selected = [family.hanna.id, family.alek.id, nora.id]
        XCTAssertThrowsError(try family.store.saveChore(
            choreID: chore, weekday: .monday, title: "Set Table",
            mode: .alternating, memberIDs: selected
        )) {
            XCTAssertEqual($0 as? HouseholdError, .invalidAssignment)
        }

        try family.store.saveChore(
            choreID: chore, weekday: .monday, title: "Set Table",
            mode: .alternating, memberIDs: selected,
            firstAlternatingMemberID: nora.id
        )

        let converted = try XCTUnwrap(family.store.snapshot.configuration(choreID: chore, on: family.store.tomorrow))
        XCTAssertEqual(converted.memberIDs.first, nora.id)
        XCTAssertEqual(Set(converted.memberIDs), Set(selected))
        XCTAssertEqual(family.store.snapshot.configuration(choreID: chore, on: family.store.day)?.mode, .all)
    }

    func testIncompleteLegacyActivationsAdvanceByHistoricalActivationOrder() throws {
        let family = try TestFamily()
        let nora = try family.store.saveMember(name: "Nora", role: .child, avatar: .star)
        let chore = try family.store.saveChore(
            weekday: .monday, title: "Empty Dishwasher", mode: .alternating,
            memberIDs: [family.hanna.id, family.alek.id, nora.id], schedulingMode: .asNeeded
        )
        let revision = try XCTUnwrap(family.store.snapshot.configuration(choreID: chore, on: family.store.day))
        let base = try family.repository.facts(householdID: revision.householdID)
        let initialSequence = try XCTUnwrap(base.map(\.sequence).max())
        let legacyDays = [CivilDay(rawValue: "2026-09-07")!, CivilDay(rawValue: "2026-09-08")!]
        let legacy = legacyDays.enumerated().map { offset, day in
            HouseholdFact(
                id: UUID(), householdID: revision.householdID,
                sequence: initialSequence + Int64(offset + 1),
                authorDeviceID: UUID(), authorMemberID: family.parent.id,
                body: .occurrence(ChoreOccurrenceDisposition(
                    choreID: chore, revisionID: revision.id, day: day,
                    state: .available, alternatingSkipBehavior: nil,
                    recordedByMemberID: family.parent.id
                ))
            )
        }
        try family.repository.commit(facts: legacy, uploaded: true)
        family.move(to: "2026-09-09T16:00:00Z")
        let upgraded = try HouseholdStore(repository: family.repository,
                                          clock: { family.clock.now }, automaticSync: false)

        for (offset, day) in legacyDays.enumerated() {
            let date = day.date(in: upgraded.calendar)
            XCTAssertEqual(upgraded.dailyList(on: date).first { $0.choreID == chore }?.turnOwnerID,
                           revision.memberIDs[offset])
        }
        XCTAssertEqual(upgraded.nextAlternatingOwner(choreID: chore)?.id, revision.memberIDs[2])
        try upgraded.setCompletion(choreID: chore, memberID: revision.memberIDs[0],
                                   date: legacyDays[0].date(in: upgraded.calendar), state: .done)
        try upgraded.setCompletion(choreID: chore, memberID: revision.memberIDs[1],
                                   date: legacyDays[1].date(in: upgraded.calendar), state: .done)
        try upgraded.activateAsNeededChore(choreID: chore)
        XCTAssertEqual(upgraded.dailyList().first { $0.choreID == chore }?.turnOwnerID, revision.memberIDs[2])
    }

    func testLegacyActivationDecodesWithoutRecordedOwner() throws {
        let oldActivation = ChoreOccurrenceDisposition(
            choreID: UUID(), revisionID: UUID(), day: CivilDay(rawValue: "2026-09-07")!,
            state: .available, alternatingSkipBehavior: nil, recordedByMemberID: UUID()
        )
        let encoded = try JSONEncoder().encode(oldActivation)
        var legacyRecord = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacyRecord.removeValue(forKey: "assignedMemberID")
        let oldPayload = try JSONSerialization.data(withJSONObject: legacyRecord)

        let decoded = try JSONDecoder().decode(ChoreOccurrenceDisposition.self, from: oldPayload)
        XCTAssertEqual(decoded, oldActivation)
        XCTAssertNil(decoded.assignedMemberID)
    }

    func testDeleteChoreRemovesCurrentVariantsAndPreservesCompletedCredit() throws {
        let family = try TestFamily()
        let scheduledIncomplete = try family.store.saveChore(
            weekday: .monday, title: "Scheduled Incomplete", mode: .particular,
            memberIDs: [family.hanna.id]
        )
        let scheduledDone = try family.store.saveChore(
            weekday: .monday, title: "Scheduled Done", mode: .particular,
            memberIDs: [family.hanna.id]
        )
        let inactiveAsNeeded = try family.store.saveChore(
            weekday: .monday, title: "Inactive As Needed", mode: .particular,
            memberIDs: [family.hanna.id], schedulingMode: .asNeeded
        )
        let activeAsNeeded = try family.store.saveChore(
            weekday: .monday, title: "Active As Needed", mode: .particular,
            memberIDs: [family.hanna.id], schedulingMode: .asNeeded
        )
        let completedAsNeeded = try family.store.saveChore(
            weekday: .monday, title: "Completed As Needed", mode: .particular,
            memberIDs: [family.hanna.id], schedulingMode: .asNeeded
        )
        let scheduledAlternating = try family.store.saveChore(
            weekday: .monday, title: "Scheduled Alternating", mode: .alternating,
            memberIDs: [family.hanna.id, family.alek.id]
        )
        let activeAlternating = try family.store.saveChore(
            weekday: .monday, title: "Active Alternating", mode: .alternating,
            memberIDs: [family.hanna.id, family.alek.id], schedulingMode: .asNeeded
        )
        try family.store.activateAsNeededChore(choreID: activeAsNeeded)
        try family.store.activateAsNeededChore(choreID: completedAsNeeded)
        try family.store.activateAsNeededChore(choreID: activeAlternating)
        try family.store.selectProfile(family.hanna.id)
        try family.store.setCompletion(choreID: scheduledDone, memberID: family.hanna.id,
                                       date: family.clock.now, state: .done)
        try family.store.setCompletion(choreID: completedAsNeeded, memberID: family.hanna.id,
                                       date: family.clock.now, state: .done)
        try family.store.selectProfile(family.parent.id)

        let deleted = [scheduledIncomplete, scheduledDone, inactiveAsNeeded, activeAsNeeded, completedAsNeeded,
                       scheduledAlternating, activeAlternating]
        for chore in deleted { try family.store.deleteChore(chore) }

        let current = family.store.dailyList()
        XCTAssertTrue(ChoreRules.visibleList(current, to: family.parent).allSatisfy { !deleted.contains($0.id) })
        XCTAssertTrue(ChoreRules.visibleList(current, to: family.hanna).allSatisfy { !deleted.contains($0.id) })
        XCTAssertNil(current.first { $0.choreID == scheduledIncomplete })
        XCTAssertNil(current.first { $0.choreID == activeAsNeeded })
        XCTAssertNil(current.first { $0.choreID == scheduledAlternating })
        XCTAssertNil(current.first { $0.choreID == activeAlternating })
        let retained = try XCTUnwrap(current.first { $0.choreID == scheduledDone })
        XCTAssertTrue(retained.isDeleted)
        XCTAssertEqual(retained.state(for: family.hanna.id), .done)
        XCTAssertFalse(PermissionService.canSetState(actor: family.hanna, target: family.hanna.id,
                                                     chore: retained, state: .unmarked))
        XCTAssertEqual(family.store.allowanceWeek(for: family.hanna.id).items
            .first { $0.choreID == scheduledDone }?.state, .done)
        XCTAssertTrue(try XCTUnwrap(current.first { $0.choreID == completedAsNeeded }).isDeleted)
        XCTAssertEqual(family.store.allowanceWeek(for: family.hanna.id).items
            .first { $0.choreID == completedAsNeeded }?.state, .done)
        XCTAssertTrue(deleted.allSatisfy {
            family.store.snapshot.configuration(choreID: $0, on: family.store.day)?.isArchived == true
        })
    }

    func testDeleteChorePreservesExplicitMissedHistoryAndAllowance() throws {
        let family = try TestFamily()
        let chore = try family.store.saveChore(
            weekday: .monday, title: "Missed Chore", mode: .particular,
            memberIDs: [family.hanna.id]
        )
        let monday = family.clock.now
        try family.store.setCompletion(choreID: chore, memberID: family.hanna.id,
                                       date: monday, state: .missed)
        let allowanceBefore = family.store.allowanceWeek(for: family.hanna.id)

        try family.store.deleteChore(chore)

        let historical = try XCTUnwrap(family.store.dailyList().first { $0.choreID == chore })
        XCTAssertTrue(historical.isDeleted)
        XCTAssertEqual(historical.state(for: family.hanna.id), .missed)
        XCTAssertEqual(family.store.allowanceWeek(for: family.hanna.id), allowanceBefore)

        family.move(to: "2026-09-08T16:00:00Z")
        let allowanceAfter = family.store.allowanceWeek(for: family.hanna.id, containing: monday)
        XCTAssertEqual(allowanceAfter.items.first { $0.choreID == chore }?.state, .missed)
        XCTAssertEqual(allowanceAfter.missing.map(\.choreID), [chore])
        XCTAssertFalse(allowanceAfter.earned)
    }

    func testDeleteChoreKeepsPriorWeekHistoryAllowanceAndStreak() throws {
        let family = try TestFamily()
        let chore = try family.store.saveChore(
            weekday: .monday, title: "Water Plants", mode: .particular,
            memberIDs: [family.hanna.id]
        )
        try family.complete(chore, as: family.hanna)
        family.move(to: "2026-09-14T16:00:00Z")
        try family.store.selectProfile(family.parent.id)
        try family.store.deleteChore(chore)

        let priorDate = ISO8601DateFormatter().date(from: "2026-09-07T16:00:00Z")!
        let prior = family.store.allowanceWeek(for: family.hanna.id, containing: priorDate)
        XCTAssertEqual(prior.items.first { $0.choreID == chore }?.state, .done)
        XCTAssertEqual(MetricsService.streak(childID: family.hanna.id,
                                             snapshot: family.store.snapshot,
                                             today: family.clock.now), 1)
        XCTAssertTrue(ChoreRules.visibleList(family.store.dailyList(), to: family.parent).isEmpty)
    }

    func testDeleteChorePreservesOptionalAnyOneAllowanceSemantics() throws {
        let family = try TestFamily()
        let chore = try family.chore(.anyOne, ids: [family.hanna.id, family.alek.id])
        try family.complete(chore, as: family.hanna)
        let streakBeforeDeletion = MetricsService.streak(
            childID: family.hanna.id, snapshot: family.store.snapshot, today: family.clock.now
        )
        XCTAssertNil(family.store.allowanceWeek(for: family.hanna.id).items.first { $0.choreID == chore })
        try family.store.selectProfile(family.parent.id)

        try family.store.deleteChore(chore)

        let hidden = try XCTUnwrap(family.store.dailyList().first { $0.choreID == chore })
        XCTAssertTrue(hidden.isDeleted)
        XCTAssertTrue(hidden.requiredMemberIDs.isEmpty)
        XCTAssertEqual(Set(hidden.eligibleMembers.map(\.id)), [family.hanna.id, family.alek.id])
        XCTAssertNil(family.store.allowanceWeek(for: family.hanna.id).items.first { $0.choreID == chore })
        XCTAssertEqual(MetricsService.streak(childID: family.hanna.id,
                                             snapshot: family.store.snapshot,
                                             today: family.clock.now), streakBeforeDeletion)
    }

    func testDeleteChoreDropsIncompleteSiblingObligations() throws {
        let family = try TestFamily()
        let chore = try family.chore(.multiple, ids: [family.hanna.id, family.alek.id])
        let monday = family.clock.now
        try family.complete(chore, as: family.hanna)
        try family.store.selectProfile(family.parent.id)

        try family.store.deleteChore(chore)
        family.move(to: "2026-09-08T16:00:00Z")

        let hidden = try XCTUnwrap(family.store.dailyList(on: monday).first { $0.choreID == chore })
        XCTAssertEqual(Set(hidden.eligibleMembers.map(\.id)), [family.hanna.id, family.alek.id])
        XCTAssertEqual(hidden.requiredMemberIDs, [family.hanna.id])
        XCTAssertEqual(family.store.allowanceWeek(for: family.hanna.id, containing: monday).items
            .first { $0.choreID == chore }?.state, .done)
        XCTAssertNil(family.store.allowanceWeek(for: family.alek.id, containing: monday).items
            .first { $0.choreID == chore })
        let alekMonday = MetricsService.weekFacts(
            childID: family.alek.id, containing: monday,
            snapshot: family.store.snapshot, today: family.clock.now
        ).first
        XCTAssertEqual(alekMonday?.requiredStates, [])
    }

    func testDeleteChoreKeepsDisplacedRevisionOutOfRequirements() throws {
        let family = try TestFamily()
        let children = [family.hanna, family.alek].sorted { $0.id.uuidString < $1.id.uuidString }
        let displacedMember = children[0]
        let winningMember = children[1]
        let chore = try family.chore(.particular, ids: [displacedMember.id])
        try family.complete(chore, as: displacedMember)
        let original = try XCTUnwrap(family.store.snapshot.configuration(choreID: chore, on: family.store.day))
        let winningRevision = ChoreRevision(
            id: UUID(), householdID: original.householdID, choreID: chore,
            weekday: original.weekday, effectiveDay: family.store.day,
            title: original.title, notes: original.notes, category: original.category,
            mode: .particular, memberIDs: [winningMember.id], isArchived: false
        )
        let facts = try family.repository.facts(householdID: original.householdID)
        let winningFact = HouseholdFact(
            id: UUID(), householdID: original.householdID,
            sequence: try XCTUnwrap(facts.map(\.sequence).max()) + 1,
            authorDeviceID: UUID(), authorMemberID: family.parent.id,
            body: .chore(winningRevision)
        )
        try family.repository.commit(facts: [winningFact], uploaded: true)
        let merged = try HouseholdStore(repository: family.repository,
                                        clock: { family.clock.now }, automaticSync: false)
        try merged.selectProfile(winningMember.id)
        try merged.setCompletion(choreID: chore, memberID: winningMember.id,
                                 date: family.clock.now, state: .done)
        try merged.selectProfile(family.parent.id)

        try merged.deleteChore(chore)

        let hidden = try XCTUnwrap(merged.dailyList().first { $0.choreID == chore })
        XCTAssertEqual(hidden.configuration.id, winningRevision.id)
        XCTAssertEqual(hidden.eligibleMembers.map(\.id), [winningMember.id])
        XCTAssertEqual(hidden.requiredMemberIDs, [winningMember.id])
        XCTAssertEqual(hidden.contributions.map(\.memberID), [winningMember.id])
        XCTAssertNil(merged.allowanceWeek(for: displacedMember.id).items.first { $0.choreID == chore })
        XCTAssertEqual(merged.allowanceWeek(for: winningMember.id).items
            .first { $0.choreID == chore }?.state, .done)
    }

    func testDeletedChoreKeepsWinningCompletionAfterStaleRevisionFact() throws {
        let family = try TestFamily()
        let chore = try family.store.saveChore(
            weekday: .monday, title: "Water Plants", mode: .particular,
            memberIDs: [family.hanna.id]
        )
        let winning = try XCTUnwrap(family.store.snapshot.configuration(choreID: chore, on: family.store.day))
        try family.store.setCompletion(choreID: chore, memberID: family.hanna.id,
                                       date: family.clock.now, state: .done)
        let beforeAllowance = family.store.allowanceWeek(for: family.hanna.id)
        let beforeFacts = family.store.weekFacts(for: family.hanna.id)
        let beforeStreak = MetricsService.streak(childID: family.hanna.id,
                                                 snapshot: family.store.snapshot,
                                                 today: family.clock.now)
        try family.store.deleteChore(chore)

        let displaced = ChoreRevision(
            id: UUID(), householdID: winning.householdID, choreID: chore, weekday: winning.weekday,
            effectiveDay: CivilDay(rawValue: "2026-09-06")!, title: "Stale Name",
            notes: winning.notes, category: winning.category, mode: winning.mode,
            memberIDs: winning.memberIDs, isArchived: false, schedulingMode: winning.schedulingMode
        )
        let facts = try family.repository.facts(householdID: winning.householdID)
        let sequence = try XCTUnwrap(facts.map(\.sequence).max())
        let stale = [
            HouseholdFact(
                id: UUID(), householdID: winning.householdID, sequence: sequence + 1,
                authorDeviceID: UUID(), authorMemberID: family.parent.id, body: .chore(displaced)
            ),
            HouseholdFact(
                id: UUID(), householdID: winning.householdID, sequence: sequence + 2,
                authorDeviceID: UUID(), authorMemberID: family.parent.id,
                body: .completion(DatedCompletion(
                    choreID: chore, revisionID: displaced.id, memberID: family.hanna.id,
                    day: family.store.day, state: .unmarked, eligibleMemberIDs: [family.hanna.id],
                    mode: .particular, recordedByMemberID: family.parent.id
                ))
            )
        ]
        try family.repository.commit(facts: stale, uploaded: true)
        let merged = try HouseholdStore(repository: family.repository,
                                        clock: { family.clock.now }, automaticSync: false)
        let hidden = try XCTUnwrap(merged.dailyList().first { $0.choreID == chore })

        XCTAssertEqual(hidden.configuration.title, "Water Plants")
        XCTAssertEqual(hidden.configuration.id, winning.id)
        XCTAssertEqual(hidden.state(for: family.hanna.id), .done)
        XCTAssertEqual(merged.allowanceWeek(for: family.hanna.id), beforeAllowance)
        XCTAssertEqual(merged.weekFacts(for: family.hanna.id), beforeFacts)
        XCTAssertEqual(MetricsService.streak(childID: family.hanna.id,
                                             snapshot: merged.snapshot,
                                             today: family.clock.now), beforeStreak)
    }

    func testDeletedChoreSnapshotRejectsLaterSameRevisionUnmarkedFact() throws {
        let family = try TestFamily()
        let chore = try family.store.saveChore(
            weekday: .monday, title: "Water Plants", mode: .particular,
            memberIDs: [family.hanna.id]
        )
        let revision = try XCTUnwrap(family.store.snapshot.configuration(choreID: chore, on: family.store.day))
        try family.store.setCompletion(choreID: chore, memberID: family.hanna.id,
                                       date: family.clock.now, state: .done)
        let allowanceBefore = family.store.allowanceWeek(for: family.hanna.id)
        let factsBefore = family.store.weekFacts(for: family.hanna.id)
        let streakBefore = MetricsService.streak(childID: family.hanna.id,
                                                 snapshot: family.store.snapshot,
                                                 today: family.clock.now)
        try family.store.deleteChore(chore)

        let facts = try family.repository.facts(householdID: revision.householdID)
        let staleUnmarked = HouseholdFact(
            id: UUID(), householdID: revision.householdID,
            sequence: try XCTUnwrap(facts.map(\.sequence).max()) + 1,
            authorDeviceID: UUID(), authorMemberID: family.hanna.id,
            body: .completion(DatedCompletion(
                choreID: chore, revisionID: revision.id, memberID: family.hanna.id,
                day: family.store.day, state: .unmarked, eligibleMemberIDs: [family.hanna.id],
                mode: .particular, recordedByMemberID: family.hanna.id
            ))
        )
        try family.repository.commit(facts: [staleUnmarked], uploaded: true)
        let merged = try HouseholdStore(repository: family.repository,
                                        clock: { family.clock.now }, automaticSync: false)
        let hidden = try XCTUnwrap(merged.dailyList().first { $0.choreID == chore })

        XCTAssertEqual(hidden.state(for: family.hanna.id), .done)
        XCTAssertEqual(merged.allowanceWeek(for: family.hanna.id), allowanceBefore)
        XCTAssertEqual(merged.weekFacts(for: family.hanna.id), factsBefore)
        XCTAssertEqual(MetricsService.streak(childID: family.hanna.id,
                                             snapshot: merged.snapshot,
                                             today: family.clock.now), streakBefore)
    }

    func testOfflineSameRevisionUnmarkedCannotRewriteSynchronizedDeletionHistory() async throws {
        let fixture = try await connectedParentInstallation()
        let chore = try fixture.family.store.saveChore(
            weekday: .monday, title: "Water Plants", mode: .particular,
            memberIDs: [fixture.family.hanna.id]
        )
        try await fixture.family.store.synchronize()
        try await fixture.guest.synchronize()
        try fixture.guest.selectProfile(fixture.family.hanna.id)

        try fixture.family.store.setCompletion(choreID: chore, memberID: fixture.family.hanna.id,
                                               date: fixture.family.clock.now, state: .done)
        let allowanceBefore = fixture.family.store.allowanceWeek(for: fixture.family.hanna.id)
        let streakBefore = MetricsService.streak(childID: fixture.family.hanna.id,
                                                 snapshot: fixture.family.store.snapshot,
                                                 today: fixture.family.clock.now)
        try fixture.family.store.deleteChore(chore)
        try await fixture.family.store.synchronize()

        try fixture.guest.setCompletion(choreID: chore, memberID: fixture.family.hanna.id,
                                        date: fixture.family.clock.now, state: .unmarked)
        try await fixture.guest.synchronize()
        try await fixture.family.store.synchronize()

        let parentHistory = try XCTUnwrap(fixture.family.store.dailyList().first { $0.choreID == chore })
        let guestHistory = try XCTUnwrap(fixture.guest.dailyList().first { $0.choreID == chore })
        XCTAssertEqual(parentHistory.state(for: fixture.family.hanna.id), .done)
        XCTAssertEqual(guestHistory.state(for: fixture.family.hanna.id), .done)
        XCTAssertEqual(fixture.family.store.allowanceWeek(for: fixture.family.hanna.id), allowanceBefore)
        XCTAssertEqual(MetricsService.streak(childID: fixture.family.hanna.id,
                                             snapshot: fixture.family.store.snapshot,
                                             today: fixture.family.clock.now), streakBefore)
        XCTAssertTrue(ChoreRules.visibleList(fixture.guest.dailyList(), to: fixture.family.hanna)
            .allSatisfy { $0.id != chore })
    }

    func testDeletingChoresPreservesPriorResolvedOutcomesAndScoring() throws {
        let family = try TestFamily()
        let done = try family.store.saveChore(
            weekday: .monday, title: "Done Chore", mode: .particular, memberIDs: [family.hanna.id]
        )
        let missed = try family.store.saveChore(
            weekday: .monday, title: "Missed Chore", mode: .particular, memberIDs: [family.hanna.id]
        )
        let notNeeded = try family.store.saveChore(
            weekday: .monday, title: "Not Needed Chore", mode: .particular, memberIDs: [family.hanna.id]
        )
        let excused = try family.store.saveChore(
            weekday: .monday, title: "Excused Chore", mode: .particular, memberIDs: [family.alek.id]
        )
        let monday = family.clock.now
        try family.store.setCompletion(choreID: done, memberID: family.hanna.id, date: monday, state: .done)
        try family.store.markOccurrenceNotNeeded(choreID: notNeeded, date: monday)
        try family.store.setExcused(memberID: family.alek.id, date: monday, excused: true)
        family.move(to: "2026-09-08T16:00:00Z")
        let beforeHannaAllowance = family.store.allowanceWeek(for: family.hanna.id, containing: monday)
        let beforeAlekAllowance = family.store.allowanceWeek(for: family.alek.id, containing: monday)
        let beforeHannaFacts = family.store.weekFacts(for: family.hanna.id, containing: monday)
        let beforeAlekFacts = family.store.weekFacts(for: family.alek.id, containing: monday)
        let beforeHannaStreak = MetricsService.streak(childID: family.hanna.id,
                                                      snapshot: family.store.snapshot,
                                                      today: family.clock.now)

        for chore in [done, missed, notNeeded, excused] { try family.store.deleteChore(chore) }

        let historical = Dictionary(uniqueKeysWithValues: family.store.dailyList(on: monday).map { ($0.id, $0) })
        XCTAssertEqual(historical[done]?.configuration.title, "Done Chore")
        XCTAssertEqual(historical[done]?.state(for: family.hanna.id), .done)
        XCTAssertEqual(historical[missed]?.state(for: family.hanna.id), .missed)
        XCTAssertEqual(historical[notNeeded]?.isNotNeeded, true)
        XCTAssertEqual(historical[excused]?.configuration.title, "Excused Chore")
        XCTAssertEqual(family.store.allowanceWeek(for: family.hanna.id, containing: monday), beforeHannaAllowance)
        XCTAssertEqual(family.store.allowanceWeek(for: family.alek.id, containing: monday), beforeAlekAllowance)
        XCTAssertEqual(family.store.weekFacts(for: family.hanna.id, containing: monday), beforeHannaFacts)
        XCTAssertEqual(family.store.weekFacts(for: family.alek.id, containing: monday), beforeAlekFacts)
        XCTAssertEqual(MetricsService.streak(childID: family.hanna.id,
                                             snapshot: family.store.snapshot,
                                             today: family.clock.now), beforeHannaStreak)
    }

    func testSameDayExcusedDeletionPreservesResolvedHistoryAfterOfflineCorrection() throws {
        let family = try TestFamily()
        let chore = try family.store.saveChore(
            weekday: .monday, title: "Excused Chore", mode: .particular,
            memberIDs: [family.hanna.id]
        )
        let monday = family.clock.now
        try family.store.setExcused(memberID: family.hanna.id, date: monday, excused: true)
        let factsBefore = family.store.weekFacts(for: family.hanna.id, containing: monday)
        let streakBefore = MetricsService.streak(childID: family.hanna.id,
                                                 snapshot: family.store.snapshot,
                                                 today: monday)
        try family.store.deleteChore(chore)

        let householdID = try XCTUnwrap(family.store.household?.id)
        let facts = try family.repository.facts(householdID: householdID)
        let staleCorrection = HouseholdFact(
            id: UUID(), householdID: householdID,
            sequence: try XCTUnwrap(facts.map(\.sequence).max()) + 1,
            authorDeviceID: UUID(), authorMemberID: family.parent.id,
            body: .excuse(Excuse(memberID: family.hanna.id, day: family.store.day, isExcused: false))
        )
        try family.repository.commit(facts: [staleCorrection], uploaded: true)
        let merged = try HouseholdStore(repository: family.repository,
                                        clock: { family.clock.now }, automaticSync: false)
        let historical = try XCTUnwrap(merged.dailyList().first { $0.choreID == chore })

        XCTAssertEqual(historical.configuration.title, "Excused Chore")
        XCTAssertTrue(historical.isExcused(family.hanna.id))
        XCTAssertTrue(merged.allowanceWeek(for: family.hanna.id, containing: monday).items.isEmpty)
        let factsAfter = merged.weekFacts(for: family.hanna.id, containing: monday)
        XCTAssertEqual(factsAfter.map(\.date), factsBefore.map(\.date))
        XCTAssertEqual(factsAfter.map(\.states), factsBefore.map(\.states))
        XCTAssertEqual(factsAfter.map(\.isExcused), factsBefore.map(\.isExcused))
        XCTAssertEqual(MetricsService.streak(childID: family.hanna.id,
                                             snapshot: merged.snapshot,
                                             today: monday), streakBefore)
    }

    func testSameDayExcusedDeletionConvergesAcrossOfflineInstallation() async throws {
        let fixture = try await connectedParentInstallation()
        let chore = try fixture.family.store.saveChore(
            weekday: .monday, title: "Excused Chore", mode: .particular,
            memberIDs: [fixture.family.hanna.id]
        )
        try await fixture.family.store.synchronize()
        try await fixture.guest.synchronize()

        try fixture.family.store.setExcused(memberID: fixture.family.hanna.id,
                                            date: fixture.family.clock.now, excused: true)
        try fixture.family.store.deleteChore(chore)
        try await fixture.family.store.synchronize()

        try fixture.guest.setExcused(memberID: fixture.family.hanna.id,
                                     date: fixture.family.clock.now, excused: false)
        try await fixture.guest.synchronize()
        try await fixture.family.store.synchronize()

        for store in [fixture.family.store, fixture.guest] {
            let historical = try XCTUnwrap(store.dailyList().first { $0.choreID == chore })
            XCTAssertEqual(historical.configuration.title, "Excused Chore")
            XCTAssertTrue(historical.isExcused(fixture.family.hanna.id))
            XCTAssertTrue(store.allowanceWeek(for: fixture.family.hanna.id).items.isEmpty)
            XCTAssertTrue(store.weekFacts(for: fixture.family.hanna.id).first?.isExcused == true)
        }
    }

    func testFirstDeterministicChoreDeletionSnapshotWinsAcrossDeliveryOrder() throws {
        let family = try TestFamily()
        let chore = try family.store.saveChore(
            weekday: .monday, title: "Completed Chore", mode: .particular,
            memberIDs: [family.hanna.id]
        )
        try family.complete(chore, as: family.hanna)
        let occurrence = try XCTUnwrap(family.store.dailyList().first { $0.choreID == chore })
        let baseFacts = try family.repository.facts(householdID: occurrence.configuration.householdID)
        let sequence = try XCTUnwrap(baseFacts.map(\.sequence).max()) + 1
        let resolved = ChoreDeletion(
            choreID: chore, day: family.store.day, recordedByMemberID: family.parent.id,
            revisionID: occurrence.configuration.id,
            eligibleMemberIDs: occurrence.eligibleMembers.map(\.id),
            turnOwnerID: occurrence.turnOwnerID, wasNotNeeded: occurrence.isNotNeeded,
            resolvedContributions: occurrence.contributions.filter { $0.state != .unmarked },
            resolvedExcusedMemberIDs: []
        )
        let stale = ChoreDeletion(
            choreID: chore, day: family.store.day, recordedByMemberID: family.parent.id,
            revisionID: occurrence.configuration.id,
            eligibleMemberIDs: occurrence.eligibleMembers.map(\.id),
            turnOwnerID: occurrence.turnOwnerID, wasNotNeeded: occurrence.isNotNeeded,
            resolvedContributions: [], resolvedExcusedMemberIDs: []
        )
        let resolvedFact = HouseholdFact(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
            householdID: occurrence.configuration.householdID, sequence: sequence,
            authorDeviceID: family.store.session.deviceID, authorMemberID: family.parent.id,
            body: .choreDeletion(resolved)
        )
        let staleFact = HouseholdFact(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!,
            householdID: occurrence.configuration.householdID, sequence: sequence,
            authorDeviceID: UUID(), authorMemberID: family.parent.id,
            body: .choreDeletion(stale)
        )
        let allowanceBefore = family.store.allowanceWeek(for: family.hanna.id)
        let factsBefore = family.store.weekFacts(for: family.hanna.id)
        let streakBefore = MetricsService.streak(childID: family.hanna.id,
                                                 snapshot: family.store.snapshot,
                                                 today: family.clock.now)

        func projectedStore(deliveries: [HouseholdFact]) throws -> HouseholdStore {
            let repository = try HouseholdRepository(inMemory: true)
            try repository.commit(facts: baseFacts, session: family.store.session, uploaded: true)
            for fact in deliveries { try repository.commit(facts: [fact], uploaded: true) }
            return try HouseholdStore(repository: repository, clock: { family.clock.now }, automaticSync: false)
        }

        let stores = try [
            projectedStore(deliveries: [resolvedFact, staleFact]),
            projectedStore(deliveries: [staleFact, resolvedFact])
        ]
        XCTAssertEqual(stores[0].snapshot, stores[1].snapshot)
        for store in stores {
            let history = try XCTUnwrap(store.dailyList().first { $0.choreID == chore })
            XCTAssertEqual(history.configuration.title, "Completed Chore")
            XCTAssertEqual(history.state(for: family.hanna.id), .done)
            XCTAssertEqual(store.allowanceWeek(for: family.hanna.id), allowanceBefore)
            XCTAssertEqual(store.weekFacts(for: family.hanna.id), factsBefore)
            XCTAssertEqual(MetricsService.streak(childID: family.hanna.id,
                                                 snapshot: store.snapshot,
                                                 today: family.clock.now), streakBefore)
            XCTAssertFalse(ChoreRules.visibleList(store.dailyList(), to: family.parent)
                .contains { $0.choreID == chore })
        }
    }

    func testPostDeletionFactsCannotRewriteEarlierChoreHistory() throws {
        let family = try TestFamily()
        let chore = try family.store.saveChore(
            weekday: .monday, title: "Completed Chore", mode: .particular,
            memberIDs: [family.hanna.id]
        )
        let revision = try XCTUnwrap(family.store.snapshot.configuration(choreID: chore, on: family.store.day))
        let monday = family.store.day
        try family.complete(chore, as: family.hanna)
        try family.store.selectProfile(family.parent.id)
        family.move(to: "2026-09-08T16:00:00Z")
        try family.store.deleteChore(chore)
        let allowanceBefore = family.store.allowanceWeek(for: family.hanna.id, containing: monday.date(in: family.store.calendar))
        let factsBefore = family.store.weekFacts(for: family.hanna.id, containing: monday.date(in: family.store.calendar))
        let streakBefore = MetricsService.streak(childID: family.hanna.id,
                                                 snapshot: family.store.snapshot,
                                                 today: family.clock.now)
        let baseFacts = try family.repository.facts(householdID: revision.householdID)
        let sequence = try XCTUnwrap(baseFacts.map(\.sequence).max())
        let staleCompletion = HouseholdFact(
            id: UUID(), householdID: revision.householdID, sequence: sequence + 1,
            authorDeviceID: UUID(), authorMemberID: family.parent.id,
            body: .completion(DatedCompletion(
                choreID: chore, revisionID: revision.id, memberID: family.hanna.id, day: monday,
                state: .unmarked, eligibleMemberIDs: [family.hanna.id], mode: .particular,
                recordedByMemberID: family.parent.id
            ))
        )
        let staleEarlierDeletion = HouseholdFact(
            id: UUID(), householdID: revision.householdID, sequence: sequence + 2,
            authorDeviceID: UUID(), authorMemberID: family.parent.id,
            body: .choreDeletion(ChoreDeletion(
                choreID: chore, day: monday, recordedByMemberID: family.parent.id,
                revisionID: revision.id, eligibleMemberIDs: [family.hanna.id],
                resolvedContributions: [], resolvedExcusedMemberIDs: []
            ))
        )

        func projectedStore(deliveries: [HouseholdFact]) throws -> (HouseholdStore, HouseholdRepository) {
            let repository = try HouseholdRepository(inMemory: true)
            try repository.commit(facts: baseFacts, session: family.store.session, uploaded: true)
            for fact in deliveries { try repository.commit(facts: [fact], uploaded: true) }
            return (try HouseholdStore(repository: repository,
                                       clock: { family.clock.now }, automaticSync: false), repository)
        }

        let projections = try [
            projectedStore(deliveries: [staleCompletion, staleEarlierDeletion]),
            projectedStore(deliveries: [staleEarlierDeletion, staleCompletion])
        ]
        XCTAssertEqual(projections[0].0.snapshot, projections[1].0.snapshot)
        for (store, repository) in projections {
            let history = try XCTUnwrap(store.dailyList(on: monday.date(in: store.calendar)).first { $0.choreID == chore })
            XCTAssertEqual(history.configuration.title, "Completed Chore")
            XCTAssertEqual(history.state(for: family.hanna.id), .done)
            XCTAssertEqual(store.allowanceWeek(for: family.hanna.id, containing: monday.date(in: store.calendar)),
                           allowanceBefore)
            XCTAssertEqual(store.weekFacts(for: family.hanna.id, containing: monday.date(in: store.calendar)),
                           factsBefore)
            XCTAssertEqual(MetricsService.streak(childID: family.hanna.id,
                                                 snapshot: store.snapshot,
                                                 today: family.clock.now), streakBefore)
            XCTAssertFalse(ChoreRules.visibleList(store.dailyList(), to: family.parent).contains { $0.choreID == chore })
            let retainedFacts = try repository.facts(householdID: revision.householdID)
            XCTAssertTrue(retainedFacts.contains { $0.id == staleCompletion.id })
            XCTAssertTrue(retainedFacts.contains { $0.id == staleEarlierDeletion.id })
        }
    }

    func testChoreDeletionConvergesAcrossParentAndChildInstallations() async throws {
        let fixture = try await connectedParentInstallation()
        let chore = try fixture.family.store.saveChore(
            weekday: .monday, title: "Empty Dishwasher", mode: .particular,
            memberIDs: [fixture.family.hanna.id]
        )
        try await fixture.family.store.synchronize()
        try await fixture.guest.synchronize()
        try fixture.guest.selectProfile(fixture.family.hanna.id)
        XCTAssertTrue(ChoreRules.visibleList(fixture.guest.dailyList(), to: fixture.family.hanna)
            .contains { $0.choreID == chore })

        try fixture.family.store.deleteChore(chore)
        try await fixture.family.store.synchronize()
        try await fixture.guest.synchronize()

        XCTAssertTrue(ChoreRules.visibleList(fixture.family.store.dailyList(), to: fixture.family.parent)
            .allSatisfy { $0.id != chore })
        XCTAssertTrue(ChoreRules.visibleList(fixture.guest.dailyList(), to: fixture.family.hanna)
            .allSatisfy { $0.id != chore })
        XCTAssertThrowsError(try fixture.guest.setCompletion(
            choreID: chore, memberID: fixture.family.hanna.id,
            date: fixture.family.clock.now, state: .done
        ))
    }

    func testAlternatingCurrentAndNextTurnSynchronizeAcrossInstallations() async throws {
        let fixture = try await connectedParentInstallation()
        let nora = try fixture.family.store.saveMember(name: "Nora", role: .child, avatar: .star)
        let chore = try fixture.family.store.saveChore(
            weekday: .monday, title: "Empty Dishwasher", mode: .alternating,
            memberIDs: [fixture.family.hanna.id, fixture.family.alek.id, nora.id],
            schedulingMode: .asNeeded, firstAlternatingMemberID: nora.id
        )
        try await fixture.family.store.synchronize()
        try await fixture.guest.synchronize()
        let first = try XCTUnwrap(fixture.family.store.nextAlternatingOwner(choreID: chore))
        XCTAssertEqual(first.id, nora.id)
        XCTAssertEqual(fixture.guest.nextAlternatingOwner(choreID: chore)?.id, first.id)

        try fixture.family.store.skipNextAlternatingChild(choreID: chore)
        try await fixture.family.store.synchronize()
        try await fixture.guest.synchronize()
        let next = try XCTUnwrap(fixture.family.store.nextAlternatingOwner(choreID: chore))
        XCTAssertNotEqual(next.id, first.id)
        XCTAssertEqual(fixture.guest.nextAlternatingOwner(choreID: chore)?.id, next.id)

        try fixture.family.store.activateAsNeededChore(choreID: chore)
        try await fixture.family.store.synchronize()
        try await fixture.guest.synchronize()
        XCTAssertEqual(fixture.family.store.dailyList().first { $0.choreID == chore }?.turnOwnerID, next.id)
        XCTAssertEqual(fixture.guest.dailyList().first { $0.choreID == chore }?.turnOwnerID, next.id)
    }

    func testStaleParentRefreshesChildCompletionBeforeMakingAlternatingChoreAvailable() async throws {
        let fixture = try await connectedParentInstallation()
        let nora = try fixture.family.store.saveMember(name: "Nora", role: .child, avatar: .star)
        let chore = try fixture.family.store.saveChore(
            weekday: .monday, title: "Empty Dishwasher", mode: .alternating,
            memberIDs: [fixture.family.hanna.id, fixture.family.alek.id, nora.id],
            schedulingMode: .asNeeded, firstAlternatingMemberID: fixture.family.hanna.id
        )
        let order = try XCTUnwrap(fixture.family.store.snapshot.configuration(
            choreID: chore, on: fixture.family.store.day
        )).memberIDs
        try await fixture.family.store.synchronize()
        try await fixture.guest.synchronize()
        try fixture.family.store.activateAsNeededChore(choreID: chore)
        try await fixture.family.store.synchronize()
        try await fixture.guest.synchronize()

        try fixture.guest.selectProfile(fixture.family.hanna.id)
        try fixture.guest.setCompletion(
            choreID: chore, memberID: fixture.family.hanna.id,
            date: fixture.family.clock.now, state: .done
        )
        try await fixture.guest.synchronize()

        fixture.family.move(to: "2026-09-08T16:00:00Z")
        XCTAssertEqual(fixture.family.store.nextAlternatingOwner(choreID: chore)?.id,
                       order[0])

        try await fixture.family.store.makeAsNeededChoreAvailable(choreID: chore)
        XCTAssertEqual(fixture.family.store.nextAlternatingOwner(choreID: chore)?.id,
                       order[1])
    }

    func testConcurrentParentSkipRejectsTheStaleDisplayedTurn() async throws {
        let fixture = try await connectedParentInstallation()
        let owner = fixture.family.store
        let guest = fixture.guest
        let id = try owner.saveChore(weekday: .monday, title: "Bins", mode: .alternating,
            memberIDs: [fixture.family.hanna.id, fixture.family.alek.id], schedulingMode: .asNeeded,
            firstAlternatingMemberID: fixture.family.hanna.id)
        try await owner.synchronize()
        try await guest.synchronize()
        let displayed = try XCTUnwrap(guest.assignment(for: id))
        XCTAssertEqual(displayed.members.first?.id, fixture.family.hanna.id)
        try owner.skipNextAlternatingChild(choreID: id)
        try await owner.synchronize()
        do {
            try await guest.skipNextAlternatingChildAfterRefreshing(expected: displayed)
            XCTFail("The second parent must not skip Alek")
        } catch { XCTAssertEqual(error as? HouseholdError, .unavailableDay) }
        XCTAssertEqual(guest.nextAlternatingOwner(choreID: id)?.id, fixture.family.alek.id)
        XCTAssertEqual(guest.snapshot.asNeededProjection(choreID: id, through: guest.day).turnAdvances.count, 1)
        XCTAssertEqual(guest.pendingCount, 0)
    }

    func testSkipRefreshesChildCompletionAndSynchronizesAcrossThreeChildInstallations() async throws {
        let fixture = try await connectedParentInstallation()
        let nora = try fixture.family.store.saveMember(name: "Nora", role: .child, avatar: .star)
        let chore = try fixture.family.store.saveChore(
            weekday: .monday, title: "Empty Dishwasher", mode: .alternating,
            memberIDs: [fixture.family.hanna.id, fixture.family.alek.id, nora.id],
            schedulingMode: .asNeeded, firstAlternatingMemberID: fixture.family.hanna.id
        )
        let order = try XCTUnwrap(fixture.family.store.snapshot.configuration(
            choreID: chore, on: fixture.family.store.day
        )).memberIDs
        try await fixture.family.store.synchronize()
        try await fixture.guest.synchronize()
        try fixture.family.store.activateAsNeededChore(choreID: chore)
        try await fixture.family.store.synchronize()
        try await fixture.guest.synchronize()

        try fixture.guest.selectProfile(order[0])
        try fixture.guest.setCompletion(
            choreID: chore, memberID: order[0], date: fixture.family.clock.now, state: .done
        )
        try await fixture.guest.synchronize()

        fixture.family.move(to: "2026-09-08T16:00:00Z")
        XCTAssertEqual(fixture.family.store.nextAlternatingOwner(choreID: chore)?.id, order[0])
        let stale = try XCTUnwrap(fixture.family.store.assignment(for: chore))
        do {
            try await fixture.family.store.skipNextAlternatingChildAfterRefreshing(expected: stale)
            XCTFail("A refreshed completion must not skip the newly revealed child")
        } catch { XCTAssertEqual(error as? HouseholdError, .unavailableDay) }
        let current = try XCTUnwrap(fixture.family.store.assignment(for: chore))
        XCTAssertEqual(current.members.first?.id, order[1])
        try await fixture.family.store.skipNextAlternatingChildAfterRefreshing(expected: current)
        XCTAssertEqual(fixture.family.store.nextAlternatingOwner(choreID: chore)?.id, order[2])

        try await fixture.family.store.synchronize()
        try await fixture.guest.synchronize()
        XCTAssertEqual(fixture.guest.nextAlternatingOwner(choreID: chore)?.id, order[2])
        XCTAssertEqual(fixture.family.store.snapshot.orderedFacts.filter {
            if case .asNeededTurnAdvance(let advance) = $0.body { return advance.choreID == chore }
            return false
        }.count, 1)
    }

    func testOfflineSkipAndMakeAvailableRecoverAfterRelaunchWithoutDuplicateAdvance() async throws {
        let fixture = try await connectedParentInstallation()
        let nora = try fixture.family.store.saveMember(name: "Nora", role: .child, avatar: .star)
        let chore = try fixture.family.store.saveChore(
            weekday: .monday, title: "Empty Dishwasher", mode: .alternating,
            memberIDs: [fixture.family.hanna.id, fixture.family.alek.id, nora.id],
            schedulingMode: .asNeeded, firstAlternatingMemberID: fixture.family.hanna.id
        )
        let order = try XCTUnwrap(fixture.family.store.snapshot.configuration(
            choreID: chore, on: fixture.family.store.day
        )).memberIDs
        try await fixture.family.store.synchronize()
        try await fixture.guest.synchronize()

        fixture.guestTransport.fetchError = CKError(.networkFailure)
        let expected = try XCTUnwrap(fixture.guest.assignment(for: chore))
        try await fixture.guest.skipNextAlternatingChildAfterRefreshing(expected: expected)
        try await fixture.guest.makeAsNeededChoreAvailable(choreID: chore)
        XCTAssertEqual(fixture.guest.pendingCount, 3)
        XCTAssertEqual(fixture.guest.dailyList().first { $0.choreID == chore }?.turnOwnerID, order[1])

        let reopened = try HouseholdStore(
            repository: fixture.guestRepository, transport: fixture.guestTransport,
            clock: { fixture.family.clock.now }, automaticSync: false
        )
        XCTAssertEqual(reopened.dailyList().first { $0.choreID == chore }?.turnOwnerID, order[1])

        fixture.guestTransport.fetchError = nil
        try await reopened.synchronize()
        try await fixture.family.store.synchronize()

        XCTAssertEqual(reopened.pendingCount, 0)
        XCTAssertEqual(fixture.family.store.dailyList().first { $0.choreID == chore }?.turnOwnerID, order[1])
        XCTAssertEqual(fixture.family.store.snapshot.orderedFacts.filter {
            if case .asNeededTurnAdvance(let advance) = $0.body { return advance.choreID == chore }
            return false
        }.count, 1)
        XCTAssertEqual(fixture.family.store.snapshot.orderedFacts.filter {
            if case .asNeededOccurrence(let occurrence) = $0.body { return occurrence.choreID == chore }
            return false
        }.count, 1)
    }

    func testOfflineWithdrawalSurvivesRelaunchAndKeepsAlternatingOwnerAcrossInstallations() async throws {
        let fixture = try await connectedParentInstallation()
        let chore = try fixture.family.store.saveChore(
            weekday: .monday, title: "Bring in bins", mode: .alternating,
            memberIDs: [fixture.family.hanna.id, fixture.family.alek.id],
            schedulingMode: .asNeeded
        )
        try await fixture.family.store.synchronize()
        try await fixture.guest.synchronize()
        let owner = try XCTUnwrap(fixture.family.store.nextAlternatingOwner(choreID: chore))
        try fixture.family.store.activateAsNeededChore(choreID: chore)
        try await fixture.family.store.synchronize()
        try await fixture.guest.synchronize()
        let occurrenceID = try XCTUnwrap(fixture.guest.dailyList().first {
            $0.choreID == chore
        }?.occurrenceID)

        fixture.guestTransport.fetchError = CKError(.networkFailure)
        try await fixture.guest.withdrawAsNeededOccurrenceAfterRefreshing(
            choreID: chore, occurrenceID: occurrenceID
        )
        XCTAssertEqual(fixture.guest.pendingCount, 1)
        XCTAssertFalse(fixture.guest.dailyList().contains { $0.choreID == chore })

        let reopened = try HouseholdStore(
            repository: fixture.guestRepository, transport: fixture.guestTransport,
            clock: { fixture.family.clock.now }, automaticSync: false
        )
        XCTAssertFalse(reopened.dailyList().contains { $0.choreID == chore })
        XCTAssertEqual(reopened.nextAlternatingOwner(choreID: chore)?.id, owner.id)

        fixture.guestTransport.fetchError = nil
        try await reopened.synchronize()
        try await fixture.family.store.synchronize()
        XCTAssertEqual(reopened.pendingCount, 0)
        XCTAssertFalse(fixture.family.store.dailyList().contains { $0.choreID == chore })
        XCTAssertEqual(fixture.family.store.nextAlternatingOwner(choreID: chore)?.id, owner.id)
    }

    func testSchedulingModeEditsPreserveAlternatingTurnsAcrossInstallations() async throws {
        let fixture = try await connectedParentInstallation()
        let nora = try fixture.family.store.saveMember(name: "Nora", role: .child, avatar: .star)
        let participants = [fixture.family.hanna.id, fixture.family.alek.id, nora.id]
        let scheduledToAsNeeded = try fixture.family.store.saveChore(
            weekday: .monday, title: "Scheduled Switch", mode: .alternating,
            memberIDs: participants
        )
        let asNeededToScheduled = try fixture.family.store.saveChore(
            weekday: .monday, title: "As Needed Switch", mode: .alternating,
            memberIDs: participants, schedulingMode: .asNeeded
        )
        let scheduledOrder = try XCTUnwrap(fixture.family.store.snapshot.configuration(
            choreID: scheduledToAsNeeded, on: fixture.family.store.day
        )).memberIDs
        let asNeededOrder = try XCTUnwrap(fixture.family.store.snapshot.configuration(
            choreID: asNeededToScheduled, on: fixture.family.store.day
        )).memberIDs
        try fixture.family.store.activateAsNeededChore(choreID: asNeededToScheduled)
        try fixture.family.store.setCompletion(choreID: asNeededToScheduled, memberID: asNeededOrder[0],
                                               date: fixture.family.clock.now, state: .done)
        try await fixture.family.store.synchronize()
        try await fixture.guest.synchronize()

        try fixture.family.store.saveChore(
            choreID: scheduledToAsNeeded, weekday: .monday, title: "Scheduled Switch",
            mode: .alternating, memberIDs: scheduledOrder, schedulingMode: .asNeeded
        )
        try fixture.family.store.saveChore(
            choreID: asNeededToScheduled, weekday: .tuesday, title: "As Needed Switch",
            mode: .alternating, memberIDs: asNeededOrder, schedulingMode: .scheduled
        )
        try await fixture.family.store.synchronize()
        try await fixture.guest.synchronize()

        fixture.family.move(to: "2026-09-08T16:00:00Z")
        fixture.guest.refreshDate()
        XCTAssertEqual(fixture.family.store.nextAlternatingOwner(choreID: scheduledToAsNeeded)?.id,
                       scheduledOrder[1])
        XCTAssertEqual(fixture.guest.nextAlternatingOwner(choreID: scheduledToAsNeeded)?.id,
                       scheduledOrder[1])
        XCTAssertEqual(fixture.family.store.dailyList().first { $0.choreID == asNeededToScheduled }?.turnOwnerID,
                       asNeededOrder[1])
        XCTAssertEqual(fixture.guest.dailyList().first { $0.choreID == asNeededToScheduled }?.turnOwnerID,
                       asNeededOrder[1])
    }

    func testDeleteChoreAlsoDefeatsPendingTomorrowEdit() throws {
        let family = try TestFamily()
        let chore = try family.store.saveChore(
            weekday: .monday, title: "Original", mode: .particular,
            memberIDs: [family.hanna.id]
        )
        try family.store.saveChore(choreID: chore, weekday: .tuesday, title: "Edited",
                                   mode: .particular, memberIDs: [family.alek.id])
        try family.store.deleteChore(chore)
        family.move(to: "2026-09-08T16:00:00Z")

        XCTAssertTrue(family.store.snapshot.configuration(choreID: chore, on: family.store.day)?.isArchived == true)
        XCTAssertTrue(ChoreRules.visibleList(family.store.dailyList(), to: family.parent)
            .allSatisfy { $0.id != chore })
    }

    func testLateOfflineEditCannotResurrectDeletedChoreOnAnyDevice() throws {
        let family = try TestFamily()
        let chore = try family.store.saveChore(
            weekday: .monday, title: "Water Plants", mode: .particular,
            memberIDs: [family.hanna.id]
        )
        try family.store.setCompletion(choreID: chore, memberID: family.hanna.id,
                                       date: family.clock.now, state: .done)
        let oldRevision = try XCTUnwrap(family.store.snapshot.configuration(choreID: chore, on: family.store.day))
        try family.store.deleteChore(chore)
        let facts = try family.repository.facts(householdID: oldRevision.householdID)
        let lateRevision = ChoreRevision(
            id: UUID(), householdID: oldRevision.householdID, choreID: chore,
            weekday: .tuesday, effectiveDay: family.store.day,
            title: "Stale Offline Edit", notes: oldRevision.notes,
            category: oldRevision.category, mode: oldRevision.mode,
            memberIDs: oldRevision.memberIDs, isArchived: false,
            schedulingMode: oldRevision.schedulingMode
        )
        let lateEdit = HouseholdFact(
            id: UUID(), householdID: oldRevision.householdID,
            sequence: try XCTUnwrap(facts.map(\.sequence).max()) + 1,
            authorDeviceID: UUID(), authorMemberID: family.parent.id,
            body: .chore(lateRevision)
        )
        try family.repository.commit(facts: [lateEdit], uploaded: true)
        let merged = try HouseholdStore(repository: family.repository,
                                        clock: { family.clock.now }, automaticSync: false)
        XCTAssertNotEqual(merged.snapshot.configuration(choreID: chore, on: merged.day)?.id, lateRevision.id)
        XCTAssertTrue(merged.snapshot.configuration(choreID: chore, on: merged.day)?.isArchived == true)
        XCTAssertTrue(try family.repository.facts(householdID: oldRevision.householdID).contains { $0.id == lateEdit.id })
        XCTAssertTrue(ChoreRules.visibleList(merged.dailyList(), to: family.parent).allSatisfy { $0.id != chore })
        XCTAssertTrue(ChoreRules.visibleList(merged.dailyList(), to: family.hanna).allSatisfy { $0.id != chore })
        XCTAssertEqual(merged.allowanceWeek(for: family.hanna.id).items.first { $0.choreID == chore }?.state, .done)
        XCTAssertThrowsError(try merged.setCompletion(choreID: chore, memberID: family.hanna.id,
                                                       date: family.clock.now, state: .unmarked))
        XCTAssertThrowsError(try merged.saveChore(choreID: chore, weekday: .monday, title: "Restore",
                                                  mode: .particular, memberIDs: [family.hanna.id]))

        family.move(to: "2026-09-08T16:00:00Z")
        let onNextDay = try HouseholdStore(repository: family.repository,
                                           clock: { family.clock.now }, automaticSync: false)
        XCTAssertTrue(ChoreRules.visibleList(onNextDay.dailyList(), to: family.parent)
            .allSatisfy { $0.id != chore })
        XCTAssertTrue(onNextDay.snapshot.isChoreDeleted(chore, on: onNextDay.day))
    }

    func testCreatorOwnerDeletionIsPermanentAndAllowsNewFamily() async throws {
        let server = TestCloudServer()
        let transport = TestTransport(server: server, account: "owner")
        let family = try TestFamily(transport: transport)
        try await family.store.connect()
        let location = try XCTUnwrap(family.store.session.location)
        XCTAssertTrue(family.store.canDeleteFamily)

        try await family.store.deleteFamily()

        XCTAssertNil(server.zones[location.zoneName])
        XCTAssertEqual(server.accountMembershipLocks["owner"]?.state, .released)
        XCTAssertNil(family.store.household)
        XCTAssertFalse(family.store.hasFamilyDeletionNotice)
        let replacement = try HouseholdStore(repository: HouseholdRepository(inMemory: true),
                                              transport: transport,
                                              clock: { family.clock.now }, automaticSync: false)
        try await replacement.reconcileAccountMembershipLock()
        XCTAssertNil(replacement.household)
        XCTAssertTrue(replacement.hasUnavailableFamilyRecovery)
        try await replacement.resetUnavailableFamily()
        try replacement.createFamily(name: "New Family", parentName: "New Parent")
        XCTAssertEqual(replacement.household?.name, "New Family")
    }

    func testSameOwnerFirstInvitationBootstrapsReplacementFamilyAfterDeletion() async throws {
        let server = TestCloudServer()
        let diagnostics = FamilyTransitionDiagnostics()
        let transport = TestTransport(server: server, account: "owner",
                                      familyTransitionDiagnostics: diagnostics)
        let family = try TestFamily(transport: transport)
        let firstHouseholdID = try XCTUnwrap(family.store.household?.id)
        let firstInvitation = try await family.store.createChildInvitation(memberID: family.hanna.id)
        let firstEvents = diagnostics.events
        let firstLocation = try XCTUnwrap(family.store.session.location)
        let firstLock = try XCTUnwrap(server.accountMembershipLocks["owner"])

        XCTAssertEqual(firstInvitation.invitation.householdID, firstHouseholdID)
        XCTAssertEqual(firstLock.householdID, firstHouseholdID)
        XCTAssertEqual(firstLock.attemptID, family.store.session.accountMembershipLockAttemptID)
        XCTAssertEqual(firstLock.state, .active)

        try await family.store.deleteFamily()

        let releasedLock = try XCTUnwrap(server.accountMembershipLocks["owner"])
        XCTAssertNil(server.zones[firstLocation.zoneName])
        XCTAssertEqual(releasedLock.householdID, firstHouseholdID)
        XCTAssertEqual(releasedLock.attemptID, firstLock.attemptID)
        XCTAssertEqual(releasedLock.state, .released)
        XCTAssertEqual(releasedLock.claimBinding, firstLock.claimBinding)
        XCTAssertEqual(releasedLock.ownerAuthorityBinding, firstLock.ownerAuthorityBinding)
        XCTAssertEqual(server.lifecycleAuthorities[firstHouseholdID]?.state, .deleted)
        XCTAssertNil(family.store.household)
        XCTAssertFalse(family.store.hasFamilyDeletionNotice)

        try family.store.createFamily(name: "Replacement Family", parentName: "Replacement Parent")
        let replacementChild = try family.store.saveMember(name: "Replacement Child", role: .child, avatar: .star)
        try family.store.finishSetup()
        let replacementHouseholdID = try XCTUnwrap(family.store.household?.id)

        XCTAssertNotEqual(replacementHouseholdID, firstHouseholdID)
        XCTAssertNil(family.store.session.location)
        XCTAssertNil(family.store.session.accountMembershipLockAttemptID)

        let replacementInvitation = try await family.store.createChildInvitation(memberID: replacementChild.id)

        let replacementLocation = try XCTUnwrap(family.store.session.location)
        let replacementLock = try XCTUnwrap(server.accountMembershipLocks["owner"])
        let replacementZone = try XCTUnwrap(server.zones[replacementLocation.zoneName])
        XCTAssertEqual(server.createCalls, 2)
        XCTAssertEqual(replacementLock.householdID, replacementHouseholdID)
        XCTAssertNotEqual(replacementLock.attemptID, firstLock.attemptID)
        XCTAssertEqual(replacementLock.attemptID, family.store.session.accountMembershipLockAttemptID)
        XCTAssertEqual(replacementLock.state, .active)
        XCTAssertEqual(replacementLock.claimBinding,
                       AccountMembershipBinding.owner(householdID: replacementHouseholdID))
        XCTAssertEqual(replacementZone.owner, "owner")
        XCTAssertEqual(replacementInvitation.invitation.householdID, replacementHouseholdID)
        XCTAssertEqual(replacementInvitation.invitation.memberID, replacementChild.id)
        XCTAssertTrue(replacementZone.pendingInvitationParticipants
            .contains(replacementInvitation.invitation.cloudShareParticipantID))
        XCTAssertTrue(HouseholdSnapshot(facts: Array(replacementZone.facts.values)).invitations
            .contains(replacementInvitation.invitation))

        let events = diagnostics.events
        let initialPreflight = try XCTUnwrap(firstEvents.first { $0.stage == .preflight }?.preflight)
        XCTAssertNil(initialPreflight.lockState)
        XCTAssertEqual(initialPreflight.lockMatchesTargetHousehold, false)
        XCTAssertEqual(initialPreflight.lockMatchesOtherHousehold, false)
        XCTAssertEqual(initialPreflight.localLocationState, .absent)
        XCTAssertEqual(initialPreflight.cloudTargetZoneExists, false)
        XCTAssertEqual(initialPreflight.accountGenerationStable, true)

        let preflight = try XCTUnwrap(events.first { $0.stage == .preflight }?.preflight)
        XCTAssertEqual(preflight.lockState, .released)
        XCTAssertEqual(preflight.lockMatchesTargetHousehold, false)
        XCTAssertEqual(preflight.lockMatchesOtherHousehold, true)
        XCTAssertEqual(preflight.localLocationState, .absent)
        XCTAssertEqual(preflight.cloudTargetZoneExists, false)
        XCTAssertEqual(preflight.accountGenerationStable, true)

        let requiredStages: [FamilyTransitionDiagnosticStage] = [
            .invitationStart, .preflight, .participantLookup, .membershipLockAcquire,
            .membershipValidationTimeWrite, .zoneCreate, .lifecycleAuthorityPrepare,
            .journalFetch, .journalUpload,
            .membershipLockActivate, .validationTimeWrite, .shareFetch, .shareCreate,
            .participantCreate, .invitationAppend, .invitationFactUpload, .completed
        ]
        for (label, bootstrapEvents) in [("Family A", firstEvents), ("Family B", events)] {
            for stage in requiredStages {
                XCTAssertTrue(bootstrapEvents.contains { $0.stage == stage },
                              "\(label) is missing diagnostic stage \(stage.rawValue)")
            }
            let firstIndices = try requiredStages.map { stage in
                try XCTUnwrap(bootstrapEvents.firstIndex { $0.stage == stage },
                              "\(label) is missing diagnostic stage \(stage.rawValue)")
            }
            XCTAssertEqual(firstIndices, firstIndices.sorted(), "\(label) stage order changed")
        }

        for bootstrapEvents in [firstEvents, events] {
            let acquired = try XCTUnwrap(bootstrapEvents.first {
                $0.stage == .membershipLockAcquire && $0.outcome == .succeeded
            })
            XCTAssertEqual(acquired.lockState, .provisional)
            XCTAssertEqual(acquired.householdMatchesTarget, true)
            XCTAssertEqual(acquired.attemptMatchesExpected, true)
            XCTAssertEqual(acquired.participantMatchesExpected, true)
            XCTAssertEqual(acquired.accountGenerationStable, true)

            let activated = try XCTUnwrap(bootstrapEvents.first {
                $0.stage == .membershipLockActivate && $0.outcome == .succeeded
            })
            XCTAssertEqual(activated.lockState, .active)
            XCTAssertEqual(activated.householdMatchesTarget, true)
            XCTAssertEqual(activated.attemptMatchesExpected, true)
            XCTAssertEqual(activated.participantMatchesExpected, true)
            XCTAssertEqual(activated.accountGenerationStable, true)
        }
    }

    func testOwnerTransitionPreflightReadsBrokenStateWithoutMutationOrRetry() async throws {
        let server = TestCloudServer()
        let diagnostics = FamilyTransitionDiagnostics()
        let transport = TestTransport(server: server, account: "owner",
                                      familyTransitionDiagnostics: diagnostics)
        let family = try TestFamily(transport: transport)
        _ = try await family.store.createChildInvitation(memberID: family.hanna.id)
        try await family.store.deleteFamily()
        try family.store.createFamily(name: "Replacement Family", parentName: "Replacement Parent")
        let child = try family.store.saveMember(name: "Replacement Child", role: .child, avatar: .star)
        try family.store.finishSetup()
        let retryAfter = 17.0
        transport.invitationValidationTimeFailures = 1
        transport.invitationValidationTimeError = CKError(
            .serviceUnavailable,
            userInfo: [CKErrorRetryAfterKey: NSNumber(value: retryAfter)]
        )

        do {
            _ = try await family.store.createChildInvitation(memberID: child.id)
            XCTFail("The injected first invitation failure must be reported")
        } catch {
            XCTAssertEqual((error as? CKError)?.code, .serviceUnavailable)
        }

        let failure = try XCTUnwrap(diagnostics.events.first {
            $0.stage == .validationTimeWrite && $0.outcome == .failed
        })
        XCTAssertEqual(failure.cloudErrors, [FamilyTransitionCloudError(
            code: .serviceUnavailable,
            codeName: String(describing: CKError.Code.serviceUnavailable),
            source: .topLevel,
            retryAfterSeconds: retryAfter,
            count: 1
        )])

        let location = try XCTUnwrap(family.store.session.location)
        let lockBefore = try XCTUnwrap(server.accountMembershipLocks["owner"])
        let zoneBefore = try XCTUnwrap(server.zones[location.zoneName])
        let uploadsBefore = transport.uploadedIDs
        let createsBefore = server.createCalls
        let acquireWritesBefore = transport.accountLockAcquireMutationEnqueues
        let activationWritesBefore = transport.accountLockActivationMutationEnqueues
        let releaseWritesBefore = transport.accountLockMutationEnqueues
        let lifecycleWritesBefore = transport.lifecycleMutationEnqueues
        let validationTimeCallsBefore = transport.invitationValidationTimeCalls

        let collected = await family.store.collectOwnerTransitionPreflight()
        let snapshot = try XCTUnwrap(collected)

        XCTAssertEqual(snapshot.lockState, .active)
        XCTAssertEqual(snapshot.lockMatchesTargetHousehold, true)
        XCTAssertEqual(snapshot.lockMatchesOtherHousehold, false)
        XCTAssertEqual(snapshot.lockAttemptMatchesLocal, true)
        XCTAssertEqual(snapshot.lockBindingMatchesTargetOwner, true)
        XCTAssertEqual(snapshot.lockOwnerAuthorityMatchesTargetOwner, true)
        XCTAssertEqual(snapshot.lifecycleState, .active)
        XCTAssertEqual(snapshot.localLocationState, .ownerForTarget)
        XCTAssertEqual(snapshot.cloudTargetZoneExists, true)
        XCTAssertEqual(snapshot.accountMatchesLocalParticipant, true)
        XCTAssertEqual(snapshot.accountGenerationStable, true)
        XCTAssertEqual(snapshot.householdRootFactCount, 2)
        XCTAssertEqual(snapshot.memberFactCount, 2)
        XCTAssertEqual(snapshot.shareExists, false)
        XCTAssertEqual(snapshot.shareParticipantCount, 0)
        XCTAssertEqual(snapshot.invitationReferenceCount, 0)
        XCTAssertEqual(snapshot.invitationClaimCount, 0)
        XCTAssertEqual(snapshot.childMemberCount, 1)
        XCTAssertEqual(snapshot.childInvitationCount, 0)
        XCTAssertEqual(snapshot.childClaimCount, 0)
        XCTAssertEqual(snapshot.exactChildRecoveryBindingCount, 0)
        XCTAssertTrue(snapshot.cloudErrors.isEmpty)

        XCTAssertEqual(server.accountMembershipLocks["owner"], lockBefore)
        let zoneAfter = try XCTUnwrap(server.zones[location.zoneName])
        XCTAssertEqual(zoneAfter.facts, zoneBefore.facts)
        XCTAssertEqual(zoneAfter.shareExists, zoneBefore.shareExists)
        XCTAssertEqual(zoneAfter.pendingInvitationParticipants, zoneBefore.pendingInvitationParticipants)
        XCTAssertEqual(zoneAfter.participants, zoneBefore.participants)
        XCTAssertEqual(transport.uploadedIDs, uploadsBefore)
        XCTAssertEqual(server.createCalls, createsBefore)
        XCTAssertEqual(transport.accountLockAcquireMutationEnqueues, acquireWritesBefore)
        XCTAssertEqual(transport.accountLockActivationMutationEnqueues, activationWritesBefore)
        XCTAssertEqual(transport.accountLockMutationEnqueues, releaseWritesBefore)
        XCTAssertEqual(transport.lifecycleMutationEnqueues, lifecycleWritesBefore)
        XCTAssertEqual(transport.invitationValidationTimeCalls, validationTimeCallsBefore)
        XCTAssertEqual(transport.invitationValidationTimeFailures, 0)
    }

    func testFamilyTransitionCloudErrorSeparatesTopLevelAndPartialItemCodes() throws {
        let recordID = CKRecord.ID(recordName: "synthetic")
        let error = CKError(.partialFailure, userInfo: [
            CKErrorRetryAfterKey: NSNumber(value: 3),
            CKPartialErrorsByItemIDKey: [
                recordID: CKError(.serviceUnavailable,
                                  userInfo: [CKErrorRetryAfterKey: NSNumber(value: 11)])
            ]
        ])

        let values = FamilyTransitionDiagnostics.cloudErrors(from: error)

        XCTAssertEqual(values.count, 2)
        XCTAssertTrue(values.contains {
            $0.code == .partialFailure && $0.source == .topLevel && $0.retryAfterSeconds == 3
                && $0.count == 1
        })
        XCTAssertTrue(values.contains {
            $0.code == .serviceUnavailable && $0.source == .partialItem && $0.retryAfterSeconds == 11
                && $0.count == 1
        })
    }

    func testFamilyTransitionExportContainsOnlySafeComparisonsAndCounts() throws {
        let diagnostics = FamilyTransitionDiagnostics()
        let householdID = UUID()
        let attemptID = UUID()
        let participantID = "private-participant-value"
        diagnostics.begin(targetHouseholdID: householdID,
                          localAttemptID: attemptID,
                          localParticipantID: participantID)
        diagnostics.record(
            stage: .membershipLockAcquire,
            outcome: .succeeded,
            lock: AccountMembershipLock(
                householdID: householdID,
                attemptID: attemptID,
                state: .provisional,
                expiresAt: .distantFuture,
                claimBinding: AccountMembershipBinding.owner(householdID: householdID)
            ),
            participantID: participantID,
            accountGenerationStable: true,
            factCount: 4
        )
        diagnostics.finish(outcome: .failed, error: CKError(
            .serviceUnavailable,
            userInfo: [CKErrorRetryAfterKey: NSNumber(value: 9)]
        ))

        let export = diagnostics.exportLines().joined(separator: "\n")

        XCTAssertFalse(export.contains(householdID.uuidString))
        XCTAssertFalse(export.contains(attemptID.uuidString))
        XCTAssertFalse(export.contains(participantID))
        XCTAssertFalse(export.contains(AccountMembershipBinding.owner(householdID: householdID)))
        XCTAssertTrue(export.contains("householdMatchesTarget=true"))
        XCTAssertTrue(export.contains("attemptMatchesExpected=true"))
        XCTAssertTrue(export.contains("participantMatchesExpected=true"))
        XCTAssertTrue(export.contains("accountGenerationStable=true"))
        XCTAssertTrue(export.contains("factCount=4"))
        XCTAssertTrue(export.contains("cloudError="))
        XCTAssertTrue(export.contains(":\(CKError.Code.serviceUnavailable.rawValue):topLevel:"))
        XCTAssertTrue(export.contains("retryAfter=9.0"))
    }

    func testChildRecoveryPreflightReadsPrivateLockAndOldSharedZoneWithoutMutation() async throws {
        let server = TestCloudServer()
        let owner = try TestFamily(transport: TestTransport(server: server, account: "owner"))
        let invitation = try await owner.store.createChildInvitation(memberID: owner.hanna.id)
        let diagnostics = FamilyTransitionDiagnostics()
        let childTransport = TestTransport(server: server, account: "child",
                                           familyTransitionDiagnostics: diagnostics)
        let child = try HouseholdStore(repository: HouseholdRepository(inMemory: true),
                                       transport: childTransport,
                                       clock: { owner.clock.now }, automaticSync: false)
        try await child.redeemInvitation(invitation.qrPayload)
        let childLock = try XCTUnwrap(server.accountMembershipLocks["child"])
        let childUploads = childTransport.uploadedIDs
        let acquireWrites = childTransport.accountLockAcquireMutationEnqueues
        let activationWrites = childTransport.accountLockActivationMutationEnqueues
        let releaseWrites = childTransport.accountLockMutationEnqueues
        let lifecycleWrites = childTransport.lifecycleMutationEnqueues

        let visibleValue = await child.collectChildRecoveryPreflight()
        let visible = try XCTUnwrap(visibleValue)

        XCTAssertEqual(visible.furthestStage, .exactMembership)
        XCTAssertEqual(visible.result, .exactCommittedMembershipMatchesLock)
        XCTAssertEqual(visible.lockState, .active)
        XCTAssertEqual(visible.lockMatchesLocalHousehold, true)
        XCTAssertEqual(visible.lockAttemptMatchesLocal, true)
        XCTAssertEqual(visible.lockBindingMatchesLocal, true)
        XCTAssertEqual(visible.lockHasOwnerAuthorityBinding, true)
        XCTAssertEqual(visible.lifecycleState, .active)
        XCTAssertEqual(visible.localLocationState, .sharedForTarget)
        XCTAssertEqual(visible.accountMatchesLocalParticipant, true)
        XCTAssertEqual(visible.accountGenerationStable, true)
        XCTAssertEqual(visible.sharedZoneExists, true)
        XCTAssertEqual(visible.shareExists, true)
        XCTAssertEqual(visible.currentParticipantPresentOnShare, true)
        XCTAssertEqual(visible.currentParticipantCanWrite, true)
        XCTAssertEqual(visible.committedExactMembershipPresent, true)
        XCTAssertEqual(visible.exactMemberMatchesLocalSelection, true)
        XCTAssertEqual(visible.exactMemberRoleIsChild, true)
        XCTAssertEqual(visible.exactBindingMatchesLock, true)
        XCTAssertTrue(visible.authoritativeValidationSkipped)
        XCTAssertFalse(visible.productionResolveCompleted)
        XCTAssertTrue(visible.cloudErrors.isEmpty)
        XCTAssertEqual(server.accountMembershipLocks["child"], childLock)
        XCTAssertEqual(childTransport.uploadedIDs, childUploads)
        XCTAssertEqual(childTransport.accountLockAcquireMutationEnqueues, acquireWrites)
        XCTAssertEqual(childTransport.accountLockActivationMutationEnqueues, activationWrites)
        XCTAssertEqual(childTransport.accountLockMutationEnqueues, releaseWrites)
        XCTAssertEqual(childTransport.lifecycleMutationEnqueues, lifecycleWrites)

        try await owner.store.deleteFamily()
        let missingValue = await child.collectChildRecoveryPreflight()
        let missing = try XCTUnwrap(missingValue)

        XCTAssertEqual(missing.furthestStage, .sharedZone)
        XCTAssertEqual(missing.result, .sharedZoneMissing)
        XCTAssertEqual(missing.lockState, .active)
        XCTAssertEqual(missing.lockMatchesLocalHousehold, true)
        XCTAssertEqual(missing.lockAttemptMatchesLocal, true)
        XCTAssertEqual(missing.lockBindingMatchesLocal, true)
        XCTAssertEqual(missing.lockHasOwnerAuthorityBinding, true)
        XCTAssertEqual(missing.lifecycleState, .deleted)
        XCTAssertEqual(missing.localLocationState, .sharedForTarget)
        XCTAssertEqual(missing.sharedZoneExists, false)
        XCTAssertFalse(missing.productionResolveCompleted)
        XCTAssertEqual(server.accountMembershipLocks["child"], childLock)
        XCTAssertEqual(childTransport.uploadedIDs, childUploads)
        XCTAssertEqual(childTransport.accountLockAcquireMutationEnqueues, acquireWrites)
        XCTAssertEqual(childTransport.accountLockActivationMutationEnqueues, activationWrites)
        XCTAssertEqual(childTransport.accountLockMutationEnqueues, releaseWrites)
        XCTAssertEqual(childTransport.lifecycleMutationEnqueues, lifecycleWrites)
    }

    func testSuspendedFamilyDeletionCannotClearReplacementFamily() async throws {
        let server = TestCloudServer()
        let transport = TestTransport(server: server, account: "owner")
        let family = try TestFamily(transport: transport)
        try await family.store.connect()
        let deletedHouseholdID = try XCTUnwrap(family.store.household?.id)
        let suspended = expectation(description: "Family deletion suspended")
        var resume: CheckedContinuation<Void, Never>?
        transport.beforeDeleteFamilyData = {
            await withCheckedContinuation { continuation in
                resume = continuation
                suspended.fulfill()
            }
        }
        let deletion = Task { try await family.store.deleteFamily() }
        await fulfillment(of: [suspended], timeout: 5)

        XCTAssertThrowsError(try family.store.resetLocalData()) { error in
            XCTAssertEqual(error as? HouseholdError, .pendingChanges)
        }
        resume?.resume()
        try await deletion.value

        XCTAssertEqual(server.lifecycleAuthorities[deletedHouseholdID]?.state, .deleted)
        XCTAssertEqual(server.accountMembershipLocks["owner"]?.state, .released)
        XCTAssertNil(family.store.household)

        try family.store.createFamily(name: "Replacement Family", parentName: "Replacement Parent")
        let replacementSession = family.store.session
        let replacementFacts = family.store.snapshot

        XCTAssertEqual(family.store.session, replacementSession)
        XCTAssertEqual(family.store.snapshot, replacementFacts)
        XCTAssertEqual(family.store.household?.name, "Replacement Family")
        XCTAssertEqual(try family.repository.session(), replacementSession)
    }

    func testDeleteFamilyRequiresCreatorAndCloudOwner() async throws {
        let fixture = try await connectedParentInstallation()
        let secondParent = try fixture.family.store.saveMember(name: "Second Parent", role: .parent, avatar: .sun)
        fixture.family.move(to: "2026-09-08T16:00:00Z")
        try fixture.family.store.selectProfile(secondParent.id)
        XCTAssertFalse(fixture.family.store.canDeleteFamily)
        do { try await fixture.family.store.deleteFamily(); XCTFail("Another parent must not delete the family") }
        catch { XCTAssertEqual(error as? HouseholdError, .permission) }

        XCTAssertFalse(fixture.guest.canDeleteFamily)
        do { try await fixture.guest.deleteFamily(); XCTFail("A shared participant must not delete the family") }
        catch { XCTAssertEqual(error as? HouseholdError, .permission) }
        XCTAssertNotNil(fixture.server.zones[fixture.family.store.session.location!.zoneName])
    }

    func testDeleteFamilyRetriesCloudAndMembershipFailuresWithoutFalseSuccess() async throws {
        let server = TestCloudServer()
        let transport = TestTransport(server: server, account: "owner")
        let family = try TestFamily(transport: transport)
        try await family.store.connect()
        let location = try XCTUnwrap(family.store.session.location)
        transport.deleteFamilyFailures = 1

        do { try await family.store.deleteFamily(); XCTFail("Network failure must be reported") }
        catch { XCTAssertEqual((error as? CKError)?.code, .networkFailure) }
        XCTAssertNotNil(family.store.household)
        XCTAssertNotNil(server.zones[location.zoneName])
        XCTAssertEqual(server.accountMembershipLocks["owner"]?.state, .active)

        transport.accountLockReleaseFailures = 1
        do { try await family.store.deleteFamily(); XCTFail("Membership cleanup failure must be reported") }
        catch { XCTAssertEqual((error as? CKError)?.code, .networkFailure) }
        XCTAssertNotNil(family.store.household)
        XCTAssertNil(server.zones[location.zoneName])
        XCTAssertEqual(server.accountMembershipLocks["owner"]?.state, .active)

        let relaunched = try HouseholdStore(repository: family.repository, transport: transport,
                                             clock: { family.clock.now }, automaticSync: false)
        XCTAssertTrue(relaunched.canDeleteFamily)
        try await relaunched.deleteFamily()
        XCTAssertNil(relaunched.household)
        XCTAssertEqual(server.accountMembershipLocks["owner"]?.state, .released)
        XCTAssertEqual(transport.deleteFamilyAttempts, 3)
    }

    func testDeleteFamilyRetryAfterReleasedLockFinishesLocalCleanup() async throws {
        let server = TestCloudServer()
        let transport = TestTransport(server: server, account: "owner")
        let family = try TestFamily(transport: transport)
        try await family.store.connect()
        let resetter = TestAccountLocalDataResetter()
        let deleting = try HouseholdStore(
            repository: family.repository,
            transport: transport,
            clock: { family.clock.now },
            automaticSync: false,
            localDataResetter: resetter
        )
        resetter.error = CKError(.networkFailure)
        let releaseWrites = transport.accountLockMutationEnqueues

        do { try await deleting.deleteFamily(); XCTFail("Local cleanup failure must be reported") }
        catch { XCTAssertEqual((error as? CKError)?.code, .networkFailure) }

        let releasedLock = try XCTUnwrap(server.accountMembershipLocks["owner"])
        XCTAssertEqual(releasedLock.state, .released)
        XCTAssertEqual(transport.accountLockMutationEnqueues, releaseWrites + 1)
        XCTAssertEqual(deleting.session.pendingFamilyDeletion, true)
        XCTAssertNotNil(deleting.household)

        var modifiedLock = releasedLock
        modifiedLock.claimBinding = "different-owner-claim"
        server.accountMembershipLocks["owner"] = modifiedLock
        resetter.error = nil
        let relaunched = try HouseholdStore(
            repository: family.repository,
            transport: transport,
            clock: { family.clock.now },
            automaticSync: false,
            localDataResetter: resetter
        )
        do { try await relaunched.deleteFamily(); XCTFail("Modified released lock must be refused") }
        catch { XCTAssertEqual(error as? HouseholdError, .accountMembershipConflict) }
        XCTAssertNotNil(relaunched.household)

        server.accountMembershipLocks["owner"] = releasedLock
        try await relaunched.deleteFamily()

        XCTAssertNil(relaunched.household)
        XCTAssertEqual(server.accountMembershipLocks["owner"], releasedLock)
        XCTAssertEqual(transport.accountLockMutationEnqueues, releaseWrites + 1)
    }

    func testDeletingIntentAndRevocationDoNotReleaseChildLock() async throws {
        let server = TestCloudServer()
        let ownerTransport = TestTransport(server: server, account: "owner")
        let family = try TestFamily(transport: ownerTransport)
        let invitation = try await family.store.createChildInvitation(memberID: family.hanna.id)
        let childAccount = "child"
        let child = try HouseholdStore(repository: HouseholdRepository(inMemory: true),
                                       transport: TestTransport(server: server, account: childAccount),
                                       clock: { family.clock.now }, automaticSync: false)
        try await child.redeemInvitation(invitation.qrPayload)
        let householdID = try XCTUnwrap(family.store.household?.id)
        let location = try XCTUnwrap(family.store.session.location)
        let childLock = try XCTUnwrap(server.accountMembershipLocks[childAccount])
        ownerTransport.deleteFamilyFailures = 1

        do { try await family.store.deleteFamily(); XCTFail("Zone deletion failure must be reported") }
        catch { XCTAssertEqual((error as? CKError)?.code, .networkFailure) }

        XCTAssertEqual(server.lifecycleAuthorities[householdID]?.state, .deleting)
        XCTAssertNotNil(server.zones[location.zoneName])
        server.zones[location.zoneName]?.participants.remove(childAccount)
        let reinstalled = try HouseholdStore(repository: HouseholdRepository(inMemory: true),
                                             transport: TestTransport(server: server, account: childAccount),
                                             clock: { family.clock.now }, automaticSync: false)
        do {
            try await reinstalled.reconcileAccountMembershipLock()
            XCTFail("Revocation must not turn deleting intent into terminal deletion")
        } catch {
            XCTAssertEqual(error as? HouseholdError, .invitationUnavailable)
        }
        XCTAssertEqual(server.accountMembershipLocks[childAccount], childLock)
        XCTAssertTrue(reinstalled.requiresMembershipRecovery)
        XCTAssertFalse(reinstalled.hasFamilyDeletionNotice)
        XCTAssertFalse(reinstalled.hasUnavailableFamilyRecovery)

        try await family.store.deleteFamily()
        XCTAssertEqual(server.lifecycleAuthorities[householdID]?.state, .deleted)
    }

    func testDeletingIntentAfterZoneDeletionWaitsForOwnerFinalization() async throws {
        let server = TestCloudServer()
        let ownerTransport = TestTransport(server: server, account: "owner")
        let family = try TestFamily(transport: ownerTransport)
        let invitation = try await family.store.createChildInvitation(memberID: family.hanna.id)
        let childAccount = "child"
        var installedChild: HouseholdStore? = try HouseholdStore(
            repository: HouseholdRepository(inMemory: true),
            transport: TestTransport(server: server, account: childAccount),
            clock: { family.clock.now }, automaticSync: false
        )
        try await installedChild?.redeemInvitation(invitation.qrPayload)
        let householdID = try XCTUnwrap(family.store.household?.id)
        let location = try XCTUnwrap(family.store.session.location)
        let childLock = try XCTUnwrap(server.accountMembershipLocks[childAccount])
        ownerTransport.lifecycleFinalizeFailures = 1

        do { try await family.store.deleteFamily(); XCTFail("Lifecycle finalization failure must be reported") }
        catch { XCTAssertEqual((error as? CKError)?.code, .networkFailure) }
        XCTAssertNil(server.zones[location.zoneName])
        XCTAssertEqual(server.lifecycleAuthorities[householdID]?.state, .deleting)
        installedChild = nil

        let reinstalled = try HouseholdStore(repository: HouseholdRepository(inMemory: true),
                                             transport: TestTransport(server: server, account: childAccount),
                                             clock: { family.clock.now }, automaticSync: false)
        do {
            try await reinstalled.reconcileAccountMembershipLock()
            XCTFail("Deleting authority must not release the child lock")
        } catch {
            XCTAssertEqual(error as? HouseholdError, .invitationUnavailable)
        }
        XCTAssertEqual(server.accountMembershipLocks[childAccount], childLock)
        XCTAssertTrue(reinstalled.requiresMembershipRecovery)
        XCTAssertFalse(reinstalled.hasFamilyDeletionNotice)
        XCTAssertFalse(reinstalled.hasUnavailableFamilyRecovery)

        try await family.store.deleteFamily()
        XCTAssertNil(family.store.household)
        XCTAssertEqual(server.lifecycleAuthorities[householdID]?.state, .deleted)
        XCTAssertEqual(server.accountMembershipLocks["owner"]?.state, .released)

        try await reinstalled.reconcileAccountMembershipLock()
        let released = try XCTUnwrap(server.accountMembershipLocks[childAccount])
        XCTAssertEqual(released.state, .released)
        XCTAssertEqual(released.householdID, childLock.householdID)
        XCTAssertEqual(released.attemptID, childLock.attemptID)
        XCTAssertEqual(released.claimBinding, childLock.claimBinding)
        XCTAssertEqual(released.ownerAuthorityBinding, childLock.ownerAuthorityBinding)
        XCTAssertFalse(reinstalled.requiresMembershipRecovery)
        XCTAssertTrue(reinstalled.hasUnavailableFamilyRecovery)
        XCTAssertEqual(reinstalled.unavailableFamilyReason, .deleted)
    }

    func testChildRecoveryPreflightKeepsFailedReadsUnknown() async throws {
        let server = TestCloudServer()
        let owner = try TestFamily(transport: TestTransport(server: server, account: "owner"))
        let invitation = try await owner.store.createChildInvitation(memberID: owner.hanna.id)
        let transport = TestTransport(server: server, account: "child")
        let child = try HouseholdStore(repository: HouseholdRepository(inMemory: true), transport: transport,
                                       clock: { owner.clock.now }, automaticSync: false)
        try await child.redeemInvitation(invitation.qrPayload)

        transport.preflightAccountLockReadError = CKError(.networkFailure)
        let lockUnavailableValue = await child.collectChildRecoveryPreflight()
        let lockUnavailable = try XCTUnwrap(lockUnavailableValue)
        XCTAssertEqual(lockUnavailable.result, .membershipLockUnavailable)
        XCTAssertNil(lockUnavailable.lockState)
        XCTAssertEqual(lockUnavailable.cloudErrors.map(\.code), [.networkFailure])

        transport.preflightAccountLockReadError = nil
        transport.preflightSharedZoneReadError = CKError(.permissionFailure)
        let zoneUnavailableValue = await child.collectChildRecoveryPreflight()
        let zoneUnavailable = try XCTUnwrap(zoneUnavailableValue)
        XCTAssertEqual(zoneUnavailable.result, .sharedZoneUnavailable)
        XCTAssertNil(zoneUnavailable.sharedZoneExists)
        XCTAssertEqual(zoneUnavailable.cloudErrors.map(\.code), [.permissionFailure])
    }

    func testForgedDeletionAuthorityCannotReleaseChildLock() async throws {
        let server = TestCloudServer()
        let family = try TestFamily(transport: TestTransport(server: server, account: "owner"))
        let invitation = try await family.store.createChildInvitation(memberID: family.hanna.id)
        let childAccount = "child"
        let child = try HouseholdStore(repository: HouseholdRepository(inMemory: true),
                                       transport: TestTransport(server: server, account: childAccount),
                                       clock: { family.clock.now }, automaticSync: false)
        try await child.redeemInvitation(invitation.qrPayload)
        let householdID = try XCTUnwrap(family.store.household?.id)
        let location = try XCTUnwrap(family.store.session.location)
        let lock = try XCTUnwrap(server.accountMembershipLocks[childAccount])
        server.zones.removeValue(forKey: location.zoneName)
        server.lifecycleAuthorities[householdID] = TestCloudServer.LifecycleAuthority(
            state: .deleted,
            creator: "attacker",
            lastModifier: "attacker"
        )

        let reinstalled = try HouseholdStore(repository: HouseholdRepository(inMemory: true),
                                             transport: TestTransport(server: server, account: childAccount),
                                             clock: { family.clock.now }, automaticSync: false)
        do {
            try await reinstalled.reconcileAccountMembershipLock()
            XCTFail("Forged lifecycle authority must not release the lock")
        } catch {
            XCTAssertEqual(error as? HouseholdError, .accountMembershipConflict)
        }
        XCTAssertEqual(server.accountMembershipLocks[childAccount], lock)
        XCTAssertTrue(reinstalled.requiresMembershipRecovery)
        XCTAssertFalse(reinstalled.hasUnavailableFamilyRecovery)
    }

    func testLifecycleReadFailureRetainsChildLock() async throws {
        for lifecycleError in [CKError(.networkFailure), CKError(.permissionFailure)] {
            let server = TestCloudServer()
            let family = try TestFamily(transport: TestTransport(server: server, account: "owner"))
            let invitation = try await family.store.createChildInvitation(memberID: family.hanna.id)
            let childAccount = "child-\(lifecycleError.code.rawValue)"
            let childTransport = TestTransport(server: server, account: childAccount)
            let child = try HouseholdStore(repository: HouseholdRepository(inMemory: true),
                                           transport: childTransport,
                                           clock: { family.clock.now }, automaticSync: false)
            try await child.redeemInvitation(invitation.qrPayload)
            let location = try XCTUnwrap(family.store.session.location)
            let lock = try XCTUnwrap(server.accountMembershipLocks[childAccount])
            server.zones.removeValue(forKey: location.zoneName)
            childTransport.lifecycleStateError = lifecycleError
            let reinstalled = try HouseholdStore(repository: HouseholdRepository(inMemory: true),
                                                 transport: childTransport,
                                                 clock: { family.clock.now }, automaticSync: false)

            do { try await reinstalled.reconcileAccountMembershipLock(); XCTFail("Lifecycle read must fail") }
            catch { XCTAssertEqual((error as? CKError)?.code, lifecycleError.code) }
            XCTAssertEqual(server.accountMembershipLocks[childAccount], lock)
            XCTAssertTrue(reinstalled.requiresMembershipRecovery)
            XCTAssertFalse(reinstalled.hasFamilyDeletionNotice)
            XCTAssertFalse(reinstalled.hasUnavailableFamilyRecovery)
        }
    }

    func testCompletedCloudDeletionOffersSuccessfulLocalCleanup() async throws {
        let server = TestCloudServer()
        let transport = TestTransport(server: server, account: "owner")
        let family = try TestFamily(transport: transport)
        try await family.store.connect()
        let location = try XCTUnwrap(family.store.session.location)
        transport.accountLockReleaseFailures = 2

        do { try await family.store.deleteFamily(); XCTFail("Membership cleanup must fail") }
        catch { XCTAssertEqual((error as? CKError)?.code, .networkFailure) }
        XCTAssertNil(server.zones[location.zoneName])
        XCTAssertEqual(family.store.session.pendingFamilyDeletion, true)
        let relaunched = try HouseholdStore(repository: family.repository, transport: transport,
                                             clock: { family.clock.now }, automaticSync: false)

        do { try await relaunched.deleteFamily(); XCTFail("Membership cleanup must still fail") }
        catch { XCTAssertEqual((error as? CKError)?.code, .networkFailure) }
        XCTAssertTrue(relaunched.canDeleteFamily)
        XCTAssertEqual(server.accountMembershipLocks["owner"]?.state, .active)

        try await relaunched.deleteFamily()
        XCTAssertNil(relaunched.household)
        XCTAssertFalse(relaunched.hasFamilyDeletionNotice)
        XCTAssertEqual(server.accountMembershipLocks["owner"]?.state, .released)
    }

    func testPermissionFailureDoesNotExposeUnconfirmedFamilyDeletionRetry() async throws {
        let server = TestCloudServer()
        let transport = TestTransport(server: server, account: "owner")
        let family = try TestFamily(transport: transport)
        try await family.store.connect()
        let location = try XCTUnwrap(family.store.session.location)
        transport.fetchError = CKError(.permissionFailure)

        do { try await family.store.synchronize(); XCTFail("Permission failure must be reported") }
        catch { XCTAssertEqual((error as? CKError)?.code, .permissionFailure) }

        XCTAssertTrue(family.store.familyAccessLost)
        XCTAssertNil(family.store.session.pendingFamilyDeletion)
        XCTAssertFalse(family.store.canFinishDeletingFamily)
        XCTAssertFalse(family.store.hasFamilyDeletionNotice)
        XCTAssertNotNil(server.zones[location.zoneName])
        XCTAssertEqual(server.accountMembershipLocks["owner"]?.state, .active)
    }

    func testInvitedDeviceDetectsDeletedFamilyAndCannotResurrectIt() async throws {
        let fixture = try await connectedParentInstallation()
        let location = try XCTUnwrap(fixture.family.store.session.location)
        let householdID = location.householdID
        let guestLock = try XCTUnwrap(fixture.server.accountMembershipLocks["guest"])
        try await fixture.family.store.deleteFamily()
        fixture.guestTransport.fetchError = CKError(.permissionFailure)

        try await fixture.guest.synchronize()
        XCTAssertEqual(fixture.guest.household?.id, householdID)
        XCTAssertFalse(fixture.guest.familyAccessLost)
        XCTAssertTrue(fixture.guest.cloudIsReadOnly)
        XCTAssertFalse(fixture.guest.requiresMembershipRecovery)
        XCTAssertFalse(fixture.guest.isCheckingAccountMembership)
        XCTAssertFalse(fixture.guest.hasFamilyDeletionNotice)
        XCTAssertTrue(fixture.guest.hasUnavailableFamilyRecovery)
        XCTAssertEqual(fixture.guest.unavailableFamilyReason, .deleted)
        XCTAssertFalse(try fixture.guestRepository.facts(householdID: householdID).isEmpty)
        XCTAssertNil(fixture.server.zones[location.zoneName])
        let released = try XCTUnwrap(fixture.server.accountMembershipLocks["guest"])
        XCTAssertEqual(released.state, .released)
        XCTAssertEqual(released.householdID, guestLock.householdID)
        XCTAssertEqual(released.attemptID, guestLock.attemptID)
        XCTAssertEqual(released.claimBinding, guestLock.claimBinding)
        XCTAssertEqual(released.ownerAuthorityBinding, guestLock.ownerAuthorityBinding)

        let relaunched = try HouseholdStore(repository: fixture.guestRepository,
                                            transport: fixture.guestTransport,
                                            clock: { fixture.family.clock.now }, automaticSync: false)
        try await relaunched.reconcileAccountMembershipLock()
        XCTAssertEqual(relaunched.household?.id, householdID)
        XCTAssertTrue(relaunched.hasUnavailableFamilyRecovery)
        try await relaunched.resetUnavailableFamily()
        XCTAssertNil(relaunched.household)
        XCTAssertFalse(relaunched.hasUnavailableFamilyRecovery)
        XCTAssertFalse(relaunched.requiresMembershipRecovery)

        try relaunched.createFamily(name: "Guest New Family", parentName: "Guest Parent")
        XCTAssertEqual(relaunched.household?.name, "Guest New Family")
        XCTAssertNil(fixture.server.zones[location.zoneName])
    }

    func testParentDeleteAllDataWaitsForExistingChildResetThenAllowsFreshCreation() async throws {
        let server = TestCloudServer()
        let owner = try TestFamily(transport: TestTransport(server: server, account: "owner"))
        let invitation = try await owner.store.createChildInvitation(memberID: owner.hanna.id)
        let childRepository = try HouseholdRepository(inMemory: true)
        let childTransport = TestTransport(server: server, account: "child")
        let child = try HouseholdStore(
            repository: childRepository,
            transport: childTransport,
            clock: { owner.clock.now },
            automaticSync: false
        )
        try await child.redeemInvitation(invitation.qrPayload)
        let oldHouseholdID = try XCTUnwrap(owner.store.household?.id)
        let oldLocation = try XCTUnwrap(owner.store.session.location)
        let oldChildLock = try XCTUnwrap(server.accountMembershipLocks["child"])

        try await owner.store.deleteAllFamilyData()
        childTransport.fetchError = CKError(.zoneNotFound)
        try await child.synchronize()

        XCTAssertNil(owner.store.household)
        XCTAssertTrue(try owner.repository.facts(householdID: oldHouseholdID).isEmpty)
        XCTAssertEqual(server.lifecycleAuthorities[oldHouseholdID]?.state, .deleted)
        XCTAssertNil(server.zones[oldLocation.zoneName])
        XCTAssertTrue(child.hasUnavailableFamilyRecovery)
        XCTAssertEqual(child.unavailableFamilyReason, .deleted)
        XCTAssertEqual(child.household?.id, oldHouseholdID)
        XCTAssertFalse(try childRepository.facts(householdID: oldHouseholdID).isEmpty)
        let released = try XCTUnwrap(server.accountMembershipLocks["child"])
        XCTAssertEqual(released.state, .released)
        XCTAssertEqual(released.householdID, oldChildLock.householdID)
        XCTAssertEqual(released.attemptID, oldChildLock.attemptID)

        do {
            try await child.redeemInvitation(invitation.qrPayload)
            XCTFail("A stale invitation must stay blocked while reset is pending")
        } catch {
            XCTAssertEqual(error as? HouseholdError, .pendingChanges)
        }
        try await child.resetUnavailableFamily()

        XCTAssertNil(child.household)
        XCTAssertFalse(child.hasUnavailableFamilyRecovery)
        XCTAssertTrue(try childRepository.facts(householdID: oldHouseholdID).isEmpty)
        do {
            try await child.redeemInvitation(invitation.qrPayload)
            XCTFail("A deleted family's stale invitation must not survive Reset App")
        } catch {
            XCTAssertEqual(error as? HouseholdError, .invitation)
        }
        try child.createFamily(name: "Fresh Family", parentName: "Fresh Parent")
        XCTAssertNotEqual(child.household?.id, oldHouseholdID)
    }

    func testAuthoritativeRevocationOffersResetAndNewInvitationReplacesOnlyOldGeneration() async throws {
        let server = TestCloudServer()
        let first = try TestFamily(transport: TestTransport(server: server, account: "first-owner"))
        let firstInvitation = try await first.store.createChildInvitation(memberID: first.hanna.id)
        let childTransport = TestTransport(server: server, account: "child")
        let child = try HouseholdStore(
            repository: HouseholdRepository(inMemory: true),
            transport: childTransport,
            clock: { first.clock.now },
            automaticSync: false
        )
        try await child.redeemInvitation(firstInvitation.qrPayload)
        let oldLock = try XCTUnwrap(server.accountMembershipLocks["child"])
        let oldLocation = try XCTUnwrap(child.session.location)

        try await first.store.revokeInvitation(firstInvitation.invitation)
        try await child.synchronize()

        XCTAssertFalse(try XCTUnwrap(server.zones[oldLocation.zoneName]).participants.contains("child"))
        XCTAssertTrue(child.hasUnavailableFamilyRecovery)
        XCTAssertEqual(child.unavailableFamilyReason, .membershipRevoked)
        XCTAssertEqual(server.accountMembershipLocks["child"]?.state, .released)
        try await child.resetUnavailableFamily()

        let second = try TestFamily(transport: TestTransport(server: server, account: "second-owner"))
        let secondInvitation = try await second.store.createChildInvitation(memberID: second.hanna.id)
        try await child.redeemInvitation(secondInvitation.qrPayload)

        let replacement = try XCTUnwrap(server.accountMembershipLocks["child"])
        XCTAssertEqual(child.household?.id, second.store.household?.id)
        XCTAssertEqual(child.selectedMember?.id, second.hanna.id)
        XCTAssertNotEqual(replacement.householdID, oldLock.householdID)
        XCTAssertNotEqual(replacement.attemptID, oldLock.attemptID)
        XCTAssertEqual(replacement.state, .active)
    }

    func testRevocationAuthorityFailuresRemainReconnectOnlyAndPreserveMembership() async throws {
        let server = TestCloudServer()
        let ownerTransport = TestTransport(server: server, account: "owner")
        let family = try TestFamily(transport: ownerTransport)
        let invitation = try await family.store.createChildInvitation(memberID: family.hanna.id)
        let childTransport = TestTransport(server: server, account: "child")
        let child = try HouseholdStore(
            repository: HouseholdRepository(inMemory: true),
            transport: childTransport,
            clock: { family.clock.now },
            automaticSync: false
        )
        try await child.redeemInvitation(invitation.qrPayload)
        let location = try XCTUnwrap(child.session.location)
        let lock = try XCTUnwrap(server.accountMembershipLocks["child"])

        ownerTransport.membershipRevocationPublishError = CKError(.networkFailure)
        do {
            try await family.store.revokeInvitation(invitation.invitation)
            XCTFail("Revocation must not remove access without durable authority")
        } catch {
            XCTAssertEqual((error as? CKError)?.code, .networkFailure)
        }
        XCTAssertTrue(try XCTUnwrap(server.zones[location.zoneName]).participants.contains("child"))
        XCTAssertFalse(family.store.snapshot.isInvitationRevoked(invitation.invitation.id))

        server.zones[location.zoneName]?.participants.remove("child")
        childTransport.membershipRevocationStateError = CKError(.networkFailure)
        do {
            try await child.synchronize()
            XCTFail("Missing access must remain a reconnect error without revocation authority")
        } catch {
            XCTAssertEqual((error as? CKError)?.code, .permissionFailure)
        }

        XCTAssertTrue(child.familyAccessLost)
        XCTAssertFalse(child.hasUnavailableFamilyRecovery)
        XCTAssertEqual(server.accountMembershipLocks["child"], lock)
        XCTAssertEqual(child.household?.id, family.store.household?.id)
    }

    func testReconciliationConfirmsDeletedFamilyAfterPermissionFailure() async throws {
        let fixture = try await connectedParentInstallation()
        let householdID = try XCTUnwrap(fixture.family.store.household?.id)
        try await fixture.family.store.deleteFamily()
        fixture.guestTransport.fetchError = CKError(.permissionFailure)

        try await fixture.guest.reconcileAccountMembershipLock()

        XCTAssertEqual(fixture.guest.household?.id, householdID)
        XCTAssertTrue(fixture.guest.hasUnavailableFamilyRecovery)
        XCTAssertEqual(fixture.guest.unavailableFamilyReason, .deleted)
        XCTAssertFalse(try fixture.guestRepository.facts(householdID: householdID).isEmpty)
        XCTAssertEqual(fixture.server.accountMembershipLocks["guest"]?.state, .released)

        try await fixture.guest.resetUnavailableFamily()
        XCTAssertNil(fixture.guest.household)
        XCTAssertTrue(try fixture.guestRepository.facts(householdID: householdID).isEmpty)
    }

    func testReinstalledChildCannotRecoverDeletedFamilyAndCanJoinNewInvitation() async throws {
        let server = TestCloudServer()
        let oldFamily = try TestFamily(transport: TestTransport(server: server, account: "old-owner"))
        let oldInvitation = try await oldFamily.store.createChildInvitation(memberID: oldFamily.hanna.id)
        let childAccount = "reinstalled-child"
        var installedChild: HouseholdStore? = try HouseholdStore(
            repository: HouseholdRepository(inMemory: true),
            transport: TestTransport(server: server, account: childAccount),
            clock: { oldFamily.clock.now }, automaticSync: false
        )
        try await installedChild?.redeemInvitation(oldInvitation.qrPayload)
        let oldHouseholdID = try XCTUnwrap(oldFamily.store.household?.id)
        let oldLocation = try XCTUnwrap(oldFamily.store.session.location)
        XCTAssertEqual(installedChild?.household?.id, oldHouseholdID)
        XCTAssertEqual(server.accountMembershipLocks[childAccount]?.state, .active)

        try await oldFamily.store.deleteFamily()
        installedChild = nil

        let reinstalledChild = try HouseholdStore(
            repository: HouseholdRepository(inMemory: true),
            transport: TestTransport(server: server, account: childAccount),
            clock: { oldFamily.clock.now }, automaticSync: false
        )
        try await reinstalledChild.reconcileAccountMembershipLock()

        XCTAssertNil(server.zones[oldLocation.zoneName])
        XCTAssertEqual(server.accountMembershipLocks[childAccount]?.householdID, oldHouseholdID)
        XCTAssertEqual(server.accountMembershipLocks[childAccount]?.state, .released)
        XCTAssertFalse(reinstalledChild.requiresMembershipRecovery)
        XCTAssertNil(reinstalledChild.household)
        XCTAssertTrue(reinstalledChild.hasUnavailableFamilyRecovery)
        XCTAssertEqual(reinstalledChild.unavailableFamilyReason, .deleted)
        let recoveredFamilies = try await reinstalledChild.discoverFamilies()
        XCTAssertTrue(recoveredFamilies.isEmpty)
        do {
            try await reinstalledChild.redeemInvitation(oldInvitation.qrPayload)
            XCTFail("Reset must be required before accepting another invitation")
        } catch {
            XCTAssertEqual(error as? HouseholdError, .pendingChanges)
        }
        XCTAssertNil(reinstalledChild.household)
        XCTAssertNil(reinstalledChild.session.pendingInvitationPackage)

        try await reinstalledChild.resetUnavailableFamily()
        XCTAssertFalse(reinstalledChild.hasUnavailableFamilyRecovery)
        do {
            try await reinstalledChild.redeemInvitation(oldInvitation.qrPayload)
            XCTFail("A deleted family's invitation must not be redeemable after reset")
        } catch {
            XCTAssertEqual(error as? HouseholdError, .invitation)
        }

        let newFamily = try TestFamily(transport: TestTransport(server: server, account: "new-owner"))
        let newInvitation = try await newFamily.store.createChildInvitation(memberID: newFamily.hanna.id)
        try await reinstalledChild.redeemInvitation(newInvitation.qrPayload)

        XCTAssertEqual(reinstalledChild.household?.id, newFamily.store.household?.id)
        XCTAssertEqual(reinstalledChild.selectedMember?.id, newFamily.hanna.id)
        XCTAssertEqual(server.accountMembershipLocks[childAccount]?.householdID, newFamily.store.household?.id)
        XCTAssertEqual(server.accountMembershipLocks[childAccount]?.state, .active)
        XCTAssertNotEqual(reinstalledChild.household?.id, oldHouseholdID)
    }

    private typealias ConnectedInstallation = (
        family: TestFamily, server: TestCloudServer, guest: HouseholdStore,
        guestRepository: HouseholdRepository, guestTransport: TestTransport
    )

    private func connectedParentInstallation() async throws -> ConnectedInstallation {
        let server = TestCloudServer()
        let family = try TestFamily(transport: TestTransport(server: server, account: "owner"))
        try await family.store.connect()
        let guestTransport = TestTransport(server: server, account: "guest")
        let guestRepository = try HouseholdRepository(inMemory: true)
        let guest = try HouseholdStore(repository: guestRepository,
                                       transport: guestTransport,
                                       clock: { family.clock.now }, automaticSync: false)
        let location = try XCTUnwrap(family.store.session.location)
        try await guest.join(url: URL(string: "https://test.invalid/\(location.zoneName)")!)
        try guest.requestProfiles([family.parent.id, family.hanna.id], deviceName: "Family iPad")
        try await guest.synchronize()
        try await family.store.synchronize()
        try family.store.approve(try XCTUnwrap(family.store.pendingRequests.first),
                                 memberIDs: [family.parent.id, family.hanna.id])
        try await family.store.synchronize()
        try await guest.synchronize()
        try guest.selectProfile(family.parent.id)
        return (family, server, guest, guestRepository, guestTransport)
    }
}
