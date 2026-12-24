import SwiftUI

struct FamilyChoresView: View {
    @Environment(HouseholdStore.self) private var store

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
                        Label(chores.isEmpty ? "Set Up As Needed Chores" : "All As Needed Chores",
                              systemImage: "list.bullet")
                            .frame(minHeight: 44)
                    }
                    .accessibilityIdentifier("home-as-needed")
                }
            }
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

    var body: some View {
        let items = store.outstandingPreview
        VStack(alignment: .leading, spacing: 10) {
            SectionHeading(title: "Outstanding Chores", systemImage: "checklist")
            SectionCard {
                VStack(alignment: .leading, spacing: 12) {
                    if items.isEmpty {
                        Label("All caught up for the last seven days.", systemImage: "checkmark.circle")
                            .foregroundStyle(AppTheme.success)
                    }
                    ForEach(items) { item in
                        OutstandingChoreRow(item: item)
                        Divider()
                    }
                    NavigationLink {
                        ChoreHistoryView(outstandingOnly: true)
                    } label: {
                        Label("All Outstanding & Missed", systemImage: "clock.arrow.circlepath")
                            .frame(minHeight: 44)
                    }
                    .accessibilityIdentifier("all-outstanding")
                }
            }
        }
    }
}

struct OutstandingChoreRow: View {
    @Environment(HouseholdStore.self) private var store
    let item: OutstandingChore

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
            Text(item.chore.displayTitle).font(.headline)
            Text(item.anyOne ? "\(item.member.displayName) · Any one child" : item.member.displayName)
                .font(.subheadline)
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Image(systemName: item.missed ? "clock.badge.exclamationmark" : "circle")
                    .accessibilityHidden(true)
                Text("\(item.status) · \(date)")
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(item.missed ? AppTheme.warning : AppTheme.secondaryText)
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
