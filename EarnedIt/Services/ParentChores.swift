import Foundation

/// A scheduled chore repeats its ID across weeks. A member can also have several
/// distinct as-needed assignments on the same day.
struct OutstandingChore: Identifiable {
    struct ID: Hashable {
        let choreID: UUID
        let occurrenceID: UUID?
        let day: CivilDay
        let memberID: UUID
    }

    let chore: DailyChore
    let member: FamilyMember
    var id: ID {
        ID(choreID: chore.choreID, occurrenceID: chore.occurrenceID, day: chore.day, memberID: member.id)
    }
    var missed: Bool { chore.state(for: member.id) == .missed }
    var status: String { missed ? "Missed" : "Outstanding" }
    var anyOne: Bool { chore.configuration.mode == .anyOne }
}

extension ChoreRevision {
    func assignmentTitle(number: Int?) -> String {
        guard let number else { return title }
        return "\(title) · Assignment \(number)"
    }
}

extension AsNeededControlProjection {
    func assignments(on day: CivilDay, revisionID: UUID) -> [ProjectedAsNeededOccurrence] {
        occurrences.filter { $0.day == day && $0.revisionID == revisionID && $0.status != .withdrawn }
    }
}

extension DailyChore {
    var outstanding: [OutstandingChore] {
        guard isActiveOccurrence, !isDeleted, !deletionLocked, !isNotNeeded, !isFullyComplete, day <= today else { return [] }
        return remainingMembers.filter { !isExcused($0.id) }.map { OutstandingChore(chore: self, member: $0) }
    }
}

struct ParentChoreDay: Identifiable {
    let id: CivilDay
    let chores: [DailyChore]
    var outstanding: [OutstandingChore] { chores.flatMap(\.outstanding) }
}

struct AsNeededAssignment: Identifiable {
    let revision: ChoreRevision
    let displayTitle: String
    let day: CivilDay
    let controlHead: UUID?
    let open: ProjectedAsNeededOccurrence?
    let members: [FamilyMember]
    var id: UUID { revision.choreID }
    var names: String { members.map(\.displayName).formatted(.list(type: .and)) }
    var label: String {
        if members.isEmpty { return "No eligible children today" }
        if open != nil { return "Assigned to \(names)" }
        if revision.mode == .alternating { return "Next turn: \(names)" }
        return revision.mode == .anyOne ? "Any one of \(names)" : names
    }
}

@MainActor
extension HouseholdStore {
    func choreDays(ending end: CivilDay) -> [ParentChoreDay] {
        guard let household, let parent = selectedMember, parent.role == .parent else { return [] }
        let projection = ChoreProjection(snapshot: snapshot, today: day)
        return (0..<7).compactMap { offset in
            let date = min(end, day).adding(days: -offset, calendar: calendar)
            guard date >= household.createdDay else { return nil }
            let rows = ChoreRules.dailyList(day: date, projection: projection)
            return ParentChoreDay(id: date, chores: ChoreRules.visibleList(rows, to: parent))
        }
    }

    var outstandingPreview: [OutstandingChore] {
        let recent = choreDays(ending: day).flatMap(\.outstanding)
        var preview = Array(recent.prefix(3))
        if !preview.contains(where: \.missed), let missed = recent.first(where: \.missed) {
            preview[preview.count - 1] = missed
        }
        return preview
    }

    func completeOutstanding(_ item: OutstandingChore) throws {
        try PermissionService.requireParent(selectedMember)
        let date = item.chore.day.date(in: calendar)
        guard let current = dailyList(on: date).first(where: {
            $0.configuration.id == item.chore.configuration.id && $0.occurrenceID == item.chore.occurrenceID
        }), current.outstanding.contains(where: { $0.id == item.id }) else {
            throw HouseholdError.unavailableDay
        }
        try setCompletion(choreID: current.choreID, occurrenceID: current.occurrenceID,
                          memberID: item.member.id, date: date, state: .done)
    }

    private var asNeededChoreIDs: Set<UUID> {
        Set(snapshot.revisions.lazy.filter { $0.schedulingMode == .asNeeded }.map(\.choreID))
            .subtracting(snapshot.deletedChoreIDs)
    }

    var familyChores: [AsNeededAssignment] {
        guard selectedMember?.role == .parent else { return [] }
        return asNeededChoreIDs.compactMap { assignment(for: $0) }.sorted {
            let order = $0.revision.title.localizedStandardCompare($1.revision.title)
            return order == .orderedSame ? $0.id.uuidString < $1.id.uuidString : order == .orderedAscending
        }
    }

    func managementRevision(for choreID: UUID) -> ChoreRevision? {
        snapshot.configuration(choreID: choreID, on: tomorrow)
    }

    func managedAsNeededChores(projection: ChoreProjection) -> [ChoreRevision] {
        return asNeededChoreIDs.compactMap { id -> ChoreRevision? in
            if let current = assignmentRevision(for: id, open: projection.asNeeded(id).openOccurrence) { return current }
            guard let upcoming = managementRevision(for: id),
                  upcoming.effectiveDay == tomorrow, upcoming.schedulingMode == .asNeeded,
                  !upcoming.isArchived else { return nil }
            return upcoming
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    func assignment(for id: UUID) -> AsNeededAssignment? {
        assignment(for: id, projection: snapshot.asNeededProjection(choreID: id, through: day))
    }

    private func assignmentRevision(for id: UUID, open: ProjectedAsNeededOccurrence?) -> ChoreRevision? {
        guard let revision = snapshot.configuration(choreID: id, on: day),
              !revision.isArchived, !snapshot.deletedChoreIDs.contains(id) else { return nil }
        if let open { return snapshot.revisions.first { $0.id == open.revisionID } }
        return revision.schedulingMode == .asNeeded ? revision : nil
    }

    func assignment(for id: UUID, projection: AsNeededControlProjection) -> AsNeededAssignment? {
        guard let revision = assignmentRevision(for: id, open: projection.openOccurrence) else { return nil }
        let members: [FamilyMember]
        if let open = projection.openOccurrence {
            let assigned = open.responsibilityOwnerID ?? open.assignedMemberID
            members = (assigned.map { [$0] } ?? open.eligibleMemberIDs).compactMap { snapshot.member($0) }
        } else if revision.mode == .alternating {
            let owner = ChoreRules.expectedAsNeededOwner(choreID: id, on: day, snapshot: snapshot,
                                                       projection: projection)
            members = owner.flatMap { snapshot.member($0) }.map { [$0] } ?? []
        } else {
            members = ChoreRules.eligibleMembers(for: revision, on: day, snapshot: snapshot)
        }
        let count = projection.openOccurrence.map { projection.assignments(on: $0.day, revisionID: revision.id).count } ?? 0
        return AsNeededAssignment(revision: revision, displayTitle: revision.assignmentTitle(number: count > 1 ? count : nil),
                                  day: day, controlHead: projection.controlHeadID,
                                  open: projection.openOccurrence, members: members)
    }
}

/// Keep a displaced assignment reviewable without transferring its completion
/// to another occurrence or consuming an extra turn.
struct AssignmentReview: Identifiable, Equatable {
    let id: UUID
    let day: CivilDay
    let title: String
    let contributions: [String]

    var explanation: String {
        if contributions.isEmpty {
            return "The shared chore history took precedence. This assignment didn’t take effect."
        }
        let names = contributions.formatted(.list(type: .and))
        return "The shared chore history took precedence. The completion for \(names) on this assignment didn’t count. Check the accepted assignment before making a correction."
    }
}

extension HouseholdSnapshot {
    func assignmentReviews(through today: CivilDay) -> [AssignmentReview] {
        var accepted: [UUID: Set<UUID>] = [:]
        var contributions: [UUID: [UUID: DailyStateKind]] = [:]
        for fact in orderedFacts {
            if case .asNeededOccurrenceCompletion(let value) = fact.body {
                contributions[value.occurrenceID, default: [:]][value.memberID] = value.state
            }
        }
        return orderedFacts.compactMap { fact in
            guard case .asNeededOccurrence(let open) = fact.body, open.day <= today,
                  !isChoreDeleted(open.choreID, on: open.day) else { return nil }
            if accepted[open.choreID] == nil {
                let projection = asNeededProjection(choreID: open.choreID, through: today)
                accepted[open.choreID] = Set(projection.occurrences.map(\.activationFactID))
            }
            guard accepted[open.choreID]?.contains(fact.id) == false,
                  let revision = revisions.first(where: { $0.id == open.revisionID }) else { return nil }
            let names = members.filter { contributions[open.id]?[$0.id] == .done }.map(\.displayName)
            return AssignmentReview(id: fact.id, day: open.day, title: revision.title, contributions: names)
        }
    }
}
