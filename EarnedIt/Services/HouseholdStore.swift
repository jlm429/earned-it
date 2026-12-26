import Foundation
import Observation
import CloudKit
import UIKit

@MainActor
@Observable
final class HouseholdStore {
    static let supportedJournalCapability = JournalCapability.familyExtras
    @TaskLocal private static var cloudMutationToken: UUID?

    private enum MissingFamilyAccessOutcome: Equatable {
        case notMissing
        case familyDeleted
        case accessLost
    }

    private struct StaleOwnerMembershipReleaseCandidate {
        let lock: AccountMembershipLock
        let participantID: String
        let accountGeneration: UInt64
    }

    private static let pendingInvitationCleanupRetryDelay: TimeInterval = 30
    private let repository: HouseholdRepository
    private let transport: (any HouseholdTransport)?
    private let accountDataResetCoordinator: AccountDataResetCoordinator?
    private let localDataResetter: any AccountLocalDataResetting
    private let clock: () -> Date
    private let automaticSync: Bool
    private let activityAlerts: any ActivityAlerting
    private var processingActivityAlerts = false
    private var requestingActivityAlertPermission = false
    private(set) var activityAlertPermission: ActivityAlertPermission = .notDetermined
    private(set) var activityBadgePermission: ActivityAlertPermission = .notDetermined
    private(set) var snapshot = HouseholdSnapshot() {
        didSet { reconcileAssignmentReview() }
    }
    private(set) var session: DeviceSession {
        didSet {
            if (oldValue.location != nil && session.location != oldValue.location)
                || (oldValue.pendingFamilyDeletion != true && session.pendingFamilyDeletion == true)
                || (oldValue.accountDataResetProgress == nil && session.accountDataResetProgress != nil) {
                syncFeedback.reset()
            }
        }
    }
    private(set) var midnightTimerRevision = UUID()
    private(set) var today: Date {
        didSet {
            if assignmentReview != nil, CivilDay(oldValue, calendar: calendar) != day {
                reconcileAssignmentReview()
            }
        }
    }
    private(set) var isSyncing = false
    private(set) var syncMessage = "On this device"
    private(set) var lastSyncedAt: Date?
    private(set) var cloudAccessBlocked = false
    private(set) var cloudIsReadOnly = false
    private var transportRequiresAppUpdate = false
    private(set) var isCheckingAccountMembership = false
    private(set) var isJoiningInvitation = false
    private(set) var isDeletingAllEarnedItData = false
    private(set) var requiresMembershipRecovery = false
    private(set) var canReleaseStaleOwnerMembership = false
    private(set) var rejectedChanges: [UUID: String] = [:]
    var errorMessage: String?
    let syncFeedback: SyncFeedback
    var assignmentReview: AssignmentReview?
    private var syncAccountGeneration: UInt64?
    private var syncTask: Task<Void, Never>?
    private var activeSync: Task<Void, Error>?
    private var syncWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var invitationCleanupTail: Task<Void, Never>?
    private var syncAgain = false
    private var deferredAutomaticSync = false
    private var facts: [HouseholdFact] = []
    private var staleOwnerMembershipReleaseCandidate: StaleOwnerMembershipReleaseCandidate?
    private var recoveredOwnerDeletionCandidate: StaleOwnerMembershipReleaseCandidate?
    private var activeCloudMutationToken: UUID?
    private var cloudMutationWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var automaticMembershipReconciliationTask: Task<Void, Error>?
    private var automaticMembershipReconciliationID: UUID?

    init(repository: HouseholdRepository, transport: (any HouseholdTransport)? = nil,
         clock: @escaping () -> Date = { .now }, automaticSync: Bool = true,
         syncTiming: SyncFeedback.Timing = .init(),
         performLocalMigrations: Bool = true,
         activityAlerts: (any ActivityAlerting)? = nil,
         localDataResetter: any AccountLocalDataResetting = NoOpAccountLocalDataResetter(),
         accountDataResetCloudBoundary: (any AccountDataResetCloudBoundary)? = nil,
         accountDataResetJournal: FileAccountDataResetJournal? = nil) throws {
        syncFeedback = SyncFeedback(timing: syncTiming)
        self.repository = repository
        self.transport = transport
        self.localDataResetter = localDataResetter
        let resetBoundary: (any AccountDataResetCloudBoundary)?
        if let accountDataResetCloudBoundary {
            resetBoundary = accountDataResetCloudBoundary
        } else {
            resetBoundary = transport
        }
        let resetCoordinator = resetBoundary.map {
            AccountDataResetCoordinator(
                repository: repository,
                transport: $0,
                localDataResetter: localDataResetter,
                journal: accountDataResetJournal
            )
        }
        accountDataResetCoordinator = resetCoordinator
        self.clock = clock
        self.automaticSync = automaticSync
        self.activityAlerts = activityAlerts ?? DisabledActivityAlerts()
        session = try repository.session()
        if let resetCoordinator {
            _ = try resetCoordinator.restoredProgress()
            session = try repository.session()
        }
        today = clock()
        isCheckingAccountMembership = transport != nil && session.accountDataResetProgress == nil
            && session.householdID == nil
            && session.pendingInvitationAcceptance == nil && session.pendingInvitationPackage == nil
        cloudIsReadOnly = session.location != nil && session.cloudCanWrite != true
        try reload()
        if performLocalMigrations { try migrateLegacyProfileAccess() }
    }

    var household: Household? { snapshot.household }
    var hasPendingAccountDataReset: Bool { session.accountDataResetProgress != nil }
    var hasPendingInvitationPackage: Bool { session.pendingInvitationPackage != nil }
    var hasPendingInvitationAcceptance: Bool { session.pendingInvitationAcceptance != nil }
    var lastJoinReceipt: LastJoinReceipt? { session.lastJoinReceipt }
    var hasFamilyDeletionNotice: Bool { session.familyDeletionNoticeState == .pending }
    var hasUnavailableFamilyRecovery: Bool { session.unavailableFamilyRecovery != nil }
    var unavailableFamilyReason: UnavailableFamilyReason? { session.unavailableFamilyRecovery?.reason }
    var calendar: Calendar { household?.calendar ?? AppCalendar.current }
    var day: CivilDay { CivilDay(today, calendar: calendar) }
    var nextHouseholdMidnight: Date { tomorrow.date(in: calendar) }
    var tomorrow: CivilDay { day.adding(days: 1, calendar: calendar) }
    var profiles: [FamilyMember] { PermissionService.availableProfiles(snapshot: snapshot, session: session, day: day) }
    var selectedMember: FamilyMember? { profiles.first { $0.id == session.selectedMemberID } }
    var children: [FamilyMember] { snapshot.members.filter { $0.role == .child && snapshot.isActive($0, on: tomorrow) } }
    var pendingCount: Int { (try? session.householdID.map { try repository.pending(householdID: $0).count }) ?? 0 }
    var hasPendingChanges: Bool {
        guard let id = session.householdID else { return false }
        return (try? repository.hasPending(householdID: id)) == true
    }
    var pendingRequests: [ProfileRequest] {
        snapshot.requests.filter { request in !snapshot.grants.contains { $0.requestID == request.id } }
    }
    var currentRequest: ProfileRequest? {
        snapshot.requests.last { $0.deviceID == session.deviceID && $0.cloudParticipantID == session.cloudParticipantID }
    }
    var familyInvitations: [FamilyInvitation] { snapshot.invitations.sorted { $0.createdAt > $1.createdAt } }
    var familyAccessLost: Bool { session.familyAccessLost == true }
    var canRemoveUnavailableFamilyFromDevice: Bool {
        familyAccessLost && session.accountMembershipLockAttemptID == nil
    }
    var canDeleteFamily: Bool {
        guard let selectedMember else { return false }
        return selectedMember.role == .parent && session.location?.isOwner == true
            && selectedMember.id == snapshot.creatorMemberID
    }
    var canDeleteAllFamilyData: Bool {
        guard let selectedMember, selectedMember.role == .parent,
              selectedMember.id == snapshot.creatorMemberID else { return false }
        return session.location == nil || session.location?.isOwner == true
    }
    var canFinishDeletingFamily: Bool {
        canFinishRecoveredFamilyDeletion || (canDeleteFamily && familyAccessLost
            && session.pendingFamilyDeletion == true && session.accountMembershipLockAttemptID != nil)
    }
    var canFinishRecoveredFamilyDeletion: Bool {
        requiresMembershipRecovery && session.householdID == nil && recoveredOwnerDeletionCandidate != nil
    }
    var pendingInvitationCleanupID: String? {
        guard let pending = session.pendingInvitationAcceptance else { return nil }
        return "\(pending.location.id)/\(pending.invitationID?.uuidString ?? "pending")/\(pending.phase.rawValue)"
    }
    var latestInvitationDiagnostics: String? { transport?.familyTransitionDiagnostics.latestInvitationTrace }
    var requiresAppUpdate: Bool {
        transportRequiresAppUpdate
            || snapshot.requiredJournalCapability > Self.supportedJournalCapability
    }

    func recordInvitationErrorBeforePresentation(_ error: Error) {
        transport?.familyTransitionDiagnostics.recordUserFacingErrorConversion(error)
    }

    func cloudAccountDidChange() {
        canReleaseStaleOwnerMembership = false
        staleOwnerMembershipReleaseCandidate = nil
        recoveredOwnerDeletionCandidate = nil
        transport?.accountDidChange()
        invalidateStaleSync()
    }

    private func invalidateStaleSync() {
        let generation = transport?.accountGeneration
        guard syncAccountGeneration != generation else { return }
        syncAccountGeneration = generation
        syncTask?.cancel()
        syncTask = nil
        deferredAutomaticSync = false
        syncFeedback.reset()
    }

    func deleteAllEarnedItData() async throws {
        await cancelAutomaticMembershipReconciliation()
        try await withExclusiveCloudMutation(allowPendingReset: true) {
            guard !isSyncing, activeSync == nil else { throw HouseholdError.pendingChanges }
            try await requireNoUnfinishedOwnerDeletionBeforeAccountReset()
            guard let accountDataResetCoordinator else { throw HouseholdError.cloudUnavailable }
            guard !isDeletingAllEarnedItData else { return }
            isDeletingAllEarnedItData = true
            isCheckingAccountMembership = false
            syncTask?.cancel()
            invitationCleanupTail?.cancel()
            ShareAcceptance.shared.pending = nil
            syncAgain = false
            defer {
                ShareAcceptance.shared.pending = nil
                isDeletingAllEarnedItData = false
            }
            do {
                try await accountDataResetCoordinator.run { progress in
                    if let persisted = try? repository.session(),
                       persisted.accountDataResetProgress != nil || progress == nil {
                        session = persisted
                    } else {
                        session.accountDataResetProgress = progress
                    }
                }
                try resetAfterAccountDataReset()
            } catch {
                if let persisted = try? repository.session(), persisted.accountDataResetProgress != nil {
                    session = persisted
                }
                throw error
            }
        }
    }

    func reconcileAccountMembershipLockAutomatically() async throws {
        if let task = automaticMembershipReconciliationTask {
            try await task.value
            return
        }
        let id = UUID()
        let task = Task { try await self.reconcileAccountMembershipLock() }
        automaticMembershipReconciliationTask = task
        automaticMembershipReconciliationID = id
        defer {
            if automaticMembershipReconciliationID == id {
                automaticMembershipReconciliationTask = nil
                automaticMembershipReconciliationID = nil
            }
        }
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    func retryAccountMembershipRecovery() async throws {
        await cancelAutomaticMembershipReconciliation()
        try await reconcileAccountMembershipLock()
    }

    private func cancelAutomaticMembershipReconciliation() async {
        guard let task = automaticMembershipReconciliationTask else { return }
        let id = automaticMembershipReconciliationID
        task.cancel()
        _ = try? await task.value
        if automaticMembershipReconciliationID == id {
            automaticMembershipReconciliationTask = nil
            automaticMembershipReconciliationID = nil
        }
    }

    private func waitForActiveCloudMutation() async throws {
        guard activeCloudMutationToken != nil else { return }
        try Task.checkCancellation()
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard activeCloudMutationToken != nil else {
                    continuation.resume()
                    return
                }
                cloudMutationWaiters[id] = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let continuation = self?.cloudMutationWaiters.removeValue(forKey: id) else { return }
                continuation.resume(throwing: CancellationError())
            }
        }
    }

    private func resumeCloudMutationWaiters() {
        let waiters = Array(cloudMutationWaiters.values)
        cloudMutationWaiters.removeAll()
        for continuation in waiters { continuation.resume() }
    }

    private func withExclusiveCloudMutation<T>(
        allowPendingReset: Bool = false,
        cancelScheduledSync: Bool = false,
        whenCloudMutationActive: (@MainActor () -> T)? = nil,
        _ operation: @MainActor () async throws -> T
    ) async throws -> T {
        if let token = Self.cloudMutationToken {
            guard token == activeCloudMutationToken else {
                if activeCloudMutationToken != nil, let whenCloudMutationActive {
                    return whenCloudMutationActive()
                }
                throw HouseholdError.pendingChanges
            }
            return try await operation()
        }
        if activeCloudMutationToken != nil {
            if let whenCloudMutationActive { return whenCloudMutationActive() }
            throw HouseholdError.pendingChanges
        }
        guard !isDeletingAllEarnedItData,
              allowPendingReset || !hasPendingAccountDataReset else {
            throw HouseholdError.pendingChanges
        }
        let token = UUID()
        activeCloudMutationToken = token
        if cancelScheduledSync { invalidateStaleSync() }
        let interruptedLocation = cancelScheduledSync && syncTask?.isCancelled == false ? session.location : nil
        let interruptedGeneration = syncAccountGeneration
        if cancelScheduledSync {
            syncTask?.cancel()
            syncTask = nil
        }
        defer {
            let ownsMutation = activeCloudMutationToken == token
            let shouldRunDeferredSync = ownsMutation && deferredAutomaticSync
            if ownsMutation {
                activeCloudMutationToken = nil
                resumeCloudMutationWaiters()
            }
            if shouldRunDeferredSync {
                deferredAutomaticSync = false
                scheduleSync()
            } else if ownsMutation, let interruptedLocation, session.location == interruptedLocation,
                      transport?.accountGeneration == interruptedGeneration,
                      hasPendingChanges || (syncFeedback.location == interruptedLocation && syncFeedback.retryAt != nil) {
                scheduleSync()
            }
        }
        return try await Self.$cloudMutationToken.withValue(token) {
            try await operation()
        }
    }

    private func requireInvitationIngressAllowed() throws {
        guard !isDeletingAllEarnedItData, !hasPendingAccountDataReset,
              !hasUnavailableFamilyRecovery, recoveredOwnerDeletionCandidate == nil else {
            throw HouseholdError.pendingChanges
        }
    }

    private func resetAfterAccountDataReset() throws {
        session = try repository.session()
        facts = []
        rejectedChanges = [:]
        snapshot = HouseholdSnapshot()
        syncMessage = "On this device"
        lastSyncedAt = nil
        cloudAccessBlocked = false
        cloudIsReadOnly = false
        transportRequiresAppUpdate = false
        isCheckingAccountMembership = false
        requiresMembershipRecovery = false
        canReleaseStaleOwnerMembership = false
        staleOwnerMembershipReleaseCandidate = nil
        transport?.familyTransitionDiagnostics.clearInvitationAttempt()
        errorMessage = nil
    }

    #if DEBUG
    func prepareStaleOwnerMembershipRecoveryUITest() {
        guard session.householdID == nil, session.pendingInvitationAcceptance == nil else { return }
        isCheckingAccountMembership = false
        requiresMembershipRecovery = true
        canReleaseStaleOwnerMembership = true
    }

    func prepareMembershipRecoveryProgressUITest() {
        guard session.householdID == nil, session.pendingInvitationAcceptance == nil else { return }
        isCheckingAccountMembership = true
        requiresMembershipRecovery = false
        canReleaseStaleOwnerMembership = false
    }

    func prepareRecoveredOwnerDeletionUITest() {
        guard session.householdID == nil else { return }
        let householdID = UUID()
        isCheckingAccountMembership = false
        requiresMembershipRecovery = true
        recoveredOwnerDeletionCandidate = .init(
            lock: AccountMembershipLock(householdID: householdID, attemptID: UUID(), state: .active,
                expiresAt: .distantFuture, claimBinding: AccountMembershipBinding.owner(householdID: householdID),
                ownerAuthorityBinding: AccountMembershipBinding.ownerAuthority(participantID: "synthetic-owner")),
            participantID: "synthetic-owner", accountGeneration: 0
        )
    }

    func preparePendingFamilyDeletionUITest() throws {
        guard let household else { return }
        var updated = session
        updated.location = CloudLocation(
            householdID: household.id,
            zoneName: "EarnedIt-\(household.id.uuidString)",
            ownerName: "synthetic-owner",
            isOwner: true
        )
        updated.cloudParticipantID = "synthetic-owner"
        updated.accountMembershipLockAttemptID = UUID()
        updated.pendingFamilyDeletion = true
        try repository.commit(facts: [], session: updated)
        session = updated
        syncTask?.cancel()
        syncTask = nil
        syncAgain = false
        deferredAutomaticSync = false
        isCheckingAccountMembership = false
    }

    func prepareFamilyAccessLostUITest() throws {
        guard let household else { return }
        var updated = session
        updated.location = CloudLocation(
            householdID: household.id,
            zoneName: "EarnedIt-\(household.id.uuidString)",
            ownerName: "synthetic-owner",
            isOwner: false
        )
        updated.cloudParticipantID = "synthetic-child"
        updated.accountMembershipLockAttemptID = UUID()
        updated.familyAccessLost = true
        try repository.commit(facts: [], session: updated)
        session = updated
        cloudAccessBlocked = true
        cloudIsReadOnly = true
    }

    func prepareUnavailableFamilyRecoveryUITest() throws {
        if household == nil {
            try createFamily(name: "Deleted Family", parentName: "Parent")
            let child = try saveMember(name: "Child", role: .child, avatar: .star)
            try finishSetup()
            try selectProfile(child.id)
        }
        guard let household else { throw HouseholdError.noHousehold }
        let attemptID = UUID()
        let participant = "synthetic-child"
        let claimBinding = "synthetic-deleted-family-claim"
        var updated = session
        updated.location = CloudLocation(
            householdID: household.id,
            zoneName: "EarnedIt-\(household.id.uuidString)",
            ownerName: "synthetic-owner",
            isOwner: false
        )
        updated.cloudParticipantID = participant
        updated.accountMembershipLockAttemptID = attemptID
        updated.accountMembershipClaimBinding = claimBinding
        updated.cloudCanWrite = false
        updated.familyAccessLost = false
        updated.unavailableFamilyRecovery = UnavailableFamilyRecovery(
            householdID: household.id,
            membershipAttemptID: attemptID,
            claimBinding: claimBinding,
            ownerAuthorityBinding: AccountMembershipBinding.ownerAuthority(participantID: "synthetic-owner"),
            reason: .deleted,
            membershipReleased: true
        )
        try repository.commit(facts: [], session: updated)
        session = updated
        cloudAccessBlocked = true
        cloudIsReadOnly = true
    }

    func prepareInvitationActionsUITest(isOwner: Bool) throws {
        if household == nil {
            try createFamily(name: "Invitation Test Family", parentName: "Test Parent")
            let child = try saveMember(name: "Hanna", role: .child, avatar: .flower)
            try finishSetup()
            guard let household, let parent = selectedMember else { throw HouseholdError.noHousehold }
            let shareURL = URL(string: "https://test.invalid/synthetic-invitation")!
            let invitation = FamilyInvitation(
                id: UUID(),
                householdID: household.id,
                claimFactID: UUID(),
                memberID: child.id,
                role: .child,
                codeDigest: InvitationCode.digest("2345-6789-AB")!,
                createdAt: clock(),
                expiresAt: .distantFuture,
                createdByMemberID: parent.id,
                cloudShareParticipantID: "synthetic-invitation-participant",
                cloudShareURLDigest: InvitationCode.shareURLDigest(shareURL)
            )
            try append([.invitation(invitation)], scheduleSynchronization: false)
            var updated = session
            updated.location = CloudLocation(
                householdID: household.id,
                zoneName: "EarnedIt-\(household.id.uuidString)",
                ownerName: "synthetic-owner",
                isOwner: isOwner
            )
            updated.cloudParticipantID = isOwner ? "synthetic-owner" : "synthetic-invited-parent"
            try repository.commit(facts: [], session: updated)
            session = updated
        }
    }
    #endif

    func dailyList(on date: Date? = nil) -> [DailyChore] {
        ChoreRules.dailyList(snapshot: snapshot, day: CivilDay(date ?? today, calendar: calendar), today: day)
    }

    func nextAlternatingOwner(choreID: UUID) -> FamilyMember? {
        ChoreRules.nextAlternatingOwner(choreID: choreID, on: day, snapshot: snapshot)
    }

    func choreAssignmentDay(choreID: UUID) -> CivilDay {
        snapshot.revisions.contains { $0.choreID == choreID } ? tomorrow : day
    }

    func eligibleChildren(choreID: UUID) -> [FamilyMember] {
        let effective = choreAssignmentDay(choreID: choreID)
        return snapshot.members.filter { $0.role == .child && snapshot.isActive($0, on: effective) }
    }

    func orderedEligibleChildren(choreID: UUID, selectedMemberIDs: Set<UUID>) -> [FamilyMember] {
        let eligible = eligibleChildren(choreID: choreID)
        let byID = Dictionary(uniqueKeysWithValues: eligible.map { ($0.id, $0) })
        let effective = choreAssignmentDay(choreID: choreID)
        let retained = snapshot.configuration(choreID: choreID, on: effective)?.memberIDs.compactMap {
            selectedMemberIDs.contains($0) ? byID[$0] : nil
        } ?? []
        let retainedIDs = Set(retained.map(\.id))
        return retained + eligible.filter { selectedMemberIDs.contains($0.id) && !retainedIDs.contains($0.id) }
    }

    func weekFacts(for memberID: UUID, containing date: Date? = nil) -> [DayFacts] {
        MetricsService.weekFacts(childID: memberID, containing: date ?? today, snapshot: snapshot, today: today)
    }

    func allowanceWeek(for memberID: UUID, containing date: Date? = nil) -> AllowanceWeek {
        AllowanceService.week(childID: memberID, containing: date ?? today, snapshot: snapshot, today: today)
    }

    func allowanceHistory(for memberID: UUID) -> [AllowanceWeek] {
        AllowanceService.history(childID: memberID, snapshot: snapshot, today: today)
    }

    func bonusHistory(for memberID: UUID) -> [RecordedBonus] {
        FamilyExtrasRules.bonuses(memberID: memberID, snapshot: snapshot)
    }

    func awardBonus(memberID: UUID, text: String, currencyCode: String, note: String,
                    awardID: UUID, locale: Locale = .autoupdatingCurrent) throws {
        refreshDate()
        try requireParent()
        guard let parent = selectedMember, let child = snapshot.member(memberID),
              child.role == .child, snapshot.isActive(child, on: day),
              let amount = try AllowanceAmount.parse(text, currencyCode: currencyCode, locale: locale),
              amount.minorUnits > 0, note.count <= 120 else { throw HouseholdError.invalidBonus }
        let award = BonusAward(memberID: memberID, amount: amount, day: day,
                               note: note.trimmingCharacters(in: .whitespacesAndNewlines),
                               recordedByMemberID: parent.id)
        // Repeated Save on the same form is idempotent. Independent awards remain distinct.
        if let existing = snapshot.orderedFacts.first(where: { $0.id == awardID }) {
            guard existing.body == .bonusAward(award) else { throw HouseholdError.invalidBonus }
            return
        }
        try append(.bonusAward(award), id: awardID)
    }

    func canNudge(_ chore: DailyChore) -> Bool {
        guard selectedMember?.role == .parent, !cloudIsReadOnly, !cloudAccessBlocked else { return false }
        return FamilyExtrasRules.nudgeTargets(for: chore).contains {
            !FamilyExtrasRules.hasNudge(for: chore, memberID: $0.id, snapshot: snapshot, now: clock())
        }
    }

    func nudge(choreID: UUID, occurrenceID: UUID? = nil) throws {
        refreshDate()
        try requireParent()
        guard let parent = selectedMember,
              let chore = dailyList().first(where: { $0.choreID == choreID && $0.occurrenceID == occurrenceID }),
              canNudge(chore) else { throw HouseholdError.nudgeUnavailable }
        for child in FamilyExtrasRules.nudgeTargets(for: chore) where
            !FamilyExtrasRules.hasNudge(for: chore, memberID: child.id, snapshot: snapshot, now: clock()) {
            try append(.choreNudge(ChoreNudge(scope: ChoreScope(chore), memberID: child.id,
                                             recordedByMemberID: parent.id, sentAt: today)))
        }
    }

    var swaps: [ProjectedSwap] { SwapRules.project(snapshot: snapshot, today: day) }

    func swapCandidates(for chore: DailyChore) -> [(FamilyMember, CivilDay)] {
        guard let actor = selectedMember, !cloudIsReadOnly, !cloudAccessBlocked else { return [] }
        return SwapRules.candidates(for: chore, actor: actor, snapshot: snapshot, today: day)
    }

    func requestSwap(choreID: UUID, recipientID: UUID) throws {
        refreshDate()
        try requireWriteAccess()
        guard let actor = selectedMember,
              let chore = dailyList().first(where: { $0.choreID == choreID && $0.occurrenceID == nil }),
              let candidate = swapCandidates(for: chore).first(where: { $0.0.id == recipientID })
        else { throw HouseholdError.swapUnavailable }
        try append(.swapRequest(SwapRequest(scope: ChoreScope(chore), requesterID: actor.id,
                                            recipientID: recipientID, repaymentDay: candidate.1)))
    }

    func decideSwap(requestFactID: UUID, kind: SwapDecisionKind) throws {
        refreshDate()
        try requireWriteAccess()
        guard let actor = selectedMember, actor.role == .child,
              let swap = swaps.first(where: { $0.id == requestFactID }), swap.status == .pending,
              swap.request.scope.day == day,
              actor.id == (kind == .cancelled ? swap.request.requesterID : swap.request.recipientID)
        else { throw HouseholdError.swapUnavailable }
        try append(.swapDecision(SwapDecision(requestFactID: requestFactID, memberID: actor.id,
                                              day: day, kind: kind)))
    }

    func saveAllowance(memberID: UUID, text: String, currencyCode: String, locale: Locale = .autoupdatingCurrent) throws {
        try requireParent()
        guard let member = snapshot.member(memberID), member.role == .child,
              snapshot.isActive(member, on: day) else { throw HouseholdError.permission }
        let amount = try AllowanceAmount.parse(text, currencyCode: currencyCode, locale: locale)
        let start = CivilDay(AppCalendar.weekStart(containing: today, calendar: calendar), calendar: calendar)
        try append(.allowance(AllowanceRevision(memberID: memberID, effectiveWeek: start, amount: amount)))
    }

    /// A local presentation receipt prevents replay after relaunch without syncing profile selection.
    func consumeCelebration(for memberID: UUID) throws -> Bool {
        today = clock()
        guard selectedMember?.id == memberID, selectedMember?.role == .child,
              let previous = allowanceHistory(for: memberID).dropFirst().first, previous.earned else { return false }
        guard !(session.celebratedWeeks ?? []).contains(previous.id) else { return false }
        let retained = Set(snapshot.members.filter { $0.role == .child }.flatMap { allowanceHistory(for: $0.id).map(\.id) })
        var updated = session
        updated.celebratedWeeks = (session.celebratedWeeks ?? []).filter { retained.contains($0) } + [previous.id]
        try repository.commit(facts: [], session: updated)
        session = updated
        return true
    }

    func perform(_ action: () throws -> Void) {
        do { try action() } catch { errorMessage = error.localizedDescription }
    }

    func significantTimeChanged() {
        midnightTimerRevision = UUID()
        refreshDate()
    }

    func refreshDate() {
        today = clock()
        scheduleSync()
    }

    func selectProfile(_ id: UUID?) throws {
        today = clock()
        if let id, !profiles.contains(where: { $0.id == id }) { throw HouseholdError.permission }
        var updated = session
        updated.selectedMemberID = id
        try repository.commit(facts: [], session: updated)
        session = updated
        activityAlerts.setEnabled(false)
        Task { await activityAlerts.clear() }
    }

    var activity: [FamilyActivity] {
        guard let member = selectedMember, !familyAccessLost, !hasPendingAccountDataReset,
              !requiresAppUpdate else { return [] }
        return FamilyActivityRules.activity(snapshot: snapshot, today: day)
            .filter { $0.recipientIDs.contains(member.id) }
    }

    var unreadActivityCount: Int { activity.filter { !isActivityRead($0) }.count }
    var activityRevision: String {
        "\(session.householdID?.uuidString ?? "")/\(selectedMember?.id.uuidString ?? "")/\(snapshot.orderedFacts.count)/\(day)/\(cloudAccessBlocked)/\(familyAccessLost)/\(activityAlertsEnabled)/\(unreadActivityCount)"
    }

    private func activityKey(_ item: FamilyActivity, memberID: UUID) -> String {
        "\(session.householdID?.uuidString ?? "")/\(memberID)/\(item.id)"
    }

    func isActivityRead(_ item: FamilyActivity) -> Bool {
        guard let member = selectedMember else { return true }
        return session.readActivityKeys?.contains(activityKey(item, memberID: member.id)) == true
    }

    func markActivityRead(_ item: FamilyActivity) throws {
        guard let member = selectedMember, activity.contains(where: { $0.id == item.id }) else { return }
        var updated = session
        updated.readActivityKeys = Array(Set((updated.readActivityKeys ?? []) + [activityKey(item, memberID: member.id)]))
        try repository.commit(facts: [], session: updated)
        session = updated
    }

    var activityAlertsEnabled: Bool {
        session.activityAlertsEnabled ?? (activityAlertPermission == .allowed)
    }

    var activityAlertsNeedSettings: Bool {
        activityAlertPermission == .denied || activityBadgePermission == .denied
    }

    func setActivityAlertsEnabled(_ enabled: Bool) async {
        do {
            var updated = session
            updated.activityAlertsEnabled = enabled
            // Enabling never replays this profile's existing Activity backlog.
            if enabled, let member = selectedMember {
                updated.processedActivityAlertKeys = Array(Set((updated.processedActivityAlertKeys ?? [])
                    + activity.map { activityKey($0, memberID: member.id) }))
            }
            try repository.commit(facts: [], session: updated)
            session = updated
            activityAlerts.setEnabled(false)
            if !enabled {
                await activityAlerts.clear()
            } else {
                activityAlertPermission = await activityAlerts.permission()
                if activityAlertsEnabled, activityAlertPermission == .notDetermined,
                   !requestingActivityAlertPermission {
                    requestingActivityAlertPermission = true
                    defer { requestingActivityAlertPermission = false }
                    activityAlertPermission = try await activityAlerts.requestPermission()
                }
            }
            await processActivityAlerts()
        } catch { errorMessage = error.localizedDescription }
    }

    func requestActivityAlertPermission() async {
        await setActivityAlertsEnabled(true)
    }

    /// Alert receipts are local, profile-scoped, and independent of unread activity.
    /// A denied alert never removes the source fact or blocks chore mutations.
    func processActivityAlerts() async {
        guard !processingActivityAlerts else { return }
        let startingRevision = activityRevision
        processingActivityAlerts = true
        defer {
            processingActivityAlerts = false
            if activityRevision != startingRevision {
                Task { await processActivityAlerts() }
            }
        }
        activityAlertPermission = await activityAlerts.permission()
        activityBadgePermission = await activityAlerts.badgePermission()
        guard let member = selectedMember, !cloudAccessBlocked, !familyAccessLost,
              !hasPendingAccountDataReset, !requiresAppUpdate else {
            activityAlerts.setEnabled(false)
            await activityAlerts.clear()
            return
        }
        activityAlerts.setEnabled(activityAlertsEnabled && activityAlertPermission == .allowed)
        if !activityAlertsEnabled || activityAlertPermission != .allowed {
            await activityAlerts.clear()
        } else if activityBadgePermission == .allowed {
            do { try await activityAlerts.setBadgeCount(unreadActivityCount) }
            catch { if !Task.isCancelled { errorMessage = error.localizedDescription } }
        }
        let expectedHouseholdID = session.householdID
        let unprocessed = activity.filter {
            session.processedActivityAlertKeys?.contains(activityKey($0, memberID: member.id)) != true
        }
        guard !unprocessed.isEmpty else { return }
        let incoming = unprocessed.filter { item in
            item.isAlertEligible && !isActivityRead(item)
                && snapshot.orderedFacts.first(where: { $0.id == item.id })?.authorMemberID != member.id
                && (item.punt == nil || item.punt?.status == .pending)
        }
        do {
            if activityAlertsEnabled, activityAlertPermission == .allowed, let latest = incoming.first {
                try await activityAlerts.deliver(identifier: activityKey(latest, memberID: member.id))
                // A chore may be completed while the native notification call is suspended.
                if !activity.contains(where: { $0.id == latest.id }) { await activityAlerts.clear() }
            }
            guard selectedMember?.id == member.id, session.householdID == expectedHouseholdID,
                  !familyAccessLost, !hasPendingAccountDataReset else {
                await activityAlerts.clear()
                return
            }
            if !activityAlertsEnabled { await activityAlerts.clear() }
            var updated = session
            updated.processedActivityAlertKeys = Array(Set((updated.processedActivityAlertKeys ?? [])
                + unprocessed.map { activityKey($0, memberID: member.id) }))
            try repository.commit(facts: [], session: updated)
            session = updated
            if activityBadgePermission == .allowed {
                try await activityAlerts.setBadgeCount(activityAlertsEnabled && activityAlertPermission == .allowed
                                                       ? unreadActivityCount : 0)
            }
        } catch {
            if !Task.isCancelled { errorMessage = error.localizedDescription }
        }
    }

    func createFamily(name: String, parentName: String, timeZone: TimeZone = .current) throws {
        today = clock()
        try requireWriteAccess()
        guard session.householdID == nil else { throw HouseholdError.alreadyHasHousehold }
        guard session.pendingInvitationAcceptance == nil else {
            throw HouseholdError.accountMembershipConflict
        }
        guard !requiresMembershipRecovery else { throw HouseholdError.accountMembershipConflict }
        let name = try validatedName(name)
        let parentName = try validatedName(parentName)
        var calendar = AppCalendar.current
        calendar.timeZone = timeZone
        let household = Household(id: UUID(), name: name, timeZoneID: timeZone.identifier,
                                  createdDay: CivilDay(clock(), calendar: calendar), creatorDeviceID: session.deviceID)
        let parent = FamilyMember(id: UUID(), householdID: household.id, displayName: parentName,
                                  role: .parent, avatar: .sun, joinedDay: household.createdDay)
        var updated = session
        updated.householdID = household.id
        updated.selectedMemberID = parent.id
        updated.legacyProfileIDs = []
        let created = [
            HouseholdFact(id: UUID(), householdID: household.id, sequence: 1, authorDeviceID: session.deviceID,
                          authorMemberID: parent.id, body: .household(household)),
            HouseholdFact(id: UUID(), householdID: household.id, sequence: 2, authorDeviceID: session.deviceID,
                          authorMemberID: parent.id, body: .member(parent))
        ]
        try repository.commit(facts: created, session: updated)
        session = updated
        try reload()
    }

    func finishSetup() throws {
        try requireParent()
        guard var household, !children.isEmpty else { throw HouseholdError.missingChildren }
        household.isSetupComplete = true
        try append(.household(household))
    }

    func renameFamily(_ name: String) throws {
        try requireParent()
        guard session.pendingFamilyDeletion != true else { throw HouseholdError.permission }
        guard var household else { throw HouseholdError.noHousehold }
        let name = try validatedName(name)
        guard name != household.name else { return }
        household.name = name
        try append(.household(household))
    }

    @discardableResult
    func saveMember(id: UUID = UUID(), name: String, role: UserRole, avatar: AvatarOption) throws -> FamilyMember {
        try requireParent()
        guard let household else { throw HouseholdError.noHousehold }
        let name = try validatedName(name)
        guard !snapshot.members.contains(where: {
            $0.id != id && $0.role == role && $0.archivedFrom == nil
                && $0.displayName.localizedCaseInsensitiveCompare(name) == .orderedSame
        }) else { throw HouseholdError.duplicateName }
        let member: FamilyMember
        if var existing = snapshot.member(id) {
            guard existing.role == role else { throw HouseholdError.permission }
            existing.displayName = name
            existing.avatar = avatar
            member = existing
        } else {
            // Joining all-children chores is immediate, independent of next-day chore edits.
            // Persist the household day so reload and sync never backdate membership.
            member = FamilyMember(id: id, householdID: household.id, displayName: name, role: role,
                                  avatar: avatar, joinedDay: role == .child || !household.isSetupComplete ? day : tomorrow)
        }
        try append(.member(member))
        return member
    }

    func archiveMember(_ id: UUID) throws {
        try requireParent()
        guard var member = snapshot.member(id), member.id != selectedMember?.id else { throw HouseholdError.lastParent }
        if member.role == .parent && snapshot.members.filter({ $0.role == .parent && snapshot.isActive($0, on: tomorrow) }).count <= 1 {
            throw HouseholdError.lastParent
        }
        member.archivedFrom = tomorrow
        try append(.member(member))
    }

    @discardableResult
    func saveChore(choreID: UUID = UUID(), weekday: Weekday, title: String, notes: String = "",
                   category: ResponsibilityCategory = .home, mode: RequirementMode, memberIDs: [UUID],
                   schedulingMode: ChoreSchedulingMode = .scheduled,
                   firstAlternatingMemberID: UUID? = nil) throws -> UUID {
        try requireParent()
        guard let household else { throw HouseholdError.noHousehold }
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.count <= 80, notes.count <= 300 else { throw HouseholdError.invalidAssignment }
        let effective = choreAssignmentDay(choreID: choreID)
        guard !snapshot.isChoreDeleted(choreID, on: effective) else { throw HouseholdError.invalidAssignment }
        let eligible = eligibleChildren(choreID: choreID)
        let eligibleIDs = eligible.map(\.id)
        let ids = Set(memberIDs)
        let current = snapshot.configuration(choreID: choreID, on: effective)
        let currentIsLegacy = current.map { !RequirementMode.assignmentChoices.contains($0.mode) } ?? false
        let preservesLegacy = currentIsLegacy && current?.mode == mode && current?.memberIDs == memberIDs
        if currentIsLegacy && !RequirementMode.assignmentChoices.contains(mode) && !preservesLegacy {
            throw HouseholdError.invalidAssignment
        }
        if !preservesLegacy {
            guard mode == .all || ids.isSubset(of: Set(eligibleIDs)) else { throw HouseholdError.invalidAssignment }
            switch mode {
            case .particular: guard ids.count == 1 else { throw HouseholdError.invalidAssignment }
            case .multiple: guard ids.count >= 2 else { throw HouseholdError.invalidAssignment }
            case .anyOne: guard !ids.isEmpty else { throw HouseholdError.invalidAssignment }
            case .all: guard !eligibleIDs.isEmpty else { throw HouseholdError.invalidAssignment }
            case .alternating: guard ids.count >= 2 else { throw HouseholdError.invalidAssignment }
            }
        }
        var orderedIDs = preservesLegacy ? memberIDs
            : orderedEligibleChildren(choreID: choreID, selectedMemberIDs: ids).map(\.id)
        if mode == .alternating {
            if current != nil, current?.mode != .alternating, firstAlternatingMemberID == nil {
                throw HouseholdError.invalidAssignment
            }
            let implicitFirstID = current?.memberIDs.first(where: orderedIDs.contains) ?? memberIDs.first
            var firstID = firstAlternatingMemberID ?? implicitFirstID
            if current?.mode == .alternating,
               firstAlternatingMemberID == current?.memberIDs.first,
               firstAlternatingMemberID.map({ !orderedIDs.contains($0) }) == true {
                firstID = implicitFirstID
            }
            guard let firstID, let index = orderedIDs.firstIndex(of: firstID) else {
                throw HouseholdError.invalidAssignment
            }
            orderedIDs = Array(orderedIDs[index...] + orderedIDs[..<index])
        }
        let revision = ChoreRevision(id: UUID(), householdID: household.id, choreID: choreID, weekday: weekday,
                                     effectiveDay: effective, title: title, notes: notes, category: category, mode: mode,
                                     memberIDs: mode == .all ? [] : orderedIDs, isArchived: false,
                                     schedulingMode: schedulingMode)
        try append(.chore(revision))
        return choreID
    }

    func archiveChore(_ choreID: UUID) throws {
        try requireParent()
        guard let old = snapshot.configuration(choreID: choreID, on: tomorrow) else { throw HouseholdError.invalidAssignment }
        try append(.chore(ChoreRevision(id: UUID(), householdID: old.householdID, choreID: choreID,
                                       weekday: old.weekday, effectiveDay: tomorrow, title: old.title, notes: old.notes,
                                       category: old.category, mode: old.mode, memberIDs: old.memberIDs, isArchived: true,
                                       schedulingMode: old.schedulingMode)))
    }

    /// Removes a chore from current lists immediately while retaining immutable dated facts.
    func deleteChore(_ choreID: UUID) throws {
        try requireParent()
        guard !snapshot.isChoreDeleted(choreID, on: day), let parent = selectedMember else {
            throw HouseholdError.invalidAssignment
        }
        let current = snapshot.configuration(choreID: choreID, on: day)
        let future = snapshot.configuration(choreID: choreID, on: tomorrow)
        let currentOccurrences = dailyList().filter { $0.choreID == choreID }
        let currentOccurrence = currentOccurrences.first
        guard current?.isArchived == false || future?.isArchived == false else {
            throw HouseholdError.invalidAssignment
        }
        var tombstones: [HouseholdFactBody] = []
        if let current, !current.isArchived {
            tombstones.append(.chore(ChoreRevision(
                id: UUID(), householdID: current.householdID, choreID: choreID,
                weekday: current.weekday, effectiveDay: day, title: current.title,
                notes: current.notes, category: current.category, mode: current.mode,
                memberIDs: current.memberIDs, isArchived: true,
                schedulingMode: current.schedulingMode
            )))
        }
        if let future, !future.isArchived, future.id != current?.id {
            tombstones.append(.chore(ChoreRevision(
                id: UUID(), householdID: future.householdID, choreID: choreID,
                weekday: future.weekday, effectiveDay: tomorrow, title: future.title,
                notes: future.notes, category: future.category, mode: future.mode,
                memberIDs: future.memberIDs, isArchived: true,
                schedulingMode: future.schedulingMode
            )))
        }
        if let current, current.schedulingMode == .asNeeded {
            let resolved = currentOccurrences.filter {
                $0.asNeededStatus == .completed
            }.compactMap { occurrence -> ResolvedAsNeededDeletionOccurrence? in
                guard let occurrenceID = occurrence.occurrenceID else { return nil }
                return ResolvedAsNeededDeletionOccurrence(
                    id: occurrenceID, revisionID: occurrence.configuration.id,
                    day: occurrence.day, eligibleMemberIDs: occurrence.eligibleMembers.map(\.id),
                    requiredMemberIDs: Array(occurrence.requiredMemberIDs),
                    assignedMemberID: occurrence.turnOwnerID,
                    contributions: occurrence.contributions.filter { $0.state != .unmarked },
                    excusedMemberIDs: occurrence.eligibleMembers.filter { member in
                        snapshot.excuses.contains {
                            $0.memberID == member.id && $0.day == day && $0.isExcused
                        }
                    }.map(\.id)
                )
            }
            tombstones.append(.occurrenceAwareChoreDeletion(OccurrenceAwareChoreDeletion(
                choreID: choreID, day: day, recordedByMemberID: parent.id,
                revisionID: current.id, resolvedOccurrences: resolved
            )))
            try appendOccurrenceAware(tombstones, recordedByMemberID: parent.id)
        } else {
            tombstones.append(.choreDeletion(ChoreDeletion(
                choreID: choreID, day: day, recordedByMemberID: parent.id,
                revisionID: current?.id,
                eligibleMemberIDs: currentOccurrence?.eligibleMembers.map(\.id),
                turnOwnerID: currentOccurrence?.turnOwnerID,
                wasNotNeeded: currentOccurrence?.isNotNeeded,
                resolvedContributions: currentOccurrence?.contributions.filter { $0.state != .unmarked },
                resolvedExcusedMemberIDs: currentOccurrence.map { occurrence in
                    occurrence.eligibleMembers.filter { member in
                        snapshot.excuses.contains {
                            $0.memberID == member.id && $0.day == day && $0.isExcused
                        }
                    }.map(\.id)
                } ?? []
            )))
            try append(tombstones)
        }
    }

    func activateAsNeededChore(choreID: UUID, date: Date? = nil) throws {
        try requireParent()
        let occurrenceDay = CivilDay(date ?? today, calendar: calendar)
        let projection = snapshot.asNeededProjection(choreID: choreID, through: occurrenceDay)
        guard occurrenceDay == day,
              let revision = snapshot.configuration(choreID: choreID, on: occurrenceDay),
              !revision.isArchived, !snapshot.isChoreDeleted(choreID, on: occurrenceDay),
              revision.schedulingMode == .asNeeded,
              projection.openOccurrence == nil,
              let parent = selectedMember else { throw HouseholdError.unavailableDay }
        let eligible = ChoreRules.eligibleMembers(for: revision, on: occurrenceDay, snapshot: snapshot)
        guard !eligible.isEmpty else { throw HouseholdError.unavailableDay }
        let assigned = revision.mode == .alternating
            ? ChoreRules.nextAlternatingOwner(choreID: choreID, on: occurrenceDay, snapshot: snapshot)?.id : nil
        if revision.mode == .alternating, assigned == nil { throw HouseholdError.unavailableDay }
        let required = revision.mode == .anyOne ? []
            : (assigned.map { [$0] } ?? eligible.map(\.id))
        try appendOccurrenceAware(.asNeededOccurrence(AsNeededOccurrence(
            id: UUID(), choreID: choreID, revisionID: revision.id, day: occurrenceDay,
            eligibleMemberIDs: eligible.map(\.id), requiredMemberIDs: required,
            assignedMemberID: assigned, expectedControlHeadID: projection.controlHeadID,
            recordedByMemberID: parent.id
        )), recordedByMemberID: parent.id)
    }

    private func requireCurrentAssignment(_ expected: AsNeededAssignment, choreID: UUID) throws {
        guard expected.id == choreID, expected.day == day, expected.open == nil,
              let current = assignment(for: choreID), current.open == nil,
              current.controlHead == expected.controlHead, current.revision.id == expected.revision.id,
              current.members.map(\.id) == expected.members.map(\.id) else {
            throw HouseholdError.unavailableDay
        }
    }

    func makeAsNeededChoreAvailable(choreID: UUID, expected: AsNeededAssignment? = nil) async throws {
        try requireParent()
        if let expected { try requireCurrentAssignment(expected, choreID: choreID) }
        // A peer may already have closed an occurrence that still looks open here.
        // Fresh opens carry their own expected head and assignment in the journal.
        if snapshot.asNeededProjection(choreID: choreID, through: day).openOccurrence != nil {
            try await refreshSharedHistoryBeforeAsNeededMutation()
        }
        try activateAsNeededChore(choreID: choreID)
    }

    func skipNextAlternatingChild(choreID: UUID) throws {
        try requireParent()
        let projection = snapshot.asNeededProjection(choreID: choreID, through: day)
        guard let revision = snapshot.configuration(choreID: choreID, on: day),
              !revision.isArchived, !snapshot.isChoreDeleted(choreID, on: day),
              revision.mode == .alternating,
              revision.schedulingMode == .asNeeded,
              projection.openOccurrence == nil,
              let owner = nextAlternatingOwner(choreID: choreID),
              Set(ChoreRules.eligibleMembers(for: revision, on: day, snapshot: snapshot).map(\.id)).count > 1,
              let parent = selectedMember else { throw HouseholdError.unavailableDay }
        try appendOccurrenceAware(.asNeededTurnAdvance(AsNeededTurnAdvance(
            choreID: choreID, revisionID: revision.id, expectedMemberID: owner.id,
            day: day, expectedControlHeadID: projection.controlHeadID,
            recordedByMemberID: parent.id
        )), recordedByMemberID: parent.id)
    }

    func withdrawAsNeededOccurrence(choreID: UUID, occurrenceID: UUID) throws {
        try requireParent()
        let projection = snapshot.asNeededProjection(choreID: choreID, through: day)
        guard let parent = selectedMember,
              projection.controlledOccurrenceID == occurrenceID,
              let open = projection.occurrences.first(where: { $0.id == occurrenceID && $0.status == .open }),
              !open.contributions.values.contains(where: { $0.state == .done }),
              let head = projection.controlHeadID else { throw HouseholdError.unavailableDay }
        try appendOccurrenceAware(.asNeededOccurrenceResolution(AsNeededOccurrenceResolution(
            occurrenceID: occurrenceID, choreID: choreID, revisionID: open.revisionID,
            day: open.day, state: .withdrawn, expectedControlHeadID: head,
            recordedByMemberID: parent.id
        )), recordedByMemberID: parent.id)
    }

    func withdrawAsNeededOccurrenceAfterRefreshing(choreID: UUID, occurrenceID: UUID) async throws {
        try await refreshSharedHistoryBeforeAsNeededMutation()
        try withdrawAsNeededOccurrence(choreID: choreID, occurrenceID: occurrenceID)
    }

    func skipNextAlternatingChildAfterRefreshing(expected: AsNeededAssignment) async throws {
        try await refreshSharedHistoryBeforeAsNeededMutation()
        try requireCurrentAssignment(expected, choreID: expected.id)
        try skipNextAlternatingChild(choreID: expected.id)
    }

    private func refreshSharedHistoryBeforeAsNeededMutation() async throws {
        try requireParent()
        guard session.location != nil else { return }
        do {
            try await synchronize()
        } catch let error as CKError where Self.canContinueAsNeededMutationOffline(after: error) {
            // The fact journal remains the source of truth while temporarily offline.
        }
        try requireParent()
    }

    private static func canContinueAsNeededMutationOffline(after error: CKError) -> Bool {
        switch error.code {
        case .networkFailure, .networkUnavailable, .requestRateLimited, .serviceUnavailable, .zoneBusy:
            return true
        default:
            return false
        }
    }

    func markOccurrenceNotNeeded(choreID: UUID, date: Date,
                                 alternatingSkipBehavior: AlternatingSkipBehavior? = nil) throws {
        try requireParent()
        let occurrenceDay = CivilDay(date, calendar: calendar)
        guard occurrenceDay <= day,
              let chore = dailyList(on: date).first(where: { $0.id == choreID }),
              chore.isScheduledOccurrence,
              !chore.isNotNeeded, chore.completedMembers.isEmpty,
              let parent = selectedMember else { throw HouseholdError.unavailableDay }
        if chore.configuration.mode == .alternating {
            guard alternatingSkipBehavior != nil else { throw HouseholdError.invalidAssignment }
        } else if alternatingSkipBehavior != nil {
            throw HouseholdError.invalidAssignment
        }
        try append(.occurrence(ChoreOccurrenceDisposition(
            choreID: choreID, revisionID: chore.configuration.id, day: chore.day, state: .notNeeded,
            alternatingSkipBehavior: alternatingSkipBehavior, recordedByMemberID: parent.id
        )))
    }

    func restoreScheduledRequirement(choreID: UUID, date: Date) throws {
        try requireParent()
        let occurrenceDay = CivilDay(date, calendar: calendar)
        guard occurrenceDay == day,
              let chore = dailyList(on: date).first(where: { $0.choreID == choreID }),
              chore.isScheduledOccurrence, chore.isNotNeeded,
              let dispositionFactID = snapshot.scheduledNotNeededFactID(
                choreID: choreID, revisionID: chore.configuration.id, on: occurrenceDay
              ), let parent = selectedMember else { throw HouseholdError.unavailableDay }
        try appendOccurrenceAware(.scheduledOccurrenceRestoration(ScheduledOccurrenceRestoration(
            choreID: choreID, revisionID: chore.configuration.id, day: occurrenceDay,
            dispositionFactID: dispositionFactID, recordedByMemberID: parent.id
        )), recordedByMemberID: parent.id)
    }

    func setCompletion(choreID: UUID, occurrenceID: UUID? = nil, memberID: UUID,
                       date: Date, state: DailyStateKind) throws {
        try requireWriteAccess()
        let requestedDay = CivilDay(date, calendar: calendar)
        if selectedMember?.role == .child && !PermissionService.canChildEdit(day: requestedDay, today: day) {
            throw HouseholdError.completionLocked
        }
        guard let actor = selectedMember else { throw HouseholdError.permission }
        guard !snapshot.deletedChoreIDs.contains(choreID) else { throw HouseholdError.unavailableDay }
        let matches = dailyList(on: date).filter { $0.choreID == choreID }
        let preferredOccurrenceID = occurrenceID ?? snapshot.asNeededProjection(
            choreID: choreID, through: day
        ).occurrences.last(where: { $0.day == requestedDay && $0.status != .withdrawn })?.id
        let chore = preferredOccurrenceID.flatMap { id in matches.first { $0.occurrenceID == id } }
            ?? matches.first(where: { $0.isActionableOccurrence }) ?? matches.last
        guard let chore, occurrenceID == nil || chore.occurrenceID == occurrenceID,
              PermissionService.canSetState(actor: actor, target: memberID, chore: chore, state: state) else {
            throw HouseholdError.permission
        }
        if state == .done && chore.state(for: memberID) == .done { return }
        if let occurrenceID = chore.occurrenceID {
            let projected = snapshot.asNeededProjection(choreID: choreID, through: day)
            guard let occurrence = projected.occurrences.first(where: { $0.id == occurrenceID }),
                  occurrence.status != .withdrawn else { throw HouseholdError.permission }
            if occurrence.isLegacy,
               snapshot.requiredJournalCapability < JournalCapability.occurrenceAwareChores {
                try append(.completion(DatedCompletion(
                    choreID: choreID, revisionID: chore.configuration.id,
                    memberID: memberID, day: chore.day, state: state,
                    eligibleMemberIDs: (chore.configuration.mode == .anyOne
                        ? chore.eligibleMembers : chore.requiredMembers).map(\.id),
                    mode: chore.configuration.mode, recordedByMemberID: actor.id
                )))
                return
            }
            var recordedState = state
            if occurrence.status == .completed, state == .unmarked,
               requestedDay < day || projected.controlHeadID != occurrence.closureFactID {
                recordedState = .missed
            }
            let completion = AsNeededOccurrenceCompletion(
                occurrenceID: occurrenceID, choreID: choreID,
                revisionID: chore.configuration.id, memberID: memberID, day: chore.day,
                state: recordedState,
                eligibleMemberIDs: chore.configuration.mode == .anyOne
                    ? chore.eligibleMembers.map(\.id) : chore.requiredMembers.map(\.id),
                mode: chore.configuration.mode, recordedByMemberID: actor.id
            )
            try appendOccurrenceAware(.asNeededOccurrenceCompletion(completion),
                                      recordedByMemberID: actor.id)
            return
        }
        try append(.completion(DatedCompletion(choreID: choreID, revisionID: chore.configuration.id,
                                              memberID: memberID, day: chore.day, state: state,
                                              eligibleMemberIDs: (chore.configuration.mode == .anyOne
                                                  ? chore.eligibleMembers : chore.requiredMembers).map(\.id),
                                              mode: chore.configuration.mode, recordedByMemberID: actor.id)))
    }

    func setExcused(memberID: UUID, date: Date, excused: Bool) throws {
        try requireParent()
        let dateDay = CivilDay(date, calendar: calendar)
        guard dateDay <= day, let member = snapshot.member(memberID), member.role == .child,
              member.isActive(on: dateDay) else { throw HouseholdError.unavailableDay }
        try append(.excuse(Excuse(memberID: memberID, day: dateDay, isExcused: excused)))
    }

    func puntProjection(for chore: DailyChore) -> PuntProjection? {
        guard chore.configuration.mode == .alternating else { return nil }
        let projection = ChoreProjection(snapshot: snapshot, today: day)
        guard let original = PuntRules.originalOwner(scope: PuntRules.scope(for: chore), projection: projection) else {
            return nil
        }
        return PuntRules.project(scope: PuntRules.scope(for: chore), originalOwnerID: original,
                                 snapshot: snapshot, today: day)
    }

    func puntRecipients(for chore: DailyChore) -> [FamilyMember] {
        guard let actor = selectedMember,
              PermissionService.canRequestPunt(actor: actor, chore: chore, today: day),
              let projection = puntProjection(for: chore), !projection.isClosed,
              projection.pending == nil, projection.accepted == nil else { return [] }
        return ChoreRules.eligibleMembers(for: chore.configuration, on: day, snapshot: snapshot)
            .filter { $0.id != actor.id }
    }

    func requestPunt(choreID: UUID, occurrenceID: UUID? = nil, recipientID: UUID) throws {
        try requireWriteAccess()
        guard let actor = selectedMember,
              let chore = dailyList().first(where: { $0.choreID == choreID && $0.occurrenceID == occurrenceID }),
              puntRecipients(for: chore).contains(where: { $0.id == recipientID }) else {
            throw HouseholdError.puntUnavailable
        }
        try append(.puntRequest(PuntRequest(scope: PuntRules.scope(for: chore),
                                            requesterID: actor.id, recipientID: recipientID)))
    }

    func decidePunt(requestFactID: UUID, kind: PuntDecisionKind) throws {
        try requireWriteAccess()
        guard let actor = selectedMember,
              let source = snapshot.orderedFacts.first(where: { $0.id == requestFactID }),
              case .puntRequest(let request) = source.body,
              request.scope.day == day,
              let chore = dailyList().first(where: { PuntRules.scope(for: $0) == request.scope }),
              let projection = puntProjection(for: chore), !projection.isClosed,
              projection.pending?.id == requestFactID,
              PermissionService.canDecidePunt(actor: actor, request: request, kind: kind) else {
            throw HouseholdError.puntUnavailable
        }
        try append(.puntDecision(PuntDecision(requestFactID: requestFactID, scope: request.scope,
                                              day: day, memberID: actor.id, kind: kind)))
    }

    func requestProfiles(_ ids: [UUID], deviceName: String) throws {
        try requireWriteAccess()
        guard let participant = session.cloudParticipantID, session.location != nil,
              !ids.isEmpty, Set(ids).isSubset(of: Set(snapshot.members.filter { snapshot.isActive($0, on: day) }.map(\.id))) else {
            throw HouseholdError.missingProfile
        }
        try append(.request(ProfileRequest(id: UUID(), deviceID: session.deviceID, cloudParticipantID: participant,
                                          deviceName: try validatedName(deviceName), memberIDs: ids)))
    }

    func approve(_ request: ProfileRequest, memberIDs: [UUID]) throws {
        try requireParent()
        guard let parent = selectedMember, snapshot.requests.contains(request),
              Set(memberIDs).isSubset(of: Set(request.memberIDs)) else { throw HouseholdError.permission }
        try append(.grant(ProfileGrant(requestID: request.id, deviceID: request.deviceID,
                                       cloudParticipantID: request.cloudParticipantID, memberIDs: memberIDs,
                                       approvedBy: parent.id)))
    }

    func revoke(_ grant: ProfileGrant) throws {
        try requireParent()
        guard let parent = selectedMember else { throw HouseholdError.permission }
        try append(.grant(ProfileGrant(requestID: grant.requestID, deviceID: grant.deviceID,
                                       cloudParticipantID: grant.cloudParticipantID, memberIDs: [], approvedBy: parent.id)))
    }

    func invitationStatus(_ invitation: FamilyInvitation) -> InvitationLifecycleStatus {
        snapshot.invitationStatus(invitation, now: clock())
    }

    func canRecoverInvitation(_ invitation: FamilyInvitation) -> Bool {
        session.location?.isOwner == true
            && session.location?.householdID == invitation.householdID
            && snapshot.invitation(invitation.id) == invitation
            && snapshot.invitationClaim(invitation.id) == nil
            && !snapshot.isInvitationRevoked(invitation.id)
            && !invitation.cloudShareParticipantID.isEmpty
            && InvitationCode.isSHA256Digest(invitation.cloudShareURLDigest)
    }

    func createChildInvitation(memberID: UUID) async throws -> IssuedFamilyInvitation {
        try await withExclusiveCloudMutation(cancelScheduledSync: true) {
            transport?.familyTransitionDiagnostics.clearInvitationAttempt()
            try requireParent()
            guard let member = snapshot.member(memberID), member.role == .child,
                  snapshot.isActive(member, on: day) else { throw HouseholdError.permission }
            return try await issueInvitation(for: member, adding: nil)
        }
    }

    func createParentInvitation(name: String, avatar: AvatarOption) async throws -> IssuedFamilyInvitation {
        try await withExclusiveCloudMutation(cancelScheduledSync: true) {
            transport?.familyTransitionDiagnostics.clearInvitationAttempt()
            try requireParent()
            guard let household else { throw HouseholdError.noHousehold }
            let name = try validatedName(name)
            guard !snapshot.members.contains(where: {
                $0.role == .parent && $0.archivedFrom == nil
                    && $0.displayName.localizedCaseInsensitiveCompare(name) == .orderedSame
            }) else { throw HouseholdError.duplicateName }
            let member = FamilyMember(id: UUID(), householdID: household.id, displayName: name, role: .parent,
                                      avatar: avatar, joinedDay: day)
            return try await issueInvitation(for: member, adding: member)
        }
    }

    func recoverInvitation(_ invitation: FamilyInvitation) async throws -> RecoveredFamilyInvitation {
        try await withExclusiveCloudMutation(cancelScheduledSync: true) {
            try requireParent()
            guard snapshot.invitation(invitation.id) == invitation,
                  let expectedURLDigest = invitation.cloudShareURLDigest,
                  InvitationCode.isSHA256Digest(expectedURLDigest),
                  !invitation.cloudShareParticipantID.isEmpty,
                  let transport, let location = session.location, location.isOwner else {
                throw HouseholdError.invitationUnavailable
            }
            let validationTime = try await transport.invitationValidationTime(
                in: location,
                clientTime: clock()
            )
            guard snapshot.invitationStatus(invitation, now: validationTime) == .available else {
                throw HouseholdError.invitationUnavailable
            }
            let access = try await transport.recoverInvitationAccess(
                participantID: invitation.cloudShareParticipantID,
                from: location
            )
            guard access.participantID == invitation.cloudShareParticipantID,
                  InvitationCode.shareURLDigest(access.url) == expectedURLDigest else {
                throw HouseholdError.invitationUnavailable
            }
            return RecoveredFamilyInvitation(invitation: invitation, shareURL: access.url)
        }
    }

    func revokeInvitation(_ invitation: FamilyInvitation) async throws {
        try await withExclusiveCloudMutation {
            try requireParent()
            try await synchronize()
            try requireParent()
            guard snapshot.invitation(invitation.id) == invitation,
                  snapshot.invitationClaim(invitation.id)?.deviceID != session.deviceID,
                  let parent = selectedMember, let transport, let location = session.location else {
                throw HouseholdError.permission
            }
            if let claim = snapshot.invitationClaim(invitation.id),
               let member = snapshot.member(invitation.memberID) {
                let expectedAccountGeneration = transport.accountGeneration
                guard let expectedParticipantID = session.cloudParticipantID,
                      try await transport.participantID() == expectedParticipantID,
                      transport.accountGeneration == expectedAccountGeneration else {
                    throw HouseholdError.wrongAccount
                }
                guard location.isOwner,
                      claim.memberID == invitation.memberID,
                      claim.codeDigest == invitation.codeDigest else {
                    throw HouseholdError.permission
                }
                let membership = AccountFamilyMembership(
                    invitation: invitation,
                    claim: claim,
                    member: member
                )
                try await transport.publishMembershipRevocation(
                    householdID: invitation.householdID,
                    claimBinding: AccountMembershipBinding.invitation(membership),
                    expectedParticipantID: expectedParticipantID
                )
                guard transport.accountGeneration == expectedAccountGeneration,
                      try await transport.participantID() == expectedParticipantID else {
                    throw HouseholdError.wrongAccount
                }
            }
            try await transport.revokeInvitationAccess(participantID: invitation.cloudShareParticipantID, from: location)
            var bodies: [HouseholdFactBody] = [
                .invitationRevocation(InvitationRevocation(invitationID: invitation.id,
                                                           revokedByMemberID: parent.id))
            ]
            if snapshot.invitationClaim(invitation.id) == nil, invitation.role == .parent,
               var unclaimedParent = snapshot.member(invitation.memberID) {
                unclaimedParent.archivedFrom = day
                bodies.append(.member(unclaimedParent))
            }
            try append(bodies)
            try await synchronize()
        }
    }

    @discardableResult
    func collectOwnerTransitionPreflight() async -> OwnerTransitionPreflightSnapshot? {
        guard let household, let transport else { return nil }
        let diagnostics = transport.familyTransitionDiagnostics
        let ownsDiagnosticRun = !diagnostics.isActive
        if ownsDiagnosticRun {
            diagnostics.begin(targetHouseholdID: household.id,
                              localAttemptID: session.accountMembershipLockAttemptID,
                              localParticipantID: session.cloudParticipantID)
        }
        let localFacts = (try? repository.facts(householdID: household.id)) ?? []
        let localPendingCount = (try? repository.pending(householdID: household.id,
                                                         includingRejected: true).count) ?? 0
        let result = await transport.ownerTransitionPreflight(
            targetHouseholdID: household.id,
            localSession: session,
            localFacts: localFacts,
            localPendingFactCount: localPendingCount
        )
        diagnostics.record(preflight: result)
        if ownsDiagnosticRun {
            diagnostics.finish(outcome: result.cloudErrors.isEmpty ? .succeeded : .failed)
        }
        return result
    }

    @discardableResult
    func collectChildRecoveryPreflight() async -> ChildRecoveryPreflightSnapshot? {
        guard let transport,
              let householdID = session.location?.householdID ?? session.householdID else { return nil }
        let diagnostics = transport.familyTransitionDiagnostics
        diagnostics.begin(targetHouseholdID: householdID,
                          localAttemptID: session.accountMembershipLockAttemptID,
                          localParticipantID: session.cloudParticipantID)
        let localFacts = (try? repository.facts(householdID: householdID)) ?? []
        let result = await transport.childRecoveryPreflight(localSession: session, localFacts: localFacts)
        diagnostics.record(childRecoveryPreflight: result)
        diagnostics.finish(outcome: result.cloudErrors.isEmpty ? .succeeded : .failed)
        return result
    }

    private func issueInvitation(for member: FamilyMember, adding newMember: FamilyMember?) async throws
        -> IssuedFamilyInvitation {
        try requireParent()
        guard session.pendingFamilyDeletion != true else { throw HouseholdError.permission }
        guard let household, member.householdID == household.id, member.role == .parent || newMember == nil else {
            throw HouseholdError.permission
        }
        guard let transport else { throw HouseholdError.cloudUnavailable }
        if !household.isSetupComplete { try finishSetup() }
        let diagnostics = transport.familyTransitionDiagnostics
        diagnostics.beginInvitation(
            householdID: household.id,
            targetRole: member.role,
            localAttemptID: session.accountMembershipLockAttemptID,
            localParticipantID: session.cloudParticipantID,
            hasCloudLocation: session.location != nil
        )
        do {
            try await collectInvitationDiagnosticPreamble(household: household)
            if session.location == nil { _ = await collectOwnerTransitionPreflight() }
            if session.location?.isOwner == true {
                diagnostics.record(stage: .invitationAccessPruning, outcome: .started,
                                   householdID: household.id)
                do {
                    try await pruneUnavailableInvitationAccess()
                    diagnostics.record(stage: .invitationAccessPruning, outcome: .succeeded,
                                       householdID: household.id)
                } catch {
                    diagnostics.record(stage: .invitationAccessPruning, outcome: .failed,
                                       householdID: household.id, error: error)
                    throw error
                }
            } else {
                diagnostics.record(stage: .invitationAccessPruning, outcome: .skipped,
                                   householdID: household.id)
            }
            diagnostics.record(stage: .invitationGeneration, outcome: .started,
                               householdID: household.id)
            let code: String
            do {
                code = try InvitationCode.generate()
                diagnostics.record(stage: .invitationGeneration, outcome: .succeeded,
                                   householdID: household.id)
            } catch {
                diagnostics.record(stage: .invitationGeneration, outcome: .failed,
                                   householdID: household.id, error: error)
                throw error
            }
            if session.location == nil {
                diagnostics.record(stage: .zoneConnectionBootstrap, outcome: .started,
                                   householdID: household.id)
                do {
                    try await connect()
                    diagnostics.record(stage: .zoneConnectionBootstrap, outcome: .succeeded,
                                       householdID: household.id)
                } catch {
                    diagnostics.record(stage: .zoneConnectionBootstrap, outcome: .failed,
                                       householdID: household.id, error: error)
                    throw error
                }
            } else {
                diagnostics.record(stage: .zoneConnectionBootstrap, outcome: .skipped,
                                   householdID: household.id)
                diagnostics.record(stage: .initialFactSynchronization, outcome: .skipped,
                                   householdID: household.id)
            }
            diagnostics.record(stage: .preInvitationSynchronization, outcome: .started,
                               householdID: household.id)
            do {
                try await synchronize()
                diagnostics.record(stage: .preInvitationSynchronization, outcome: .succeeded,
                                   householdID: household.id)
            } catch {
                diagnostics.record(stage: .preInvitationSynchronization, outcome: .failed,
                                   householdID: household.id, error: error)
                throw error
            }
            diagnostics.record(stage: .invitationStateValidation, outcome: .started,
                               householdID: household.id)
            guard let location = session.location, let parent = selectedMember else {
                diagnostics.record(stage: .invitationStateValidation, outcome: .failed,
                                   householdID: household.id, error: HouseholdError.cloudUnavailable)
                throw HouseholdError.cloudUnavailable
            }
            diagnostics.record(stage: .invitationStateValidation, outcome: .succeeded,
                               householdID: household.id)
            let now = try await transport.invitationValidationTime(in: location, clientTime: clock())
            let issuedMember = newMember.map {
                FamilyMember(id: $0.id, householdID: $0.householdID, displayName: $0.displayName,
                             role: $0.role, avatar: $0.avatar,
                             joinedDay: CivilDay(now, calendar: household.calendar), archivedFrom: $0.archivedFrom)
            }
            let access = try await transport.createInvitationAccess(for: location,
                                                                    title: household.name, role: member.role)
            let invitation = FamilyInvitation(id: UUID(), householdID: household.id, claimFactID: UUID(),
                                              memberID: member.id, role: member.role,
                                              codeDigest: InvitationCode.digest(code)!, createdAt: now,
                                              expiresAt: now.addingTimeInterval(InvitationCode.lifetime),
                                              createdByMemberID: parent.id,
                                              cloudShareParticipantID: access.participantID,
                                              cloudShareURLDigest: InvitationCode.shareURLDigest(access.url))
            do {
                var bodies: [HouseholdFactBody] = []
                if let issuedMember { bodies.append(.member(issuedMember)) }
                bodies.append(.invitation(invitation))
                diagnostics.record(stage: .invitationAppend, outcome: .started, householdID: household.id,
                                   factCount: bodies.count)
                try append(bodies, scheduleSynchronization: false)
                diagnostics.record(stage: .invitationAppend, outcome: .succeeded, householdID: household.id,
                                   factCount: bodies.count)
                try await synchronize()
                diagnostics.finish(outcome: .succeeded)
                return IssuedFamilyInvitation(invitation: invitation, code: code, shareURL: access.url)
            } catch {
                if snapshot.invitation(invitation.id) == nil {
                    diagnostics.record(stage: .invitationAppend, outcome: .failed,
                                       householdID: household.id, error: error)
                }
                try? await transport.revokeInvitationAccess(participantID: access.participantID, from: location)
                if snapshot.invitation(invitation.id) != nil {
                    var cleanup: [HouseholdFactBody] = [
                        .invitationRevocation(InvitationRevocation(invitationID: invitation.id,
                                                                   revokedByMemberID: parent.id))
                    ]
                    if var unsharedParent = issuedMember {
                        unsharedParent.archivedFrom = day
                        cleanup.append(.member(unsharedParent))
                    }
                    try? append(cleanup)
                }
                throw error
            }
        } catch {
            diagnostics.recordInternalError(error)
            if diagnostics.isActive { diagnostics.finish(outcome: .failed, error: error) }
            throw error
        }
    }

    private func collectInvitationDiagnosticPreamble(household: Household) async throws {
        guard let transport else { return }
        let diagnostics = transport.familyTransitionDiagnostics
        let generation = transport.accountGeneration
        diagnostics.record(stage: .invitationDiagnosticPreamble, outcome: .started,
                           householdID: household.id)

        diagnostics.record(stage: .invitationDiagnosticIdentityRead, outcome: .started,
                           householdID: household.id)
        let participant: String?
        do {
            let currentParticipant = try await transport.participantID()
            participant = currentParticipant
            diagnostics.recordAccountIdentity(
                participantID: currentParticipant,
                stable: transport.accountGeneration == generation
            )
            diagnostics.record(stage: .invitationDiagnosticIdentityRead, outcome: .succeeded,
                               householdID: household.id, participantID: currentParticipant,
                               accountGenerationStable: transport.accountGeneration == generation)
        } catch {
            participant = nil
            diagnostics.record(stage: .invitationDiagnosticIdentityRead, outcome: .failed,
                               householdID: household.id,
                               accountGenerationStable: transport.accountGeneration == generation,
                               error: error)
        }

        let expectedOwnerBinding = AccountMembershipBinding.owner(householdID: household.id)
        let expectedOwnerAuthorityBinding = participant.map {
            AccountMembershipBinding.ownerAuthority(participantID: $0)
        }
        diagnostics.recordExpectedOwnerMembership(
            householdID: household.id,
            memberID: selectedMember?.id,
            role: selectedMember?.role,
            locationIsOwner: session.location?.isOwner == true,
            participantID: participant
        )
        diagnostics.record(stage: .invitationDiagnosticMembershipLockRead, outcome: .started,
                           householdID: household.id)
        do {
            let lock = try await transport.accountMembershipLock()
            diagnostics.record(stage: .invitationDiagnosticMembershipLockRead,
                               outcome: lock == nil ? .absent : .succeeded,
                               lock: lock, householdID: household.id,
                               accountGenerationStable: transport.accountGeneration == generation)
            diagnostics.recordMembershipLock(
                lock,
                expectedOwnerBinding: expectedOwnerBinding,
                expectedOwnerAuthorityBinding: expectedOwnerAuthorityBinding,
                localAttemptID: session.accountMembershipLockAttemptID
            )
            if let location = session.location, let participant {
                let comparison = ownerMembershipComparison(
                    lock: lock,
                    binding: expectedOwnerBinding,
                    imported: snapshot,
                    location: location,
                    participant: participant
                )
                diagnostics.recordOwnerComparison(comparison)
                diagnostics.recordOwnerBranch(
                    comparison.permitsActiveOwnerReuse
                        ? .readOnlyPreambleExactActiveOwnerCandidate
                        : .readOnlyPreambleRequiresOwnerReconciliation,
                    result: "observed"
                )
            } else {
                diagnostics.recordOwnerBranch(.readOnlyPreambleUnavailable, result: "observed")
            }
        } catch {
            diagnostics.record(stage: .invitationDiagnosticMembershipLockRead, outcome: .failed,
                               householdID: household.id,
                               accountGenerationStable: transport.accountGeneration == generation,
                               error: error)
            diagnostics.recordOwnerBranch(.readOnlyPreambleUnavailable, result: "observed")
        }
        guard transport.accountGeneration == generation else {
            diagnostics.record(stage: .invitationDiagnosticPreamble, outcome: .failed,
                               householdID: household.id,
                               accountGenerationStable: false,
                               error: HouseholdError.wrongAccount)
            throw HouseholdError.wrongAccount
        }
        diagnostics.record(stage: .invitationDiagnosticPreamble, outcome: .succeeded,
                           householdID: household.id)
    }

    func connect() async throws {
        try await withExclusiveCloudMutation {
        guard !familyAccessLost else { throw HouseholdError.ownerMembershipUnavailable }
        try requireParent()
        guard let household, let transport else { throw HouseholdError.cloudUnavailable }
        if session.location != nil {
            try await synchronize()
            try await reconcileAccountMembershipLock()
            return
        }
        var connectingSession = session
        let accountGeneration = transport.accountGeneration
        transport.familyTransitionDiagnostics.record(stage: .participantLookup, outcome: .started,
                                                     householdID: household.id)
        let participant: String
        do {
            participant = try await transport.participantID()
            transport.familyTransitionDiagnostics.expect(participantID: participant)
            transport.familyTransitionDiagnostics.recordAccountIdentity(
                participantID: participant,
                stable: true
            )
            transport.familyTransitionDiagnostics.record(stage: .participantLookup, outcome: .succeeded,
                                                         householdID: household.id,
                                                         participantID: participant)
        } catch {
            transport.familyTransitionDiagnostics.record(stage: .participantLookup, outcome: .failed,
                                                         householdID: household.id, error: error)
            throw error
        }
        guard transport.accountGeneration == accountGeneration else { throw HouseholdError.wrongAccount }
        if connectingSession.accountMembershipLockAttemptID != nil {
            let isAuthoritative = try await incompleteOwnerConnectionIsAuthoritative(
                expectedSession: connectingSession,
                householdID: household.id,
                participant: participant,
                expectedAccountGeneration: accountGeneration
            )
            if !isAuthoritative {
                try markFamilyAccessLost(expectedSession: connectingSession)
                throw HouseholdError.ownerMembershipUnavailable
            }
        } else {
            let attemptID = UUID()
            var prepared = connectingSession
            prepared.cloudParticipantID = participant
            prepared.accountMembershipLockAttemptID = attemptID
            prepared.ownerConnectionBootstrap = OwnerConnectionBootstrap(
                householdID: household.id,
                attemptID: attemptID,
                participantID: participant
            )
            try repository.commit(facts: [], session: prepared)
            session = prepared
            connectingSession = prepared
        }
        transport.familyTransitionDiagnostics.record(stage: .connectionStateValidation, outcome: .started,
                                                     householdID: household.id)
        guard session.deviceID == connectingSession.deviceID,
              session.householdID == connectingSession.householdID, session.location == nil else {
            transport.familyTransitionDiagnostics.record(stage: .connectionStateValidation, outcome: .failed,
                                                         householdID: household.id,
                                                         error: HouseholdError.noHousehold)
            throw HouseholdError.noHousehold
        }
        transport.familyTransitionDiagnostics.record(stage: .connectionStateValidation, outcome: .succeeded,
                                                     householdID: household.id)
        let binding = AccountMembershipBinding.owner(householdID: household.id)
        let lock = try await acquireAccountMembershipLock(householdID: household.id,
                                                          attemptID: connectingSession.accountMembershipLockAttemptID,
                                                          matching: binding)
        transport.familyTransitionDiagnostics.expect(attemptID: lock.attemptID)
        var provisional = session
        provisional.cloudParticipantID = participant
        provisional.accountMembershipLockAttemptID = lock.attemptID
        try repository.commit(facts: [], session: provisional)
        session = provisional
        let location = try await transport.createZone(for: household)
        let lifecycleState = try await transport.ensureFamilyLifecycleAuthority(
            householdID: household.id,
            expectedParticipantID: participant
        )
        transport.familyTransitionDiagnostics.record(stage: .lifecycleAuthorityValidation, outcome: .started,
                                                     householdID: household.id)
        guard lifecycleState == .active else {
            transport.familyTransitionDiagnostics.record(stage: .lifecycleAuthorityValidation, outcome: .failed,
                                                         householdID: household.id,
                                                         error: HouseholdError.accountMembershipConflict)
            throw HouseholdError.accountMembershipConflict
        }
        transport.familyTransitionDiagnostics.record(stage: .lifecycleAuthorityValidation, outcome: .succeeded,
                                                     householdID: household.id)
        transport.familyTransitionDiagnostics.record(stage: .connectionStateValidation, outcome: .started,
                                                     householdID: household.id)
        guard session.deviceID == connectingSession.deviceID,
              session.householdID == connectingSession.householdID, session.location == nil else {
            transport.familyTransitionDiagnostics.record(stage: .connectionStateValidation, outcome: .failed,
                                                         householdID: household.id,
                                                         error: HouseholdError.noHousehold)
            throw HouseholdError.noHousehold
        }
        transport.familyTransitionDiagnostics.record(stage: .connectionStateValidation, outcome: .succeeded,
                                                     householdID: household.id)
        var updated = session
        updated.location = location
        updated.cloudParticipantID = participant
        updated.accountMembershipLockAttemptID = lock.attemptID
        updated.ownerConnectionBootstrap = nil
        try repository.commit(facts: [], session: updated)
        session = updated
        transport.familyTransitionDiagnostics.record(stage: .initialFactSynchronization, outcome: .started,
                                                     householdID: household.id)
        do {
            try await synchronize()
            transport.familyTransitionDiagnostics.record(stage: .initialFactSynchronization, outcome: .succeeded,
                                                         householdID: household.id)
        } catch {
            transport.familyTransitionDiagnostics.record(stage: .initialFactSynchronization, outcome: .failed,
                                                         householdID: household.id, error: error)
            throw error
        }
        let active = try await transport.activateAccountMembershipLock(householdID: household.id,
                                                                        attemptID: lock.attemptID,
                                                                        claimBinding: binding,
                                                                        ownerAuthorityBinding: ownerAuthorityBinding(
                                                                            for: location,
                                                                            participant: participant
                                                                        ),
                                                                        now: clock())
        var connected = session
        connected.accountMembershipLockAttemptID = active.attemptID
        connected.accountMembershipClaimBinding = binding
        try repository.commit(facts: [], session: connected)
        session = connected
        }
    }

    func discoverFamilies() async throws -> [CloudFamily] {
        guard session.householdID == nil else { throw HouseholdError.alreadyHasHousehold }
        guard let transport else { throw HouseholdError.cloudUnavailable }
        _ = try await transport.participantID()
        return try await transport.discoverFamilies()
    }

    func discoverOwnerRecoveries() async throws -> [CloudFamily] {
        guard session.householdID == nil else { throw HouseholdError.alreadyHasHousehold }
        let candidates = try await filteredOwnerRecoveryCandidates()
        guard candidates.count == 1 else { return [] }
        return [candidates[0].family]
    }

    func recoverOwnerFamily(_ location: CloudLocation) async throws {
        try await withExclusiveCloudMutation {
        guard session.householdID == nil, location.isOwner else { throw HouseholdError.invitationUnavailable }
        guard let transport else { throw HouseholdError.cloudUnavailable }
        let participant = try await transport.participantID()
        let binding = AccountMembershipBinding.owner(householdID: location.householdID)
        if let existing = try await transport.accountMembershipLock(), existing.state == .active,
           (existing.householdID != location.householdID || existing.claimBinding != binding) {
            throw HouseholdError.accountMembershipConflict
        }
        let candidates = try await filteredOwnerRecoveryCandidates()
        guard candidates.count == 1, candidates[0].family.location == location else {
            throw HouseholdError.invitationUnavailable
        }
        let member = candidates[0].member
        let attemptID = session.accountMembershipLockAttemptID ?? UUID()
        let lock = try await acquireAccountMembershipLock(householdID: location.householdID,
                                                          attemptID: attemptID, matching: binding)
        if session.accountMembershipLockAttemptID != lock.attemptID || session.cloudParticipantID != participant {
            var provisional = session
            provisional.accountMembershipLockAttemptID = lock.attemptID
            provisional.cloudParticipantID = participant
            try repository.commit(facts: [], session: provisional)
            session = provisional
        }
        let refreshed: (family: CloudFamily, member: FamilyMember, facts: [HouseholdFact])
        do {
            let refreshedCandidates = try await filteredOwnerRecoveryCandidates()
            guard refreshedCandidates.count == 1, let candidate = refreshedCandidates.first,
                  candidate.family.location == location,
                  candidate.member.id == member.id else { throw HouseholdError.invitationUnavailable }
            refreshed = candidate
        } catch {
            if lock.state == .provisional, lock.attemptID == attemptID {
                if (try? await transport.releaseAccountMembershipLock(
                    householdID: location.householdID, attemptID: attemptID,
                    expectedParticipantID: participant, now: clock()
                )) == true {
                    var cleared = session
                    cleared.accountMembershipLockAttemptID = nil
                    do {
                        try repository.commit(facts: [], session: cleared)
                        session = cleared
                    } catch {}
                }
            }
            throw error
        }
        let lifecycleState = try await transport.ensureFamilyLifecycleAuthority(
            householdID: location.householdID,
            expectedParticipantID: participant
        )
        guard lifecycleState == .active else { throw HouseholdError.accountMembershipConflict }
        let active = try await transport.activateAccountMembershipLock(householdID: location.householdID,
                                                                        attemptID: lock.attemptID,
                                                                        claimBinding: binding,
                                                                        ownerAuthorityBinding: ownerAuthorityBinding(
                                                                            for: location,
                                                                            participant: participant
                                                                        ),
                                                                        now: clock())
        var updated = session
        updated.householdID = location.householdID
        updated.location = location
        updated.cloudParticipantID = participant
        updated.selectedMemberID = member.id
        updated.cloudCanWrite = true
        updated.legacyProfileIDs = [member.id]
        updated.accountMembershipLockAttemptID = active.attemptID
        updated.accountMembershipClaimBinding = binding
        try repository.commit(facts: refreshed.facts, session: updated, uploaded: true)
        session = updated
        try reload()
        cloudIsReadOnly = false
        syncMessage = "Family connected"
        }
    }

    func join(url: URL) async throws {
        try await withExclusiveCloudMutation {
        try requireInvitationIngressAllowed()
        guard session.householdID == nil else { throw HouseholdError.alreadyHasHousehold }
        guard let transport else { throw HouseholdError.cloudUnavailable }
        let participant = try await transport.participantID()
        let location = try await transport.invitationLocation(for: url)
        var binding = location.isOwner ? AccountMembershipBinding.owner(householdID: location.householdID) : nil
        if binding == nil, try await transport.hasAcceptedAccess(to: location) {
            let remote = try await transport.fetch(from: location)
            try validate(remote, householdID: location.householdID)
            binding = try await membershipEvidence(
                in: HouseholdSnapshot(facts: remote),
                location: location,
                participant: participant
            ).binding
        }
        let lock = try await acquireAccountMembershipLock(householdID: location.householdID,
                                                          attemptID: session.accountMembershipLockAttemptID,
                                                          matching: binding)
        if session.accountMembershipLockAttemptID != lock.attemptID || session.cloudParticipantID != participant {
            var updated = session
            updated.accountMembershipLockAttemptID = lock.attemptID
            updated.cloudParticipantID = participant
            try repository.commit(facts: [], session: updated)
            session = updated
        }
        try await transport.accept(url: url, expected: location)
        try await importFamily(location, participant: participant, accountLockAttemptID: lock.attemptID)
        }
    }

    func join(url: URL, invitationCode: String) async throws {
        try await withExclusiveCloudMutation {
        try requireInvitationIngressAllowed()
        var components = URLComponents()
        components.scheme = "earnedit-invitation"
        components.host = "join"
        components.queryItems = [URLQueryItem(name: "code", value: invitationCode),
                                 URLQueryItem(name: "share", value: url.absoluteString)]
        guard let package = components.url else { throw HouseholdError.invitationNotFound }
        try await redeemInvitation(package.absoluteString)
        }
    }

    func redeemInvitation(_ text: String,
                          openShareURL: (URL) async -> Bool = { await UIApplication.shared.open($0) }) async throws {
        try await withExclusiveCloudMutation {
        try requireInvitationIngressAllowed()
        guard let credential = InvitationCredential(text: text),
              let digest = InvitationCode.digest(credential.code) else { throw HouseholdError.invitationNotFound }
        guard !isJoiningInvitation else { return }
        recordJoinReceipt { $0 = LastJoinReceipt() }
        guard let transport else { throw HouseholdError.cloudUnavailable }
        let participant: String
        do { participant = try await transport.participantID() }
        catch {
            recordJoinFailure(stage: .package, error: error)
            throw error
        }
        if let pending = session.pendingInvitationPackage {
            guard pending.cloudParticipantID == participant else { throw HouseholdError.wrongAccount }
            guard pending.codeDigest == digest,
                  credential.shareURL == nil || credential.shareURL == pending.shareURL else {
                throw HouseholdError.invitationNotFound
            }
        } else if let shareURL = credential.shareURL {
            try persistInvitationPackage(PendingInvitationPackage(codeDigest: digest, shareURL: shareURL,
                                                                   cloudParticipantID: participant))
        }
        if hasPendingInvitationPackage {
            _ = try await continuePendingInvitation(allowAppleVerification: true, openShareURL: openShareURL)
        } else {
            try await redeemCredential(codeDigest: digest, shareURL: nil)
        }
        }
    }

    func openRawAppleInvitation(
        _ text: String,
        openShareURL: (URL) async -> Bool = { await UIApplication.shared.open($0) }
    ) async throws {
        try requireInvitationIngressAllowed()
        guard session.householdID == nil else { throw HouseholdError.alreadyHasHousehold }
        guard let url = InvitationCredential.rawAppleShareURL(from: text) else {
            throw HouseholdError.invitationNotFound
        }
        guard await openShareURL(url) else { throw HouseholdError.invitation }
    }

    /// Retry the same package after cold launch, native callback, or interrupted acceptance.
    /// Opening Apple's URL is conditional on its verification error and explicit user retry.
    @discardableResult
    func continuePendingInvitation(allowAppleVerification: Bool = false,
                                   openShareURL: (URL) async -> Bool = { await UIApplication.shared.open($0) }) async throws -> Bool {
        try await withExclusiveCloudMutation {
        try requireInvitationIngressAllowed()
        guard !isJoiningInvitation, var pending = session.pendingInvitationPackage else { return false }
        if session.lastJoinReceipt == nil { recordJoinReceipt { $0 = LastJoinReceipt() } }
        guard let transport else { throw HouseholdError.cloudUnavailable }
        isJoiningInvitation = true
        defer { isJoiningInvitation = false }
        guard try await transport.participantID() == pending.cloudParticipantID else { throw HouseholdError.wrongAccount }
        do {
            try await redeemCredential(codeDigest: pending.codeDigest, shareURL: pending.shareURL)
            try persistInvitationPackage(nil)
            return selectedMember != nil
        } catch let error as CKError where error.code == .participantMayNeedVerification {
            recordJoinFailure(stage: .metadata, error: error)
            pending.needsAppleVerification = true
            try persistInvitationPackage(pending)
            if allowAppleVerification {
                guard await openShareURL(pending.shareURL) else { throw HouseholdError.invitation }
            }
            return false
        } catch {
            recordJoinFailure(stage: joinFailureStage, error: error, preserveExisting: true)
            try clearTerminalInvitationPackage(after: error)
            throw error
        }
        }
    }

    private func persistInvitationPackage(_ package: PendingInvitationPackage?) throws {
        var updated = session
        updated.pendingInvitationPackage = package
        try repository.commit(facts: [], session: updated)
        session = updated
    }

    private func clearTerminalInvitationPackage(after error: Error) throws {
        // Interrupted delivery retains its original digest and account. A terminal refusal
        // clears only the local delivery package so a parent can send a new invitation.
        if !(error is CancellationError), !(error is CKError),
           (error as? HouseholdError) != .familyStillSyncing {
            try persistInvitationPackage(nil)
        }
    }

    private func redeemCredential(codeDigest: String, shareURL: URL?) async throws {
        guard let transport else { throw HouseholdError.cloudUnavailable }
        if session.householdID == nil,
           !hasPendingInvitationPackage || session.pendingInvitationAcceptance?.phase == .cleanupRequired {
            try await retryInvitationCleanup()
        }
        if let location = session.location, let participant = session.cloudParticipantID {
            do {
                if let shareURL,
                   session.pendingInvitationAcceptance?.phase == .awaitingRedemption {
                    guard try await transport.invitationLocation(for: shareURL) == location else {
                        throw HouseholdError.invitationNotFound
                    }
                }
                try await redeemPreparedInvitation(codeDigest: codeDigest, in: location, participant: participant)
            }
            catch {
                guard session.pendingInvitationAcceptance?.phase == .awaitingRedemption else { throw error }
                if let cloudError = error as? CKError, Self.isRetryableInvitationError(cloudError) { throw error }
                if hasPendingInvitationPackage, (error as? HouseholdError) == .familyStillSyncing {
                    throw error
                }
                try await abandonPendingInvitationAcceptance(preserving: error)
            }
            return
        }
        guard session.householdID == nil else { throw HouseholdError.alreadyHasHousehold }
        let participant = try await transport.participantID()
        if let shareURL {
            let location = try await transport.invitationLocation(for: shareURL)
            if try await resumeAccountMembership(participant: participant, requestedLocation: location,
                                                 invitationCodeDigest: codeDigest) { return }
            try await prepareInvitationAcceptance(url: shareURL, location: location, participant: participant)
            try await redeemPreparedInvitation(codeDigest: codeDigest, in: location, participant: participant)
            return
        }
        if try await resumeAccountMembership(participant: participant, requestedLocation: nil,
                                             invitationCodeDigest: codeDigest) { return }
        let families = try await transport.discoverFamilies()
        for family in families {
            let remote = try await transport.fetch(from: family.location)
            let imported = HouseholdSnapshot(facts: remote)
            if imported.invitations.contains(where: { $0.codeDigest == codeDigest }) {
                try await redeemInvitation(codeDigest: codeDigest, in: family.location, participant: participant, remote: remote)
                return
            }
        }
        throw HouseholdError.invitationNotFound
    }

    func accept(metadata: CKShare.Metadata) async {
        do {
            try requireInvitationIngressAllowed()
            guard let transport else { throw HouseholdError.cloudUnavailable }
            let location = try transport.invitationLocation(for: metadata)
            try await acceptSystemInvitation(location: location) {
                try await transport.accept(metadata: metadata, expected: location)
            }
        } catch { errorMessage = error.localizedDescription }
    }

    func acceptSystemInvitation(location: CloudLocation, _ acceptance: () async throws -> Void) async throws {
        try await withExclusiveCloudMutation {
        try requireInvitationIngressAllowed()
        if session.lastJoinReceipt == nil { recordJoinReceipt { $0 = LastJoinReceipt() } }
        if let package = session.pendingInvitationPackage {
            guard !isJoiningInvitation else { return }
            isJoiningInvitation = true
            defer { isJoiningInvitation = false }
            guard let transport else { throw HouseholdError.cloudUnavailable }
            guard try await transport.participantID() == package.cloudParticipantID else {
                throw HouseholdError.wrongAccount
            }
            guard try await transport.invitationLocation(for: package.shareURL) == location else {
                throw HouseholdError.invitationNotFound
            }
            do {
                if session.location == location, selectedMember != nil {
                    try await redeemCredential(codeDigest: package.codeDigest, shareURL: package.shareURL)
                } else {
                    try await prepareInvitationAcceptance(location: location, participant: package.cloudParticipantID,
                                                           acceptance: acceptance)
                    try await redeemPreparedInvitation(codeDigest: package.codeDigest, in: location,
                                                       participant: package.cloudParticipantID)
                }
                try persistInvitationPackage(nil)
            } catch {
                recordJoinFailure(stage: joinFailureStage, error: error, preserveExisting: true)
                try clearTerminalInvitationPackage(after: error)
                throw error
            }
            return
        }
        try await acceptSystemInvitationAccess(location: location, acceptance)
        }
    }

    private func acceptSystemInvitationAccess(location: CloudLocation, _ acceptance: () async throws -> Void) async throws {
        guard session.householdID == nil else { throw HouseholdError.alreadyHasHousehold }
        guard let transport else { throw HouseholdError.cloudUnavailable }
        let participant = try await transport.participantID()
        let isResumingAcceptance = session.pendingInvitationAcceptance != nil
        if let pending = session.pendingInvitationAcceptance {
            guard pending.location == location,
                  pending.cloudParticipantID == participant,
                  pending.phase == .acceptingAccess || pending.phase == .awaitingRedemption else {
                throw HouseholdError.accountMembershipConflict
            }
        } else {
            let accessExisted = try await transport.hasAcceptedAccess(to: location)
            let acceptedParticipantBeforeAttempt: String?
            if accessExisted {
                acceptedParticipantBeforeAttempt = try await transport.acceptedInvitationParticipantID(in: location)
            } else {
                acceptedParticipantBeforeAttempt = nil
            }
            guard !accessExisted, acceptedParticipantBeforeAttempt == nil else {
                throw HouseholdError.accountMembershipConflict
            }
            let lock = try await acquireAccountMembershipLock(householdID: location.householdID)
            guard lock.state == .provisional,
                  lock.householdID == location.householdID,
                  lock.claimBinding == nil else {
                throw HouseholdError.accountMembershipConflict
            }
            recordJoinReceipt { $0.lock = .provisional }
            try beginPendingInvitationAcceptance(location: location, participant: participant,
                                                 accessExistedBeforeAttempt: accessExisted, attemptID: lock.attemptID)
        }
        do {
            if session.pendingInvitationAcceptance?.phase == .acceptingAccess {
                var alreadyCommitted = false
                if isResumingAcceptance {
                    alreadyCommitted = try await promotePendingNativeAcceptanceIfCommitted(
                        location: location,
                        participant: participant
                    )
                }
                if !alreadyCommitted {
                    do {
                        try await acceptance()
                        recordJoinReceipt { $0.nativeAcceptance = .yes }
                        try confirmPendingInvitationAcceptance(location: location, participant: participant)
                    } catch let cloudError as CKError where Self.isRetryableInvitationError(cloudError) {
                        let committed: Bool
                        do {
                            committed = try await promotePendingNativeAcceptanceIfCommitted(
                                location: location,
                                participant: participant
                            )
                        } catch {
                            throw cloudError
                        }
                        guard committed else { throw cloudError }
                    }
                }
            }
            let invitation = try await identifyPendingInvitation(in: location)
            try await redeemInvitation(
                codeDigest: invitation.codeDigest,
                in: location,
                participant: participant,
                expectedInvitationID: invitation.id
            )
        }
        catch let cloudError as CKError where Self.isRetryableInvitationError(cloudError) { throw cloudError }
        catch {
            recordJoinFailure(stage: joinFailureStage, error: error, preserveExisting: true)
            try await abandonPendingInvitationAcceptance(preserving: error)
        }
    }

    func joinExisting(_ location: CloudLocation) async throws {
        try await withExclusiveCloudMutation {
        try requireInvitationIngressAllowed()
        guard session.householdID == nil else { throw HouseholdError.alreadyHasHousehold }
        guard let transport else { throw HouseholdError.cloudUnavailable }
        let participant = try await transport.participantID()
        let binding = location.isOwner ? AccountMembershipBinding.owner(householdID: location.householdID) : nil
        let lock = try await acquireAccountMembershipLock(householdID: location.householdID,
                                                          attemptID: session.accountMembershipLockAttemptID,
                                                          matching: binding)
        try await importFamily(location, participant: participant, accountLockAttemptID: lock.attemptID)
        }
    }

    private func redeemPreparedInvitation(codeDigest: String, in location: CloudLocation, participant: String) async throws {
        do { try await redeemInvitation(codeDigest: codeDigest, in: location, participant: participant) }
        catch let cloudError as CKError where Self.isRetryableInvitationError(cloudError)
            || (hasPendingInvitationPackage && cloudError.code == .operationCancelled) { throw cloudError }
        catch {
            if hasPendingInvitationPackage,
               error is CancellationError || (error as? HouseholdError) == .familyStillSyncing { throw error }
            try persistInvitationPackage(nil)
            try await abandonPendingInvitationAcceptance(preserving: error)
        }
    }

    private func redeemInvitation(
        codeDigest: String,
        in location: CloudLocation,
        participant: String,
        remote suppliedFacts: [HouseholdFact]? = nil,
        expectedInvitationID: UUID? = nil
    ) async throws {
        guard let transport else { throw HouseholdError.cloudUnavailable }
        let expectedAccountGeneration = transport.accountGeneration
        guard try await transport.participantID() == participant,
              transport.accountGeneration == expectedAccountGeneration else {
            throw HouseholdError.wrongAccount
        }
        guard session.householdID == nil || session.householdID == location.householdID else {
            throw HouseholdError.alreadyHasHousehold
        }
        let remote: [HouseholdFact]
        if let suppliedFacts { remote = suppliedFacts }
        else {
            do { remote = try await transport.fetch(from: location) }
            catch {
                if Self.isInvitationVisibilityError(error) {
                    recordJoinReceipt { $0.sharedZoneVisible = .no }
                }
                recordJoinFailure(stage: .sharedVisibility, error: error)
                if hasPendingInvitationPackage, Self.isInvitationVisibilityError(error) {
                    throw HouseholdError.familyStillSyncing
                }
                throw error
            }
        }
        recordJoinReceipt { $0.sharedZoneVisible = .yes }
        try validate(remote, householdID: location.householdID)
        let imported = HouseholdSnapshot(facts: remote)
        try validateCompleteFamily(imported, householdID: location.householdID)
        let existingEvidence = try await membershipEvidence(
            in: imported,
            location: location,
            participant: participant
        )
        if let membership = existingEvidence.membership {
            recordJoinReceipt {
                $0.claim = .committed
                $0.exactMembership = .yes
            }
            guard codeDigest == membership.claim.codeDigest else {
                throw HouseholdError.accountMembershipConflict
            }
            let canWrite = try await transport.canWrite(to: location)
            guard canWrite else { throw HouseholdError.readOnly }
            let lock = try await activateAccountMembershipLock(
                location: location, claimBinding: AccountMembershipBinding.invitation(membership)
            )
            recordJoinReceipt { $0.lock = .active }
            try await attachAfterValidatingInvitationAccess(
                remote: remote, location: location, participant: participant,
                membership: membership, cloudCanWrite: canWrite,
                accountLockAttemptID: lock.attemptID,
                expectedSession: session
            )
            return
        }
        let invitation = expectedInvitationID.flatMap(imported.invitation)
            ?? imported.invitations.first(where: { $0.codeDigest == codeDigest })
        guard let invitation, invitation.codeDigest == codeDigest,
              expectedInvitationID == nil || invitation.id == expectedInvitationID else {
            recordJoinRefusal(.invitationRecordMissing, stage: .exactInvitation, error: .invitationNotFound)
            throw HouseholdError.invitationNotFound
        }
        guard let member = imported.member(invitation.memberID) else {
            recordJoinRefusal(.memberRecordMissing, stage: .exactInvitation, error: .invitationNotFound)
            throw HouseholdError.invitationNotFound
        }
        guard member.role == invitation.role else {
            recordJoinRefusal(.roleMismatch, stage: .exactInvitation, error: .invitationNotFound)
            throw HouseholdError.invitationNotFound
        }
        guard invitation.householdID == location.householdID else {
            recordJoinRefusal(.householdMismatch, stage: .exactInvitation, error: .invitationNotFound)
            throw HouseholdError.invitationNotFound
        }
        recordJoinReceipt {
            $0.claim = .absent
            $0.exactMembership = .no
        }
        if imported.isInvitationRevoked(invitation.id) {
            recordJoinRefusal(.revoked, stage: .exactInvitation, error: .invitationRevoked)
            throw HouseholdError.invitationRevoked
        }
        let hasExactAccess = try await transport.hasInvitationAccess(
            participantID: invitation.cloudShareParticipantID,
            in: location
        )
        guard hasExactAccess else {
            recordJoinRefusal(.participantSlotMismatch, stage: .exactInvitation, error: .invitationNotFound)
            throw HouseholdError.invitationNotFound
        }
        recordJoinReceipt {
            $0.failureStage = nil
            $0.failureCategory = .none
            $0.refusalReason = .none
        }
        let validationTime = try await transport.invitationValidationTime(in: location, clientTime: clock())
        guard let importedHousehold = imported.household,
              imported.isActive(member, on: CivilDay(validationTime, calendar: importedHousehold.calendar)) else {
            recordJoinRefusal(.memberInactive, stage: .exactInvitation, error: .invitationUnavailable)
            throw HouseholdError.invitationUnavailable
        }
        if let existing = imported.invitationClaim(invitation.id) {
            _ = existing
            recordJoinRefusal(.alreadyClaimed, stage: .claim, error: .invitationConsumed)
            throw HouseholdError.invitationConsumed
        }
        guard validationTime < invitation.expiresAt else {
            recordJoinRefusal(.expired, stage: .exactInvitation, error: .invitationExpired)
            throw HouseholdError.invitationExpired
        }
        guard try await transport.canWrite(to: location) else {
            recordJoinRefusal(.writeUnavailable, stage: .claim, error: .readOnly)
            throw HouseholdError.readOnly
        }
        let attemptID: UUID
        if let replacementAttemptID = try await replaceRevokedMembershipLockIfNeeded(
            in: imported,
            location: location,
            participant: participant,
            invitation: invitation,
            validatedAt: validationTime
        ) {
            attemptID = replacementAttemptID
        } else if let pending = session.pendingInvitationAcceptance, pending.location == location,
           let pendingAttemptID = pending.accountLockAttemptID {
            attemptID = pendingAttemptID
        } else {
            attemptID = try await acquireAccountMembershipLock(householdID: location.householdID).attemptID
            recordJoinReceipt { $0.lock = .provisional }
            try beginPendingInvitationAcceptance(location: location, participant: participant,
                                                 accessExistedBeforeAttempt: true, attemptID: attemptID)
            try confirmPendingInvitationAcceptance(location: location, participant: participant)
            var pending = try requirePendingInvitation(location: location)
            pending.invitationID = invitation.id
            pending.expiresAt = invitation.expiresAt
            try persistPendingInvitation(pending)
        }
        let previousSequence = remote.map(\.sequence).max() ?? 0
        guard previousSequence < Int64.max - 1 else { throw HouseholdError.malformedData }
        let claim = InvitationClaim(invitationID: invitation.id, deviceID: session.deviceID,
                                    cloudParticipantID: participant, memberID: invitation.memberID,
                                    codeDigest: invitation.codeDigest, claimedAt: validationTime)
        let invitationFact = HouseholdFact(id: invitation.claimFactID, householdID: location.householdID,
                                           sequence: previousSequence + 1, authorDeviceID: session.deviceID,
                                           authorMemberID: nil, body: .invitationClaim(claim))
        let accountFact = HouseholdFact(id: InvitationCode.accountClaimID(householdID: location.householdID,
                                                                          participantID: participant,
                                                                          generationID: invitation.id),
                                        householdID: location.householdID, sequence: previousSequence + 2,
                                        authorDeviceID: session.deviceID, authorMemberID: nil,
                                        body: .invitationClaim(claim))
        let confirmedClaims: [HouseholdFact]
        do {
            confirmedClaims = try await transport.claimInvitation(
                [invitationFact, accountFact],
                in: location,
                expectedParticipantID: participant,
                expectedInvitationParticipantID: invitation.cloudShareParticipantID,
                expectedAccountGeneration: expectedAccountGeneration
            )
        } catch HouseholdError.invitationConsumed {
            let refreshed = try await transport.fetch(from: location)
            try validate(refreshed, householdID: location.householdID)
            let refreshedSnapshot = HouseholdSnapshot(facts: refreshed)
            let refreshedEvidence = try await membershipEvidence(
                in: refreshedSnapshot,
                location: location,
                participant: participant
            )
            if let membership = refreshedEvidence.membership,
               membership.claim.codeDigest == invitation.codeDigest,
               membership.invitation.id == invitation.id {
                let canWrite = try await transport.canWrite(to: location)
                let lock = try await activateAccountMembershipLock(
                    location: location, claimBinding: AccountMembershipBinding.invitation(membership),
                    attemptID: attemptID
                )
                recordJoinReceipt {
                    $0.claim = .committed
                    $0.lock = .active
                    $0.exactMembership = .yes
                }
                try await attachAfterValidatingInvitationAccess(
                    remote: refreshed, location: location, participant: participant,
                    membership: membership, cloudCanWrite: canWrite,
                    accountLockAttemptID: lock.attemptID,
                    expectedSession: session
                )
                return
            }
            recordJoinRefusal(.atomicClaimConflict, stage: .claim, error: .invitationConsumed)
            throw HouseholdError.invitationConsumed
        } catch {
            recordJoinFailure(stage: .claim, error: error)
            throw error
        }
        recordJoinReceipt {
            $0.claim = .committed
            $0.exactMembership = .yes
        }
        let membership = AccountFamilyMembership(invitation: invitation, claim: claim, member: member)
        let lock = try await activateAccountMembershipLock(
            location: location, claimBinding: AccountMembershipBinding.invitation(membership),
            attemptID: attemptID
        )
        recordJoinReceipt { $0.lock = .active }
        try await attachAfterValidatingInvitationAccess(
            remote: remote + confirmedClaims, location: location, participant: participant,
            membership: membership, cloudCanWrite: true,
            accountLockAttemptID: lock.attemptID,
            expectedSession: session
        )
        syncMessage = "Family joined"
    }

    private func importFamily(_ location: CloudLocation, participant: String,
                              accountLockAttemptID: UUID? = nil) async throws {
        guard let transport else { throw HouseholdError.cloudUnavailable }
        let remote = try await transport.fetch(from: location)
        try validate(remote, householdID: location.householdID)
        let imported = HouseholdSnapshot(facts: remote)
        try validateCompleteFamily(imported, householdID: location.householdID)
        let canWrite = try await transport.canWrite(to: location)
        guard session.householdID == nil else { throw HouseholdError.alreadyHasHousehold }
        var updated = session
        updated.householdID = location.householdID
        updated.location = location
        updated.cloudParticipantID = participant
        updated.selectedMemberID = nil
        updated.cloudCanWrite = canWrite
        updated.legacyProfileIDs = []
        updated.accountMembershipLockAttemptID = accountLockAttemptID
        updated.accountMembershipClaimBinding = nil
        try repository.commit(facts: remote, session: updated, uploaded: true)
        session = updated
        cloudIsReadOnly = !canWrite
        try reload()
        syncMessage = "Family connected"
    }

    private func attach(remote: [HouseholdFact], location: CloudLocation, participant: String,
                        membership: AccountFamilyMembership, cloudCanWrite: Bool,
                        accountLockAttemptID: UUID) throws {
        let imported = HouseholdSnapshot(facts: remote)
        guard let committed = try imported.committedAccountMembership(participantID: participant),
              AccountMembershipBinding.invitation(committed) == AccountMembershipBinding.invitation(membership) else {
            throw HouseholdError.malformedData
        }
        var updated = session
        updated.householdID = location.householdID
        updated.location = location
        updated.cloudParticipantID = participant
        updated.selectedMemberID = membership.member.id
        updated.cloudCanWrite = cloudCanWrite
        updated.legacyProfileIDs = []
        updated.pendingInvitationAcceptance = nil
        updated.accountMembershipLockAttemptID = accountLockAttemptID
        updated.accountMembershipClaimBinding = AccountMembershipBinding.invitation(membership)
        try repository.commit(facts: remote, session: updated, uploaded: true)
        session = updated
        cloudIsReadOnly = !cloudCanWrite
        try reload()
        recordJoinReceipt {
            $0.localAttach = .yes
            $0.failureStage = nil
            $0.failureCategory = .none
            $0.refusalReason = .none
        }
    }

    private func attachAfterValidatingInvitationAccess(
        remote: [HouseholdFact],
        location: CloudLocation,
        participant: String,
        membership: AccountFamilyMembership,
        cloudCanWrite: Bool,
        accountLockAttemptID: UUID,
        expectedSession: DeviceSession
    ) async throws {
        guard let transport,
              try await transport.hasInvitationAccess(
                  participantID: membership.invitation.cloudShareParticipantID,
                  in: location
        ) else {
            throw HouseholdError.invitationNotFound
        }
        try requireInvitationAttachmentSession(
            expectedSession,
            location: location,
            participant: participant,
            membership: membership
        )
        try attach(
            remote: remote,
            location: location,
            participant: participant,
            membership: membership,
            cloudCanWrite: cloudCanWrite,
            accountLockAttemptID: accountLockAttemptID
        )
    }

    private func requireInvitationAttachmentSession(
        _ expectedSession: DeviceSession,
        location: CloudLocation,
        participant: String,
        membership: AccountFamilyMembership
    ) throws {
        guard session == expectedSession,
              expectedSession.selectedMemberID == nil,
              expectedSession.accountMembershipClaimBinding == nil else {
            throw HouseholdError.accountMembershipConflict
        }
        if let pending = expectedSession.pendingInvitationAcceptance {
            guard pending.location == location,
                  pending.cloudParticipantID == participant,
                  pending.invitationID == nil || pending.invitationID == membership.invitation.id else {
                throw HouseholdError.accountMembershipConflict
            }
        }
        if let householdID = expectedSession.householdID {
            guard householdID == location.householdID,
                  expectedSession.location == location,
                  expectedSession.cloudParticipantID == participant,
                  profiles.isEmpty else {
                throw HouseholdError.accountMembershipConflict
            }
        } else {
            guard expectedSession.location == nil,
                  expectedSession.cloudParticipantID == nil else {
                throw HouseholdError.accountMembershipConflict
            }
        }
    }

    private func acquireAccountMembershipLock(householdID: UUID, attemptID: UUID? = nil,
                                              matching claimBinding: String? = nil) async throws
        -> AccountMembershipLock {
        guard let transport else { throw HouseholdError.cloudUnavailable }
        let candidate = attemptID ?? session.accountMembershipLockAttemptID ?? UUID()
        transport.familyTransitionDiagnostics.expect(attemptID: candidate)
        var lock = try await transport.acquireAccountMembershipLock(
            householdID: householdID,
            attemptID: candidate,
            leaseDuration: InvitationCode.lifetime,
            clientTime: clock()
        )
        if lock.state == .provisional, lock.householdID == householdID, lock.attemptID == candidate {
            return lock
        }
        if lock.state == .provisional, lock.householdID == householdID,
           lock.claimBinding == nil,
           let location = try await transport.membershipLocation(householdID: householdID),
           !location.isOwner, try await transport.hasAcceptedAccess(to: location) {
            let remote = try await transport.fetch(from: location)
            try validate(remote, householdID: householdID)
            let imported = HouseholdSnapshot(facts: remote)
            try validateCompleteFamily(imported, householdID: householdID)
            let invitation = try await matchedPendingInvitation(in: imported, location: location)
            let validationTime = try await transport.invitationValidationTime(in: location, clientTime: clock())
            if imported.invitationStatus(invitation, now: validationTime) == .available,
               validationTime < lock.expiresAt {
                // The account already accepted this exact invitation. Local envelope loss does
                // not turn its same-household provisional lease into unrelated membership.
                return lock
            }
        }
        if lock.state == .active, lock.householdID == householdID,
           let claimBinding, lock.claimBinding == claimBinding {
            if let localBinding = session.accountMembershipClaimBinding, localBinding != claimBinding {
                throw HouseholdError.accountMembershipConflict
            }
            return lock
        }
        if lock.state == .active, lock.householdID == householdID,
           claimBinding == nil, session.householdID == nil {
            return lock
        }
        if lock.state == .active, session.householdID == nil {
            try await reconcileInactiveAccountMembershipLock(lock)
            lock = try await transport.acquireAccountMembershipLock(
                householdID: householdID,
                attemptID: candidate,
                leaseDuration: InvitationCode.lifetime,
                clientTime: clock()
            )
            if lock.state == .provisional, lock.householdID == householdID, lock.attemptID == candidate {
                return lock
            }
        }
        let validationTime = try await transport.accountMembershipValidationTime(clientTime: clock())
        if lock.state == .provisional, lock.expiresAt <= validationTime {
            try await reconcileExpiredAccountMembershipLock(lock)
            lock = try await transport.acquireAccountMembershipLock(
                householdID: householdID,
                attemptID: candidate,
                leaseDuration: InvitationCode.lifetime,
                clientTime: clock()
            )
            if lock.state == .provisional, lock.householdID == householdID, lock.attemptID == candidate {
                return lock
            }
            if lock.state == .active, lock.householdID == householdID,
               let claimBinding, lock.claimBinding == claimBinding {
                return lock
            }
        }
        throw HouseholdError.accountMembershipConflict
    }

    private func replaceRevokedMembershipLockIfNeeded(
        in imported: HouseholdSnapshot,
        location: CloudLocation,
        participant: String,
        invitation: FamilyInvitation,
        validatedAt: Date
    ) async throws -> UUID? {
        guard let transport,
              session.householdID == nil,
              let existing = try await transport.accountMembershipLock(),
              existing.householdID == location.householdID,
              existing.state == .active else {
            return nil
        }
        guard let revokedClaimBinding = existing.claimBinding,
              revokedMembershipBindingMatches(existing, in: imported, participant: participant) else {
            throw HouseholdError.accountMembershipConflict
        }
        let deviceID = session.deviceID
        let replacementAttemptID: UUID
        if let pendingAttemptID = session.pendingInvitationAcceptance?.accountLockAttemptID,
           pendingAttemptID != existing.attemptID {
            replacementAttemptID = pendingAttemptID
        } else {
            replacementAttemptID = UUID()
        }
        if var pending = session.pendingInvitationAcceptance {
            guard pending.location == location,
                  pending.cloudParticipantID == participant,
                  pending.phase != .cleanupRequired else { throw HouseholdError.accountMembershipConflict }
            pending.accountLockAttemptID = replacementAttemptID
            pending.invitationID = invitation.id
            pending.expiresAt = invitation.expiresAt
            try persistPendingInvitation(pending)
        } else {
            try beginPendingInvitationAcceptance(
                location: location,
                participant: participant,
                accessExistedBeforeAttempt: true,
                attemptID: replacementAttemptID
            )
            try confirmPendingInvitationAcceptance(location: location, participant: participant)
            var pending = try requirePendingInvitation(location: location)
            pending.invitationID = invitation.id
            pending.expiresAt = invitation.expiresAt
            try persistPendingInvitation(pending)
        }
        guard session.deviceID == deviceID,
              try await transport.participantID() == participant else { throw HouseholdError.wrongAccount }
        transport.familyTransitionDiagnostics.expect(attemptID: replacementAttemptID)
        let replacement = try await transport.replaceActiveRevokedAccountMembershipLock(
            householdID: location.householdID,
            revokedAttemptID: existing.attemptID,
            revokedClaimBinding: revokedClaimBinding,
            replacementAttemptID: replacementAttemptID,
            expectedParticipantID: participant,
            leaseDuration: InvitationCode.lifetime,
            validatedAt: validatedAt
        )
        guard replacement.state == .provisional,
              replacement.householdID == location.householdID,
              replacement.attemptID == replacementAttemptID,
              session.deviceID == deviceID,
              try await transport.participantID() == participant else {
            throw HouseholdError.accountMembershipConflict
        }
        recordJoinReceipt { $0.lock = .provisional }
        return replacementAttemptID
    }

    private func revokedMembershipBindingMatches(
        _ lock: AccountMembershipLock,
        in imported: HouseholdSnapshot,
        participant: String
    ) -> Bool {
        guard let binding = lock.claimBinding else { return false }
        return imported.invitationClaims.contains { claim in
            guard claim.cloudParticipantID == participant,
                  let invitation = imported.invitation(claim.invitationID),
                  imported.isInvitationRevoked(invitation.id),
                  invitation.memberID == claim.memberID,
                  invitation.codeDigest == claim.codeDigest,
                  let member = imported.member(claim.memberID),
                  member.role == invitation.role else { return false }
            return AccountMembershipBinding.invitation(
                AccountFamilyMembership(invitation: invitation, claim: claim, member: member)
            ) == binding
        }
    }

    private func establishUnavailableFamilyIfMembershipRevokedFromJournal(
        _ lock: AccountMembershipLock,
        in imported: HouseholdSnapshot,
        participant: String,
        expectedSession: DeviceSession,
        expectedAccountGeneration: UInt64
    ) async throws -> Bool {
        guard let transport,
              lock.state == .active,
              revokedMembershipBindingMatches(lock, in: imported, participant: participant),
              transport.accountGeneration == expectedAccountGeneration,
              try await transport.participantID() == participant,
              transport.accountGeneration == expectedAccountGeneration,
              try await transport.accountMembershipLock() == lock,
              transport.accountGeneration == expectedAccountGeneration,
              session == expectedSession else { return false }
        try persistUnavailableFamily(
            reason: .membershipRevoked,
            lock: lock,
            participant: participant,
            expectedSession: expectedSession
        )
        try? await releaseUnavailableFamilyMembership(
            expectedParticipantID: participant,
            expectedAccountGeneration: expectedAccountGeneration
        )
        return true
    }

    private func establishUnavailableFamilyIfMembershipRevokedFromAuthority(
        _ lock: AccountMembershipLock,
        participant: String,
        expectedSession: DeviceSession,
        expectedAccountGeneration: UInt64
    ) async throws -> Bool {
        guard let transport,
              lock.state == .active || lock.state == .released,
              let claimBinding = lock.claimBinding,
              !claimBinding.isEmpty,
              claimBinding != AccountMembershipBinding.owner(householdID: lock.householdID),
              let ownerAuthorityBinding = lock.ownerAuthorityBinding,
              transport.accountGeneration == expectedAccountGeneration,
              try await transport.membershipRevocationIsAuthoritative(
                  householdID: lock.householdID,
                  claimBinding: claimBinding,
                  ownerAuthorityBinding: ownerAuthorityBinding,
                  expectedParticipantID: participant
              ),
              transport.accountGeneration == expectedAccountGeneration,
              try await transport.participantID() == participant,
              transport.accountGeneration == expectedAccountGeneration,
              try await transport.accountMembershipLock() == lock,
              transport.accountGeneration == expectedAccountGeneration,
              session == expectedSession else { return false }
        try persistUnavailableFamily(
            reason: .membershipRevoked,
            lock: lock,
            participant: participant,
            expectedSession: expectedSession
        )
        try? await releaseUnavailableFamilyMembership(
            expectedParticipantID: participant,
            expectedAccountGeneration: expectedAccountGeneration
        )
        return true
    }

    private func reconcileInactiveAccountMembershipLock(_ lock: AccountMembershipLock) async throws {
        guard let transport else { throw HouseholdError.cloudUnavailable }
        let accountGeneration = transport.accountGeneration
        let participant = try await transport.participantID()
        guard transport.accountGeneration == accountGeneration else { throw HouseholdError.wrongAccount }
        guard let location = try await transport.membershipLocation(householdID: lock.householdID) else {
            if try await establishUnavailableFamilyIfDeleted(
                lock,
                participant: participant,
                expectedSession: session,
                expectedAccountGeneration: accountGeneration
            ) {
                throw HouseholdError.pendingChanges
            }
            if try await establishUnavailableFamilyIfMembershipRevokedFromAuthority(
                lock,
                participant: participant,
                expectedSession: session,
                expectedAccountGeneration: accountGeneration
            ) {
                throw HouseholdError.pendingChanges
            }
            throw HouseholdError.accountMembershipConflict
        }
        let remote = try await transport.fetch(from: location)
        try validate(remote, householdID: location.householdID)
        let imported = HouseholdSnapshot(facts: remote)
        guard let current = try await membershipEvidence(
            in: imported,
            location: location,
            participant: participant
        ).binding,
              current == lock.claimBinding else { throw HouseholdError.accountMembershipConflict }
        throw HouseholdError.accountMembershipConflict
    }

    private func reconcileExpiredAccountMembershipLock(_ lock: AccountMembershipLock) async throws {
        guard let transport else { throw HouseholdError.cloudUnavailable }
        let accountGeneration = transport.accountGeneration
        let participant = try await transport.participantID()
        guard transport.accountGeneration == accountGeneration else { throw HouseholdError.wrongAccount }
        guard let location = try await transport.membershipLocation(householdID: lock.householdID) else {
            guard transport.accountGeneration == accountGeneration,
                  try await transport.releaseAccountMembershipLock(
                      expectedLock: lock,
                      expectedParticipantID: participant,
                      reason: .expiredProvisional,
                      clientTime: clock(),
                      expectedAccountGeneration: accountGeneration
                  ) else {
                throw HouseholdError.accountMembershipConflict
            }
            return
        }
        let remote = try await transport.fetch(from: location)
        do {
            try validate(remote, householdID: location.householdID)
            let imported = HouseholdSnapshot(facts: remote)
            if let binding = try await membershipEvidence(
                in: imported,
                location: location,
                participant: participant
            ).binding {
                _ = try await transport.activateAccountMembershipLock(householdID: lock.householdID,
                                                                       attemptID: lock.attemptID,
                                                                       claimBinding: binding,
                                                                       ownerAuthorityBinding: ownerAuthorityBinding(
                                                                           for: location,
                                                                           participant: participant
                                                                       ),
                                                                       now: clock())
                return
            }
        } catch is HouseholdError {
            throw HouseholdError.accountMembershipConflict
        }
        throw HouseholdError.accountMembershipConflict
    }

    private func membershipEvidence(
        in imported: HouseholdSnapshot,
        location: CloudLocation,
        participant: String
    ) async throws -> (binding: String?, membership: AccountFamilyMembership?) {
        guard imported.household?.id == location.householdID else { return (nil, nil) }
        if location.isOwner {
            return (AccountMembershipBinding.owner(householdID: location.householdID), nil)
        }
        if let membership = try imported.committedAccountMembership(participantID: participant) {
            guard let transport,
                  try await transport.hasInvitationAccess(
                      participantID: membership.invitation.cloudShareParticipantID,
                      in: location
                  ) else {
                throw HouseholdError.invitationNotFound
            }
            return (AccountMembershipBinding.invitation(membership), membership)
        }
        if imported.grants.contains(where: { grant in
            grant.cloudParticipantID == participant && grant.memberIDs.contains { imported.member($0) != nil }
        }) {
            return (
                AccountMembershipBinding.legacyShared(
                    householdID: location.householdID,
                    participantID: participant
                ),
                nil
            )
        }
        return (nil, nil)
    }

    private func ownerAuthorityBinding(for location: CloudLocation, participant: String) -> String {
        AccountMembershipBinding.ownerAuthority(
            participantID: location.isOwner ? participant : location.ownerName
        )
    }

    private func establishUnavailableFamilyIfDeleted(
        _ lock: AccountMembershipLock,
        location: CloudLocation? = nil,
        participant: String,
        expectedSession: DeviceSession,
        expectedAccountGeneration: UInt64
    ) async throws -> Bool {
        guard let transport,
              transport.accountGeneration == expectedAccountGeneration,
              lock.state == .active || lock.state == .released else { return false }
        let hasExactOwnerClaim = lock.claimBinding == AccountMembershipBinding.owner(
            householdID: lock.householdID
        )
        let exactOwnerAuthorityBinding = exactOwnerAuthorityBinding(for: lock, participant: participant)
        if hasExactOwnerClaim, exactOwnerAuthorityBinding == nil { return false }
        let ownerAuthorityBinding = exactOwnerAuthorityBinding ?? lock.ownerAuthorityBinding ?? location.flatMap { candidate in
            guard candidate.householdID == lock.householdID else { return nil }
            return self.ownerAuthorityBinding(for: candidate, participant: participant)
        }
        guard let ownerAuthorityBinding,
              let state = try await transport.familyLifecycleState(
                householdID: lock.householdID,
                ownerAuthorityBinding: ownerAuthorityBinding,
                expectedParticipantID: participant
              ),
              state == .deleted,
              transport.accountGeneration == expectedAccountGeneration,
              try await transport.membershipLocation(householdID: lock.householdID) == nil,
              transport.accountGeneration == expectedAccountGeneration,
              try await transport.accountMembershipLock() == lock,
              transport.accountGeneration == expectedAccountGeneration,
              session == expectedSession else { return false }
        try persistUnavailableFamily(
            reason: .deleted,
            lock: lock,
            participant: participant,
            expectedSession: expectedSession
        )
        try? await releaseUnavailableFamilyMembership(
            expectedParticipantID: participant,
            expectedAccountGeneration: expectedAccountGeneration
        )
        return true
    }

    private func exactOwnerAuthorityBinding(for lock: AccountMembershipLock, participant: String) -> String? {
        guard lock.state == .active || lock.state == .released,
              lock.claimBinding == AccountMembershipBinding.owner(householdID: lock.householdID) else { return nil }
        let expected = AccountMembershipBinding.ownerAuthority(participantID: participant)
        guard lock.ownerAuthorityBinding == nil || lock.ownerAuthorityBinding == expected else { return nil }
        return expected
    }

    private func persistUnavailableFamily(
        reason: UnavailableFamilyReason,
        lock: AccountMembershipLock,
        participant: String,
        expectedSession: DeviceSession
    ) throws {
        guard session == expectedSession,
              lock.state == .active || lock.state == .released,
              expectedSession.householdID == nil || expectedSession.householdID == lock.householdID,
              expectedSession.cloudParticipantID == nil || expectedSession.cloudParticipantID == participant,
              expectedSession.accountMembershipLockAttemptID == nil
                || expectedSession.accountMembershipLockAttemptID == lock.attemptID,
              expectedSession.accountMembershipClaimBinding == nil
                || expectedSession.accountMembershipClaimBinding == lock.claimBinding else {
            throw HouseholdError.accountMembershipConflict
        }
        var recovery = UnavailableFamilyRecovery(
            householdID: lock.householdID,
            membershipAttemptID: lock.attemptID,
            claimBinding: lock.claimBinding,
            ownerAuthorityBinding: lock.ownerAuthorityBinding,
            reason: reason,
            membershipReleased: lock.state == .released
        )
        if let existing = expectedSession.unavailableFamilyRecovery {
            guard existing.householdID == recovery.householdID,
                  existing.membershipAttemptID == recovery.membershipAttemptID,
                  existing.claimBinding == recovery.claimBinding,
                  existing.ownerAuthorityBinding == recovery.ownerAuthorityBinding,
                  existing.reason == recovery.reason else {
                throw HouseholdError.accountMembershipConflict
            }
            recovery.membershipReleased = recovery.membershipReleased || existing.membershipReleased
        }
        var updated = expectedSession
        updated.cloudParticipantID = participant
        updated.accountMembershipLockAttemptID = lock.attemptID
        updated.accountMembershipClaimBinding = lock.claimBinding
        updated.cloudCanWrite = false
        updated.familyAccessLost = false
        updated.unavailableFamilyRecovery = recovery
        try repository.commit(facts: [], session: updated)
        session = updated
        cloudAccessBlocked = true
        cloudIsReadOnly = true
        isCheckingAccountMembership = false
        requiresMembershipRecovery = false
        canReleaseStaleOwnerMembership = false
        staleOwnerMembershipReleaseCandidate = nil
        syncMessage = "Family no longer available"
    }

    private func releaseUnavailableFamilyMembership(
        expectedParticipantID: String,
        expectedAccountGeneration: UInt64
    ) async throws {
        guard let transport, var recovery = session.unavailableFamilyRecovery else {
            throw HouseholdError.accountMembershipConflict
        }
        guard transport.accountGeneration == expectedAccountGeneration,
              try await transport.participantID() == expectedParticipantID,
              transport.accountGeneration == expectedAccountGeneration,
              session.cloudParticipantID == expectedParticipantID else {
            throw HouseholdError.wrongAccount
        }
        let currentLock = try await transport.accountMembershipLock()
        guard transport.accountGeneration == expectedAccountGeneration else {
            throw HouseholdError.wrongAccount
        }
        if currentLock == nil {
            recovery.membershipReleased = true
        } else if let currentLock, recovery.matches(currentLock), currentLock.state == .released {
            recovery.membershipReleased = true
        } else if let currentLock, recovery.matches(currentLock), currentLock.state == .active {
            let releaseReason: AccountMembershipLockReleaseReason = recovery.reason == .deleted
                ? .confirmedFamilyDeletion : .confirmedMembershipRevocation
            guard try await transport.releaseAccountMembershipLock(
                expectedLock: currentLock,
                expectedParticipantID: expectedParticipantID,
                reason: releaseReason,
                clientTime: clock(),
                expectedAccountGeneration: expectedAccountGeneration
            ) else { throw HouseholdError.accountMembershipConflict }
            recovery.membershipReleased = true
        } else {
            throw HouseholdError.accountMembershipConflict
        }
        guard transport.accountGeneration == expectedAccountGeneration,
              session.unavailableFamilyRecovery?.householdID == recovery.householdID,
              session.unavailableFamilyRecovery?.membershipAttemptID == recovery.membershipAttemptID else {
            throw HouseholdError.wrongAccount
        }
        var updated = session
        updated.unavailableFamilyRecovery = recovery
        try repository.commit(facts: [], session: updated)
        session = updated
    }

    private func incompleteOwnerConnectionIsAuthoritative(
        expectedSession: DeviceSession,
        householdID: UUID,
        participant: String,
        expectedAccountGeneration: UInt64
    ) async throws -> Bool {
        guard let transport,
              expectedSession.householdID == householdID,
              expectedSession.location == nil,
              expectedSession.accountMembershipClaimBinding == nil,
              let attemptID = expectedSession.accountMembershipLockAttemptID,
              let bootstrap = expectedSession.ownerConnectionBootstrap,
              bootstrap.householdID == householdID,
              bootstrap.attemptID == attemptID,
              bootstrap.participantID == participant else {
            return false
        }
        guard expectedSession.cloudParticipantID == participant else {
            throw HouseholdError.wrongAccount
        }
        guard transport.accountGeneration == expectedAccountGeneration else {
            throw HouseholdError.wrongAccount
        }
        let lock = try await transport.accountMembershipLock()
        guard transport.accountGeneration == expectedAccountGeneration else {
            throw HouseholdError.wrongAccount
        }
        return lock?.householdID == householdID
            && lock?.attemptID == attemptID
            && lock?.state == .provisional
            && lock?.claimBinding == nil
    }

    private func markFamilyAccessLost(expectedSession: DeviceSession) throws {
        guard session == expectedSession else { throw HouseholdError.pendingChanges }
        var updated = expectedSession
        updated.cloudCanWrite = false
        updated.familyAccessLost = true
        try repository.commit(facts: [], session: updated)
        session = updated
        cloudAccessBlocked = true
        cloudIsReadOnly = true
        syncMessage = "Family access needs attention"
    }

    private func handleMissingFamilyAccess(
        _ error: Error,
        location: CloudLocation,
        participant: String,
        expectedSession: DeviceSession,
        expectedAccountGeneration: UInt64
    ) async throws -> MissingFamilyAccessOutcome {
        guard let cloudError = error as? CKError,
              [.unknownItem, .permissionFailure, .zoneNotFound, .userDeletedZone].contains(cloudError.code) else {
            return .notMissing
        }
        guard let transport,
              transport.accountGeneration == expectedAccountGeneration else {
            throw HouseholdError.wrongAccount
        }
        if let attemptID = expectedSession.accountMembershipLockAttemptID,
           let lock = try? await transport.accountMembershipLock(),
           lock.householdID == location.householdID,
           lock.attemptID == attemptID {
            do {
                if try await establishUnavailableFamilyIfDeleted(
                    lock,
                    location: location,
                    participant: participant,
                    expectedSession: expectedSession,
                    expectedAccountGeneration: expectedAccountGeneration
                ) {
                    return .familyDeleted
                }
                if try await establishUnavailableFamilyIfMembershipRevokedFromAuthority(
                    lock,
                    participant: participant,
                    expectedSession: expectedSession,
                    expectedAccountGeneration: expectedAccountGeneration
                ) {
                    return .familyDeleted
                }
            } catch HouseholdError.wrongAccount {
                throw HouseholdError.wrongAccount
            } catch {}
        }
        guard transport.accountGeneration == expectedAccountGeneration else {
            throw HouseholdError.wrongAccount
        }
        try markFamilyAccessLost(expectedSession: expectedSession)
        return .accessLost
    }

    private func ownerRecoveryMember(in imported: HouseholdSnapshot) -> FamilyMember? {
        guard imported.household != nil else { return nil }
        let invitedParentIDs = Set(imported.invitations.compactMap { invitation -> UUID? in
            invitation.role == .parent ? invitation.memberID : nil
        })
        let candidates = imported.members.filter {
            $0.role == .parent && $0.archivedFrom == nil && !invitedParentIDs.contains($0.id)
        }
        return candidates.count == 1 ? candidates[0] : nil
    }

    private func ownerRecoveryCandidates(restrictedTo householdID: UUID? = nil) async throws
        -> [(family: CloudFamily, member: FamilyMember, facts: [HouseholdFact])] {
        guard let transport else { throw HouseholdError.cloudUnavailable }
        var candidates: [(family: CloudFamily, member: FamilyMember, facts: [HouseholdFact])] = []
        for family in try await transport.discoverFamilies()
        where family.location.isOwner && (householdID == nil || family.location.householdID == householdID) {
            if let candidate = try await ownerRecoveryCandidate(for: family) {
                candidates.append(candidate)
            }
        }
        return candidates
    }

    private func filteredOwnerRecoveryCandidates() async throws
        -> [(family: CloudFamily, member: FamilyMember, facts: [HouseholdFact])] {
        guard let transport else { throw HouseholdError.cloudUnavailable }
        guard let lock = try await transport.accountMembershipLock(), lock.state == .active else {
            return try await ownerRecoveryCandidates()
        }
        guard lock.claimBinding == AccountMembershipBinding.owner(householdID: lock.householdID) else {
            return []
        }
        return try await ownerRecoveryCandidates(restrictedTo: lock.householdID)
    }

    private func ownerRecoveryCandidate(for family: CloudFamily) async throws
        -> (family: CloudFamily, member: FamilyMember, facts: [HouseholdFact])? {
        guard let transport else { throw HouseholdError.cloudUnavailable }
        let remote = try await transport.fetch(from: family.location)
        try validate(remote, householdID: family.location.householdID)
        let imported = HouseholdSnapshot(facts: remote)
        try validateCompleteFamily(imported, householdID: family.location.householdID)
        guard let member = ownerRecoveryMember(in: imported) else { return nil }
        return (family, member, remote)
    }

    private func activateAccountMembershipLock(location: CloudLocation, claimBinding: String,
                                               attemptID suppliedAttemptID: UUID? = nil) async throws
        -> AccountMembershipLock {
        guard let transport else { throw HouseholdError.cloudUnavailable }
        let participant = try await transport.participantID()
        let attemptID: UUID
        if let existing = suppliedAttemptID ?? session.pendingInvitationAcceptance?.accountLockAttemptID {
            attemptID = existing
        } else {
            let acquired = try await acquireAccountMembershipLock(householdID: location.householdID,
                                                                  matching: claimBinding)
            attemptID = acquired.attemptID
        }
        return try await transport.activateAccountMembershipLock(
            householdID: location.householdID,
            attemptID: attemptID,
            claimBinding: claimBinding,
            ownerAuthorityBinding: ownerAuthorityBinding(for: location, participant: participant),
            now: clock()
        )
    }

    private func prepareInvitationAcceptance(url: URL, location: CloudLocation, participant: String) async throws {
        guard let transport else { throw HouseholdError.cloudUnavailable }
        try await prepareInvitationAcceptance(location: location, participant: participant) {
            try await transport.accept(url: url, expected: location)
        }
    }

    private func prepareInvitationAcceptance(location: CloudLocation, participant: String,
                                             acceptance: () async throws -> Void) async throws {
        guard let transport else { throw HouseholdError.cloudUnavailable }
        let isResumingAcceptance = session.pendingInvitationAcceptance != nil
        if let pending = session.pendingInvitationAcceptance, hasPendingInvitationPackage {
            guard pending.location == location, pending.cloudParticipantID == participant,
                  pending.phase != .cleanupRequired else { throw HouseholdError.invitationNotFound }
        } else {
            let accessExisted = try await transport.hasAcceptedAccess(to: location)
            let lock = try await acquireAccountMembershipLock(householdID: location.householdID)
            recordJoinReceipt {
                switch lock.state {
                case .provisional: $0.lock = .provisional
                case .active: $0.lock = .active
                case .released: $0.lock = .released
                }
            }
            try beginPendingInvitationAcceptance(location: location, participant: participant,
                                                 accessExistedBeforeAttempt: accessExisted, attemptID: lock.attemptID)
        }
        do {
            if session.pendingInvitationAcceptance?.phase == .acceptingAccess {
                var alreadyCommitted = false
                if isResumingAcceptance {
                    alreadyCommitted = try await promotePendingNativeAcceptanceIfCommitted(
                        location: location,
                        participant: participant
                    )
                }
                if !alreadyCommitted {
                    do {
                        try await acceptance()
                        recordJoinReceipt { $0.nativeAcceptance = .yes }
                        try Task.checkCancellation()
                        guard try await transport.participantID() == participant else {
                            throw HouseholdError.wrongAccount
                        }
                        try confirmPendingInvitationAcceptance(location: location, participant: participant)
                    } catch let cloudError as CKError where Self.isRetryableInvitationError(cloudError) {
                        let committed: Bool
                        do {
                            committed = try await promotePendingNativeAcceptanceIfCommitted(
                                location: location,
                                participant: participant
                            )
                        } catch {
                            throw cloudError
                        }
                        guard committed else { throw cloudError }
                    } catch {
                        let stage: JoinFailureStage = (error as? CKError)?.code == .participantMayNeedVerification
                            ? .metadata : .nativeAcceptance
                        recordJoinFailure(stage: stage, error: error)
                        throw error
                    }
                }
            }
            try await identifyPendingInvitation(in: location)
        } catch let cloudError as CKError where Self.isRetryableInvitationError(cloudError)
            || (hasPendingInvitationPackage && (cloudError.code == .participantMayNeedVerification
                                                 || cloudError.code == .operationCancelled)) {
            throw cloudError
        } catch is CancellationError where hasPendingInvitationPackage {
            throw CancellationError()
        } catch {
            if hasPendingInvitationPackage, session.pendingInvitationAcceptance?.phase == .awaitingRedemption,
               (Self.isInvitationVisibilityError(error)
                || ((error as? HouseholdError) == .invitationNotFound
                    && session.lastJoinReceipt?.refusalReason == .invitationRecordMissing)) {
                throw HouseholdError.familyStillSyncing
            }
            try await abandonPendingInvitationAcceptance(preserving: error)
        }
    }

    private func beginPendingInvitationAcceptance(location: CloudLocation, participant: String,
                                                  accessExistedBeforeAttempt: Bool, attemptID: UUID) throws {
        let continuingImport = session.householdID == location.householdID && session.location == location
            && session.cloudParticipantID == participant && session.accountMembershipClaimBinding == nil
            && profiles.isEmpty
        guard (session.householdID == nil || continuingImport), session.pendingInvitationAcceptance == nil else {
            throw HouseholdError.alreadyHasHousehold
        }
        let retainedFactIDs = try repository.facts(householdID: location.householdID).map(\.id)
        var updated = session
        updated.pendingInvitationAcceptance = PendingInvitationAcceptance(
            location: location,
            cloudParticipantID: participant,
            retainedFactIDs: retainedFactIDs,
            accessExistedBeforeAttempt: accessExistedBeforeAttempt,
            accountLockAttemptID: attemptID,
            invitationID: nil,
            expiresAt: nil,
            phase: .acceptingAccess
        )
        try repository.commit(facts: [], session: updated)
        session = updated
    }

    private func requirePendingInvitation(location: CloudLocation) throws -> PendingInvitationAcceptance {
        guard let pending = session.pendingInvitationAcceptance, pending.location == location else {
            throw HouseholdError.invitationNotFound
        }
        return pending
    }

    private func confirmPendingInvitationAcceptance(location: CloudLocation, participant: String) throws {
        guard var pending = session.pendingInvitationAcceptance,
              pending.location == location,
              pending.cloudParticipantID == participant,
              pending.phase == .acceptingAccess else { throw HouseholdError.invitationNotFound }
        pending.phase = .awaitingRedemption
        var updated = session
        updated.pendingInvitationAcceptance = pending
        try repository.commit(facts: [], session: updated)
        session = updated
    }

    private func promotePendingNativeAcceptanceIfCommitted(
        location: CloudLocation,
        participant: String
    ) async throws -> Bool {
        guard let pending = session.pendingInvitationAcceptance,
              pending.location == location,
              pending.cloudParticipantID == participant,
              pending.phase == .acceptingAccess,
              pending.accessExistedBeforeAttempt == false,
              let transport else { return false }
        guard try await transport.acceptedInvitationParticipantID(in: location) != nil else { return false }
        guard try await transport.participantID() == participant else { throw HouseholdError.wrongAccount }
        try requirePendingInvitationSession(pending)
        try confirmPendingInvitationAcceptance(location: location, participant: participant)
        recordJoinReceipt { $0.nativeAcceptance = .yes }
        return true
    }

    @discardableResult
    private func identifyPendingInvitation(in location: CloudLocation) async throws -> FamilyInvitation {
        guard var pending = session.pendingInvitationAcceptance,
              pending.location == location,
              pending.phase == .awaitingRedemption,
              let transport else { throw HouseholdError.invitationNotFound }
        let remote: [HouseholdFact]
        do {
            remote = try await transport.fetch(from: location)
            recordJoinReceipt { $0.sharedZoneVisible = .yes }
        } catch {
            if Self.isInvitationVisibilityError(error) {
                recordJoinReceipt { $0.sharedZoneVisible = .no }
            }
            recordJoinFailure(stage: .sharedVisibility, error: error)
            throw error
        }
        try validate(remote, householdID: location.householdID)
        let imported = HouseholdSnapshot(facts: remote)
        try validateCompleteFamily(imported, householdID: location.householdID)
        let invitation: FamilyInvitation
        do { invitation = try await matchedPendingInvitation(in: imported, location: location) }
        catch {
            recordJoinFailure(stage: .exactInvitation, error: error)
            throw error
        }
        try requirePendingInvitationSession(pending)
        if let invitationID = pending.invitationID, invitation.id != invitationID {
            throw HouseholdError.accountMembershipConflict
        }
        pending.invitationID = pending.invitationID ?? invitation.id
        pending.expiresAt = pending.expiresAt ?? invitation.expiresAt
        try persistPendingInvitation(pending)
        let validationTime = try await transport.invitationValidationTime(in: location, clientTime: clock())
        switch imported.invitationStatus(invitation, now: validationTime) {
        case .available:
            recordJoinReceipt {
                $0.claim = .absent
                $0.exactMembership = .no
                $0.failureStage = nil
                $0.failureCategory = .none
                $0.refusalReason = .none
            }
            return invitation
        case .expired:
            recordJoinRefusal(.expired, stage: .exactInvitation, error: .invitationExpired)
            throw HouseholdError.invitationExpired
        case .revoked:
            recordJoinRefusal(.revoked, stage: .exactInvitation, error: .invitationRevoked)
            throw HouseholdError.invitationRevoked
        case .consumed:
            recordJoinRefusal(.alreadyClaimed, stage: .claim, error: .invitationConsumed)
            throw HouseholdError.invitationConsumed
        }
    }

    private func matchedPendingInvitation(in imported: HouseholdSnapshot,
                                          location: CloudLocation) async throws -> FamilyInvitation {
        guard let transport else { throw HouseholdError.cloudUnavailable }
        if let package = session.pendingInvitationPackage {
            let urlDigest = InvitationCode.shareURLDigest(package.shareURL)
            let matches = imported.invitations.filter {
                $0.codeDigest == package.codeDigest && $0.cloudShareURLDigest == urlDigest
            }
            guard matches.count == 1, let invitation = matches.first else {
                let reason: JoinRefusalReason
                if matches.count > 1 {
                    reason = .participantSlotAmbiguous
                } else if imported.invitations.contains(where: {
                    $0.codeDigest == package.codeDigest || $0.cloudShareURLDigest == urlDigest
                }) {
                    reason = .participantSlotMismatch
                } else {
                    reason = .invitationRecordMissing
                }
                recordJoinRefusal(reason, stage: .exactInvitation, error: .invitationNotFound)
                throw HouseholdError.invitationNotFound
            }
            return invitation
        }
        let currentParticipantID = try await transport.acceptedInvitationParticipantID(in: location)
        let matches = currentParticipantID.map { participantID in
            imported.invitations.filter { $0.cloudShareParticipantID == participantID }
        } ?? []
        guard matches.count == 1, let invitation = matches.first else {
            let reason: JoinRefusalReason
            if matches.count > 1 {
                reason = .participantSlotAmbiguous
            } else if imported.invitations.isEmpty {
                reason = .invitationRecordMissing
            } else {
                reason = .participantSlotMismatch
            }
            recordJoinRefusal(reason, stage: .exactInvitation, error: .invitationNotFound)
            throw HouseholdError.invitationNotFound
        }
        return invitation
    }

    private func persistPendingInvitation(_ pending: PendingInvitationAcceptance) throws {
        var updated = session
        updated.pendingInvitationAcceptance = pending
        try repository.commit(facts: [], session: updated)
        session = updated
    }

    private func requirePendingInvitationSession(_ pending: PendingInvitationAcceptance) throws {
        guard session.pendingInvitationAcceptance == pending,
              session.selectedMemberID == nil,
              session.accountMembershipClaimBinding == nil else {
            throw HouseholdError.accountMembershipConflict
        }
        if let householdID = session.householdID {
            guard householdID == pending.location.householdID,
                  session.location == pending.location,
                  session.cloudParticipantID == pending.cloudParticipantID,
                  session.accountMembershipLockAttemptID == pending.accountLockAttemptID,
                  profiles.isEmpty else {
                throw HouseholdError.accountMembershipConflict
            }
        } else {
            guard session.location == nil,
                  session.cloudParticipantID == nil else {
                throw HouseholdError.accountMembershipConflict
            }
        }
    }

    private func markPendingInvitationForCleanup(_ pending: PendingInvitationAcceptance) throws {
        try requirePendingInvitationSession(pending)
        var cleanup = pending
        cleanup.phase = .cleanupRequired
        var updated = session
        updated.householdID = nil
        updated.selectedMemberID = nil
        updated.cloudParticipantID = nil
        updated.location = nil
        updated.cloudCanWrite = nil
        updated.legacyProfileIDs = nil
        updated.pendingInvitationAcceptance = cleanup
        try repository.discardFacts(householdID: pending.location.householdID,
                                    retaining: Set(pending.retainedFactIDs ?? []), updating: updated)
        session = updated
        facts = []
        rejectedChanges = [:]
        snapshot = HouseholdSnapshot()
        cloudAccessBlocked = false
        cloudIsReadOnly = false
        syncMessage = "On this device"
    }

    private func abandonPendingInvitationAcceptance(preserving error: Error) async throws -> Never {
        guard let pending = session.pendingInvitationAcceptance else { throw error }
        if pending.phase != .cleanupRequired {
            try markPendingInvitationForCleanup(pending)
        }
        do { try await retryInvitationCleanup() } catch {}
        throw error
    }

    private nonisolated static func isRetryableInvitationError(_ error: CKError) -> Bool {
        switch error.code {
        case .networkFailure, .networkUnavailable, .serviceUnavailable, .requestRateLimited,
             .zoneBusy, .notAuthenticated, .quotaExceeded:
            return true
        default:
            return false
        }
    }

    private nonisolated static func isInvitationVisibilityError(_ error: Error) -> Bool {
        if (error as? HouseholdError) == .familyStillSyncing { return true }
        guard let cloudError = error as? CKError else { return false }
        return cloudError.code == .zoneNotFound || cloudError.code == .unknownItem
            || cloudError.code == .permissionFailure
    }

    func recordJoinRootRoute(_ route: JoinRootRoute) {
        guard session.lastJoinReceipt != nil, session.lastJoinReceipt?.rootRoute != route else { return }
        recordJoinReceipt { $0.rootRoute = route }
    }

    private func recordJoinReceipt(_ change: (inout LastJoinReceipt) -> Void) {
        var updated = session
        var receipt = updated.lastJoinReceipt ?? LastJoinReceipt()
        change(&receipt)
        updated.lastJoinReceipt = receipt
        guard (try? repository.commit(facts: [], session: updated)) != nil else { return }
        session = updated
    }

    private func recordJoinFailure(stage: JoinFailureStage, error: Error, preserveExisting: Bool = false) {
        recordJoinReceipt {
            if preserveExisting, $0.failureStage != nil { return }
            $0.failureStage = stage
            $0.failureCategory = Self.joinFailureCategory(for: error)
            if stage == .nativeAcceptance { $0.nativeAcceptance = .no }
        }
    }

    private func recordJoinRefusal(_ reason: JoinRefusalReason, stage: JoinFailureStage,
                                   error: HouseholdError) {
        recordJoinReceipt {
            $0.refusalReason = reason
            $0.failureStage = stage
            $0.failureCategory = Self.joinFailureCategory(for: error)
        }
    }

    private var joinFailureStage: JoinFailureStage {
        if session.lastJoinReceipt?.nativeAcceptance != .yes { return .nativeAcceptance }
        if session.lastJoinReceipt?.sharedZoneVisible != .yes { return .sharedVisibility }
        if session.lastJoinReceipt?.claim != .committed { return .claim }
        if session.lastJoinReceipt?.lock != .active { return .lock }
        return .localAttach
    }

    private nonisolated static func joinFailureCategory(for error: Error) -> JoinFailureCategory {
        if error is CancellationError { return .cancelled }
        if let cloudError = error as? CKError {
            if isRetryableInvitationError(cloudError) { return .cloudKitRetryable }
            switch cloudError.code {
            case .zoneNotFound, .unknownItem: return .cloudKitVisibility
            case .permissionFailure: return .cloudKitPermission
            default: return .cloudKitOther
            }
        }
        switch error as? HouseholdError {
        case .accountMembershipConflict: return .accountConflict
        case .wrongAccount: return .wrongAccount
        case .readOnly: return .readOnly
        case .invitation, .invitationNotFound, .invitationExpired, .invitationRevoked,
             .invitationConsumed, .invitationUnavailable, .familyStillSyncing:
            return .invitationRefused
        default: return .other
        }
    }

    func pendingInvitationCleanupDelay() async throws -> TimeInterval? {
        try await withExclusiveCloudMutation {
        guard let pending = session.pendingInvitationAcceptance else { return nil }
        if pending.phase == .cleanupRequired {
            return Self.pendingInvitationCleanupRetryDelay
        }
        guard pending.phase == .awaitingRedemption else { return nil }
        guard let expiration = pending.expiresAt else {
            return Self.pendingInvitationCleanupRetryDelay
        }
        guard let transport else { throw HouseholdError.cloudUnavailable }
        do {
            let validationTime = try await transport.invitationValidationTime(
                in: pending.location, clientTime: clock()
            )
            return min(max(0, expiration.timeIntervalSince(validationTime)), InvitationCode.lifetime)
        } catch let error as CKError where Self.isRetryableInvitationError(error) {
            return Self.pendingInvitationCleanupRetryDelay
        }
        }
    }

    func retryScheduledInvitationCleanup() async throws -> TimeInterval? {
        // Package delivery owns continuation while awaiting Apple's UI or an in-flight join.
        guard !isJoiningInvitation, !hasPendingInvitationPackage else {
            return Self.pendingInvitationCleanupRetryDelay
        }
        do {
            try await retryInvitationCleanup()
            return nil
        } catch let error as CKError where Self.isRetryableInvitationError(error) {
            return Self.pendingInvitationCleanupRetryDelay
        } catch HouseholdError.invitationNotFound
            where session.pendingInvitationAcceptance?.phase == .awaitingRedemption {
            return Self.pendingInvitationCleanupRetryDelay
        }
    }

    func retryInvitationCleanup() async throws {
        try await withExclusiveCloudMutation {
        let predecessor = invitationCleanupTail
        let cleanup = Task { @MainActor in
            await predecessor?.value
            try Task.checkCancellation()
            try await performInvitationCleanup()
        }
        invitationCleanupTail = Task { _ = try? await cleanup.value }
        try await withTaskCancellationHandler {
            try await cleanup.value
        } onCancel: {
            cleanup.cancel()
        }
        }
    }

    private func performInvitationCleanup() async throws {
        try Task.checkCancellation()
        guard var pending = session.pendingInvitationAcceptance else { return }
        guard let transport else { throw HouseholdError.cloudUnavailable }
        guard try await transport.participantID() == pending.cloudParticipantID else {
            throw HouseholdError.wrongAccount
        }
        try Task.checkCancellation()
        var shouldInspectRemote = true
        if pending.phase == .acceptingAccess {
            if try await promotePendingNativeAcceptanceIfCommitted(
                location: pending.location,
                participant: pending.cloudParticipantID
            ) {
                pending = try requirePendingInvitation(location: pending.location)
            } else {
                shouldInspectRemote = false
            }
        }
        if shouldInspectRemote, pending.accountLockAttemptID == nil {
            let attemptID = try await acquireAccountMembershipLock(
                householdID: pending.location.householdID
            ).attemptID
            try requirePendingInvitationSession(pending)
            pending.accountLockAttemptID = attemptID
            try persistPendingInvitation(pending)
        }
        let remote: [HouseholdFact]?
        if shouldInspectRemote {
            remote = try await accessibleFacts(at: pending.location)
        } else {
            remote = nil
        }
        try Task.checkCancellation()
        if let remote {
            try validate(remote, householdID: pending.location.householdID)
            let imported = HouseholdSnapshot(facts: remote)
            try validateCompleteFamily(imported, householdID: pending.location.householdID)
            let evidence = try await membershipEvidence(
                in: imported,
                location: pending.location,
                participant: pending.cloudParticipantID
            )
            if let membership = evidence.membership {
                if let invitationID = pending.invitationID,
                   membership.invitation.id != invitationID {
                    throw HouseholdError.accountMembershipConflict
                }
                let canWrite = try await transport.canWrite(to: pending.location)
                try requirePendingInvitationSession(pending)
                let lock = try await activateAccountMembershipLock(
                    location: pending.location, claimBinding: AccountMembershipBinding.invitation(membership),
                    attemptID: pending.accountLockAttemptID
                )
                try await attachAfterValidatingInvitationAccess(
                    remote: remote, location: pending.location, participant: pending.cloudParticipantID,
                    membership: membership, cloudCanWrite: canWrite,
                    accountLockAttemptID: lock.attemptID,
                    expectedSession: session
                )
                return
            }
            if pending.phase == .awaitingRedemption {
                if pending.invitationID == nil || pending.expiresAt == nil {
                    let invitation = try await matchedPendingInvitation(in: imported, location: pending.location)
                    try requirePendingInvitationSession(pending)
                    if let invitationID = pending.invitationID, invitation.id != invitationID {
                        throw HouseholdError.accountMembershipConflict
                    }
                    pending.invitationID = pending.invitationID ?? invitation.id
                    pending.expiresAt = pending.expiresAt ?? invitation.expiresAt
                    try persistPendingInvitation(pending)
                }
                let validationTime = try await transport.invitationValidationTime(
                    in: pending.location, clientTime: clock()
                )
                if let invitationID = pending.invitationID,
                   let invitation = imported.invitation(invitationID),
                   !imported.isInvitationRevoked(invitationID),
                   imported.invitationClaim(invitationID) == nil,
                   validationTime < (pending.expiresAt ?? invitation.expiresAt) {
                    try requirePendingInvitationSession(pending)
                    try await redeemInvitation(
                        codeDigest: invitation.codeDigest,
                        in: pending.location,
                        participant: pending.cloudParticipantID,
                        remote: remote,
                        expectedInvitationID: invitation.id
                    )
                    return
                }
            }
        }
        try Task.checkCancellation()
        try markPendingInvitationForCleanup(pending)
        if pending.accessExistedBeforeAttempt == false {
            try Task.checkCancellation()
            try await transport.leave(pending.location, expectedParticipantID: pending.cloudParticipantID)
        }
        if let attemptID = pending.accountLockAttemptID {
            try Task.checkCancellation()
            guard try await transport.releaseAccountMembershipLock(householdID: pending.location.householdID,
                                                                   attemptID: attemptID,
                                                                   expectedParticipantID: pending.cloudParticipantID,
                                                                   now: clock()) else {
                throw HouseholdError.accountMembershipConflict
            }
            recordJoinReceipt { $0.lock = .released }
        }
        try Task.checkCancellation()
        var updated = session
        updated.pendingInvitationAcceptance = nil
        updated.accountMembershipLockAttemptID = nil
        updated.accountMembershipClaimBinding = nil
        updated.ownerConnectionBootstrap = nil
        try repository.commit(facts: [], session: updated)
        session = updated
    }

    func reconcileAccountMembershipLock() async throws {
        try await withExclusiveCloudMutation {
        guard !hasUnavailableFamilyRecovery else { return }
        if session.householdID == nil, session.pendingInvitationAcceptance == nil {
            try await recoverExistingAccountMembership()
            return
        }
        if session.pendingInvitationAcceptance == nil,
           session.location == nil,
           session.accountMembershipLockAttemptID != nil,
           let householdID = session.householdID,
           let transport {
            let expectedSession = session
            let accountGeneration = transport.accountGeneration
            let participant = try await transport.participantID()
            guard transport.accountGeneration == accountGeneration else { throw HouseholdError.wrongAccount }
            let isAuthoritative = try await incompleteOwnerConnectionIsAuthoritative(
                expectedSession: expectedSession,
                householdID: householdID,
                participant: participant,
                expectedAccountGeneration: accountGeneration
            )
            if !isAuthoritative {
                try markFamilyAccessLost(expectedSession: expectedSession)
            }
            return
        }
        guard session.pendingInvitationAcceptance == nil,
              let location = session.location,
              let participant = session.cloudParticipantID,
              let transport else { return }
        let expectedSession = session
        let accountGeneration = transport.accountGeneration
        guard try await transport.participantID() == participant,
              transport.accountGeneration == accountGeneration else { throw HouseholdError.wrongAccount }
        do {
            let remote = try await transport.fetch(from: location)
            try validate(remote, householdID: location.householdID)
            let imported = HouseholdSnapshot(facts: remote)
            try await reconcileAccountMembershipLock(imported: imported, location: location,
                                                      participant: participant,
                                                      expectedAccountGeneration: accountGeneration)
        } catch {
            switch try await handleMissingFamilyAccess(
                error,
                location: location,
                participant: participant,
                expectedSession: expectedSession,
                expectedAccountGeneration: accountGeneration
            ) {
            case .familyDeleted, .accessLost:
                return
            case .notMissing:
                throw error
            }
        }
        }
    }

    /// Local absence is a bootstrap condition, never evidence that the account left its family.
    private func recoverExistingAccountMembership() async throws {
        guard let transport else {
            isCheckingAccountMembership = false
            return
        }
        isCheckingAccountMembership = true
        defer { isCheckingAccountMembership = false }
        let deviceID = session.deviceID
        let expectedSession = session
        canReleaseStaleOwnerMembership = false
        staleOwnerMembershipReleaseCandidate = nil
        recoveredOwnerDeletionCandidate = nil
        do {
            let accountGeneration = transport.accountGeneration
            let participant = try await transport.participantID()
            guard transport.accountGeneration == accountGeneration else { throw HouseholdError.wrongAccount }
            guard let lock = try await recoveryMembershipLock(participant: participant) else {
                requiresMembershipRecovery = false
                return
            }
            guard lock.state != .released else {
                let expectedSession = session
                if let completed = expectedSession.completedUnavailableFamilyRecovery,
                   completed.membershipReleased,
                   completed.matches(lock) {
                    requiresMembershipRecovery = false
                    syncMessage = "Ready to create or join a family"
                    return
                }
                if let binding = exactOwnerAuthorityBinding(for: lock, participant: participant),
                   try await transport.familyLifecycleState(
                    householdID: lock.householdID, ownerAuthorityBinding: binding,
                    expectedParticipantID: participant
                   ) == .deleting {
                    let candidate = StaleOwnerMembershipReleaseCandidate(
                        lock: lock, participantID: participant, accountGeneration: accountGeneration
                    )
                    try await validateRecoveredOwnerDeletion(candidate, expectedSession: expectedSession)
                    recoveredOwnerDeletionCandidate = candidate
                    requiresMembershipRecovery = true
                    syncMessage = "Finish deleting your previous family"
                    return
                }
                let hasExactOwnerClaim = lock.claimBinding == AccountMembershipBinding.owner(
                    householdID: lock.householdID
                )
                if try await establishUnavailableFamilyIfDeleted(
                    lock,
                    participant: participant,
                    expectedSession: expectedSession,
                    expectedAccountGeneration: accountGeneration
                ) {
                    requiresMembershipRecovery = false
                    return
                }
                if try await establishUnavailableFamilyIfMembershipRevokedFromAuthority(
                    lock,
                    participant: participant,
                    expectedSession: expectedSession,
                    expectedAccountGeneration: accountGeneration
                ) {
                    requiresMembershipRecovery = false
                    return
                }
                if hasExactOwnerClaim {
                    guard try await clearReleasedOwnerMembershipRouting(
                        lock: lock,
                        participant: participant,
                        expectedSession: expectedSession,
                        expectedAccountGeneration: accountGeneration
                    ) else { throw HouseholdError.accountMembershipConflict }
                    syncMessage = "Ready to create or join a family"
                }
                requiresMembershipRecovery = false
                return
            }
            requiresMembershipRecovery = true
            var location: CloudLocation?
            if lock.state == .provisional {
                guard lock.claimBinding == nil else {
                    throw HouseholdError.accountMembershipConflict
                }
                if try await transport.releaseAccountMembershipLock(
                    expectedLock: lock,
                    expectedParticipantID: participant,
                    reason: .expiredProvisional,
                    clientTime: clock(),
                    expectedAccountGeneration: accountGeneration
                ) {
                    guard try await transport.participantID() == participant,
                          transport.accountGeneration == accountGeneration,
                          session == expectedSession else { throw HouseholdError.wrongAccount }
                    requiresMembershipRecovery = false
                    syncMessage = "Ready to create or join a family"
                    return
                }
                location = try await transport.membershipLocation(householdID: lock.householdID)
                if location == nil {
                    try await validateRecovery(deviceID: deviceID, participant: participant, lock: lock)
                }
            } else {
                location = try await transport.membershipLocation(householdID: lock.householdID)
            }
            guard let location else {
                let hasExactOwnerClaim = lock.state == .active
                    && lock.claimBinding == AccountMembershipBinding.owner(householdID: lock.householdID)
                if hasExactOwnerClaim {
                    guard let ownerAuthorityBinding = exactOwnerAuthorityBinding(
                        for: lock,
                        participant: participant
                    ) else { throw HouseholdError.accountMembershipConflict }
                    let lifecycleState: FamilyLifecycleState?
                    do {
                        lifecycleState = try await transport.familyLifecycleState(
                            householdID: lock.householdID,
                            ownerAuthorityBinding: ownerAuthorityBinding,
                            expectedParticipantID: participant
                        )
                    } catch HouseholdError.accountMembershipConflict {
                        throw HouseholdError.accountMembershipConflict
                    } catch HouseholdError.wrongAccount {
                        throw HouseholdError.wrongAccount
                    } catch {
                        try await validateRecovery(
                            deviceID: deviceID,
                            participant: participant,
                            accountGeneration: accountGeneration,
                            lock: lock
                        )
                        staleOwnerMembershipReleaseCandidate = .init(
                            lock: lock,
                            participantID: participant,
                            accountGeneration: accountGeneration
                        )
                        canReleaseStaleOwnerMembership = true
                        throw error
                    }
                    if lifecycleState == .deleted {
                        if try await establishUnavailableFamilyIfDeleted(
                            lock,
                            participant: participant,
                            expectedSession: expectedSession,
                            expectedAccountGeneration: accountGeneration
                        ) {
                            requiresMembershipRecovery = false
                            return
                        }
                        throw HouseholdError.accountMembershipConflict
                    }
                    if lifecycleState == .deleting {
                        let candidate = StaleOwnerMembershipReleaseCandidate(
                            lock: lock, participantID: participant, accountGeneration: accountGeneration
                        )
                        try await validateRecoveredOwnerDeletion(candidate, expectedSession: expectedSession)
                        recoveredOwnerDeletionCandidate = candidate
                        syncMessage = "Finish deleting your previous family"
                        return
                    }
                    try await validateRecovery(
                        deviceID: deviceID,
                        participant: participant,
                        accountGeneration: accountGeneration,
                        lock: lock
                    )
                    staleOwnerMembershipReleaseCandidate = .init(
                        lock: lock,
                        participantID: participant,
                        accountGeneration: accountGeneration
                    )
                    canReleaseStaleOwnerMembership = true
                    throw HouseholdError.ownerMembershipUnavailable
                }
                if try await establishUnavailableFamilyIfDeleted(
                    lock,
                    participant: participant,
                    expectedSession: expectedSession,
                    expectedAccountGeneration: accountGeneration
                ) {
                    requiresMembershipRecovery = false
                    return
                }
                if try await establishUnavailableFamilyIfMembershipRevokedFromAuthority(
                    lock,
                    participant: participant,
                    expectedSession: expectedSession,
                    expectedAccountGeneration: accountGeneration
                ) {
                    requiresMembershipRecovery = false
                    return
                }
                throw HouseholdError.invitationUnavailable
            }
            if try await establishUnavailableFamilyIfMembershipRevokedFromAuthority(
                lock,
                participant: participant,
                expectedSession: expectedSession,
                expectedAccountGeneration: accountGeneration
            ) {
                requiresMembershipRecovery = false
                return
            }
            if location.isOwner {
                let lifecycleState = try await transport.ensureFamilyLifecycleAuthority(
                    householdID: location.householdID,
                    expectedParticipantID: participant
                )
                guard lifecycleState == .active else { throw HouseholdError.accountMembershipConflict }
            }
            let remote = try await transport.fetch(from: location)
            try validate(remote, householdID: lock.householdID)
            let imported = HouseholdSnapshot(facts: remote)
            guard imported.household?.id == lock.householdID else { throw HouseholdError.familyStillSyncing }
            if !location.isOwner { try validateCompleteFamily(imported, householdID: lock.householdID) }
            if try await establishUnavailableFamilyIfMembershipRevokedFromJournal(
                lock,
                in: imported,
                participant: participant,
                expectedSession: expectedSession,
                expectedAccountGeneration: accountGeneration
            ) {
                requiresMembershipRecovery = false
                return
            }
            let evidence = try await membershipEvidence(
                in: imported,
                location: location,
                participant: participant
            )
            let membership = evidence.membership
            let binding = evidence.binding
            if lock.state == .active {
                guard let binding, binding == lock.claimBinding else { throw HouseholdError.accountMembershipConflict }
            } else {
                guard lock.claimBinding == nil else { throw HouseholdError.accountMembershipConflict }
            }
            let canWrite = try await transport.canWrite(to: location)
            try await validateRecovery(deviceID: deviceID, participant: participant, lock: lock)
            if let membership {
                guard !location.isOwner else { throw HouseholdError.accountMembershipConflict }
                let validationTime = try await transport.accountMembershipValidationTime(clientTime: clock())
                guard let household = imported.household,
                      imported.isActive(membership.member, on: CivilDay(validationTime, calendar: household.calendar)) else {
                    throw HouseholdError.invitationUnavailable
                }
                try await validateRecovery(deviceID: deviceID, participant: participant, lock: lock)
                let active = try await transport.activateAccountMembershipLock(
                    householdID: lock.householdID, attemptID: lock.attemptID,
                    claimBinding: AccountMembershipBinding.invitation(membership),
                    ownerAuthorityBinding: ownerAuthorityBinding(for: location, participant: participant),
                    now: clock()
                )
                guard try await transport.participantID() == participant,
                      session.deviceID == deviceID, session.householdID == nil else { throw HouseholdError.wrongAccount }
                try await attachAfterValidatingInvitationAccess(
                    remote: remote, location: location, participant: participant,
                    membership: membership, cloudCanWrite: canWrite,
                    accountLockAttemptID: active.attemptID,
                    expectedSession: session
                )
            } else if location.isOwner || binding != nil {
                let member: FamilyMember
                if location.isOwner {
                    guard let owner = ownerRecoveryMember(in: imported) else { throw HouseholdError.accountMembershipConflict }
                    member = owner
                } else {
                    // A legacy account grant may lack the lost installation's selected identity.
                    // Recover only a single exact profile; multiple choices cannot confer authority.
                    let validationTime = try await transport.accountMembershipValidationTime(clientTime: clock())
                    guard let exact = legacyRecoveryMember(in: imported, participant: participant, now: validationTime) else {
                        throw HouseholdError.accountMembershipConflict
                    }
                    try await validateRecovery(deviceID: deviceID, participant: participant, lock: lock)
                    member = exact
                }
                guard let binding else { throw HouseholdError.accountMembershipConflict }
                let active = try await transport.activateAccountMembershipLock(
                    householdID: lock.householdID, attemptID: lock.attemptID, claimBinding: binding,
                    ownerAuthorityBinding: ownerAuthorityBinding(for: location, participant: participant),
                    now: clock()
                )
                guard try await transport.participantID() == participant,
                      session.deviceID == deviceID, session.householdID == nil else { throw HouseholdError.wrongAccount }
                var updated = session
                updated.householdID = lock.householdID
                updated.location = location
                updated.cloudParticipantID = participant
                updated.selectedMemberID = member.id
                updated.cloudCanWrite = canWrite
                updated.legacyProfileIDs = [member.id]
                updated.accountMembershipLockAttemptID = active.attemptID
                updated.accountMembershipClaimBinding = binding
                try repository.commit(facts: remote, session: updated, uploaded: true)
                session = updated
                cloudIsReadOnly = !canWrite
                try reload()
            } else {
                // Apple acceptance supplies transport access only. Retain the original provisional
                // attempt and require the exact unclaimed invitation before granting any profile.
                guard lock.state == .provisional else { throw HouseholdError.accountMembershipConflict }
                let invitation = try await matchedPendingInvitation(in: imported, location: location)
                let validationTime = try await transport.invitationValidationTime(in: location, clientTime: clock())
                guard imported.invitationStatus(invitation, now: validationTime) == .available,
                      validationTime < lock.expiresAt else { throw HouseholdError.invitationUnavailable }
                try await validateRecovery(deviceID: deviceID, participant: participant, lock: lock)
                try beginPendingInvitationAcceptance(location: location, participant: participant,
                                                     accessExistedBeforeAttempt: true, attemptID: lock.attemptID)
                try confirmPendingInvitationAcceptance(location: location, participant: participant)
                var pending = try requirePendingInvitation(location: location)
                pending.invitationID = invitation.id
                pending.expiresAt = invitation.expiresAt
                try persistPendingInvitation(pending)
                try await importFamily(location, participant: participant, accountLockAttemptID: lock.attemptID)
            }
            requiresMembershipRecovery = false
            syncMessage = "Family reconnected"
        } catch {
            requiresMembershipRecovery = true
            throw error
        }
    }

    func releaseStaleOwnerMembership() async throws {
        try await withExclusiveCloudMutation {
        guard canReleaseStaleOwnerMembership, requiresMembershipRecovery,
              session.householdID == nil, session.pendingInvitationAcceptance == nil,
              let candidate = staleOwnerMembershipReleaseCandidate,
              let transport else { throw HouseholdError.accountMembershipConflict }
        canReleaseStaleOwnerMembership = false
        staleOwnerMembershipReleaseCandidate = nil
        let expectedSession = session
        let participant = try await transport.participantID()
        guard participant == candidate.participantID,
              transport.accountGeneration == candidate.accountGeneration else { throw HouseholdError.wrongAccount }
        guard let lock = try await transport.accountMembershipLock(),
              lock == candidate.lock,
              exactOwnerAuthorityBinding(for: lock, participant: participant) != nil,
              try await transport.membershipLocation(householdID: lock.householdID) == nil else {
            throw HouseholdError.accountMembershipConflict
        }
        try await validateRecovery(
            deviceID: expectedSession.deviceID,
            participant: participant,
            accountGeneration: candidate.accountGeneration,
            lock: lock
        )
        let lifecycle = try await transport.familyLifecycleState(
            householdID: lock.householdID,
            ownerAuthorityBinding: AccountMembershipBinding.ownerAuthority(participantID: participant),
            expectedParticipantID: participant
        )
        guard lifecycle != .deleting else { throw HouseholdError.pendingChanges }
        try await validateRecovery(deviceID: expectedSession.deviceID, participant: participant,
                                   accountGeneration: candidate.accountGeneration, lock: lock)
        guard session == expectedSession else { throw HouseholdError.accountMembershipConflict }
        guard transport.accountGeneration == candidate.accountGeneration else { throw HouseholdError.wrongAccount }
        guard try await transport.releaseAccountMembershipLock(
            expectedLock: lock,
            expectedParticipantID: participant,
            reason: .ownerSelfRelease,
            clientTime: clock(),
            expectedAccountGeneration: candidate.accountGeneration
        ) else { throw HouseholdError.accountMembershipConflict }
        guard try await transport.participantID() == participant,
              transport.accountGeneration == candidate.accountGeneration,
              session == expectedSession else { throw HouseholdError.wrongAccount }
        try persistSessionByClearingMembershipRouting(expectedSession)
        requiresMembershipRecovery = false
        errorMessage = nil
        syncMessage = "Ready to create or join a family"
        }
    }

    /// Do not let the general account reset discard the only surviving owner deletion identity.
    private func requireNoUnfinishedOwnerDeletionBeforeAccountReset() async throws {
        guard !hasPendingAccountDataReset, session.householdID == nil, let transport else { return }
        guard recoveredOwnerDeletionCandidate == nil else { throw HouseholdError.pendingChanges }
        let expectedSession = session
        let generation = transport.accountGeneration
        let participant = try await transport.participantID()
        try await transport.requireAccountForReset(participant, generation: generation)
        let lock = try await transport.accountMembershipLock()
        try await transport.requireAccountForReset(participant, generation: generation)
        if let lock, let binding = exactOwnerAuthorityBinding(for: lock, participant: participant) {
            let state = try await transport.familyLifecycleState(
                householdID: lock.householdID, ownerAuthorityBinding: binding,
                expectedParticipantID: participant
            )
            try await transport.requireAccountForReset(participant, generation: generation)
            guard state != .deleting else { throw HouseholdError.pendingChanges }
            let currentLock = try await transport.accountMembershipLock()
            try await transport.requireAccountForReset(participant, generation: generation)
            guard currentLock == lock else { throw HouseholdError.accountMembershipConflict }
        }
        guard session == expectedSession else { throw HouseholdError.accountMembershipConflict }
    }

    private func validateRecoveredOwnerDeletion(
        _ candidate: StaleOwnerMembershipReleaseCandidate,
        expectedSession: DeviceSession
    ) async throws {
        guard let transport, session == expectedSession, session.householdID == nil,
              session.pendingInvitationAcceptance == nil else { throw HouseholdError.accountMembershipConflict }
        try await transport.requireRecoveredOwnerDeletion(
            expectedLock: candidate.lock,
            expectedParticipantID: candidate.participantID,
            expectedAccountGeneration: candidate.accountGeneration
        )
        guard session == expectedSession else { throw HouseholdError.accountMembershipConflict }
    }

    func finishRecoveredFamilyDeletion() async throws {
        try await withExclusiveCloudMutation {
            guard canFinishRecoveredFamilyDeletion, var candidate = recoveredOwnerDeletionCandidate,
                  let transport else { throw HouseholdError.accountMembershipConflict }
            let expectedSession = session
            let receipt = UnavailableFamilyRecovery(
                householdID: candidate.lock.householdID, membershipAttemptID: candidate.lock.attemptID,
                claimBinding: candidate.lock.claimBinding, ownerAuthorityBinding: candidate.lock.ownerAuthorityBinding,
                reason: .deleted, membershipReleased: true
            )
            try await transport.requireAccountForReset(candidate.participantID,
                                                      generation: candidate.accountGeneration)
            let currentLock = try await transport.accountMembershipLock()
            try await transport.requireAccountForReset(candidate.participantID,
                                                      generation: candidate.accountGeneration)
            guard let currentLock,
                  currentLock == candidate.lock || (candidate.lock.state == .active
                    && currentLock.state == .released && receipt.matches(currentLock)) else {
                throw HouseholdError.accountMembershipConflict
            }
            candidate = StaleOwnerMembershipReleaseCandidate(
                lock: currentLock, participantID: candidate.participantID,
                accountGeneration: candidate.accountGeneration
            )
            try await validateRecoveredOwnerDeletion(candidate, expectedSession: expectedSession)
            recoveredOwnerDeletionCandidate = candidate
            try await transport.finalizeRecoveredFamilyDeletion(
                expectedLock: candidate.lock,
                expectedParticipantID: candidate.participantID,
                expectedAccountGeneration: candidate.accountGeneration
            )
            try await validateRecoveredOwnerDeletion(candidate, expectedSession: expectedSession)
            if candidate.lock.state == .active {
                guard try await transport.releaseAccountMembershipLock(
                    expectedLock: candidate.lock,
                    expectedParticipantID: candidate.participantID,
                    reason: .confirmedFamilyDeletion,
                    clientTime: clock(),
                    expectedAccountGeneration: candidate.accountGeneration
                ) else { throw HouseholdError.accountMembershipConflict }
            }
            try await transport.requireAccountForReset(candidate.participantID,
                                                      generation: candidate.accountGeneration)
            let releasedLock = try await transport.accountMembershipLock()
            try await transport.requireAccountForReset(candidate.participantID,
                                                      generation: candidate.accountGeneration)
            guard let releasedLock, releasedLock.state == .released, receipt.matches(releasedLock),
                  session == expectedSession else { throw HouseholdError.accountMembershipConflict }
            let releasedCandidate = StaleOwnerMembershipReleaseCandidate(
                lock: releasedLock, participantID: candidate.participantID,
                accountGeneration: candidate.accountGeneration
            )
            recoveredOwnerDeletionCandidate = releasedCandidate
            try await validateRecoveredOwnerDeletion(releasedCandidate, expectedSession: expectedSession)
            try purgeAllLocalFamilyData(expectedHouseholdID: candidate.lock.householdID,
                                        retainingUnavailableFamilyReset: receipt)
        }
    }

    private func clearReleasedOwnerMembershipRouting(
        lock: AccountMembershipLock,
        participant: String,
        expectedSession: DeviceSession,
        expectedAccountGeneration: UInt64
    ) async throws -> Bool {
        guard let transport,
              transport.accountGeneration == expectedAccountGeneration,
              lock.state == .released,
              lock.claimBinding == AccountMembershipBinding.owner(householdID: lock.householdID),
              exactOwnerAuthorityBinding(for: lock, participant: participant) != nil,
              expectedSession.cloudParticipantID == nil || expectedSession.cloudParticipantID == participant,
              expectedSession.accountMembershipLockAttemptID == nil
                || expectedSession.accountMembershipLockAttemptID == lock.attemptID,
              expectedSession.accountMembershipClaimBinding == nil
                || expectedSession.accountMembershipClaimBinding == lock.claimBinding,
              expectedSession.location == nil || expectedSession.location?.householdID == lock.householdID else {
            return false
        }
        guard try await transport.membershipLocation(householdID: lock.householdID) == nil,
              transport.accountGeneration == expectedAccountGeneration else { return false }
        guard try await transport.accountMembershipLock() == lock,
              transport.accountGeneration == expectedAccountGeneration else { return false }
        guard try await transport.participantID() == participant,
              transport.accountGeneration == expectedAccountGeneration,
              session == expectedSession else { return false }
        try persistSessionByClearingMembershipRouting(expectedSession)
        return true
    }

    private func persistSessionByClearingMembershipRouting(_ expectedSession: DeviceSession) throws {
        var releasedSession = expectedSession
        releasedSession.cloudParticipantID = nil
        releasedSession.location = nil
        releasedSession.cloudCanWrite = nil
        releasedSession.accountMembershipLockAttemptID = nil
        releasedSession.accountMembershipClaimBinding = nil
        releasedSession.ownerConnectionBootstrap = nil
        guard releasedSession != expectedSession else { return }
        try repository.commit(facts: [], session: releasedSession)
        session = releasedSession
    }

    private func legacyRecoveryMember(in imported: HouseholdSnapshot, participant: String, now: Date) -> FamilyMember? {
        let ids = Set(imported.grants.filter { $0.cloudParticipantID == participant }.flatMap(\.memberIDs))
        guard ids.count == 1, let id = ids.first, let member = imported.member(id),
              let household = imported.household,
              imported.isActive(member, on: CivilDay(now, calendar: household.calendar)) else { return nil }
        return member
    }

    private func recoveryMembershipLock(participant: String) async throws -> AccountMembershipLock? {
        guard let transport else { throw HouseholdError.cloudUnavailable }
        if let existing = try await transport.accountMembershipLock() { return existing }
        // Older installations may have journal authority without a private account lock.
        // Inspect all accessible candidates before reserving anything or choosing a profile.
        var candidates: [(CloudLocation, String)] = []
        for family in try await transport.discoverFamilies() {
            let remote = try await transport.fetch(from: family.location)
            try validate(remote, householdID: family.location.householdID)
            let imported = HouseholdSnapshot(facts: remote)
            if !family.location.isOwner,
               imported.invitationClaims.contains(where: { $0.cloudParticipantID == participant }),
               try imported.committedAccountMembership(participantID: participant) == nil {
                continue
            }
            let evidence = try await membershipEvidence(
                in: imported,
                location: family.location,
                participant: participant
            )
            guard let binding = evidence.binding else { continue }
            if family.location.isOwner {
                guard ownerRecoveryMember(in: imported) != nil else { throw HouseholdError.accountMembershipConflict }
            } else if evidence.membership == nil {
                let validationTime = try await transport.accountMembershipValidationTime(clientTime: clock())
                guard legacyRecoveryMember(in: imported, participant: participant, now: validationTime) != nil else {
                    throw HouseholdError.accountMembershipConflict
                }
            }
            candidates.append((family.location, binding))
        }
        guard candidates.count <= 1 else { throw HouseholdError.accountMembershipConflict }
        guard let candidate = candidates.first else { return nil }
        requiresMembershipRecovery = true
        guard try await transport.participantID() == participant else { throw HouseholdError.wrongAccount }
        let attemptID = UUID()
        let lock = try await transport.acquireAccountMembershipLock(
            householdID: candidate.0.householdID, attemptID: attemptID,
            leaseDuration: InvitationCode.lifetime, clientTime: clock()
        )
        guard lock.householdID == candidate.0.householdID,
              (lock.state == .provisional && lock.attemptID == attemptID)
                || (lock.state == .active && lock.claimBinding == candidate.1) else {
            throw HouseholdError.accountMembershipConflict
        }
        return lock
    }

    private func validateRecovery(
        deviceID: UUID,
        participant: String,
        accountGeneration: UInt64? = nil,
        lock: AccountMembershipLock
    ) async throws {
        guard let transport, session.deviceID == deviceID, session.householdID == nil,
              session.pendingInvitationAcceptance == nil,
              try await transport.participantID() == participant,
              accountGeneration == nil || transport.accountGeneration == accountGeneration else {
            throw HouseholdError.wrongAccount
        }
        guard try await transport.accountMembershipLock() == lock else { throw HouseholdError.accountMembershipConflict }
        guard accountGeneration == nil || transport.accountGeneration == accountGeneration else {
            throw HouseholdError.wrongAccount
        }
    }

    private func reconcileAccountMembershipLock(imported: HouseholdSnapshot, location: CloudLocation,
                                                participant: String,
                                                expectedAccountGeneration: UInt64) async throws {
        guard let transport else { throw HouseholdError.cloudUnavailable }
        let diagnostics = transport.familyTransitionDiagnostics
        diagnostics.record(stage: .ownerMembershipValidation, outcome: .started,
                           householdID: location.householdID)
        var shouldMarkMembershipReadOnlyOnConflict = false
        do {
            diagnostics.recordAccountIdentity(
                participantID: participant,
                stable: transport.accountGeneration == expectedAccountGeneration
            )
            diagnostics.recordExpectedOwnerMembership(
                householdID: location.householdID,
                memberID: selectedMember?.id,
                role: selectedMember?.role,
                locationIsOwner: location.isOwner,
                participantID: participant
            )
            guard transport.accountGeneration == expectedAccountGeneration,
                  try await transport.participantID() == participant,
                  transport.accountGeneration == expectedAccountGeneration else { throw HouseholdError.wrongAccount }
            if location.isOwner {
                let lifecycleState = try await transport.ensureFamilyLifecycleAuthority(
                    householdID: location.householdID,
                    expectedParticipantID: participant
                )
                diagnostics.record(stage: .lifecycleAuthorityValidation, outcome: .started,
                                   householdID: location.householdID)
                guard lifecycleState == .active else {
                    diagnostics.record(stage: .lifecycleAuthorityValidation, outcome: .failed,
                                       householdID: location.householdID,
                                       error: HouseholdError.accountMembershipConflict)
                    throw HouseholdError.accountMembershipConflict
                }
                diagnostics.record(stage: .lifecycleAuthorityValidation, outcome: .succeeded,
                                   householdID: location.householdID)
            }
            shouldMarkMembershipReadOnlyOnConflict = true
            guard transport.accountGeneration == expectedAccountGeneration else { throw HouseholdError.wrongAccount }
            diagnostics.record(stage: .membershipLockRead, outcome: .started,
                               householdID: location.householdID)
            let currentLock: AccountMembershipLock?
            do {
                currentLock = try await transport.accountMembershipLock()
                diagnostics.record(stage: .membershipLockRead,
                                   outcome: currentLock == nil ? .absent : .succeeded,
                                   lock: currentLock,
                                   householdID: location.householdID)
            } catch {
                diagnostics.record(stage: .membershipLockRead, outcome: .failed,
                                   householdID: location.householdID, error: error)
                throw error
            }
            guard transport.accountGeneration == expectedAccountGeneration else { throw HouseholdError.wrongAccount }
            let expectedOwnerBinding = AccountMembershipBinding.owner(householdID: location.householdID)
            let expectedOwnerAuthorityBinding = AccountMembershipBinding.ownerAuthority(participantID: participant)
            diagnostics.recordMembershipLock(
                currentLock,
                expectedOwnerBinding: expectedOwnerBinding,
                expectedOwnerAuthorityBinding: expectedOwnerAuthorityBinding,
                localAttemptID: session.accountMembershipLockAttemptID
            )
            if let currentLock,
               try await establishUnavailableFamilyIfMembershipRevokedFromAuthority(
                    currentLock,
                    participant: participant,
                    expectedSession: session,
                    expectedAccountGeneration: expectedAccountGeneration
               ) {
                diagnostics.record(stage: .ownerMembershipValidation, outcome: .succeeded,
                                   householdID: location.householdID)
                return
            }
            if let currentLock,
               try await establishUnavailableFamilyIfMembershipRevokedFromJournal(
                    currentLock,
                    in: imported,
                    participant: participant,
                    expectedSession: session,
                    expectedAccountGeneration: expectedAccountGeneration
               ) {
                diagnostics.record(stage: .ownerMembershipValidation, outcome: .succeeded,
                                   householdID: location.householdID)
                return
            }
            guard let binding = try await membershipEvidence(
                in: imported,
                location: location,
                participant: participant
            ).binding else {
                diagnostics.recordOwnerBranch(.noDerivedMembershipBindingValidateRetainedAttempt,
                                              result: "selected")
                try validateRetainedMembershipAttempt(currentLock, location: location)
                diagnostics.record(stage: .ownerMembershipValidation, outcome: .succeeded,
                                   householdID: location.householdID)
                return
            }
            let comparison = ownerMembershipComparison(
                lock: currentLock,
                binding: binding,
                imported: imported,
                location: location,
                participant: participant
            )
            diagnostics.recordOwnerComparison(comparison)
            if let localBinding = session.accountMembershipClaimBinding, localBinding != binding {
                diagnostics.recordOwnerBranch(.localClaimBindingConflict, result: "failed")
                throw HouseholdError.accountMembershipConflict
            }
            if let currentLock {
                if comparison.permitsActiveOwnerReuse {
                    diagnostics.recordOwnerBranch(.reuseExactActiveOwnerMembership, result: "selected")
                    let active = try await transport.activateAccountMembershipLock(
                        householdID: location.householdID,
                        attemptID: currentLock.attemptID,
                        claimBinding: binding,
                        ownerAuthorityBinding: ownerAuthorityBinding(for: location, participant: participant),
                        now: clock()
                    )
                    guard transport.accountGeneration == expectedAccountGeneration,
                          try await transport.participantID() == participant,
                          transport.accountGeneration == expectedAccountGeneration,
                          session.householdID == location.householdID,
                          session.location == location,
                          session.cloudParticipantID == participant else {
                        throw HouseholdError.wrongAccount
                    }
                    guard active == currentLock else { throw HouseholdError.accountMembershipConflict }
                    if session.accountMembershipLockAttemptID != active.attemptID
                        || session.accountMembershipClaimBinding != binding {
                        var updated = session
                        updated.accountMembershipLockAttemptID = active.attemptID
                        updated.accountMembershipClaimBinding = binding
                        try repository.commit(facts: [], session: updated)
                        session = updated
                    }
                    diagnostics.record(stage: .ownerMembershipValidation, outcome: .succeeded,
                                       householdID: location.householdID)
                    return
                }
                diagnostics.recordOwnerBranch(.validateRetainedAttemptThenAcquire, result: "selected")
                try validateRetainedMembershipAttempt(currentLock, location: location)
            } else {
                diagnostics.recordOwnerBranch(.acquireMissingMembershipLock, result: "selected")
            }
            let lock = try await acquireAccountMembershipLock(
                householdID: location.householdID,
                attemptID: session.accountMembershipLockAttemptID,
                matching: binding
            )
            diagnostics.recordOwnerBranch(.activateMembershipLock, result: "selected")
            let active = try await transport.activateAccountMembershipLock(
                householdID: location.householdID,
                attemptID: lock.attemptID,
                claimBinding: binding,
                ownerAuthorityBinding: ownerAuthorityBinding(for: location, participant: participant),
                now: clock()
            )
            if session.accountMembershipLockAttemptID != active.attemptID
                || session.accountMembershipClaimBinding != binding {
                var updated = session
                updated.accountMembershipLockAttemptID = active.attemptID
                updated.accountMembershipClaimBinding = binding
                try repository.commit(facts: [], session: updated)
                session = updated
            }
            diagnostics.record(stage: .ownerMembershipValidation, outcome: .succeeded,
                               householdID: location.householdID)
        } catch HouseholdError.accountMembershipConflict {
            diagnostics.record(stage: .ownerMembershipValidation, outcome: .failed,
                               householdID: location.householdID,
                               error: HouseholdError.accountMembershipConflict)
            if shouldMarkMembershipReadOnlyOnConflict {
                var updated = session
                updated.cloudCanWrite = false
                try repository.commit(facts: [], session: updated)
                session = updated
                cloudIsReadOnly = true
            }
            throw HouseholdError.accountMembershipConflict
        } catch {
            diagnostics.record(stage: .ownerMembershipValidation, outcome: .failed,
                               householdID: location.householdID, error: error)
            throw error
        }
    }

    private func validateRetainedMembershipAttempt(
        _ lock: AccountMembershipLock?,
        location: CloudLocation
    ) throws {
        guard let lock else { return }
        guard let localAttemptID = session.accountMembershipLockAttemptID else {
            throw HouseholdError.accountMembershipConflict
        }
        guard lock.householdID == location.householdID,
              lock.attemptID == localAttemptID,
              lock.state != .released else {
            throw HouseholdError.accountMembershipConflict
        }
    }

    private func ownerMembershipComparison(
        lock: AccountMembershipLock?,
        binding: String,
        imported: HouseholdSnapshot,
        location: CloudLocation,
        participant: String
    ) -> InvitationOwnerMembershipComparison {
        let parent = selectedMember
        let localBinding = session.accountMembershipClaimBinding
        return InvitationOwnerMembershipComparison(
            locationIsOwner: location.isOwner,
            sessionHouseholdMatchesLocation: session.householdID == location.householdID,
            sessionLocationMatches: session.location == location,
            sessionParticipantMatchesCurrentAccount: session.cloudParticipantID == participant,
            selectedMemberPresent: parent != nil,
            selectedMemberRoleIsParent: parent?.role == .parent,
            selectedMemberExistsAsParentInFetchedJournal: parent.map {
                imported.member($0.id)?.role == .parent
            } ?? false,
            derivedBindingMatchesExpectedOwner: binding == AccountMembershipBinding.owner(
                householdID: location.householdID
            ),
            lockHouseholdMatchesLocation: lock?.householdID == location.householdID,
            lockStateIsActive: lock?.state == .active,
            lockClaimBindingPresent: lock?.claimBinding != nil,
            lockClaimBindingMatchesDerivedBinding: lock?.claimBinding == binding,
            lockOwnerAuthorityBindingPresent: lock?.ownerAuthorityBinding != nil,
            lockOwnerAuthorityBindingMatchesCurrentAccount: lock?.ownerAuthorityBinding
                == AccountMembershipBinding.ownerAuthority(participantID: participant),
            localClaimBindingPresent: localBinding != nil,
            localClaimBindingMatchesDerivedBinding: localBinding.map { $0 == binding }
        )
    }

    private func accessibleFacts(at location: CloudLocation) async throws -> [HouseholdFact]? {
        guard let transport else { throw HouseholdError.cloudUnavailable }
        do { return try await transport.fetch(from: location) }
        catch let error as CKError where error.code == .unknownItem || error.code == .zoneNotFound
            || error.code == .permissionFailure {
            return nil
        }
    }

    private func resumeAccountMembership(participant: String, requestedLocation: CloudLocation?,
                                         invitationCodeDigest: String?) async throws -> Bool {
        guard let transport else { throw HouseholdError.cloudUnavailable }
        var located: [(CloudLocation, [HouseholdFact], AccountFamilyMembership)] = []
        for family in try await transport.discoverFamilies() {
            if let requestedLocation, family.location != requestedLocation { continue }
            let remote = try await transport.fetch(from: family.location)
            try validate(remote, householdID: family.location.householdID)
            let imported = HouseholdSnapshot(facts: remote)
            try validateCompleteFamily(imported, householdID: family.location.householdID)
            let evidence = try await membershipEvidence(
                in: imported,
                location: family.location,
                participant: participant
            )
            if let membership = evidence.membership {
                located.append((family.location, remote, membership))
            }
        }
        guard located.count <= 1 else { throw HouseholdError.accountMembershipConflict }
        guard let existing = located.first else { return false }
        let codeMatches = invitationCodeDigest.map { $0 == existing.2.claim.codeDigest } ?? true
        guard requestedLocation == nil || requestedLocation == existing.0, codeMatches else {
            throw HouseholdError.accountMembershipConflict
        }
        let canWrite = try await transport.canWrite(to: existing.0)
        guard canWrite else { throw HouseholdError.readOnly }
        let lock = try await activateAccountMembershipLock(
            location: existing.0, claimBinding: AccountMembershipBinding.invitation(existing.2)
        )
        try await attachAfterValidatingInvitationAccess(
            remote: existing.1, location: existing.0, participant: participant,
            membership: existing.2, cloudCanWrite: canWrite,
            accountLockAttemptID: lock.attemptID,
            expectedSession: session
        )
        return true
    }

    private func pruneUnavailableInvitationAccess() async throws {
        guard let transport, let location = session.location, location.isOwner else { return }
        let validationTime = try await transport.invitationValidationTime(in: location, clientTime: clock())
        for invitation in snapshot.invitations where snapshot.invitationClaim(invitation.id) == nil
            && (snapshot.isInvitationRevoked(invitation.id) || validationTime >= invitation.expiresAt) {
            try await transport.revokeInvitationAccess(participantID: invitation.cloudShareParticipantID,
                                                       from: location)
        }
    }

    private func validateCompleteFamily(_ imported: HouseholdSnapshot, householdID: UUID) throws {
        guard imported.household?.id == householdID else { throw HouseholdError.invitation }
        guard imported.household?.isSetupComplete == true,
              imported.members.contains(where: { $0.role == .parent }),
              imported.members.contains(where: { $0.role == .child }),
              imported.revisions.allSatisfy({ revision in revision.memberIDs.allSatisfy { imported.member($0) != nil } }),
              imported.completions.allSatisfy({ contribution in
                  imported.member(contribution.memberID) != nil && imported.revisions.contains { $0.id == contribution.revisionID }
              }) else { throw HouseholdError.familyStillSyncing }
    }

    func synchronize() async throws {
        if let token = Self.cloudMutationToken, token == activeCloudMutationToken {
            try await synchronizeExclusively()
            return
        }
        try await Self.$cloudMutationToken.withValue(nil) {
            try Task.checkCancellation()
            if activeSync != nil {
                // A request arriving during a fetch needs one subsequent pass.
                if isSyncing { syncAgain = true }
            } else {
                // The store owns accepted work, including the wait for a lifecycle
                // mutation. A disappearing refreshable view owns only its caller.
                let task = Task {
                    do {
                        repeat {
                            syncAgain = false
                            do {
                                while activeCloudMutationToken != nil {
                                    try await waitForActiveCloudMutation()
                                }
                                try await synchronizeRoutineChanges()
                            } catch {
                                // An already queued request can recover an interrupted pass.
                                // Otherwise return the real failure with the journal intact.
                                if !syncAgain || !(error is CancellationError) || syncFeedback.deferredError != nil {
                                    syncAgain = false
                                    throw error
                                }
                            }
                        } while syncAgain
                        finishSynchronization(.success(()))
                    } catch {
                        finishSynchronization(.failure(error))
                        throw error
                    }
                }
                activeSync = task
            }
            try await waitForSynchronization()
            try Task.checkCancellation()
        }
    }

    private func waitForSynchronization() async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    syncWaiters[id] = continuation
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.syncWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
            }
        }
    }

    private func finishSynchronization(_ result: Result<Void, Error>) {
        activeSync = nil
        if case .success = result { syncFeedback.reset() }
        let waiters = Array(syncWaiters.values)
        syncWaiters.removeAll()
        for waiter in waiters { waiter.resume(with: result) }
    }

    func refresh() async {
        let isRecovery = familyAccessLost || requiresAppUpdate || hasUnavailableFamilyRecovery
        do { try await synchronize() }
        catch {
            // Reconnect and update recovery retain their existing error presentation.
            if isRecovery { presentSynchronizationError(error) }
        }
    }

    private func presentSynchronizationError(_ error: Error) {
        guard !Task.isCancelled else { return }
        if error is CancellationError {
            errorMessage = "Update interrupted. Your changes are kept. Pull to refresh to try again."
        } else {
            errorMessage = error.localizedDescription
        }
    }

    private func synchronizeRoutineChanges() async throws {
        guard let location = session.location, !familyAccessLost, !hasUnavailableFamilyRecovery,
              !requiresAppUpdate, session.pendingFamilyDeletion != true else {
            try await synchronizeExclusively()
            return
        }
        invalidateStaleSync()
        let generation = syncAccountGeneration
        syncFeedback.begin(for: location)
        if let error = syncFeedback.deferredError { throw error }
        syncTask?.cancel()
        syncTask = nil
        do {
            try await synchronizeExclusively(routine: true)
        } catch {
            invalidateStaleSync()
            if generation != syncAccountGeneration {
                if syncAgain { return }
                throw error
            }
            guard session.location == location, !hasUnavailableFamilyRecovery,
                  !familyAccessLost, !hasPendingAccountDataReset else {
                syncFeedback.reset()
                throw error
            }
            syncFeedback.failed(error)
            if let retryAt = syncFeedback.retryAt { enqueueSync(at: retryAt) }
            throw error
        }
    }

    private func synchronizeExclusively(routine: Bool = false) async throws {
        try await withExclusiveCloudMutation {
            guard !isDeletingAllEarnedItData, !hasPendingAccountDataReset else {
                throw HouseholdError.pendingChanges
            }
            try await CloudFailure.$isRoutineSync.withValue(routine) {
                try await performSynchronization()
            }
        }
    }

    private func performSynchronization() async throws {
        let routine = CloudFailure.isRoutineSync
        guard let location = session.location else { return }
        guard let transport else { throw HouseholdError.cloudUnavailable }
        let expectedSession = session
        let expectedAccountGeneration = transport.accountGeneration
        isSyncing = true
        syncMessage = "Syncing…"
        defer {
            isSyncing = false
            if activeSync == nil, syncAgain { syncAgain = false; scheduleSync() }
        }
        do {
            guard session.pendingFamilyDeletion != true else { throw HouseholdError.permission }
            let participant = try await transport.participantID()
            guard participant == session.cloudParticipantID,
                  transport.accountGeneration == expectedAccountGeneration else { throw HouseholdError.wrongAccount }
            let remote = try await transport.fetch(from: location)
            try validate(remote, householdID: location.householdID)
            transportRequiresAppUpdate = false
            let remoteSnapshot = HouseholdSnapshot(facts: remote)
            try await reconcileAccountMembershipLock(imported: remoteSnapshot, location: location,
                                                      participant: participant,
                                                      expectedAccountGeneration: expectedAccountGeneration)
            if hasUnavailableFamilyRecovery { return }
            let canWrite = try await transport.canWrite(to: location)
            if routine && transport.accountGeneration != expectedAccountGeneration {
                throw HouseholdError.wrongAccount
            }
            cloudIsReadOnly = !canWrite
            var updated = session
            updated.cloudCanWrite = !cloudIsReadOnly
            updated.familyAccessLost = false
            let before = snapshot
            try repository.commit(facts: remote, session: updated, uploaded: true)
            session = updated
            try reload()
            guard !requiresAppUpdate else { throw HouseholdError.updateRequired }
            cloudAccessBlocked = false
            today = clock()
            if routine, selectedMember?.role == .parent, before.orderedFacts.count != snapshot.orderedFacts.count {
                let reviews = snapshot.assignmentReviews(through: day)
                if !reviews.isEmpty {
                    let previous = before.assignmentReviews(through: day)
                    if let new = reviews.last(where: { !previous.contains($0) }) { assignmentReview = new }
                }
            }
            let candidates = try repository.pending(householdID: location.householdID, includingRejected: true)
            var reasons: [UUID: String] = [:]
            var pending = candidates.filter { fact in
                do { try authorizePending([fact]); return true }
                catch { reasons[fact.id] = error.localizedDescription; return false }
            }
            while true {
                let available = HouseholdSnapshot(facts: remote + pending)
                let retained = pending.filter { fact in
                    guard hasUploadReferences(fact, in: available) else {
                        reasons[fact.id] = "Referenced family data is not shared yet. Ask a parent to review the retained changes, then refresh."
                        return false
                    }
                    return true
                }
                if retained.count == pending.count { break }
                pending = retained
            }
            try repository.setRejections(reasons, householdID: location.householdID)
            rejectedChanges = reasons
            if !pending.isEmpty {
                guard !cloudIsReadOnly else { throw HouseholdError.readOnly }
                try await transport.upload(pending, to: location)
                if routine && transport.accountGeneration != expectedAccountGeneration {
                    throw HouseholdError.wrongAccount
                }
                // Only acknowledge the immutable batch actually submitted.
                try repository.commit(facts: pending, uploaded: true)
            }
            if !routine, session.location == location, syncFeedback.location == location {
                syncTask?.cancel()
                syncTask = nil
                syncFeedback.reset()
            }
            lastSyncedAt = clock()
            syncMessage = "Up to date"
            if BackgroundActivityDelivery.isEnabled {
                do { try await transport.prepareActivitySubscription(in: location) }
                catch { syncMessage = "Up to date. Background alerts need attention." }
            }
        } catch {
            let missingAccessOutcome: MissingFamilyAccessOutcome
            if let participant = expectedSession.cloudParticipantID {
                missingAccessOutcome = try await handleMissingFamilyAccess(
                    error,
                    location: location,
                    participant: participant,
                    expectedSession: expectedSession,
                    expectedAccountGeneration: expectedAccountGeneration
                )
            } else {
                missingAccessOutcome = .notMissing
            }
            if missingAccessOutcome == .familyDeleted { return }
            if missingAccessOutcome == .accessLost {
                syncMessage = "Sync needs attention. Changes are kept."
                throw error
            }
            if let cloudError = error as? CKError {
                cloudAccessBlocked = [.notAuthenticated, .permissionFailure, .zoneNotFound, .userDeletedZone].contains(cloudError.code)
            } else {
                let householdError = error as? HouseholdError
                transportRequiresAppUpdate = householdError == .updateRequired
                cloudAccessBlocked = householdError == .wrongAccount || householdError == .malformedData
                    || householdError == .updateRequired
            }
            if routine, CloudFailure(error).blocksAccess { cloudAccessBlocked = true }
            if cloudAccessBlocked {
                var updated = session
                updated.cloudCanWrite = false
                try? repository.commit(facts: [], session: updated)
                session = updated
                cloudIsReadOnly = true
            }
            syncMessage = error is CancellationError
                ? "Update interrupted. Changes are kept."
                : "Sync needs attention. Changes are kept."
            throw error
        }
    }

    func scheduleSync(hasNewChanges: Bool = false) {
        invalidateStaleSync()
        guard automaticSync, let location = session.location,
              !isDeletingAllEarnedItData, !hasPendingAccountDataReset,
              session.pendingFamilyDeletion != true else { return }
        if syncFeedback.location != location && (hasNewChanges || hasPendingChanges) {
            syncFeedback.begin(for: location)
        }
        if isSyncing || activeSync != nil { syncAgain = true; return }
        if let syncTask, !syncTask.isCancelled { return }
        let retry = syncFeedback.location == location ? syncFeedback.retryAt : nil
        enqueueSync(at: retry ?? .now + .milliseconds(350))
    }

    private func enqueueSync(at deadline: ContinuousClock.Instant) {
        guard automaticSync, let location = session.location else { return }
        let generation = syncAccountGeneration
        syncTask?.cancel()
        syncTask = Task { [weak self] in
            await Self.$cloudMutationToken.withValue(nil) {
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                guard !Task.isCancelled, let self else { return }
                self.syncTask = nil
                self.invalidateStaleSync()
                guard self.syncAccountGeneration == generation, self.session.location == location,
                      !self.isDeletingAllEarnedItData,
                      !self.hasPendingAccountDataReset, self.session.pendingFamilyDeletion != true else { return }
                if self.activeCloudMutationToken != nil, self.activeSync == nil {
                    self.deferredAutomaticSync = true
                    return
                }
                await self.refresh()
            }
        }
    }

    func resetLocalData() throws {
        today = clock()
        guard activeCloudMutationToken == nil,
              !isDeletingAllEarnedItData, !hasPendingAccountDataReset else {
            throw HouseholdError.pendingChanges
        }
        guard !isSyncing else { throw HouseholdError.pendingChanges }
        guard session.pendingFamilyDeletion != true else { throw HouseholdError.pendingChanges }
        if !profiles.isEmpty { try PermissionService.requireParent(selectedMember) }
        if session.location != nil && pendingCount > 0 { throw HouseholdError.pendingChanges }
        syncTask?.cancel()
        try repository.clearLocalData(retainingRejected: session.location != nil)
        session = try repository.session()
        facts = []
        rejectedChanges = [:]
        snapshot = HouseholdSnapshot()
        syncMessage = "On this device"
        cloudAccessBlocked = false
        cloudIsReadOnly = false
        transportRequiresAppUpdate = false
        isCheckingAccountMembership = transport != nil
        requiresMembershipRecovery = false
    }

    func dismissFamilyDeletionNotice() throws {
        guard session.familyDeletionNoticeState == .pending else { return }
        var updated = session
        updated.familyDeletionNoticeState = .acknowledged
        try repository.commit(facts: [], session: updated)
        session = updated
    }

    func deleteAllFamilyData() async throws {
        guard canDeleteAllFamilyData else { throw HouseholdError.permission }
        if session.location != nil {
            try await deleteFamily()
            return
        }
        try await withExclusiveCloudMutation {
            guard !isSyncing, session.pendingFamilyDeletion != true else {
                throw HouseholdError.pendingChanges
            }
            guard let householdID = session.householdID else { throw HouseholdError.noHousehold }
            try purgeAllLocalFamilyData(expectedHouseholdID: householdID)
        }
    }

    func resetUnavailableFamily() async throws {
        await cancelAutomaticMembershipReconciliation()
        try await withExclusiveCloudMutation {
            guard !isSyncing, let recovery = session.unavailableFamilyRecovery else {
                throw HouseholdError.pendingChanges
            }
            if !recovery.membershipReleased {
                guard let transport, let participant = session.cloudParticipantID else {
                    throw HouseholdError.cloudUnavailable
                }
                let accountGeneration = transport.accountGeneration
                try await releaseUnavailableFamilyMembership(
                    expectedParticipantID: participant,
                    expectedAccountGeneration: accountGeneration
                )
            }
            guard session.unavailableFamilyRecovery?.membershipReleased == true else {
                throw HouseholdError.cloudUnavailable
            }
            var completedRecovery = recovery
            completedRecovery.membershipReleased = true
            try purgeAllLocalFamilyData(
                expectedHouseholdID: recovery.householdID,
                retainingUnavailableFamilyReset: completedRecovery
            )
        }
    }

    func deleteFamily() async throws {
        try await withExclusiveCloudMutation {
        guard !isSyncing else { throw HouseholdError.pendingChanges }
        guard let actor = selectedMember, actor.role == .parent,
              actor.id == snapshot.creatorMemberID,
              let location = session.location, location.isOwner,
              let participant = session.cloudParticipantID,
              let attemptID = session.accountMembershipLockAttemptID,
              let transport else { throw HouseholdError.permission }
        let deviceID = session.deviceID
        let householdID = location.householdID
        let expectedAccountGeneration = transport.accountGeneration
        @MainActor func requireDeletionSession(pending: Bool? = nil) throws {
            guard session.deviceID == deviceID,
                  session.householdID == householdID,
                  session.location == location,
                  session.cloudParticipantID == participant,
                  session.accountMembershipLockAttemptID == attemptID,
                  pending.map({ session.pendingFamilyDeletion == $0 }) ?? true else {
                throw HouseholdError.permission
            }
        }
        guard try await transport.participantID() == participant,
              transport.accountGeneration == expectedAccountGeneration else {
            throw HouseholdError.wrongAccount
        }
        try requireDeletionSession()

        if session.pendingFamilyDeletion != true {
            var updated = session
            updated.pendingFamilyDeletion = true
            try repository.commit(facts: [], session: updated)
            session = updated
            syncTask?.cancel()
            syncTask = nil
            syncAgain = false
            deferredAutomaticSync = false
        }

        _ = try await transport.ensureFamilyLifecycleAuthority(
            householdID: householdID,
            expectedParticipantID: participant
        )
        try requireDeletionSession(pending: true)
        try await transport.beginFamilyDeletion(
            householdID: householdID,
            expectedParticipantID: participant
        )
        try requireDeletionSession(pending: true)
        // The durable owner intent is irreversible before the zone and share are removed.
        // Local state remains available so every incomplete phase can resume idempotently.
        try await transport.deleteFamilyData(at: location, expectedParticipantID: participant)
        try requireDeletionSession(pending: true)
        try await transport.finalizeFamilyDeletion(
            householdID: householdID,
            expectedParticipantID: participant
        )
        try requireDeletionSession(pending: true)
        guard let deletingLock = try await transport.accountMembershipLock(),
              transport.accountGeneration == expectedAccountGeneration,
              deletingLock.householdID == householdID,
              deletingLock.attemptID == attemptID,
              deletingLock.state == .active || deletingLock.state == .released,
              deletingLock.claimBinding == AccountMembershipBinding.owner(householdID: householdID),
              exactOwnerAuthorityBinding(for: deletingLock, participant: participant) != nil else {
            throw HouseholdError.accountMembershipConflict
        }
        if deletingLock.state == .active {
            guard try await transport.releaseAccountMembershipLock(
                householdID: location.householdID, attemptID: attemptID,
                expectedParticipantID: participant, now: clock()
            ) else { throw HouseholdError.cloudUnavailable }
        }
        guard transport.accountGeneration == expectedAccountGeneration,
              try await transport.participantID() == participant,
              transport.accountGeneration == expectedAccountGeneration else {
            throw HouseholdError.wrongAccount
        }
        try requireDeletionSession(pending: true)
        syncTask?.cancel()
        try requireDeletionSession(pending: true)
        try purgeAllLocalFamilyData(
            expectedHouseholdID: householdID,
            retainingUnavailableFamilyReset: UnavailableFamilyRecovery(
                householdID: householdID,
                membershipAttemptID: attemptID,
                claimBinding: deletingLock.claimBinding,
                ownerAuthorityBinding: deletingLock.ownerAuthorityBinding,
                reason: .deleted,
                membershipReleased: true
            )
        )
        }
    }

    func removeUnavailableFamilyFromDevice() throws {
        guard !isDeletingAllEarnedItData, !hasPendingAccountDataReset else {
            throw HouseholdError.pendingChanges
        }
        guard canRemoveUnavailableFamilyFromDevice else { throw HouseholdError.cloudUnavailable }
        syncTask?.cancel()
        try repository.clearLocalData()
        try resetAfterLocalRemoval()
    }

    private func resetAfterLocalRemoval() throws {
        session = try repository.session()
        facts = []
        rejectedChanges = [:]
        snapshot = HouseholdSnapshot()
        syncMessage = "On this device"
        cloudAccessBlocked = false
        cloudIsReadOnly = false
        transportRequiresAppUpdate = false
        isCheckingAccountMembership = transport != nil
        requiresMembershipRecovery = false
    }

    private func purgeAllLocalFamilyData(
        expectedHouseholdID: UUID,
        retainingUnavailableFamilyReset completedRecovery: UnavailableFamilyRecovery? = nil
    ) throws {
        guard session.householdID == nil || session.householdID == expectedHouseholdID else {
            throw HouseholdError.accountMembershipConflict
        }
        var replacement = DeviceSession()
        replacement.deviceID = session.deviceID
        replacement.completedUnavailableFamilyRecovery = completedRecovery
        syncTask?.cancel()
        invitationCleanupTail?.cancel()
        ShareAcceptance.shared.pending = nil
        try localDataResetter.clearNonJournalData()
        try repository.purgeAllHouseholdData(replacementSession: replacement)
        session = replacement
        facts = []
        rejectedChanges = [:]
        snapshot = HouseholdSnapshot()
        syncMessage = "On this device"
        lastSyncedAt = nil
        cloudAccessBlocked = false
        cloudIsReadOnly = false
        transportRequiresAppUpdate = false
        isCheckingAccountMembership = false
        requiresMembershipRecovery = false
        canReleaseStaleOwnerMembership = false
        staleOwnerMembershipReleaseCandidate = nil
        recoveredOwnerDeletionCandidate = nil
        errorMessage = nil
    }

    private func requireWriteAccess() throws {
        today = clock()
        if isDeletingAllEarnedItData || hasPendingAccountDataReset {
            throw HouseholdError.pendingChanges
        }
        if requiresAppUpdate { throw HouseholdError.updateRequired }
        if cloudAccessBlocked { throw HouseholdError.cloudUnavailable }
        if cloudIsReadOnly { throw HouseholdError.readOnly }
    }

    private func requireParent() throws {
        try requireWriteAccess()
        try PermissionService.requireParent(selectedMember)
    }

    private func append(_ body: HouseholdFactBody, id: UUID? = nil) throws {
        try append([body], factIDs: id.map { [$0] })
    }

    private func appendOccurrenceAware(_ body: HouseholdFactBody,
                                       recordedByMemberID: UUID) throws {
        try appendOccurrenceAware([body], recordedByMemberID: recordedByMemberID)
    }

    private func appendOccurrenceAware(_ occurrenceAwareBodies: [HouseholdFactBody],
                                       recordedByMemberID: UUID) throws {
        var bodies: [HouseholdFactBody] = []
        if snapshot.requiredJournalCapability < JournalCapability.occurrenceAwareChores {
            guard snapshot.member(recordedByMemberID)?.role == .parent else {
                throw HouseholdError.permission
            }
            bodies.append(.journalCapability(JournalCapability(
                minimumVersion: JournalCapability.occurrenceAwareChores,
                recordedByMemberID: recordedByMemberID
            )))
        }
        bodies.append(contentsOf: occurrenceAwareBodies)
        try append(bodies)
    }

    private func append(_ bodies: [HouseholdFactBody], scheduleSynchronization: Bool = true,
                        factIDs: [UUID]? = nil) throws {
        guard let householdID = session.householdID else { throw HouseholdError.noHousehold }
        let previousSequence = facts.map(\.sequence).max() ?? 0
        guard bodies.count <= Int64.max - previousSequence else { throw HouseholdError.malformedData }
        let actorID = selectedMember?.id
        let appended = bodies.enumerated().map { index, body in
            HouseholdFact(id: factIDs?[index] ?? UUID(), householdID: householdID, sequence: previousSequence + Int64(index) + 1,
                          authorDeviceID: session.deviceID, authorMemberID: actorID, body: body)
        }
        try repository.commit(facts: appended)
        try reload()
        if scheduleSynchronization { scheduleSync(hasNewChanges: !appended.isEmpty) }
    }

    private func reconcileAssignmentReview() {
        guard let id = assignmentReview?.id else { return }
        assignmentReview = snapshot.assignmentReviews(through: day).first { $0.id == id }
    }

    private func reload() throws {
        facts = try session.householdID.map { try repository.facts(householdID: $0) } ?? []
        snapshot = HouseholdSnapshot(facts: facts)
        rejectedChanges = try session.householdID.map { try repository.rejections(householdID: $0) } ?? [:]
    }

    private func migrateLegacyProfileAccess() throws {
        guard household != nil, session.legacyProfileIDs == nil else { return }
        var updated = session
        if household?.creatorDeviceID != session.deviceID, session.location?.isOwner == true,
           let selected = session.selectedMemberID, snapshot.member(selected) != nil {
            updated.legacyProfileIDs = [selected]
        } else {
            updated.legacyProfileIDs = []
        }
        try repository.commit(facts: [], session: updated)
        session = updated
    }

    private func authorizePending(_ pending: [HouseholdFact]) throws {
        let approvedIDs = Set(profiles.map(\.id))
        for fact in pending {
            if case .request(let request) = fact.body {
                guard request.deviceID == session.deviceID, request.cloudParticipantID == session.cloudParticipantID else {
                    throw HouseholdError.permission
                }
                continue
            }
            if case .invitationClaim(let claim) = fact.body {
                guard claim.deviceID == session.deviceID,
                      claim.cloudParticipantID == session.cloudParticipantID else { throw HouseholdError.permission }
                continue
            }
            guard let memberID = fact.authorMemberID, approvedIDs.contains(memberID),
                  let author = snapshot.member(memberID) else { throw HouseholdError.missingProfile }
            switch fact.body {
            case .swapRequest(let request):
                guard author.role == .child, request.requesterID == author.id else { throw HouseholdError.permission }
            case .swapDecision(let decision):
                guard author.role == .child, decision.memberID == author.id else { throw HouseholdError.permission }
            case .puntRequest(let request):
                guard author.role == .child, request.requesterID == author.id else { throw HouseholdError.permission }
            case .puntDecision(let decision):
                guard author.role == .child, decision.memberID == author.id else { throw HouseholdError.permission }
            case .completion(let completion):
                guard author.role == .parent || completion.memberID == author.id else { throw HouseholdError.permission }
            case .asNeededOccurrenceCompletion(let completion):
                guard author.role == .parent || completion.memberID == author.id else { throw HouseholdError.permission }
            default: try PermissionService.requireParent(author)
            }
        }
    }

    private func hasUploadReferences(_ fact: HouseholdFact, in available: HouseholdSnapshot) -> Bool {
        guard available.household?.id == fact.householdID else { return false }
        if let author = fact.authorMemberID, available.member(author) == nil { return false }
        func hasMembers(_ ids: [UUID]) -> Bool { ids.allSatisfy { available.member($0) != nil } }
        switch fact.body {
        case .swapRequest(let request):
            return hasMembers([request.requesterID, request.recipientID])
                && available.revisions.contains { $0.id == request.scope.revisionID && $0.choreID == request.scope.choreID }
        case .swapDecision(let decision):
            return hasMembers([decision.memberID]) && available.orderedFacts.contains {
                guard $0.id == decision.requestFactID, case .swapRequest = $0.body else { return false }
                return true
            }
        case .bonusAward(let value): return hasMembers([value.memberID, value.recordedByMemberID])
        case .choreNudge(let value):
            return hasMembers([value.memberID, value.recordedByMemberID])
                && available.revisions.contains { $0.id == value.scope.revisionID && $0.choreID == value.scope.choreID }
                && (value.scope.occurrenceID == nil || available.orderedFacts.contains {
                    if case .asNeededOccurrence(let occurrence) = $0.body { return occurrence.id == value.scope.occurrenceID }
                    return $0.id == value.scope.occurrenceID
                })
        case .puntRequest(let request):
            return hasMembers([request.requesterID, request.recipientID])
                && available.revisions.contains { $0.id == request.scope.revisionID && $0.choreID == request.scope.choreID }
                && (request.scope.occurrenceID == nil || available.orderedFacts.contains {
                    if case .asNeededOccurrence(let occurrence) = $0.body { return occurrence.id == request.scope.occurrenceID }
                    return $0.id == request.scope.occurrenceID
                })
        case .puntDecision(let decision):
            return hasMembers([decision.memberID]) && available.orderedFacts.contains { source in
                guard source.id == decision.requestFactID,
                      case .puntRequest(let request) = source.body else { return false }
                return request.scope == decision.scope
            }
        case .household, .member: return true
        case .journalCapability(let value):
            return hasMembers([value.recordedByMemberID])
        case .chore(let value): return hasMembers(value.memberIDs)
        case .choreDeletion(let value):
            return hasMembers([value.recordedByMemberID] + (value.eligibleMemberIDs ?? [])
                + [value.turnOwnerID].compactMap { $0 }
                + (value.resolvedExcusedMemberIDs ?? [])
                + (value.resolvedContributions ?? []).flatMap {
                    $0.eligibleMemberIDs + [$0.memberID, $0.recordedByMemberID]
                })
                && available.revisions.contains {
                    $0.choreID == value.choreID && (value.revisionID == nil || $0.id == value.revisionID)
                }
        case .occurrenceAwareChoreDeletion(let value):
            var memberIDs = [value.recordedByMemberID]
            for occurrence in value.resolvedOccurrences {
                memberIDs += occurrence.eligibleMemberIDs
                memberIDs += occurrence.requiredMemberIDs
                memberIDs += occurrence.excusedMemberIDs
                if let assignedMemberID = occurrence.assignedMemberID { memberIDs.append(assignedMemberID) }
                for contribution in occurrence.contributions {
                    memberIDs += contribution.eligibleMemberIDs
                    memberIDs += [contribution.memberID, contribution.recordedByMemberID]
                }
            }
            return hasMembers(memberIDs) && available.revisions.contains {
                    $0.id == value.revisionID && $0.choreID == value.choreID
                }
        case .completion(let value):
            return hasMembers(value.eligibleMemberIDs + [value.memberID, value.recordedByMemberID])
                && available.revisions.contains { $0.id == value.revisionID && $0.choreID == value.choreID }
        case .occurrence(let value):
            return hasMembers([value.recordedByMemberID])
                && available.revisions.contains { $0.id == value.revisionID && $0.choreID == value.choreID }
        case .alternatingTurnAdvance(let value):
            return hasMembers([value.expectedMemberID, value.recordedByMemberID])
                && available.revisions.contains { $0.id == value.revisionID && $0.choreID == value.choreID }
        case .asNeededOccurrence(let value):
            return hasMembers(value.eligibleMemberIDs + value.requiredMemberIDs
                + [value.assignedMemberID, value.recordedByMemberID].compactMap { $0 })
                && available.revisions.contains { $0.id == value.revisionID && $0.choreID == value.choreID }
        case .asNeededOccurrenceCompletion(let value):
            return hasMembers(value.eligibleMemberIDs + [value.memberID, value.recordedByMemberID])
                && available.revisions.contains { $0.id == value.revisionID && $0.choreID == value.choreID }
                && available.orderedFacts.contains {
                    if case .asNeededOccurrence(let occurrence) = $0.body {
                        return occurrence.id == value.occurrenceID
                            && occurrence.choreID == value.choreID
                            && occurrence.revisionID == value.revisionID && occurrence.day == value.day
                    }
                    if case .occurrence(let occurrence) = $0.body {
                        return $0.id == value.occurrenceID && occurrence.choreID == value.choreID
                            && occurrence.revisionID == value.revisionID && occurrence.day == value.day
                            && occurrence.state == .available
                    }
                    return false
                }
        case .asNeededOccurrenceResolution(let value):
            return hasMembers([value.recordedByMemberID])
                && available.revisions.contains { $0.id == value.revisionID && $0.choreID == value.choreID }
                && available.orderedFacts.contains {
                    if case .asNeededOccurrence(let occurrence) = $0.body {
                        return occurrence.id == value.occurrenceID
                            && occurrence.choreID == value.choreID
                            && occurrence.revisionID == value.revisionID && occurrence.day == value.day
                    }
                    if case .occurrence(let occurrence) = $0.body {
                        return $0.id == value.occurrenceID && occurrence.choreID == value.choreID
                            && occurrence.revisionID == value.revisionID && occurrence.day == value.day
                            && occurrence.state == .available
                    }
                    return false
                }
        case .asNeededTurnAdvance(let value):
            return hasMembers([value.expectedMemberID, value.recordedByMemberID])
                && available.revisions.contains { $0.id == value.revisionID && $0.choreID == value.choreID }
        case .scheduledOccurrenceRestoration(let value):
            return hasMembers([value.recordedByMemberID])
                && available.revisions.contains { $0.id == value.revisionID && $0.choreID == value.choreID }
                && available.orderedFacts.contains {
                    guard $0.id == value.dispositionFactID,
                          case .occurrence(let disposition) = $0.body else { return false }
                    return disposition.choreID == value.choreID
                        && disposition.revisionID == value.revisionID
                        && disposition.day == value.day && disposition.state == .notNeeded
                }
        case .allowance(let value): return available.member(value.memberID)?.role == .child
        case .excuse(let value): return hasMembers([value.memberID])
        case .request(let value): return hasMembers(value.memberIDs)
        case .grant(let value):
            return hasMembers(value.memberIDs + [value.approvedBy])
                && available.requests.contains { $0.id == value.requestID }
        case .invitation(let value): return hasMembers([value.memberID, value.createdByMemberID])
        case .invitationClaim(let value):
            return hasMembers([value.memberID]) && available.invitation(value.invitationID) != nil
        case .invitationRevocation(let value):
            return hasMembers([value.revokedByMemberID]) && available.invitation(value.invitationID) != nil
        }
    }

    private func validatedName(_ text: String) throws -> String {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 50 else { throw HouseholdError.invalidName }
        return value
    }

    private func validateFamilyExtras(_ facts: [HouseholdFact], snapshot: HouseholdSnapshot) throws {
        func hasScope(_ scope: ChoreScope) -> Bool {
            guard let revision = snapshot.revisions.first(where: {
                $0.id == scope.revisionID && $0.choreID == scope.choreID
            }), revision.effectiveDay <= scope.day else { return false }
            if let occurrenceID = scope.occurrenceID {
                return revision.schedulingMode == .asNeeded && facts.contains {
                    if case .asNeededOccurrence(let occurrence) = $0.body {
                        return occurrence.id == occurrenceID && occurrence.choreID == scope.choreID
                            && occurrence.revisionID == scope.revisionID && occurrence.day == scope.day
                    }
                    if case .occurrence(let occurrence) = $0.body {
                        return $0.id == occurrenceID && occurrence.choreID == scope.choreID
                            && occurrence.revisionID == scope.revisionID && occurrence.day == scope.day
                            && occurrence.state == .available
                    }
                    return false
                }
            }
            return revision.schedulingMode == .scheduled
        }
        for fact in facts {
            switch fact.body {
            case .bonusAward(let value):
                guard fact.authorMemberID == value.recordedByMemberID,
                      snapshot.member(value.recordedByMemberID)?.role == .parent,
                      snapshot.member(value.memberID)?.role == .child,
                      value.amount.isValid, value.amount.minorUnits > 0, value.note.count <= 120
                else { throw HouseholdError.malformedData }
            case .choreNudge(let value):
                guard fact.authorMemberID == value.recordedByMemberID,
                      snapshot.member(value.recordedByMemberID)?.role == .parent,
                      snapshot.member(value.memberID)?.role == .child, hasScope(value.scope)
                else { throw HouseholdError.malformedData }
                if let sentAt = value.sentAt, let calendar = snapshot.household?.calendar {
                    guard sentAt >= value.scope.day.date(in: calendar),
                          sentAt < value.scope.day.adding(days: 1, calendar: calendar).date(in: calendar)
                    else { throw HouseholdError.malformedData }
                }
            case .swapRequest(let value):
                guard fact.authorMemberID == value.requesterID,
                      snapshot.member(value.requesterID)?.role == .child,
                      snapshot.member(value.recipientID)?.role == .child,
                      value.requesterID != value.recipientID, value.scope.occurrenceID == nil,
                      hasScope(value.scope), value.scope.day < value.repaymentDay,
                      let calendar = snapshot.household?.calendar,
                      value.repaymentDay <= value.scope.day.adding(days: SwapRules.repaymentWindow, calendar: calendar),
                      snapshot.revisions.first(where: { $0.id == value.scope.revisionID })?.mode == .alternating
                else { throw HouseholdError.malformedData }
            case .swapDecision(let value):
                guard fact.authorMemberID == value.memberID,
                      snapshot.member(value.memberID)?.role == .child,
                      facts.contains(where: {
                          guard $0.id == value.requestFactID, case .swapRequest(let request) = $0.body else { return false }
                          return value.day == request.scope.day
                              && value.memberID == (value.kind == .cancelled ? request.requesterID : request.recipientID)
                      }) else { throw HouseholdError.malformedData }
            default: continue
            }
        }
    }

    private func validate(_ facts: [HouseholdFact], householdID: UUID) throws {
        guard Set(facts.map(\.id)).count == facts.count,
              facts.allSatisfy({ $0.householdID == householdID && $0.sequence > 0 }) else {
            throw HouseholdError.malformedData
        }
        let ordered = facts.sorted(by: HouseholdFact.precedes)
        let capabilityIndex = ordered.firstIndex { fact in
            switch fact.body {
            case .swapRequest, .swapDecision, .bonusAward, .choreNudge: return true
            default: break
            }
            if case .puntRequest = fact.body { return true }
            if case .puntDecision = fact.body { return true }
            if case .journalCapability(let capability) = fact.body {
                return capability.minimumVersion >= JournalCapability.occurrenceAwareChores
            }
            return false
        }
        for (index, fact) in ordered.enumerated() {
            let needsOccurrenceCapability: Bool
            switch fact.body {
            case .asNeededOccurrence, .asNeededOccurrenceCompletion,
                    .asNeededOccurrenceResolution, .asNeededTurnAdvance,
                    .scheduledOccurrenceRestoration, .occurrenceAwareChoreDeletion:
                needsOccurrenceCapability = true
            default:
                needsOccurrenceCapability = false
            }
            guard !needsOccurrenceCapability || capabilityIndex.map({ $0 < index }) == true else {
                throw HouseholdError.malformedData
            }
        }
        for fact in facts {
            switch fact.body {
            case .puntRequest(let request):
                guard fact.authorMemberID == request.requesterID,
                      request.requesterID != request.recipientID else { throw HouseholdError.malformedData }
            case .puntDecision(let decision):
                guard fact.authorMemberID == decision.memberID else { throw HouseholdError.malformedData }
            case .household(let value):
                guard value.id == householdID, TimeZone(identifier: value.timeZoneID) != nil else { throw HouseholdError.malformedData }
            case .allowance(let value):
                guard value.amount?.isValid != false,
                      CivilDay(AppCalendar.weekStart(containing: value.effectiveWeek.date(in: AppCalendar.current)),
                               calendar: AppCalendar.current) == value.effectiveWeek else { throw HouseholdError.malformedData }
            case .member(let value):
                guard value.householdID == householdID else { throw HouseholdError.malformedData }
            case .chore(let value):
                guard value.householdID == householdID else { throw HouseholdError.malformedData }
            case .choreDeletion(let value):
                guard fact.authorMemberID == value.recordedByMemberID,
                      value.turnOwnerID.map({ value.eligibleMemberIDs?.contains($0) == true }) ?? true,
                      value.resolvedExcusedMemberIDs.map({
                          Set($0).isSubset(of: Set(value.eligibleMemberIDs ?? []))
                      }) ?? true,
                      value.resolvedContributions?.allSatisfy({
                          $0.choreID == value.choreID && $0.day == value.day
                              && $0.revisionID == value.revisionID && $0.state != .unmarked
                      }) ?? true,
                      value.revisionID == nil || facts.contains(where: {
                          if case .chore(let revision) = $0.body {
                              return revision.id == value.revisionID && revision.choreID == value.choreID
                          }
                          return false
                      }) else {
                    throw HouseholdError.malformedData
                }
            case .occurrenceAwareChoreDeletion(let value):
                guard fact.authorMemberID == value.recordedByMemberID,
                      Set(value.resolvedOccurrences.map(\.id)).count == value.resolvedOccurrences.count,
                      value.resolvedOccurrences.allSatisfy({ occurrence in
                          occurrence.day == value.day && occurrence.revisionID == value.revisionID
                              && Set(occurrence.requiredMemberIDs)
                                .isSubset(of: Set(occurrence.eligibleMemberIDs))
                              && Set(occurrence.contributions.map(\.memberID)).count
                                == occurrence.contributions.count
                              && occurrence.contributions.allSatisfy {
                                  $0.choreID == value.choreID
                                      && $0.revisionID == value.revisionID && $0.day == value.day
                                      && $0.state != .unmarked
                              }
                      }) else { throw HouseholdError.malformedData }
            case .occurrence(let value):
                guard fact.authorMemberID == value.recordedByMemberID,
                      value.state == .notNeeded || value.alternatingSkipBehavior == nil,
                      value.state == .available || value.assignedMemberID == nil else {
                    throw HouseholdError.malformedData
                }
            case .alternatingTurnAdvance(let value):
                guard fact.authorMemberID == value.recordedByMemberID else {
                    throw HouseholdError.malformedData
                }
            case .journalCapability(let value):
                guard value.minimumVersion >= JournalCapability.occurrenceAwareChores,
                      fact.authorMemberID == value.recordedByMemberID else {
                    throw HouseholdError.malformedData
                }
            case .asNeededOccurrence(let value):
                guard fact.authorMemberID == value.recordedByMemberID,
                      Set(value.eligibleMemberIDs).count == value.eligibleMemberIDs.count,
                      Set(value.requiredMemberIDs).isSubset(of: Set(value.eligibleMemberIDs)),
                      value.assignedMemberID.map({ value.requiredMemberIDs == [$0] }) ?? true else {
                    throw HouseholdError.malformedData
                }
            case .asNeededOccurrenceCompletion(let value):
                guard fact.authorMemberID == value.recordedByMemberID,
                      value.state != .notNeeded,
                      value.eligibleMemberIDs.contains(value.memberID) else {
                    throw HouseholdError.malformedData
                }
            case .asNeededOccurrenceResolution(let value):
                guard fact.authorMemberID == value.recordedByMemberID else {
                    throw HouseholdError.malformedData
                }
            case .asNeededTurnAdvance(let value):
                guard fact.authorMemberID == value.recordedByMemberID else {
                    throw HouseholdError.malformedData
                }
            case .scheduledOccurrenceRestoration(let value):
                guard fact.authorMemberID == value.recordedByMemberID else {
                    throw HouseholdError.malformedData
                }
            case .invitation(let value):
                guard value.householdID == householdID, value.createdAt < value.expiresAt,
                      value.expiresAt.timeIntervalSince(value.createdAt) <= InvitationCode.lifetime,
                      value.codeDigest.count == 64, !value.cloudShareParticipantID.isEmpty,
                      value.cloudShareURLDigest == nil || value.cloudShareURLDigest?.count == 64,
                      fact.authorMemberID == value.createdByMemberID else {
                    throw HouseholdError.malformedData
                }
            case .invitationClaim(let value):
                guard fact.authorMemberID == nil, fact.authorDeviceID == value.deviceID,
                      !value.cloudParticipantID.isEmpty, value.codeDigest.count == 64 else {
                    throw HouseholdError.malformedData
                }
            case .invitationRevocation(let value):
                guard fact.authorMemberID == value.revokedByMemberID else { throw HouseholdError.malformedData }
            default: break
            }
        }
        let resolved = HouseholdSnapshot(facts: facts)
        try validateFamilyExtras(facts, snapshot: resolved)
        for fact in facts {
            let scope: PuntScope
            switch fact.body {
            case .puntRequest(let request):
                scope = request.scope
                guard resolved.member(request.requesterID)?.role == .child,
                      resolved.member(request.recipientID)?.role == .child else { throw HouseholdError.malformedData }
            case .puntDecision(let decision):
                scope = decision.scope
                guard resolved.member(decision.memberID)?.role == .child,
                      facts.contains(where: { candidate in
                          guard candidate.id == decision.requestFactID,
                                case .puntRequest(let request) = candidate.body else { return false }
                          return request.scope == scope
                              && (decision.kind == .cancelled ? request.requesterID : request.recipientID) == decision.memberID
                      }) else { throw HouseholdError.malformedData }
            default: continue
            }
            guard let revision = resolved.revisions.first(where: {
                $0.id == scope.revisionID && $0.choreID == scope.choreID
            }), revision.mode == .alternating,
                  revision.effectiveDay <= scope.day,
                  (revision.schedulingMode == .asNeeded) == (scope.occurrenceID != nil),
                  scope.occurrenceID == nil || facts.contains(where: { source in
                      if case .asNeededOccurrence(let value) = source.body {
                          return value.id == scope.occurrenceID && value.choreID == scope.choreID
                              && value.revisionID == scope.revisionID && value.day == scope.day
                      }
                      if case .occurrence(let value) = source.body {
                          return source.id == scope.occurrenceID && value.choreID == scope.choreID
                              && value.revisionID == scope.revisionID && value.day == scope.day && value.state == .available
                      }
                      return false
                  }) else { throw HouseholdError.malformedData }
        }
        let revisions = facts.compactMap { fact -> ChoreRevision? in
            if case .chore(let revision) = fact.body { return revision }
            return nil
        }
        let deletions = facts.compactMap { fact -> ChoreDeletion? in
            if case .choreDeletion(let deletion) = fact.body { return deletion }
            return nil
        }
        for deletion in deletions {
            guard revisions.contains(where: {
                $0.choreID == deletion.choreID && $0.effectiveDay <= deletion.day
            }), resolved.member(deletion.recordedByMemberID)?.role == .parent else {
                throw HouseholdError.malformedData
            }
        }
        for deletion in resolved.occurrenceAwareChoreDeletions {
            guard revisions.contains(where: {
                $0.id == deletion.revisionID && $0.choreID == deletion.choreID
                    && $0.effectiveDay <= deletion.day && $0.schedulingMode == .asNeeded
            }), resolved.member(deletion.recordedByMemberID)?.role == .parent else {
                throw HouseholdError.malformedData
            }
        }
        for occurrence in resolved.occurrenceDispositions {
            guard let resolvedCalendar = resolved.household?.calendar else { throw HouseholdError.malformedData }
            guard let revision = resolved.revisions.first(where: {
                $0.id == occurrence.revisionID && $0.choreID == occurrence.choreID
            }), revision.effectiveDay <= occurrence.day, !revision.isArchived,
                  resolved.member(occurrence.recordedByMemberID)?.role == .parent else {
                throw HouseholdError.malformedData
            }
            switch occurrence.state {
            case .available:
                guard revision.schedulingMode == .asNeeded,
                      occurrence.alternatingSkipBehavior == nil else {
                    throw HouseholdError.malformedData
                }
                if let assigned = occurrence.assignedMemberID {
                    guard revision.mode == .alternating, revision.memberIDs.contains(assigned),
                          resolved.member(assigned)?.role == .child else {
                        throw HouseholdError.malformedData
                    }
                }
            case .notNeeded:
                guard revision.schedulingMode == .scheduled,
                      resolvedCalendar.component(.weekday, from: occurrence.day.date(in: resolvedCalendar))
                        == revision.weekday.rawValue,
                      (revision.mode == .alternating) == (occurrence.alternatingSkipBehavior != nil) else {
                    throw HouseholdError.malformedData
                }
            }
        }
        for advance in resolved.alternatingTurnAdvances {
            guard let revision = resolved.revisions.first(where: {
                $0.id == advance.revisionID && $0.choreID == advance.choreID
            }), revision.effectiveDay <= advance.day, !revision.isArchived,
                  revision.mode == .alternating, revision.schedulingMode == .asNeeded,
                  revision.memberIDs.contains(advance.expectedMemberID),
                  resolved.member(advance.recordedByMemberID)?.role == .parent else {
                throw HouseholdError.malformedData
            }
        }
        let occurrenceIDs = facts.compactMap { fact -> UUID? in
            if case .asNeededOccurrence(let occurrence) = fact.body { return occurrence.id }
            return nil
        }
        guard Set(occurrenceIDs).count == occurrenceIDs.count else { throw HouseholdError.malformedData }
        for fact in facts {
            switch fact.body {
            case .journalCapability(let capability):
                guard resolved.member(capability.recordedByMemberID)?.role == .parent else {
                    throw HouseholdError.malformedData
                }
            case .asNeededOccurrence(let occurrence):
                guard let revision = resolved.revisions.first(where: {
                    $0.id == occurrence.revisionID && $0.choreID == occurrence.choreID
                }), revision.schedulingMode == .asNeeded, !revision.isArchived,
                      revision.effectiveDay <= occurrence.day,
                      resolved.member(occurrence.recordedByMemberID)?.role == .parent,
                      occurrence.eligibleMemberIDs.allSatisfy({ resolved.member($0)?.role == .child }),
                      (revision.mode == .alternating) == (occurrence.assignedMemberID != nil) else {
                    throw HouseholdError.malformedData
                }
            case .asNeededOccurrenceCompletion(let completion):
                let source = facts.first { candidate in
                    if case .asNeededOccurrence(let occurrence) = candidate.body {
                        return occurrence.id == completion.occurrenceID
                            && occurrence.choreID == completion.choreID
                            && occurrence.revisionID == completion.revisionID
                            && occurrence.day == completion.day
                    }
                    if case .occurrence(let occurrence) = candidate.body {
                        return candidate.id == completion.occurrenceID
                            && occurrence.choreID == completion.choreID
                            && occurrence.revisionID == completion.revisionID
                            && occurrence.day == completion.day && occurrence.state == .available
                    }
                    return false
                }
                let sourceAllowsMember: Bool
                if let source, case .asNeededOccurrence(let occurrence) = source.body {
                    // Stale completions remain audit facts. The occurrence projection admits only
                    // the effective owner after replaying approvals in deterministic journal order.
                    sourceAllowsMember = occurrence.eligibleMemberIDs.contains(completion.memberID)
                } else {
                    sourceAllowsMember = source != nil
                }
                let author = resolved.member(completion.recordedByMemberID)
                guard sourceAllowsMember, completion.mode == resolved.revisions.first(where: {
                    $0.id == completion.revisionID
                })?.mode,
                      resolved.member(completion.memberID)?.role == .child,
                      author?.role == .parent || author?.id == completion.memberID else {
                    throw HouseholdError.malformedData
                }
            case .asNeededOccurrenceResolution(let resolution):
                let sourceMatches = facts.contains { candidate in
                    if case .asNeededOccurrence(let occurrence) = candidate.body {
                        return occurrence.id == resolution.occurrenceID
                            && occurrence.choreID == resolution.choreID
                            && occurrence.revisionID == resolution.revisionID
                            && occurrence.day == resolution.day
                    }
                    if case .occurrence(let occurrence) = candidate.body {
                        return candidate.id == resolution.occurrenceID
                            && occurrence.choreID == resolution.choreID
                            && occurrence.revisionID == resolution.revisionID
                            && occurrence.day == resolution.day && occurrence.state == .available
                    }
                    return false
                }
                guard resolved.member(resolution.recordedByMemberID)?.role == .parent,
                      sourceMatches else {
                    throw HouseholdError.malformedData
                }
            case .asNeededTurnAdvance(let advance):
                guard let revision = resolved.revisions.first(where: {
                    $0.id == advance.revisionID && $0.choreID == advance.choreID
                }), revision.mode == .alternating, revision.schedulingMode == .asNeeded,
                      revision.memberIDs.contains(advance.expectedMemberID),
                      resolved.member(advance.recordedByMemberID)?.role == .parent else {
                    throw HouseholdError.malformedData
                }
            case .scheduledOccurrenceRestoration(let restoration):
                guard let revision = resolved.revisions.first(where: {
                    $0.id == restoration.revisionID && $0.choreID == restoration.choreID
                }), revision.schedulingMode == .scheduled,
                      resolved.member(restoration.recordedByMemberID)?.role == .parent,
                      facts.contains(where: { candidate in
                          guard candidate.id == restoration.dispositionFactID,
                                case .occurrence(let disposition) = candidate.body else { return false }
                          return disposition.choreID == restoration.choreID
                              && disposition.revisionID == restoration.revisionID
                              && disposition.day == restoration.day && disposition.state == .notNeeded
                      }) else { throw HouseholdError.malformedData }
            default:
                continue
            }
        }
        guard Set(resolved.invitations.map(\.claimFactID)).count == resolved.invitations.count else {
            throw HouseholdError.malformedData
        }
        for invitation in resolved.invitations {
            guard let member = resolved.member(invitation.memberID), member.role == invitation.role,
                  resolved.member(invitation.createdByMemberID)?.role == .parent else {
                throw HouseholdError.malformedData
            }
            if let claim = resolved.invitationClaim(invitation.id) {
                guard claim.memberID == invitation.memberID, claim.codeDigest == invitation.codeDigest,
                      facts.contains(where: { $0.id == invitation.claimFactID && $0.body == .invitationClaim(claim) }) else {
                    throw HouseholdError.malformedData
                }
            }
        }
        guard resolved.invitationClaims.allSatisfy({ resolved.invitation($0.invitationID) != nil }),
              resolved.invitationRevocations.allSatisfy({ revocation in
                  resolved.invitation(revocation.invitationID) != nil
                      && resolved.member(revocation.revokedByMemberID)?.role == .parent
              }) else { throw HouseholdError.malformedData }
    }
}
