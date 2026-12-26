import SwiftUI

struct WeekdayListsView: View {
    @Environment(HouseholdStore.self) private var store
    var body: some View {
        List {
            if ChoreSyncStatus.isInline(in: store) { ChoreSyncStatus() }
            Section {
                NavigationLink("Chore History") { ChoreHistoryView() }
                    .accessibilityIdentifier("chore-history-link")
                NavigationLink("As Needed Chores") { AsNeededConfigurationView() }
                    .accessibilityIdentifier("as-needed-chores")
            }
            OutstandingChoresView(inList: true)
            Section {
                ForEach(store.household?.weekdayLists ?? []) { list in
                    NavigationLink { WeekdayConfigurationView(weekday: list.weekday) } label: {
                        HStack(spacing: 14) {
                            Image(systemName: "calendar")
                                .foregroundStyle(AppTheme.accent)
                                .frame(width: 36, height: 36)
                                .background(AppTheme.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                                .accessibilityHidden(true)
                            Text(list.weekday.title).font(.headline)
                        }.padding(.vertical, 4)
                    }
                        .accessibilityIdentifier("weekday-\(list.weekday.rawValue)")
                }
            } header: {
                Text("Scheduled")
            } footer: {
                Text("One shared recurring list per weekday. Completions are kept by date and person.")
            }
        }
        .themedListBackground()
        .choreSyncInset(in: store)
        .navigationTitle("Manage Chores")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("weekday-lists")
    }
}

struct AsNeededConfigurationView: View {
    @Environment(HouseholdStore.self) private var store
    @State private var addingChore = false
    @State private var editing: ChoreRevision?
    @State private var deleting: ChoreRevision?
    @State private var updating = false
    @State private var actionNotice: String?
    @State private var withdrawing: DailyChore?

    enum Action {
        case skip(AsNeededAssignment)
        case withdraw(DailyChore)

        @MainActor
        func perform(in store: HouseholdStore) async -> String? {
            do {
                switch self {
                case .skip(let assignment):
                    try await store.skipNextAlternatingChildAfterRefreshing(expected: assignment)
                case .withdraw(let chore):
                    guard let id = chore.occurrenceID else { throw HouseholdError.unavailableDay }
                    try await store.withdrawAsNeededOccurrenceAfterRefreshing(choreID: chore.choreID, occurrenceID: id)
                }
                return nil
            } catch {
                let guidance = (error as? HouseholdError)?.errorDescription ?? "Check the assignment and try again."
                switch self {
                case .skip(let assignment):
                    return "Couldn’t skip \(assignment.names) for “\(assignment.revision.title)”. \(guidance)"
                case .withdraw(let chore):
                    return "Couldn’t withdraw “\(chore.displayTitle)”. \(guidance)"
                }
            }
        }
    }

    private func run(_ action: Action) {
        guard !updating else { return }
        updating = true
        actionNotice = nil
        Task {
            actionNotice = await action.perform(in: store)
            updating = false
            if let actionNotice { AccessibilityNotification.Announcement(actionNotice).post() }
        }
    }

    var body: some View {
        let projection = ChoreProjection(snapshot: store.snapshot, today: store.day)
        let groups = store.asNeededGroups(projection: projection)
        List {
            if ChoreSyncStatus.isInline(in: store) { ChoreSyncStatus() }
            Section("Open Assignments") {
                if groups.open.isEmpty { Text("No open assignments.").foregroundStyle(.secondary) }
                ForEach(groups.open) { occurrence in
                    choreRow(occurrence.configuration, projection: projection, occurrence: occurrence)
                }
            }
            Section("Available to Assign") {
                if groups.available.isEmpty { Text("No chores available to assign.").foregroundStyle(.secondary) }
                ForEach(groups.available) { chore in
                    choreRow(chore, projection: projection)
                }
            }
            if !groups.unavailable.isEmpty {
                Section("No Eligible Children Today") {
                    ForEach(groups.unavailable) { chore in
                        choreRow(chore, projection: projection)
                    }
                }
            }
            if !groups.upcoming.isEmpty {
                Section("Starts Tomorrow") {
                    ForEach(groups.upcoming) { chore in
                        choreRow(chore, projection: projection)
                    }
                }
            }
            Section {
                Button("Add Chore", systemImage: "plus") { addingChore = true }
                    .accessibilityIdentifier("add-as-needed-chore")
            } footer: {
                Text("Each availability is kept separately. Completion advances an alternating turn, withdrawal keeps it, and Skip uses one turn without credit.")
            }
        }
        .themedListBackground()
        .safeAreaInset(edge: .bottom) {
            if let actionNotice {
                HStack {
                    Label(actionNotice, systemImage: "exclamationmark.triangle")
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("as-needed-action-notice")
                    Spacer(minLength: 8)
                    Button {
                        self.actionNotice = nil
                    } label: {
                        Image(systemName: "xmark").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Dismiss notice")
                }
                .padding(.leading).padding(.vertical, 8)
                .background(.regularMaterial)
            }
        }
        .choreSyncInset(in: store)
        .navigationTitle("All As Needed Chores")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $addingChore) { ResponsibilityFormView(weekday: .monday, schedulingMode: .asNeeded) }
        .sheet(item: $editing) { chore in ResponsibilityFormView(weekday: chore.weekday, existing: chore) }
        .alert(deleting.map { "Delete \"\($0.title)\"?" } ?? "Delete Chore?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        )) {
            Button("Delete", role: .destructive) {
                if let chore = deleting { store.perform { try store.deleteChore(chore.choreID) } }
                deleting = nil
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Deletion is immediate and cannot be undone. Already resolved history and allowance results are preserved.")
        }
        .confirmationDialog("Withdraw this availability?", isPresented: Binding(
            get: { withdrawing != nil }, set: { if !$0 { withdrawing = nil } }
        ), titleVisibility: .visible) {
            Button("Withdraw Availability", role: .destructive) {
                guard let occurrence = withdrawing else { return }
                withdrawing = nil
                run(.withdraw(occurrence))
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This records no completion and keeps the current alternating turn.")
        }
    }

    private func choreRow(_ chore: ChoreRevision, projection: ChoreProjection,
                          occurrence: DailyChore? = nil) -> some View {
        let accepted = projection.asNeeded(chore.choreID)
        let completedCount = accepted.completedCount(on: store.day)
        return VStack(alignment: .leading, spacing: 8) {
            Text(occurrence?.displayTitle ?? chore.title).font(.headline)
            Text(chore.mode.title).font(.subheadline).foregroundStyle(.secondary)
            if completedCount > 0 {
                Label("Completed \(completedCount) \(completedCount == 1 ? "time" : "times") today",
                      systemImage: "checkmark.circle.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppTheme.success)
            }
            if let occurrence {
                openControls(occurrence, canWithdraw: accepted.controlledOccurrenceID == occurrence.id)
            } else if let assignment = store.assignment(for: chore.choreID, projection: accepted),
                      !assignment.members.isEmpty {
                availableControls(assignment)
            }
            Menu {
                Button("Edit") { editing = store.managementRevision(for: chore.choreID) }
                Button("Delete Chore", role: .destructive) { deleting = store.managementRevision(for: chore.choreID) }
            } label: {
                Label("Manage Chore", systemImage: "ellipsis.circle").frame(minHeight: 44)
            }
            .buttonStyle(.borderless)
        }
        .padding(.vertical, 4)
    }

    private func openControls(_ occurrence: DailyChore, canWithdraw: Bool) -> some View {
        let items = occurrence.openContributions
        return Group {
            if items.isEmpty {
                Text(occurrence.eligibleMembers.isEmpty ? "No eligible children"
                     : occurrence.eligibleMembers.map(\.displayName).formatted(.list(type: .and)))
                    .font(.subheadline)
                Text(AppCalendar.displayDay(occurrence.day, calendar: store.calendar))
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(items) { item in
                OutstandingChoreRow(item: item, showsTitle: false)
            }
            Button("Withdraw Availability", systemImage: "xmark.circle") {
                withdrawing = occurrence
            }
            .buttonStyle(.bordered).controlSize(.large)
            .disabled(!canWithdraw || !occurrence.completedMembers.isEmpty || updating)
            .accessibilityLabel(occurrence.assignmentNumber == nil
                ? "Withdraw Availability" : "Withdraw Availability, \(occurrence.displayTitle)")
            .accessibilityIdentifier("withdraw-availability-\(occurrence.configuration.title.accessibilitySlug)")
            if !occurrence.completedMembers.isEmpty {
                Text("Correct completed contributions before withdrawing.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func availableControls(_ assignment: AsNeededAssignment) -> some View {
        let chore = assignment.revision
        return Group {
            Label(assignment.label, systemImage: "person.fill")
                .font(.subheadline.weight(.semibold))
                .accessibilityIdentifier("next-turn-\(chore.title.accessibilitySlug)")
            AssignChoreButton(assignment: assignment, title: "Assign")
                .disabled(updating)
            if chore.mode == .alternating, let next = assignment.members.first,
               ChoreRules.eligibleMembers(for: chore, on: store.day, snapshot: store.snapshot).count > 1 {
                Button("Skip \(next.displayName)", systemImage: "arrow.right.circle") {
                    run(.skip(assignment))
                }
                .buttonStyle(.bordered).controlSize(.large)
                .disabled(updating)
                .accessibilityIdentifier("skip-next-\(chore.title.accessibilitySlug)")
            }
        }
    }
}

private struct WeekdayConfigurationView: View {
    @Environment(HouseholdStore.self) private var store
    let weekday: Weekday
    @State private var addingChore = false
    @State private var editing: ChoreRevision?
    @State private var deleting: ChoreRevision?

    private var chores: [ChoreRevision] {
        Set(store.snapshot.revisions.map(\.choreID)).compactMap {
            store.managementRevision(for: $0)
        }.filter { $0.schedulingMode == .scheduled && $0.weekday == weekday && !$0.isArchived
            && !store.snapshot.isChoreDeleted($0.choreID, on: store.day) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    var body: some View {
        List {
            if ChoreSyncStatus.isInline(in: store) { ChoreSyncStatus() }
            Section {
                ForEach(chores) { chore in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(chore.title).font(.headline)
                        Text(chore.mode.title).font(.subheadline).foregroundStyle(.secondary)
                        if chore.effectiveDay > store.day {
                            Text("Starts tomorrow").font(.caption).foregroundStyle(.secondary)
                        }
                        HStack {
                            Button("Edit") { editing = chore }.buttonStyle(.bordered)
                            Button("Delete Chore", role: .destructive) { deleting = chore }.buttonStyle(.bordered)
                        }
                    }
                    .padding(.vertical, 4)
                }
                if chores.isEmpty { Text("No chores configured yet.").foregroundStyle(.secondary) }
                Button("Add Chore", systemImage: "plus") { addingChore = true }
                    .accessibilityIdentifier("add-responsibility")
            } footer: {
                Text("This list repeats every \(weekday.title). Edits start tomorrow. Deleted chores leave current lists immediately.")
            }
        }
        .themedListBackground()
        .choreSyncInset(in: store)
        .navigationTitle(weekday.title)
        .sheet(isPresented: $addingChore) { ResponsibilityFormView(weekday: weekday) }
        .sheet(item: $editing) { chore in ResponsibilityFormView(weekday: weekday, existing: chore) }
        .alert(deleting.map { "Delete \"\($0.title)\"?" } ?? "Delete Chore?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        )) {
            Button("Delete", role: .destructive) {
                if let chore = deleting { store.perform { try store.deleteChore(chore.choreID) } }
                deleting = nil
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Deletion is immediate and cannot be undone. Already resolved history and allowance results are preserved.")
        }
    }
}
