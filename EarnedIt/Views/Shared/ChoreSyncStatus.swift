import SwiftUI

struct ChoreSyncStatus: View {
    @Environment(HouseholdStore.self) private var store

    var body: some View {
        if Self.isVisible(in: store) {
            VStack(alignment: .leading, spacing: 8) {
                if let message = statusMessage {
                    Label(message, systemImage: store.syncFeedback.canRetry ? "exclamationmark.icloud" : "icloud")
                        .font(.footnote).foregroundStyle(AppTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("sync-status")
                }
                if !store.rejectedChanges.isEmpty {
                    Text("\(store.rejectedChanges.count) changes are saved on this device but not shared. Ask a parent to review access, then retry.")
                        .font(.caption).foregroundStyle(AppTheme.secondaryText)
                        .accessibilityIdentifier("rejected-changes")
                }
                if store.syncFeedback.canRetry || !store.rejectedChanges.isEmpty || store.cloudIsReadOnly {
                    Button("Retry", systemImage: "arrow.clockwise") {
                        Task { await store.refresh() }
                    }
                    .controlSize(.large).buttonStyle(.bordered)
                    .accessibilityIdentifier("retry-sync")
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(AppTheme.inset, in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private var statusMessage: String? {
        if let warning = store.syncFeedback.warning { return warning }
        if store.cloudIsReadOnly { return HouseholdError.readOnly.errorDescription }
        return store.syncFeedback.message(hasChanges: store.pendingCount > 0)
    }

    static func isVisible(in store: HouseholdStore) -> Bool {
        store.session.location != nil && (store.syncFeedback.stage != .silent
            || store.syncFeedback.warning != nil || store.cloudAccessBlocked
            || store.cloudIsReadOnly || !store.rejectedChanges.isEmpty)
    }
}
