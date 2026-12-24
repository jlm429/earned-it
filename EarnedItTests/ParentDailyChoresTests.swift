import XCTest
@testable import EarnedIt

@MainActor
final class ParentDailyChoresTests: XCTestCase {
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
        XCTAssertTrue(reopened.allowanceWeek(for: family.hanna.id, containing: monday).items.isEmpty)
    }
}
