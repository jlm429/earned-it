import SwiftUI

struct FamilyChoresView: View {
    @Environment(HouseholdStore.self) private var store

    @State private var addingChore = false

    var body: some View {
        let chores = store.familyChores
        VStack(alignment: .leading, spacing: 10) {
            SectionHeading(title: "Family Chores", systemImage: "person.2")
            SectionCard {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(chores.prefix(3)) { assignment in
                        ViewThatFits(in: .horizontal) {
                            HStack {
                                summary(assignment).fixedSize(horizontal: true, vertical: true)
                                Spacer(minLength: 10)
                                action(assignment)
                            }
                            VStack(alignment: .leading, spacing: 8) {
                                summary(assignment)
                                action(assignment)
                            }
                        }
                        Divider()
                    }
                    NavigationLink {
                        AsNeededConfigurationView()
                    } label: {
                        Label("All As Needed Chores", systemImage: "list.bullet")
                            .frame(minHeight: 44)
                    }
                    .accessibilityIdentifier("home-as-needed")
                    Divider()
                    Button {
                        addingChore = true
                    } label: {
                        Label("Add Chore", systemImage: "plus").frame(minHeight: 44)
                    }
                    .accessibilityIdentifier("home-add-chore")
                }
            }
        }
        .sheet(isPresented: $addingChore) {
            ResponsibilityFormView(weekday: .monday, schedulingMode: .asNeeded)
        }
    }

    private func summary(_ assignment: AsNeededAssignment) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(assignment.displayTitle).font(.headline)
            Text(assignment.label).font(.subheadline).foregroundStyle(AppTheme.secondaryText)
            if let open = assignment.open, open.day < store.day {
                Text(AppCalendar.displayDay(open.day, calendar: store.calendar))
                    .font(.caption).foregroundStyle(AppTheme.warning)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("assignment-\(assignment.revision.title.accessibilitySlug)")
    }

    @ViewBuilder
    private func action(_ assignment: AsNeededAssignment) -> some View {
        if let open = assignment.open {
            if open.day < store.day {
                NavigationLink("Review") { ChoreHistoryView(ending: open.day) }
                    .accessibilityLabel(assignment.displayTitle == assignment.revision.title ? "Review" : "Review \(assignment.displayTitle)")
                    .buttonStyle(.bordered).controlSize(.large)
            }
        } else {
            AssignChoreButton(assignment: assignment, title: "Assign")
        }
    }
}

struct AssignChoreButton: View {
    @Environment(HouseholdStore.self) private var store
    let assignment: AsNeededAssignment
    let title: String
    @State private var assigning = false

    var body: some View {
        Button {
            guard !assigning else { return }
            assigning = true
            Task {
                defer { assigning = false }
                do { try await store.makeAsNeededChoreAvailable(choreID: assignment.id, expected: assignment) }
                catch { store.errorMessage = error.userFacingDescription }
            }
        } label: {
            Text(title).frame(minHeight: 26)
        }
        .buttonStyle(.borderedProminent).controlSize(.large)
        .tint(AppTheme.heroHighlight)
        .disabled(assigning || assignment.members.isEmpty || store.cloudIsReadOnly || store.cloudAccessBlocked)
        .accessibilityLabel("\(title), \(assignment.revision.title), \(assignment.label)")
        .accessibilityIdentifier("make-available-\(assignment.revision.title.accessibilitySlug)")
    }
}

struct OutstandingChoresView: View {
    @Environment(HouseholdStore.self) private var store

    var inList = false
    @State private var expanded = false
    @State private var loaded: OutstandingChoresQuery?
    @State private var list = OutstandingChoreList(items: [])

    var body: some View {
        let query = store.outstandingQuery
        let ready = loaded != nil && loaded == query
        let loading = loaded == nil || loaded?.snapshot.household?.id != query?.snapshot.household?.id
        let title = !loading ? "Outstanding Chores (\(list.items.count))" : "Outstanding Chores"
        Group {
            if inList {
                Section(title) {
                    content(loading: loading, ready: ready)
                    NavigationLink("All Outstanding & Missed") { ChoreHistoryView(outstandingOnly: true) }
                        .accessibilityIdentifier("all-outstanding")
                }
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    SectionHeading(title: title, systemImage: "checklist")
                        .accessibilityIdentifier("outstanding-heading")
                    SectionCard {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            content(loading: loading, ready: ready)
                        }
                    }
                }
            }
        }
        .task(id: query) {
            guard let query, query != loaded else { return }
            let updated = await query.load()
            guard !Task.isCancelled else { return }
            list = updated
            loaded = query
        }
    }

    @ViewBuilder
    private func content(loading: Bool, ready: Bool) -> some View {
        if loading || (!ready && list.items.isEmpty) {
            ProgressView("Loading chores")
        } else if list.items.isEmpty {
            Label("All caught up.", systemImage: "checkmark.circle")
                .foregroundStyle(AppTheme.success)
                .accessibilityIdentifier("outstanding-empty")
        } else {
            ForEach(expanded ? list.items[...] : list.preview) { item in
                if !inList && item.id != list.items.first?.id { Divider() }
                OutstandingChoreRow(item: item)
            }
            if list.remainingCount > 0 {
                Button {
                    expanded.toggle()
                } label: {
                    Label(expanded ? "Show Less" : "Show \(list.remainingCount) More",
                          systemImage: expanded ? "chevron.up" : "chevron.down")
                        .frame(minHeight: 44)
                }
                .accessibilityIdentifier("toggle-outstanding")
            }
        }
    }
}

struct OutstandingChoreRow: View {
    @Environment(HouseholdStore.self) private var store
    let item: OutstandingChore
    var showsTitle = true

    private var date: String {
        item.chore.day == store.day ? "Today" : AppCalendar.displayDay(item.chore.day, calendar: store.calendar)
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                summary.fixedSize(horizontal: true, vertical: true)
                Spacer(minLength: 8)
                completion
            }
            VStack(alignment: .leading, spacing: 6) { summary; completion }
        }
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 3) {
            if showsTitle { Text(item.chore.displayTitle).font(.headline) }
            Text(item.anyOne ? "\(item.member.displayName) · Any one child" : item.member.displayName)
                .font(.subheadline)
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Image(systemName: item.excused ? "minus.circle" : item.overdue ? "clock.badge.exclamationmark" : "circle")
                    .accessibilityHidden(true)
                Text("\(item.status) · \(date)")
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(item.overdue && !item.excused ? AppTheme.danger : AppTheme.secondaryText)
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }

    private var completion: some View {
        Button {
            store.perform { try store.completeOutstanding(item) }
        } label: {
            Label("Done", systemImage: "checkmark")
                .labelStyle(.titleAndIcon).fixedSize(horizontal: true, vertical: false).frame(minHeight: 26)
        }
        .buttonStyle(.bordered).controlSize(.large)
        .disabled(store.cloudIsReadOnly || store.cloudAccessBlocked)
        .accessibilityLabel("Mark \(item.chore.displayTitle) done for \(item.member.displayName), \(date)")
        .accessibilityIdentifier("complete-\(item.chore.configuration.title.accessibilitySlug)-\(item.member.displayName.accessibilitySlug)-\(item.chore.day)-\(item.chore.id)")
    }
}
