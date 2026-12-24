import Foundation
import CloudKit

struct CloudFamily: Identifiable, Equatable {
    let location: CloudLocation
    let name: String
    var id: String { location.id }
}

enum AccountMembershipLockState: String, Codable, Equatable {
    case provisional
    case active
    case released
}

enum FamilyLifecycleState: String, Equatable {
    case active
    case deleting
    case deleted
}

struct AccountMembershipLock: Codable, Equatable {
    let householdID: UUID
    let attemptID: UUID
    var state: AccountMembershipLockState
    var expiresAt: Date
    var claimBinding: String?
    var ownerAuthorityBinding: String? = nil
}

enum AccountMembershipLockReleaseReason: Equatable {
    case expiredProvisional
    case confirmedFamilyDeletion
    case confirmedMembershipRevocation
    case ownerSelfRelease
}

@MainActor
protocol AccountDataResetCloudBoundary {
    var accountGeneration: UInt64 { get }
    func accountDidChange()
    func participantID() async throws -> String
    func accountDataResetTargets(expectedParticipantID: String,
                                 expectedAccountGeneration: UInt64) async throws -> [CloudAccountResetTarget]
    func deleteAccountDataResetTarget(_ target: CloudAccountResetTarget,
                                      expectedParticipantID: String,
                                      expectedAccountGeneration: UInt64) async throws
}

extension AccountDataResetCloudBoundary {
    func requireAccountForReset(_ expectedParticipantID: String, generation: UInt64) async throws {
        try Task.checkCancellation()
        guard accountGeneration == generation else { throw HouseholdError.wrongAccount }
        let participant = try await participantID()
        guard accountGeneration == generation,
              participant == expectedParticipantID else { throw HouseholdError.wrongAccount }
        try Task.checkCancellation()
    }
}

/// Production uses the same boundary exercised by the in-memory server in tests.
@MainActor
protocol HouseholdTransport: AccountDataResetCloudBoundary {
    func participantID(forRoutineSync: Bool) async throws -> String
    var familyTransitionDiagnostics: FamilyTransitionDiagnostics { get }
    var accountGeneration: UInt64 { get }
    func accountMembershipLock() async throws -> AccountMembershipLock?
    func accountMembershipValidationTime(clientTime: Date) async throws -> Date
    func acquireAccountMembershipLock(householdID: UUID, attemptID: UUID,
                                      leaseDuration: TimeInterval, clientTime: Date) async throws
        -> AccountMembershipLock
    func replaceActiveRevokedAccountMembershipLock(
        householdID: UUID,
        revokedAttemptID: UUID,
        revokedClaimBinding: String,
        replacementAttemptID: UUID,
        expectedParticipantID: String,
        leaseDuration: TimeInterval,
        validatedAt: Date
    ) async throws -> AccountMembershipLock
    func activateAccountMembershipLock(householdID: UUID, attemptID: UUID,
                                       claimBinding: String, ownerAuthorityBinding: String,
                                       now: Date) async throws -> AccountMembershipLock
    func releaseAccountMembershipLock(householdID: UUID, attemptID: UUID, expectedParticipantID: String,
                                      now: Date) async throws -> Bool
    func releaseAccountMembershipLock(expectedLock: AccountMembershipLock, expectedParticipantID: String,
                                      reason: AccountMembershipLockReleaseReason,
                                      clientTime: Date, expectedAccountGeneration: UInt64) async throws -> Bool
    func membershipLocation(householdID: UUID) async throws -> CloudLocation?
    func createZone(for household: Household) async throws -> CloudLocation
    func discoverFamilies() async throws -> [CloudFamily]
    func invitationLocation(for url: URL) async throws -> CloudLocation
    func invitationLocation(for metadata: CKShare.Metadata) throws -> CloudLocation
    func hasAcceptedAccess(to location: CloudLocation) async throws -> Bool
    func accept(url: URL) async throws -> CloudLocation
    func accept(url: URL, expected location: CloudLocation) async throws
    func accept(metadata: CKShare.Metadata) async throws -> CloudLocation
    func accept(metadata: CKShare.Metadata, expected location: CloudLocation) async throws
    func leave(_ location: CloudLocation, expectedParticipantID: String) async throws
    func deleteFamilyData(at location: CloudLocation, expectedParticipantID: String) async throws
    func ensureFamilyLifecycleAuthority(householdID: UUID, expectedParticipantID: String) async throws
        -> FamilyLifecycleState
    func beginFamilyDeletion(householdID: UUID, expectedParticipantID: String) async throws
    func finalizeFamilyDeletion(householdID: UUID, expectedParticipantID: String) async throws
    func finalizeRecoveredFamilyDeletion(expectedLock: AccountMembershipLock,
                                         expectedParticipantID: String,
                                         expectedAccountGeneration: UInt64) async throws
    func familyLifecycleState(householdID: UUID, ownerAuthorityBinding: String,
                              expectedParticipantID: String) async throws -> FamilyLifecycleState?
    func publishMembershipRevocation(householdID: UUID, claimBinding: String,
                                     expectedParticipantID: String) async throws
    func membershipRevocationIsAuthoritative(householdID: UUID, claimBinding: String,
                                             ownerAuthorityBinding: String,
                                             expectedParticipantID: String) async throws -> Bool
    func fetch(from location: CloudLocation) async throws -> [HouseholdFact]
    func prepareActivitySubscription(in location: CloudLocation) async throws
    func upload(_ facts: [HouseholdFact], to location: CloudLocation) async throws
    func share(for location: CloudLocation, title: String) async throws -> CKShare
    func createInvitationAccess(for location: CloudLocation, title: String, role: UserRole) async throws -> CloudInvitationAccess
    func recoverInvitationAccess(participantID: String, from location: CloudLocation) async throws -> CloudInvitationAccess
    func revokeInvitationAccess(participantID: String, from location: CloudLocation) async throws
    func acceptedInvitationParticipantID(in location: CloudLocation) async throws -> String?
    func hasInvitationAccess(participantID: String, in location: CloudLocation) async throws -> Bool
    func invitationValidationTime(in location: CloudLocation, clientTime: Date) async throws -> Date
    func claimInvitation(_ facts: [HouseholdFact], in location: CloudLocation,
                         expectedParticipantID: String, expectedInvitationParticipantID: String,
                         expectedAccountGeneration: UInt64) async throws -> [HouseholdFact]
    func canWrite(to location: CloudLocation) async throws -> Bool
    func ownerTransitionPreflight(targetHouseholdID: UUID, localSession: DeviceSession,
                                  localFacts: [HouseholdFact], localPendingFactCount: Int) async
        -> OwnerTransitionPreflightSnapshot
    func childRecoveryPreflight(localSession: DeviceSession, localFacts: [HouseholdFact]) async
        -> ChildRecoveryPreflightSnapshot
}

extension HouseholdTransport {
    /// The surviving private lock identifies the original deletion generation after sandbox loss.
    /// Missing access alone never permits publication of terminal deletion proof.
    func requireRecoveredOwnerDeletion(
        expectedLock: AccountMembershipLock,
        expectedParticipantID: String,
        expectedAccountGeneration: UInt64
    ) async throws {
        let ownerBinding = AccountMembershipBinding.ownerAuthority(participantID: expectedParticipantID)
        guard expectedLock.state == .active || expectedLock.state == .released,
              expectedLock.claimBinding == AccountMembershipBinding.owner(householdID: expectedLock.householdID),
              expectedLock.ownerAuthorityBinding == nil || expectedLock.ownerAuthorityBinding == ownerBinding else {
            throw HouseholdError.accountMembershipConflict
        }
        try await requireAccountForReset(expectedParticipantID, generation: expectedAccountGeneration)
        let lock = try await accountMembershipLock()
        try await requireAccountForReset(expectedParticipantID, generation: expectedAccountGeneration)
        guard lock == expectedLock else { throw HouseholdError.accountMembershipConflict }
        let location = try await membershipLocation(householdID: expectedLock.householdID)
        try await requireAccountForReset(expectedParticipantID, generation: expectedAccountGeneration)
        guard location == nil else { throw HouseholdError.accountMembershipConflict }
        let currentLock = try await accountMembershipLock()
        try await requireAccountForReset(expectedParticipantID, generation: expectedAccountGeneration)
        guard currentLock == expectedLock else { throw HouseholdError.accountMembershipConflict }
    }
}
