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
            Section("Outstanding Chores") {
                ForEach(store.outstandingPreview) { item in
                    OutstandingChoreRow(item: item).padding(.vertical, 4)
                }
                NavigationLink("All Outstanding & Missed") { ChoreHistoryView(outstandingOnly: true) }
                    .accessibilityIdentifier("all-outstanding")
            }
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

    private func hasEligibleChildrenToday(_ chore: ChoreRevision) -> Bool {
        !ChoreRules.eligibleMembers(for: chore, on: store.day, snapshot: store.snapshot).isEmpty
    }

    var body: some View {
        let projection = ChoreProjection(snapshot: store.snapshot, today: store.day)
        let chores = store.managedAsNeededChores(projection: projection)
        List {
            if ChoreSyncStatus.isInline(in: store) { ChoreSyncStatus() }
            Section {
                ForEach(chores) { chore in
                    VStack(alignment: .leading, spacing: 8) {
                        let accepted = projection.asNeeded(chore.choreID)
                        let assignment = store.assignment(for: chore.choreID, projection: accepted)
                        let open = accepted.openOccurrence.flatMap { occurrence in
                            ChoreRules.dailyList(day: occurrence.day, projection: projection).first {
                                $0.occurrenceID == occurrence.id
                            }
                        }
                        Text(open?.displayTitle ?? chore.title).font(.headline)
                        Text(chore.mode.title).font(.subheadline).foregroundStyle(.secondary)
                        if chore.effectiveDay > store.day {
                            Text("Starts tomorrow").font(.caption).foregroundStyle(.secondary)
                        }
                        let completedCount = accepted.completedCount(on: store.day)
                        if completedCount > 0 {
                            Label("Completed \(completedCount) \(completedCount == 1 ? "time" : "times") today",
                                  systemImage: "checkmark.circle.fill")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.green)
                        }
                        if let occurrence = open {
                            let owner = occurrence.turnOwner?.displayName
                            let openDay = AppCalendar.displayDay(occurrence.day, calendar: store.calendar)
                            let availability = occurrence.day == store.day ? "Available Now"
                                : "Available since \(openDay)"
                            Label("\(availability)\(owner.map { " for \($0)" } ?? "")",
                                  systemImage: "circle.dotted")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.blue)
                            ForEach(occurrence.outstanding) { item in
                                OutstandingChoreRow(item: item)
                            }
                            Button("Withdraw Availability", systemImage: "xmark.circle") {
                                withdrawing = occurrence
                            }
                            .buttonStyle(.bordered)
                            .disabled(!occurrence.completedMembers.isEmpty || updating)
                            .accessibilityLabel(occurrence.assignmentNumber == nil
                                ? "Withdraw Availability" : "Withdraw Availability, \(occurrence.displayTitle)")
                            .accessibilityIdentifier("withdraw-availability-\(chore.title.accessibilitySlug)")
                            if !occurrence.completedMembers.isEmpty {
                                Text("Correct completed contributions before withdrawing.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        } else if let assignment, assignment.open == nil {
                            if chore.mode == .alternating, let next = assignment.members.first {
                                Label("Whose Turn: \(next.displayName)", systemImage: "person.fill")
                                    .font(.subheadline.weight(.semibold))
                                    .accessibilityIdentifier("next-turn-\(chore.title.accessibilitySlug)")
                            }
                            AssignChoreButton(assignment: assignment,
                                title: completedCount > 0 ? "Make Available Again" : "Make Available")
                                .disabled(updating)
                            if chore.mode == .alternating,
                               let next = assignment.members.first,
                               Set(ChoreRules.eligibleMembers(for: chore, on: store.day,
                                                             snapshot: store.snapshot).map(\.id)).count > 1 {
                                Button("Skip \(next.displayName)", systemImage: "arrow.right.circle") {
                                    run(.skip(assignment))
                                }
                                .buttonStyle(.bordered)
                                .disabled(updating)
                                .accessibilityIdentifier("skip-next-\(chore.title.accessibilitySlug)")
                            }
                        }
                        if assignment != nil && open == nil && !hasEligibleChildrenToday(chore) {
                            Text("No eligible children today").font(.caption).foregroundStyle(.secondary)
                        }
                        Menu {
                            Button("Edit") {
                                editing = store.managementRevision(for: chore.choreID)
                            }.buttonStyle(.bordered)
                            Button("Delete Chore", role: .destructive) {
                                deleting = store.managementRevision(for: chore.choreID)
                            }.buttonStyle(.bordered)
                        } label: {
                            Label("Manage Chore", systemImage: "ellipsis.circle")
                        }
                    }
                    .padding(.vertical, 4)
                }
                if chores.isEmpty { Text("No as-needed chores yet.").foregroundStyle(.secondary) }
                Button("Add As Needed Chore", systemImage: "plus") { addingChore = true }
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
        .navigationTitle("As Needed")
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
