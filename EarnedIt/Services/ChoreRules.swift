import Foundation

struct HistoricalContribution: Identifiable, Equatable {
    struct ID: Hashable {
        let revisionID: UUID
        let memberID: UUID
    }

    let revisionID: UUID
    let member: FamilyMember
    let state: DailyStateKind

    var id: ID { ID(revisionID: revisionID, memberID: member.id) }
}

struct ResolvedOccurrence: Equatable {
    let winningRevision: ChoreRevision
    let scheduledOwner: FamilyMember?
    let activeContributions: [DatedCompletion]
    let displacedHistoricalContributions: [HistoricalContribution]
}

struct DailyChore: Identifiable, Equatable {
    let configuration: ChoreRevision
    let day: CivilDay
    let eligibleMembers: [FamilyMember]
    let requiredMemberIDs: Set<UUID>
    let turnOwnerID: UUID?
    let contributions: [DatedCompletion]
    let historicalContributions: [HistoricalContribution]
    let excusedMemberIDs: Set<UUID>
    let occurrenceDisposition: ChoreOccurrenceDisposition?
    let occurrenceID: UUID?
    let asNeededStatus: AsNeededOccurrenceStatus?
    let isActiveOccurrence: Bool
    let isDeleted: Bool
    let today: CivilDay
    var deletionLocked = false
    var assignmentNumber: Int?
    var displayTitle: String { configuration.assignmentTitle(number: assignmentNumber) }

    var id: UUID { occurrenceID ?? configuration.choreID }
    var choreID: UUID { configuration.choreID }
    var isScheduledOccurrence: Bool { isActiveOccurrence && configuration.schedulingMode == .scheduled }
    var isAsNeededOccurrence: Bool { occurrenceID != nil && configuration.schedulingMode == .asNeeded }
    var isActionableOccurrence: Bool { asNeededStatus == nil || asNeededStatus == .open }
    var requiredMembers: [FamilyMember] { eligibleMembers.filter { requiredMemberIDs.contains($0.id) } }
    var turnOwner: FamilyMember? { turnOwnerID.flatMap { id in eligibleMembers.first { $0.id == id } } }
    var isNotNeeded: Bool { occurrenceDisposition?.state == .notNeeded }
    var requiredCompletionCount: Int { requiredMembers.isEmpty ? min(1, eligibleMembers.count) : requiredMembers.count }
    var completedMembers: [FamilyMember] { eligibleMembers.filter { state(for: $0.id) == .done } }
    var notNeededMembers: [FamilyMember] { eligibleMembers.filter { state(for: $0.id) == .notNeeded } }
    var accountedMembers: [FamilyMember] { eligibleMembers.filter { state(for: $0.id).isAccountedFor } }
    func isExcused(_ memberID: UUID) -> Bool { excusedMemberIDs.contains(memberID) }
    var isFullyComplete: Bool {
        guard !eligibleMembers.isEmpty else { return false }
        if requiredMembers.isEmpty {
            return !completedMembers.isEmpty || accountedMembers.count == eligibleMembers.count
        }
        return remainingMembers.isEmpty
    }
    var remainingMembers: [FamilyMember] {
        if requiredMembers.isEmpty && !completedMembers.isEmpty { return [] }
        let expected = requiredMembers.isEmpty ? eligibleMembers : requiredMembers
        return expected.filter { !state(for: $0.id).isAccountedFor }
    }

    func state(for memberID: UUID) -> DailyStateKind {
        let state = contributions.first { $0.memberID == memberID }?.state ?? .unmarked
        return state == .unmarked && day < today ? .missed : state
    }

    func creditState(for memberID: UUID) -> DailyStateKind? {
        guard eligibleMembers.contains(where: { $0.id == memberID }), !isExcused(memberID) else { return nil }
        let state = state(for: memberID)
        // Any-one chores are optional contributions, never another child's credit or penalty.
        if !requiredMemberIDs.contains(memberID) && !state.isAccountedFor { return nil }
        return state
    }

    func turnLabel(for actor: FamilyMember) -> String? {
        guard configuration.mode == .alternating else { return nil }
        guard let turnOwner else { return "No eligible child this turn" }
        return actor.role == .child && actor.id == turnOwner.id ? "Your turn" : "\(turnOwner.displayName)’s turn"
    }
}

final class ChoreProjection {
    let snapshot: HouseholdSnapshot
    let today: CivilDay
    lazy var swaps = SwapRules.project(snapshot: snapshot, today: today)
    fileprivate lazy var dispositions = snapshot.scheduledDispositions
    fileprivate lazy var recorded = Dictionary(grouping: snapshot.recordedAssignments, by: \.day)
    fileprivate lazy var excused = Dictionary(grouping: snapshot.excuses.filter(\.isExcused), by: \.day)
        .mapValues { Set($0.map(\.memberID)) }
    private lazy var puntScopes = Set(snapshot.orderedFacts.compactMap { fact -> PuntScope? in
        if case .puntRequest(let request) = fact.body { return request.scope }
        return nil
    })
    fileprivate var scheduledOwners: [UUID: [CivilDay: UUID]] = [:]

    fileprivate func responsibleOwner(scope: PuntScope, original: UUID) -> UUID {
        let owner = puntScopes.contains(scope)
            ? PuntRules.project(scope: scope, originalOwnerID: original, snapshot: snapshot).ownerID : original
        return SwapRules.owner(choreID: scope.choreID, day: scope.day, baseOwnerID: owner, swaps: swaps)
    }

    fileprivate func disposition(scope: PuntScope, hasDone: Bool) -> ChoreOccurrenceDisposition? {
        guard !hasDone, let active = dispositions[scope] else { return nil }
        if !swaps.isEmpty, SwapRules.preservesSettledTurn(choreID: scope.choreID, day: scope.day, snapshot: snapshot,
                                          swaps: swaps, dispositionFactID: active.factID) { return nil }
        return active.value
    }

    private var accepted: [UUID: AsNeededControlProjection] = [:]
    private var assignmentsByDay: [UUID: [CivilDay: [ProjectedAsNeededOccurrence]]] = [:]

    init(snapshot: HouseholdSnapshot, today: CivilDay) {
        self.snapshot = snapshot
        self.today = today
    }

    convenience init(snapshot: HouseholdSnapshot, rotationDay: CivilDay, choreID: UUID) {
        let horizon = snapshot.orderedFacts.reduce(rotationDay) { day, fact in
            switch fact.body {
            case .asNeededOccurrence(let open) where open.choreID == choreID: max(day, open.day)
            case .asNeededTurnAdvance(let skip) where skip.choreID == choreID: max(day, skip.day)
            case .occurrence(let open) where open.choreID == choreID && open.state == .available: max(day, open.day)
            case .alternatingTurnAdvance(let skip) where skip.choreID == choreID: max(day, skip.day)
            default: day
            }
        }
        self.init(snapshot: snapshot, today: horizon)
    }

    func asNeeded(_ id: UUID, on day: CivilDay? = nil) -> AsNeededControlProjection {
        if let day, day > today { return snapshot.asNeededProjection(choreID: id, through: day) }
        if let projection = accepted[id] { return projection }
        let projection = snapshot.asNeededProjection(choreID: id, through: today)
        accepted[id] = projection
        return projection
    }

    func asNeededRows(revision: ChoreRevision, on day: CivilDay) -> [DailyChore] {
        let choreID = revision.choreID
        let projected: [ProjectedAsNeededOccurrence]
        if day > today {
            projected = asNeeded(choreID, on: day).assignments(on: day, revisionID: revision.id)
        } else {
            if assignmentsByDay[choreID] == nil {
                assignmentsByDay[choreID] = Dictionary(grouping: asNeeded(choreID).occurrences.filter {
                    $0.status != .withdrawn
                }, by: \.day)
            }
            projected = assignmentsByDay[choreID]?[day]?.filter { $0.revisionID == revision.id } ?? []
        }
        guard !projected.isEmpty else { return [] }
        let membersByID = Dictionary(uniqueKeysWithValues: snapshot.members.map { ($0.id, $0) })
        let excusedIDs = excused[day] ?? []
        return projected.enumerated().map { index, occurrence in
            let ownerID = occurrence.responsibilityOwnerID ?? occurrence.assignedMemberID ?? (revision.mode == .alternating
                ? ChoreRules.rotationOwner(choreID: choreID, on: occurrence.day, projection: self)?.id : nil)
            let members = revision.mode == .alternating
                ? ownerID.flatMap { membersByID[$0] }.map { [$0] } ?? []
                : occurrence.eligibleMemberIDs.compactMap { membersByID[$0] }
            let requiredIDs = revision.mode == .alternating
                ? Set(ownerID.map { [$0] } ?? []) : Set(occurrence.requiredMemberIDs)
            return DailyChore(
                configuration: revision, day: day, eligibleMembers: members,
                requiredMemberIDs: requiredIDs,
                turnOwnerID: ownerID,
                contributions: occurrence.contributions.values.sorted { $0.key < $1.key },
                historicalContributions: [], excusedMemberIDs: excusedIDs,
                occurrenceDisposition: nil, occurrenceID: occurrence.id,
                asNeededStatus: occurrence.status, isActiveOccurrence: true,
                isDeleted: false, today: today, deletionLocked: snapshot.deletedChoreIDs.contains(choreID),
                assignmentNumber: projected.count > 1 ? index + 1 : nil
            )
        }
    }
}

enum ChoreRules {
    static func visibleList(_ chores: [DailyChore], to member: FamilyMember) -> [DailyChore] {
        let current = chores.filter { !$0.isDeleted }
        return member.role == .parent ? current : current.filter {
            !$0.isNotNeeded && $0.eligibleMembers.contains { $0.id == member.id }
        }
    }

    static func eligibleMembers(for revision: ChoreRevision, on day: CivilDay, snapshot: HouseholdSnapshot) -> [FamilyMember] {
        snapshot.members.filter {
            $0.role == .child && $0.isActive(on: day)
                && (revision.mode == .all || revision.memberIDs.contains($0.id))
        }
    }

    static func dailyList(snapshot: HouseholdSnapshot, day: CivilDay, today: CivilDay) -> [DailyChore] {
        dailyList(day: day, projection: ChoreProjection(snapshot: snapshot, today: today))
    }

    static func dailyList(day: CivilDay, projection: ChoreProjection,
                          restrictedTo ids: Set<UUID>? = nil) -> [DailyChore] {
        let snapshot = projection.snapshot
        let today = projection.today
        guard let household = snapshot.household else { return [] }
        let weekday = household.calendar.component(.weekday, from: day.date(in: household.calendar))
        let choreIDs = ids ?? Set(snapshot.revisions.map(\.choreID))
        return choreIDs.flatMap { choreID -> [DailyChore] in
            guard let revision = snapshot.configuration(choreID: choreID, on: day) else { return [] }
            let recorded = (projection.recorded[day] ?? []).filter { $0.choreID == choreID }
            if snapshot.isChoreDeleted(choreID, on: day) {
                if let deletion = snapshot.occurrenceAwareChoreDeletions.first(where: {
                    $0.choreID == choreID && $0.day == day
                }), let original = snapshot.revisions.first(where: { $0.id == deletion.revisionID }) {
                    let membersByID = Dictionary(uniqueKeysWithValues: snapshot.members.map { ($0.id, $0) })
                    return deletion.resolvedOccurrences.enumerated().compactMap { index, occurrence in
                        let members = occurrence.eligibleMemberIDs.compactMap { membersByID[$0] }
                        guard !members.isEmpty else { return nil }
                        return DailyChore(
                            configuration: original, day: occurrence.day, eligibleMembers: members,
                            requiredMemberIDs: Set(occurrence.requiredMemberIDs),
                            turnOwnerID: occurrence.assignedMemberID,
                            contributions: occurrence.contributions,
                            historicalContributions: [],
                            excusedMemberIDs: Set(occurrence.excusedMemberIDs),
                            occurrenceDisposition: nil, occurrenceID: occurrence.id,
                            asNeededStatus: .completed, isActiveOccurrence: false,
                            isDeleted: true, today: today,
                            assignmentNumber: deletion.resolvedOccurrences.count > 1 ? index + 1 : nil
                        )
                    }
                }
                guard let deletion = snapshot.choreDeletions.first(where: {
                    $0.choreID == choreID && $0.day <= day
                }), deletion.day == day,
                      let winningRevisionID = deletion.revisionID,
                      let original = snapshot.revisions.first(where: { $0.id == winningRevisionID }) else { return [] }
                let retained: [DatedCompletion]
                if let resolved = deletion.resolvedContributions {
                    retained = resolved
                } else {
                    var latestByMember: [UUID: DatedCompletion] = [:]
                    for contribution in recorded where contribution.revisionID == winningRevisionID {
                        latestByMember[contribution.memberID] = contribution
                    }
                    retained = latestByMember.values.filter { $0.state != .unmarked }.sorted { $0.key < $1.key }
                }
                let resolvedExcusedIDs = Set(deletion.resolvedExcusedMemberIDs ?? snapshot.excuses.filter {
                    $0.day == day && $0.isExcused
                }.map(\.memberID))
                guard !retained.isEmpty || !resolvedExcusedIDs.isEmpty
                        || deletion.wasNotNeeded == true else { return [] }
                let eligibleIDs = Set(deletion.eligibleMemberIDs
                    ?? (retained.flatMap(\.eligibleMemberIDs) + Array(resolvedExcusedIDs)))
                let requiredIDs = original.mode == .anyOne ? [] : Set(retained.map(\.memberID))
                let members = snapshot.members.filter { eligibleIDs.contains($0.id) }
                let disposition = deletion.wasNotNeeded == true ? ChoreOccurrenceDisposition(
                    choreID: choreID, revisionID: original.id, day: day, state: .notNeeded,
                    alternatingSkipBehavior: original.mode == .alternating ? .keepTurn : nil,
                    recordedByMemberID: deletion.recordedByMemberID
                ) : nil
                return [DailyChore(
                    configuration: original, day: day, eligibleMembers: members,
                    requiredMemberIDs: requiredIDs,
                    turnOwnerID: deletion.turnOwnerID,
                    contributions: retained, historicalContributions: [],
                    excusedMemberIDs: resolvedExcusedIDs, occurrenceDisposition: disposition,
                    occurrenceID: nil, asNeededStatus: nil,
                    isActiveOccurrence: false, isDeleted: true, today: today
                )]
            }
            if revision.isArchived {
                guard let previous = previousConfiguration(before: revision, on: day, snapshot: snapshot) else {
                    return []
                }
                let retained = snapshot.completions.filter {
                    $0.choreID == choreID && $0.day == day && $0.revisionID == previous.id
                        && $0.state.isAccountedFor
                }
                guard !retained.isEmpty else { return [] }
                let retainedIDs = Set(retained.map(\.memberID))
                let members = snapshot.members.filter { retainedIDs.contains($0.id) }
                return [DailyChore(
                    configuration: previous, day: day, eligibleMembers: members,
                    requiredMemberIDs: retainedIDs,
                    turnOwnerID: previous.mode == .alternating ? retained.first?.memberID : nil,
                    contributions: retained, historicalContributions: [], excusedMemberIDs: [], occurrenceDisposition: nil,
                    occurrenceID: nil, asNeededStatus: nil,
                    isActiveOccurrence: false, isDeleted: true, today: today
                )]
            }

            if revision.schedulingMode == .asNeeded {
                // Resolve competing opens before filtering to the requested civil day.
                // Otherwise an older losing open can reappear in last week’s allowance.
                return projection.asNeededRows(revision: revision, on: day).filter { !$0.eligibleMembers.isEmpty }
            }
            let scheduled = revision.schedulingMode == .scheduled
                && revision.weekday.rawValue == weekday
            guard scheduled || !recorded.isEmpty else { return [] }
            let occurrenceExists = scheduled
            let scheduledMembers = occurrenceExists ? eligibleMembers(for: revision, on: day, snapshot: snapshot) : []
            let occurrence = resolveOccurrence(revision: revision, scheduledMembers: scheduledMembers,
                                               choreID: choreID, day: day, projection: projection, recorded: recorded)
            let scope = PuntScope(choreID: choreID, revisionID: revision.id, day: day, occurrenceID: nil)
            let disposition = projection.disposition(scope: scope, hasDone: occurrence.activeContributions.contains { $0.state == .done })
            let notNeeded = scheduled && disposition?.state == .notNeeded
            var members = revision.mode == .alternating
                ? occurrence.scheduledOwner.map { [$0] } ?? [] : scheduledMembers
            var requiredIDs = Set(revision.mode != .anyOne ? members.map(\.id) : [])
            if revision.mode != .alternating {
                let restorable = occurrence.activeContributions.filter { $0.mode != .anyOne }
                requiredIDs.formUnion(restorable.flatMap(\.eligibleMemberIDs))
                // A recorded assignment survives conflicting offline edits or later membership revisions.
                let recordedIDs = Set(restorable.flatMap(\.eligibleMemberIDs))
                members += snapshot.members.filter { recordedIDs.contains($0.id) && !members.contains($0) }
            }
            return [DailyChore(configuration: occurrence.winningRevision, day: day, eligibleMembers: members,
                              requiredMemberIDs: requiredIDs, turnOwnerID: occurrence.scheduledOwner?.id,
                              contributions: occurrence.activeContributions,
                              historicalContributions: occurrence.displacedHistoricalContributions,
                              excusedMemberIDs: projection.excused[day] ?? [],
                              occurrenceDisposition: notNeeded ? disposition : nil,
                              occurrenceID: nil, asNeededStatus: nil,
                              isActiveOccurrence: occurrenceExists, isDeleted: false,
                              today: today, deletionLocked: snapshot.deletedChoreIDs.contains(choreID))]
        }.sorted {
            let titleOrder = $0.configuration.title.localizedStandardCompare($1.configuration.title)
            if titleOrder != .orderedSame { return titleOrder == .orderedAscending }
            return $0.choreID.uuidString < $1.choreID.uuidString
        }
    }

    static func activeOccurrence(for revision: ChoreRevision, in chores: [DailyChore]) -> DailyChore? {
        chores.first {
            $0.configuration.id == revision.id && $0.isActiveOccurrence && $0.isActionableOccurrence
        }
    }

    static func nextAlternatingOwner(choreID: UUID, on day: CivilDay,
                                     snapshot: HouseholdSnapshot) -> FamilyMember? {
        guard let revision = snapshot.configuration(choreID: choreID, on: day),
              !revision.isArchived, !snapshot.isChoreDeleted(choreID, on: day),
              revision.mode == .alternating,
              revision.schedulingMode == .asNeeded else { return nil }
        return rotationOwner(choreID: choreID, on: day, projection: ChoreProjection(snapshot: snapshot, today: day))
    }

    static func rotationOwner(choreID: UUID, on day: CivilDay,
                              snapshot: HouseholdSnapshot) -> FamilyMember? {
        rotationOwner(choreID: choreID, on: day,
                      projection: ChoreProjection(snapshot: snapshot, rotationDay: day, choreID: choreID))
    }

    static func rotationOwner(choreID: UUID, on day: CivilDay,
                              projection: ChoreProjection) -> FamilyMember? {
        if let id = projection.scheduledOwners[choreID]?[day] { return projection.snapshot.member(id) }
        return alternatingOwner(choreID: choreID, on: day, projection: projection,
                                asNeededProjection: projection.asNeeded(choreID, on: day))
    }

    static func prepareScheduledOwners(choreID: UUID, projection: ChoreProjection) {
        _ = alternatingOwner(choreID: choreID, on: projection.today, projection: projection,
                             asNeededProjection: projection.asNeeded(choreID)) { day, owner in
            projection.scheduledOwners[choreID, default: [:]][day] = owner
        }
    }

    static func expectedAsNeededOwner(choreID: UUID, on day: CivilDay,
                                      snapshot: HouseholdSnapshot,
                                      projection: AsNeededControlProjection) -> UUID? {
        guard let revision = snapshot.configuration(choreID: choreID, on: day),
              !revision.isArchived, revision.mode == .alternating,
              revision.schedulingMode == .asNeeded else { return nil }
        return alternatingOwner(choreID: choreID, on: day, projection: ChoreProjection(snapshot: snapshot, today: day),
                                asNeededProjection: projection)?.id
    }

    private static func resolveOccurrence(revision: ChoreRevision, scheduledMembers: [FamilyMember],
                                          choreID: UUID, day: CivilDay, projection: ChoreProjection,
                                          recorded: [DatedCompletion]) -> ResolvedOccurrence {
        let snapshot = projection.snapshot
        var owner: FamilyMember?
        if revision.mode == .alternating, !scheduledMembers.isEmpty {
            owner = rotationOwner(choreID: choreID, on: day, projection: projection)
            if let originalOwner = owner {
                let scope = PuntScope(choreID: choreID, revisionID: revision.id, day: day, occurrenceID: nil)
                owner = snapshot.member(projection.responsibleOwner(scope: scope, original: originalOwner.id))
            }
        }
        func isActive(_ contribution: DatedCompletion) -> Bool {
            guard contribution.revisionID == revision.id else { return false }
            if revision.mode == .alternating {
                return contribution.mode == .alternating
                    && contribution.memberID == owner?.id
            }
            return contribution.mode != .alternating
        }
        let active: [DatedCompletion]
        if revision.mode == .alternating {
            active = recorded.last(where: isActive).map { [$0] } ?? []
        } else {
            var activeByMemberID: [UUID: DatedCompletion] = [:]
            for contribution in recorded where isActive(contribution) {
                activeByMemberID[contribution.memberID] = contribution
            }
            active = activeByMemberID.values.sorted { $0.key < $1.key }
        }
        var historicalByAssignment: [HistoricalContribution.ID: DatedCompletion] = [:]
        var historicalOrder: [HistoricalContribution.ID] = []
        for contribution in recorded where !isActive(contribution) {
            let id = HistoricalContribution.ID(revisionID: contribution.revisionID,
                                               memberID: contribution.memberID)
            if historicalByAssignment[id] == nil { historicalOrder.append(id) }
            historicalByAssignment[id] = contribution
        }
        let membersByID = Dictionary(uniqueKeysWithValues: snapshot.members.map { ($0.id, $0) })
        let historical: [HistoricalContribution] = historicalOrder.compactMap { id in
            guard let contribution = historicalByAssignment[id], let member = membersByID[id.memberID] else { return nil }
            return HistoricalContribution(revisionID: contribution.revisionID, member: member,
                                          state: contribution.state)
        }
        return ResolvedOccurrence(winningRevision: revision, scheduledOwner: owner,
                                  activeContributions: active,
                                  displacedHistoricalContributions: historical)
    }

    private static func alternatingOwner(choreID: UUID, on day: CivilDay,
                                         projection: ChoreProjection,
                                         asNeededProjection asNeeded: AsNeededControlProjection,
                                         recordScheduled: ((CivilDay, UUID) -> Void)? = nil) -> FamilyMember? {
        let snapshot = projection.snapshot
        let calendar = snapshot.household?.calendar ?? AppCalendar.current
        let exchanges = projection.swaps
        var revisionsByDay: [CivilDay: ChoreRevision] = [:]
        for revision in snapshot.revisions where revision.choreID == choreID {
            revisionsByDay[revision.effectiveDay] = revision
        }
        let timeline = revisionsByDay.values.sorted { $0.effectiveDay < $1.effectiveDay }
        var alternatingEraStarts: [UUID: CivilDay] = [:]
        var eraStart: CivilDay?
        var wasAlternating = false
        for revision in timeline {
            let isAlternating = revision.mode == .alternating && !revision.isArchived
            if isAlternating {
                if !wasAlternating { eraStart = revision.effectiveDay }
                alternatingEraStarts[revision.id] = eraStart
            } else {
                eraStart = nil
            }
            wasAlternating = isAlternating
        }
        var eventDays: Set<CivilDay> = []
        for entry in timeline.enumerated() {
            let (index, revision) = entry
            guard revision.effectiveDay <= day, revision.mode == .alternating, !revision.isArchived,
                  revision.schedulingMode == .scheduled else { continue }
            let end = timeline.indices.contains(index + 1)
                ? min(timeline[index + 1].effectiveDay, day.adding(days: 1, calendar: calendar))
                : day.adding(days: 1, calendar: calendar)
            let startDate = revision.effectiveDay.date(in: calendar)
            let weekday = calendar.component(.weekday, from: startDate)
            let offset = (revision.weekday.rawValue - weekday + 7) % 7
            var occurrence = revision.effectiveDay.adding(days: offset, calendar: calendar)
            while occurrence < end {
                eventDays.insert(occurrence)
                occurrence = occurrence.adding(days: 7, calendar: calendar)
            }
        }
        var factOrder: [UUID: Int] = [:]
        var scheduledAssignments: [(day: CivilDay, index: Int, era: CivilDay)] = []
        for (index, fact) in snapshot.orderedFacts.enumerated() {
            factOrder[fact.id] = index
            guard !asNeeded.occurrences.isEmpty else { continue }
            let decision: (day: CivilDay, revisionID: UUID, memberID: UUID?)
            switch fact.body {
            case .completion(let value) where value.choreID == choreID && value.mode == .alternating:
                decision = (value.day, value.revisionID, value.memberID)
            case .occurrence(let value) where value.choreID == choreID && value.state == .notNeeded:
                let scope = PuntScope(choreID: choreID, revisionID: value.revisionID, day: value.day, occurrenceID: nil)
                guard projection.dispositions[scope]?.factID == fact.id else { continue }
                decision = (value.day, value.revisionID, nil)
            default:
                continue
            }
            guard let revision = timeline.last(where: { $0.effectiveDay <= decision.day }),
                  revision.id == decision.revisionID, revision.schedulingMode == .scheduled,
                  let era = alternatingEraStarts[revision.id],
                  revision.weekday.rawValue == calendar.component(.weekday, from: decision.day.date(in: calendar))
            else { continue }
            if let memberID = decision.memberID {
                guard revision.memberIDs.contains(memberID),
                      snapshot.member(memberID)?.isActive(on: decision.day) == true else { continue }
            }
            scheduledAssignments.append((decision.day, index, era))
        }
        for swap in snapshot.swapPrefix ?? exchanges where swap.wasAccepted && swap.request.scope.choreID == choreID {
            guard let decision = swap.decisionFactID, let index = factOrder[decision],
                  let era = alternatingEraStarts[swap.request.scope.revisionID] else { continue }
            scheduledAssignments.append((swap.request.scope.day, index, era))
            if !swap.repaymentCancelled {
                scheduledAssignments.append((swap.request.repaymentDay, index, era))
            }
        }
        eventDays.formUnion(asNeeded.occurrences.lazy.map(\.day).filter { $0 <= day })
        eventDays.formUnion(asNeeded.turnAdvances.lazy.map(\.day).filter { $0 <= day })

        var priorOwnerID: UUID?
        var activeEraStart: CivilDay?
        var activeOwnerID: UUID?
        for eventDay in eventDays.sorted() {
            guard let revision = snapshot.configuration(choreID: choreID, on: eventDay),
                  !revision.isArchived, revision.mode == .alternating else { continue }
            let eventEraStart = alternatingEraStarts[revision.id]
            if activeEraStart != eventEraStart {
                priorOwnerID = nil
                activeEraStart = eventEraStart
            }
            let eligibleIDs = Set(snapshot.members.filter {
                $0.role == .child && $0.isActive(on: eventDay) && revision.memberIDs.contains($0.id)
            }.map(\.id))
            switch revision.schedulingMode {
            case .scheduled:
                let weekday = calendar.component(.weekday, from: eventDay.date(in: calendar))
                guard revision.weekday.rawValue == weekday,
                      let ownerID = nextOwner(after: priorOwnerID, participants: revision.memberIDs,
                                              eligibleIDs: eligibleIDs) else { continue }
                if eventDay == day { activeOwnerID = ownerID }
                recordScheduled?(eventDay, ownerID)
                let scope = PuntScope(choreID: choreID, revisionID: revision.id, day: eventDay, occurrenceID: nil)
                let responsibleID = projection.responsibleOwner(scope: scope, original: ownerID)
                let hasDone = projection.recorded[eventDay]?.last {
                    $0.choreID == choreID && $0.revisionID == revision.id
                        && $0.mode == .alternating && $0.memberID == responsibleID
                }?.state == .done
                let disposition = projection.disposition(scope: scope, hasDone: hasDone)
                let keepsTurn = disposition?.alternatingSkipBehavior == .keepTurn
                if !keepsTurn { priorOwnerID = ownerID }
            case .asNeeded:
                enum Event {
                    case occurrence(ProjectedAsNeededOccurrence)
                    case advance(AcceptedAsNeededTurnAdvance)
                }
                var events: [(Int, Event)] = []
                events += asNeeded.occurrences.filter {
                    $0.revisionID == revision.id && $0.day == eventDay
                }.map { (factOrder[$0.activationFactID] ?? .max, .occurrence($0)) }
                events += asNeeded.turnAdvances.filter {
                    $0.revisionID == revision.id && $0.day == eventDay
                }.map { (factOrder[$0.factID] ?? .max, .advance($0)) }
                for (_, event) in events.sorted(by: { $0.0 < $1.0 }) {
                    switch event {
                    case .advance(let advance):
                        guard eligibleIDs.count > 1,
                              nextOwner(after: priorOwnerID, participants: revision.memberIDs,
                                        eligibleIDs: eligibleIDs) == advance.ownerID else { continue }
                        priorOwnerID = advance.ownerID
                    case .occurrence(let occurrence):
                        guard let ownerID = occurrence.assignedMemberID
                                ?? nextOwner(after: priorOwnerID, participants: revision.memberIDs,
                                             eligibleIDs: eligibleIDs),
                              eligibleIDs.contains(ownerID) else { continue }
                        if eventDay == day && occurrence.status == .open { activeOwnerID = ownerID }
                        if !occurrence.consumesTurnOnActivation {
                            guard occurrence.status == .completed,
                                  let closure = occurrence.closureFactID.flatMap({ factOrder[$0] }),
                                  !scheduledAssignments.contains(where: {
                                      $0.era == eventEraStart && $0.day > eventDay && $0.index < closure
                                  }) else { continue }
                        }
                        priorOwnerID = ownerID
                    }
                }
            }
        }
        if let activeOwnerID { return snapshot.member(activeOwnerID) }
        guard let revision = snapshot.configuration(choreID: choreID, on: day),
              !revision.isArchived, revision.mode == .alternating,
              revision.schedulingMode == .asNeeded else { return nil }
        if activeEraStart != alternatingEraStarts[revision.id] { priorOwnerID = nil }
        let ownerID = nextOwner(after: priorOwnerID, participants: revision.memberIDs,
                                eligibleIDs: Set(snapshot.members.filter {
                                    $0.role == .child && $0.isActive(on: day)
                                        && revision.memberIDs.contains($0.id)
                                }.map(\.id)))
        return ownerID.flatMap { snapshot.member($0) }
    }

    private static func previousConfiguration(before archived: ChoreRevision, on day: CivilDay,
                                              snapshot: HouseholdSnapshot) -> ChoreRevision? {
        guard let archivedIndex = snapshot.revisions.firstIndex(where: { $0.id == archived.id }) else { return nil }
        return snapshot.revisions[..<archivedIndex].filter {
            $0.choreID == archived.choreID && $0.effectiveDay <= day && !$0.isArchived
        }.enumerated().max {
            $0.element.effectiveDay == $1.element.effectiveDay
                ? $0.offset < $1.offset : $0.element.effectiveDay < $1.element.effectiveDay
        }?.element
    }

    private static func nextOwner(after priorOwnerID: UUID?, participants: [UUID],
                                  eligibleIDs: Set<UUID>) -> UUID? {
        guard !participants.isEmpty, !eligibleIDs.isEmpty else { return nil }
        let priorIndex = priorOwnerID.flatMap { participants.firstIndex(of: $0) }
        let start = priorIndex.map { ($0 + 1) % participants.count } ?? 0
        for offset in participants.indices {
            let candidate = participants[(start + offset) % participants.count]
            if eligibleIDs.contains(candidate) { return candidate }
        }
        return nil
    }
}
