import CloudKit
import Observation

/// Only typed CloudKit information crosses the presentation boundary.
struct CloudFailure {
    @TaskLocal static var isRoutineSync = false
    static let storageMessage = "iCloud storage is full. Open Settings, tap your name, then iCloud to free up space. The family owner may also need to check their storage."
    private(set) var codes: Set<CKError.Code> = []
    private(set) var retryAfter: TimeInterval = 0

    init(_ error: Error) {
        collect(error as NSError, depth: 0)
    }

    private mutating func collect(_ error: NSError, depth: Int) {
        guard depth < 10 else { return }
        if error.domain == CKErrorDomain, let code = CKError.Code(rawValue: error.code) {
            codes.insert(code)
            if let delay = error.userInfo[CKErrorRetryAfterKey] as? NSNumber,
               delay.doubleValue.isFinite {
                retryAfter = max(retryAfter, delay.doubleValue)
            }
            if let partial = error.userInfo[CKPartialErrorsByItemIDKey] as? [AnyHashable: Error] {
                for nested in partial.values { collect(nested as NSError, depth: depth + 1) }
            }
        }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? Error {
            collect(underlying as NSError, depth: depth + 1)
        }
    }

    var blocksAccess: Bool {
        !codes.isDisjoint(with: [.notAuthenticated, .permissionFailure, .zoneNotFound, .userDeletedZone])
    }

    var isTemporary: Bool {
        !codes.isEmpty && codes.isSubset(of: [.partialFailure, .batchRequestFailed, .quotaExceeded,
            .networkFailure, .networkUnavailable, .requestRateLimited, .serviceUnavailable, .zoneBusy,
            .operationCancelled, .accountTemporarilyUnavailable, .internalError, .serverResponseLost])
    }

    var message: String? {
        if codes.contains(.quotaExceeded) { return Self.storageMessage }
        if codes.contains(.notAuthenticated) { return "Sign in to iCloud in Settings, then try again." }
        if blocksAccess { return "Check your iCloud account and ask the family owner to confirm your access." }
        return codes.isEmpty ? nil : "iCloud couldn’t finish this request. Please try again later."
    }
}

extension Error {
    var userFacingDescription: String { CloudFailure(self).message ?? localizedDescription }
}

/// One interval spans the debounce, network work and retries, including trailing passes.
@MainActor
@Observable
final class SyncFeedback {
    struct Timing {
        var indicator: Duration = .seconds(3)
        var waiting: Duration = .seconds(15)
        var delayed: Duration = .seconds(60)
        var initialRetry: TimeInterval = 3
    }

    enum Stage { case silent, syncing, waiting, delayed }
    private(set) var location: CloudLocation?
    private let timing: Timing
    private var timer: Task<Void, Never>?
    private(set) var stage = Stage.silent
    private(set) var warning: String?
    private var storageFull = false
    private(set) var retryAt: ContinuousClock.Instant?
    private var serverDelay: (deadline: ContinuousClock.Instant, error: Error)?
    private var attempts = 0

    init(timing: Timing) { self.timing = timing }

    var canRetry: Bool { warning != nil || stage == .delayed }

    func message(hasChanges: Bool) -> String? {
        if let warning {
            return storageFull && hasChanges
                ? warning + " Your changes are saved here. Sync will retry automatically."
                : warning
        }
        switch stage {
        case .silent: return nil
        case .syncing: return "Syncing…"
        case .waiting: return hasChanges ? "Changes saved locally. Waiting to sync." : "Waiting to sync."
        case .delayed: return hasChanges ? "Unable to sync. Changes saved on this device." : "Unable to sync."
        }
    }

    func begin(for location: CloudLocation) {
        if self.location != location { reset() }
        self.location = location
        guard timer == nil else { return }
        let start = ContinuousClock.now
        timer = Task { [weak self, timing] in
            for (delay, stage) in [(timing.indicator, Stage.syncing), (timing.waiting, .waiting),
                                   (timing.delayed, .delayed)] {
                do { try await Task.sleep(until: start + delay, clock: .continuous) } catch { return }
                guard !Task.isCancelled else { return }
                self?.stage = stage
            }
        }
    }

    var deferredError: Error? {
        guard let serverDelay, serverDelay.deadline > .now else { return nil }
        return serverDelay.error
    }

    func failed(_ error: Error) {
        let cloud = CloudFailure(error)
        let retryable = cloud.isTemporary || error is CancellationError
        if !retryable || cloud.codes.contains(.quotaExceeded) {
            storageFull = retryable && cloud.codes.contains(.quotaExceeded)
            warning = cloud.message ?? (error as? HouseholdError)?.errorDescription
                ?? "Unable to sync. Please try again later."
        }
        let now = ContinuousClock.now
        serverDelay = cloud.retryAfter > 0 ? (now + .seconds(cloud.retryAfter), error) : nil
        guard retryable else { retryAt = nil; return }
        let delay = min(300, timing.initialRetry * pow(2, Double(attempts)))
        attempts = min(attempts + 1, 12)
        retryAt = max(now + .seconds(delay), serverDelay?.deadline ?? now)
    }

    func reset() {
        location = nil
        timer?.cancel()
        timer = nil
        stage = .silent
        warning = nil
        storageFull = false
        serverDelay = nil
        retryAt = nil
        attempts = 0
    }
}
