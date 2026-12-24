import SwiftUI

struct ParentDashboardView: View {
    @Environment(HouseholdStore.self) private var store
    @Environment(\.dynamicTypeSize) private var typeSize
    let parent: FamilyMember
    let today: Date

    private var chores: [DailyChore] {
        ChoreRules.visibleList(store.dailyList(on: today), to: parent)
    }

    var body: some View {
        ScrollViewReader { reader in
            dashboard(reader)
        }
        .background(AppTheme.canvas)
        .navigationTitle("Today")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink { FamilyManagementView(parent: parent) } label: { Label("Manage Family", systemImage: "person.3") }
                    .accessibilityIdentifier("family-management")
            }
        }
        .refreshable { await store.refresh() }
        .accessibilityIdentifier("parent-dashboard")
    }

    private func dashboard(_ reader: ScrollViewProxy) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                DailyOverviewCard(chores: chores, familyName: store.household?.name ?? "Your family") {
                    reader.scrollTo("weekly-progress", anchor: .top)
                }
                if typeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 8) { management; history }
                } else {
                    HStack(spacing: 12) { management; history }
                }
                ChoreSyncStatus()
                if let review = store.assignmentReview,
                   store.snapshot.orderedFacts.contains(where: { $0.id == review.id }) {
                    SectionCard(tint: AppTheme.warning) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("\(review.title) · \(AppCalendar.displayDay(review.day, calendar: store.calendar))")
                                .font(.headline)
                            Text(review.explanation).font(.subheadline)
                            NavigationLink("Review History") { ChoreHistoryView(ending: review.day) }
                                .frame(minHeight: 44)
                            Button("Dismiss") { store.assignmentReview = nil }
                                .frame(minHeight: 44)
                        }
                    }
                }
                HomeColumns {
                    VStack(alignment: .leading, spacing: 20) {
                        FamilyChoresView()
                        OutstandingChoresView()
                    }
                } secondary: {
                    ParentWeeklyProgressView(parent: parent, today: today)
                        .id("weekly-progress")
                }
                SharedDailyList(actor: parent, date: today)
            }
            .padding(16)
            .frame(maxWidth: 1120)
            .frame(maxWidth: .infinity)
        }
    }

    private var management: some View {
        NavigationLink { WeekdayListsView() } label: {
            Label("Manage Chores", systemImage: "checklist")
                .frame(maxWidth: .infinity, minHeight: 26)
        }
        .buttonStyle(.borderedProminent).controlSize(.large)
        .tint(AppTheme.heroHighlight)
        .accessibilityIdentifier("weekday-lists-link")
    }

    private var history: some View {
        NavigationLink { ChoreHistoryView() } label: {
            Label("History", systemImage: "clock.arrow.circlepath")
                .frame(minHeight: 26)
        }
        .buttonStyle(.bordered).controlSize(.large)
        .accessibilityLabel("Chore History")
        .accessibilityIdentifier("chore-history-link")
    }
}

/// Summarizes the visible daily list without changing retained historical outcomes.
struct DailyOverviewCard: View {
    let chores: [DailyChore]
    var familyName = "Your family"
    let showWeek: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    private var required: [DailyChore] { chores.filter { !$0.isNotNeeded && !$0.eligibleMembers.isEmpty } }
    private var complete: Int { required.filter(\.isFullyComplete).count }

    var body: some View {
        Group {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 12) { summary; ring }
            } else {
                HStack(spacing: 16) { summary; Spacer(minLength: 0); ring }
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(HeroSurface())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("daily-overview")
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 8) {
            FeatureHeading(title: "THE DAILY PICTURE", systemImage: "sun.max")
            Text(familyName)
                .font(.system(.title2, design: .rounded, weight: .bold))
                .foregroundStyle(AppTheme.heroText).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("parent-profile-header")
            Text(required.isEmpty ? "No chores expected for this day." : "\(complete) of \(required.count) chores accounted for")
                .font(.subheadline).foregroundStyle(AppTheme.heroSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Button(action: showWeek) {
                Label("Weekly progress", systemImage: "chart.bar.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppTheme.heroText)
                    .frame(minHeight: 44)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("jump-to-week")
        }
    }

    private var ring: some View {
        ProgressRing(completed: complete, total: required.count)
    }
}
