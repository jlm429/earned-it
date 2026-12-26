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
    var fromOpenAssignment = false
    var id: ID {
        ID(choreID: chore.choreID, occurrenceID: chore.occurrenceID, day: chore.day, memberID: member.id)
    }
    var missed: Bool { chore.state(for: member.id) == .missed }
    var overdue: Bool { chore.day < chore.today }
    var excused: Bool { chore.isExcused(member.id) }
    var status: String { excused ? "Excused" : overdue ? "Overdue" : missed ? "Missed" : "Outstanding" }
    var anyOne: Bool { chore.configuration.mode == .anyOne }
}

extension ChoreRevision {
    func assignmentTitle(number: Int?) -> String {
        guard let number else { return title }
        return "\(title) · Assignment \(number)"
    }
}

extension AsNeededControlProjection {
    func assignmentCount(from start: CivilDay, through end: CivilDay) -> Int {
        Set(occurrences.lazy.filter { start <= $0.day && $0.day <= end }.map(\.id)).count
    }

    func assignments(on day: CivilDay, revisionID: UUID) -> [ProjectedAsNeededOccurrence] {
        occurrences.filter { $0.day == day && $0.revisionID == revisionID && $0.status != .withdrawn }
    }
}

extension DailyChore {
    var openContributions: [OutstandingChore] {
        guard asNeededStatus == .open, !deletionLocked, !isDeleted, day <= today else { return [] }
        return eligibleMembers.filter { state(for: $0.id) != .done }.map {
            OutstandingChore(chore: self, member: $0, fromOpenAssignment: true)
        }
    }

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
        return revision.mode == .anyOne ? "Any one of \(names)" : "Next up: \(names)"
    }
}

struct OutstandingChoreList {
    let items: [OutstandingChore]

    var preview: ArraySlice<OutstandingChore> { items.prefix(3) }
    var remainingCount: Int { items.count - preview.count }
}

/// One snapshot and projection for the count and every visible row, including prior weeks.
struct OutstandingChoresQuery: Equatable {
    let snapshot: HouseholdSnapshot
    let today: CivilDay

    @concurrent
    func load() async -> OutstandingChoreList {
        result()
    }

    func result() -> OutstandingChoreList {
        OutstandingChoreList(items: items())
    }

    private func items() -> [OutstandingChore] {
        guard let household = snapshot.household else { return [] }
        let projection = ChoreProjection(snapshot: snapshot, today: today)
        let calendar = household.calendar
        let revisions = snapshot.revisions.filter { !$0.isArchived && !snapshot.deletedChoreIDs.contains($0.choreID) }
        let choreIDs = Set(revisions.map(\.choreID))
        let scheduled = revisions.filter { $0.schedulingMode == .scheduled }
        let weekdays = Set(scheduled.map { $0.weekday.rawValue })
        for id in Set(scheduled.filter { $0.mode == .alternating }.map(\.choreID)) {
            if Task.isCancelled { return [] }
            ChoreRules.prepareScheduledOwners(choreID: id, projection: projection)
        }
        var dates = Set<CivilDay>()
        for id in Set(revisions.filter { $0.schedulingMode == .asNeeded }.map(\.choreID)) {
            if Task.isCancelled { return [] }
            dates.formUnion(projection.asNeeded(id).occurrences.map(\.day))
        }
        // Weekdays only narrow the candidate dates. Daily rules still resolve all revisions and turns.
        if let first = scheduled.map(\.effectiveDay).min() {
            var date = max(first, household.createdDay)
            while date <= today {
                if Task.isCancelled { return [] }
                if weekdays.contains(calendar.component(.weekday, from: date.date(in: calendar))) {
                    dates.insert(date)
                }
                date = date.adding(days: 1, calendar: calendar)
            }
        }
        var result: [OutstandingChore] = []
        for date in dates.sorted() where date >= household.createdDay && date <= today {
            if Task.isCancelled { return [] }
            result += ChoreRules.dailyList(day: date, projection: projection, restrictedTo: choreIDs)
                .flatMap(\.outstanding)
        }
        return result
    }
}

struct AsNeededGroups {
    var open: [DailyChore] = []
    var unavailable: [ChoreRevision] = []
    var available: [AsNeededAssignment] = []
    var upcoming: [ChoreRevision] = []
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

    var outstandingQuery: OutstandingChoresQuery? {
        guard selectedMember?.role == .parent else { return nil }
        return OutstandingChoresQuery(snapshot: snapshot, today: day)
    }

    func completeOutstanding(_ item: OutstandingChore) throws {
        try PermissionService.requireParent(selectedMember)
        let date = item.chore.day.date(in: calendar)
        guard let current = dailyList(on: date).first(where: {
            $0.configuration.id == item.chore.configuration.id && $0.occurrenceID == item.chore.occurrenceID
        }), (item.fromOpenAssignment ? current.openContributions : current.outstanding)
            .contains(where: { $0.id == item.id }) else {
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
        let today = day
        let start = today.adding(days: -29, calendar: calendar)
        let projection = ChoreProjection(snapshot: snapshot, today: today)
        var counts: [UUID: Int] = [:]
        let assignments = asNeededChoreIDs.compactMap { id -> AsNeededAssignment? in
            let accepted = projection.asNeeded(id)
            counts[id] = accepted.assignmentCount(from: start, through: today)
            guard let assignment = assignment(for: id, projection: accepted),
                  assignment.open != nil || !assignment.members.isEmpty else { return nil }
            return assignment
        }
        return assignments.sorted {
            let lhs = counts[$0.id, default: 0], rhs = counts[$1.id, default: 0]
            if lhs != rhs { return lhs > rhs }
            return Self.precedes($0.revision, $1.revision)
        }
    }

    private static func precedes(_ lhs: ChoreRevision, _ rhs: ChoreRevision) -> Bool {
        let order = lhs.title.localizedStandardCompare(rhs.title)
        return order == .orderedSame ? lhs.choreID.uuidString < rhs.choreID.uuidString : order == .orderedAscending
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
        }.sorted(by: Self.precedes)
    }

    func asNeededGroups(projection: ChoreProjection) -> AsNeededGroups {
        var groups = AsNeededGroups()
        for chore in managedAsNeededChores(projection: projection) {
            let accepted = projection.asNeeded(chore.choreID)
            let openDays = Set(accepted.occurrences.filter { $0.status == .open }.map(\.day))
            if !openDays.isEmpty {
                for date in openDays.sorted() {
                    guard let revision = snapshot.configuration(choreID: chore.choreID, on: date) else { continue }
                    groups.open += projection.asNeededRows(revision: revision, on: date).filter { $0.asNeededStatus == .open }
                }
            } else if chore.effectiveDay > day {
                groups.upcoming.append(chore)
            } else if let assignment = assignment(for: chore.choreID, projection: accepted),
                      !assignment.members.isEmpty {
                groups.available.append(assignment)
            } else {
                groups.unavailable.append(chore)
            }
        }
        return groups
    }

    func assignment(for id: UUID) -> AsNeededAssignment? {
        assignment(for: id, projection: snapshot.asNeededProjection(choreID: id, through: day))
    }

    private func assignmentRevision(for id: UUID, open: ProjectedAsNeededOccurrence?) -> ChoreRevision? {
        guard !snapshot.deletedChoreIDs.contains(id) else { return nil }
        if let open { return snapshot.revisions.first { $0.id == open.revisionID } }
        guard let revision = snapshot.configuration(choreID: id, on: day),
              !revision.isArchived else { return nil }
        return revision.schedulingMode == .asNeeded ? revision : nil
    }

    private func assignment(for id: UUID, projection: AsNeededControlProjection) -> AsNeededAssignment? {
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
