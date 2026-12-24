import SwiftUI

struct ChoreHistoryView: View {
    @Environment(HouseholdStore.self) private var store
    @State private var selectedEnd: CivilDay?
    @State private var outstandingOnly: Bool

    init(ending: CivilDay? = nil, outstandingOnly: Bool = false) {
        _selectedEnd = State(initialValue: ending)
        _outstandingOnly = State(initialValue: outstandingOnly)
    }

    private var end: CivilDay { min(selectedEnd ?? store.day, store.day) }
    private var first: CivilDay { store.household?.createdDay ?? store.day }
    private var start: CivilDay { max(first, end.adding(days: -6, calendar: store.calendar)) }

    var body: some View {
        let reviews = outstandingOnly ? [] : store.snapshot.assignmentReviews(through: store.day)
        let days = store.choreDays(ending: end).filter { day in
            outstandingOnly ? !day.outstanding.isEmpty
                : !day.chores.isEmpty || reviews.contains { $0.day == day.id }
        }
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if ChoreSyncStatus.isInline(in: store) { ChoreSyncStatus() }
                SectionCard {
                    VStack(alignment: .leading, spacing: 12) {
                        DatePicker("Through", selection: Binding(
                            get: { end.date(in: store.calendar) },
                            set: { selectedEnd = CivilDay($0, calendar: store.calendar) }
                        ), in: min(first, store.day).date(in: store.calendar)...store.today, displayedComponents: .date)
                        .accessibilityIdentifier("family-day")
                        HStack {
                            Button("Earlier", systemImage: "chevron.left") {
                                selectedEnd = end.adding(days: -7, calendar: store.calendar)
                            }
                            .disabled(start <= first)
                            .accessibilityIdentifier("history-earlier")
                            Spacer()
                            Button("Later", systemImage: "chevron.right") {
                                selectedEnd = min(store.day, end.adding(days: 7, calendar: store.calendar))
                            }
                            .disabled(end >= store.day)
                            .accessibilityIdentifier("history-later")
                        }
                        .buttonStyle(.bordered).controlSize(.large)
                        Toggle("Outstanding and missed only", isOn: $outstandingOnly)
                            .accessibilityIdentifier("outstanding-only")
                    }
                }
                if days.isEmpty {
                    Text(outstandingOnly ? "No outstanding chores for these dates." : "No chores for these dates.")
                        .foregroundStyle(AppTheme.secondaryText)
                }
                ForEach(days) { day in
                    SectionHeading(title: AppCalendar.displayDay(day.id, calendar: store.calendar), systemImage: "calendar")
                    if outstandingOnly {
                        ForEach(day.outstanding) { item in
                            SectionCard { OutstandingChoreRow(item: item) }
                        }
                    } else if let parent = store.selectedMember {
                        ForEach(reviews.filter { $0.day == day.id }) { review in
                            SectionCard(tint: AppTheme.warning) {
                                VStack(alignment: .leading, spacing: 6) {
                                    Label(review.title, systemImage: "arrow.triangle.branch").font(.headline)
                                    Text(review.explanation).font(.subheadline)
                                }
                            }
                        }
                        ForEach(day.chores) { chore in
                            ResponsibilityRow(chore: chore, actor: parent)
                        }
                    }
                }
            }
            .padding(16).frame(maxWidth: 700).frame(maxWidth: .infinity)
        }
        .background(AppTheme.canvas)
        .choreSyncInset(in: store)
        .navigationTitle("Chore History")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await store.refresh() }
        .accessibilityIdentifier("chore-history")
    }
}
