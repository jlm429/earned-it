import SwiftUI

struct ResponsibilityRow: View {
    @Environment(HouseholdStore.self) private var store
    let chore: DailyChore
    let actor: FamilyMember
    @State private var choosingRotationBehavior = false
    @State private var confirmingNotNeeded = false
    @State private var feedback = 0
    @MotionPreference private var reduceMotion

    var body: some View {
        SectionCard(tint: chore.isNotNeeded ? AppTheme.info : chore.isFullyComplete ? AppTheme.success : nil) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top) {
                    CategoryBadge(category: chore.configuration.category)
                        .accessibilityIdentifier("category-\(chore.configuration.title.accessibilitySlug)")
                    Spacer(minLength: 8)
                    if chore.isFullyComplete && !chore.isNotNeeded {
                        Image(systemName: "checkmark.seal.fill")
                            .foregroundStyle(AppTheme.success).font(.title3)
                            .accessibilityHidden(true)
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(chore.displayTitle).font(.headline)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(statusLabel).font(.subheadline).foregroundStyle(AppTheme.secondaryText)
                        .accessibilityIdentifier("full-status-\(chore.configuration.title.accessibilitySlug)")
                }
                ChoreFlowLayout {
                    if !chore.isNotNeeded {
                        ForEach(chore.eligibleMembers) { member in
                            memberControl(member)
                        }
                    }
                }
                if !chore.configuration.notes.isEmpty {
                    Text(chore.configuration.notes).font(.subheadline).foregroundStyle(AppTheme.secondaryText)
                }
                SwapControls(chore: chore, actor: actor)
                if actor.role == .parent && !FamilyExtrasRules.nudgeTargets(for: chore).isEmpty {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        Button {
                            store.perform {
                                try store.nudge(choreID: chore.choreID, occurrenceID: chore.occurrenceID)
                                feedback += 1
                            }
                        } label: {
                            Label { Text(store.canNudge(chore) ? "Nudge" : "Nudge again soon")
                                .fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "bell.badge") }
                        }
                        .frame(minHeight: 44).buttonStyle(.bordered)
                        .disabled(!store.canNudge(chore))
                        .accessibilityValue(chore.assignmentNumber == nil ? "" : chore.displayTitle)
                        .accessibilityHint("Reminds children with unfinished work through Activity and enabled device notifications after sync. You can nudge again after one minute.")
                        .accessibilityIdentifier("nudge-\(chore.configuration.title.accessibilitySlug)")
                    }
                }
                if chore.eligibleMembers.isEmpty {
                    Text("No eligible children for this date.").font(.subheadline).foregroundStyle(AppTheme.secondaryText)
                }
                if actor.role == .parent && !chore.historicalContributions.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Earlier assignment history").font(.caption.weight(.semibold))
                            .foregroundStyle(AppTheme.secondaryText)
                        ForEach(chore.historicalContributions) { contribution in
                            historicalContributionLabel(contribution)
                        }
                    }
                }
                if canMarkNotNeeded {
                    Button("Not Needed Today", systemImage: "minus.circle") {
                        if chore.configuration.mode == .alternating {
                            choosingRotationBehavior = true
                        } else {
                            confirmingNotNeeded = true
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .accessibilityIdentifier("not-needed-\(chore.configuration.title.accessibilitySlug)")
                }
                if canRestoreRequirement {
                    Button("Restore Requirement", systemImage: "arrow.uturn.backward.circle") {
                        store.perform {
                            try store.restoreScheduledRequirement(
                                choreID: chore.choreID,
                                date: chore.day.date(in: store.calendar)
                            )
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .accessibilityIdentifier("restore-requirement-\(chore.configuration.title.accessibilitySlug)")
                }
            }
        }
        .confirmationDialog("What should happen to the next turn?", isPresented: $choosingRotationBehavior,
                            titleVisibility: .visible) {
            Button("Keep Turn") { markNotNeeded(rotation: .keepTurn) }
                .accessibilityIdentifier("keep-turn")
            Button("Advance Rotation") { markNotNeeded(rotation: .advanceRotation) }
                .accessibilityIdentifier("advance-rotation")
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Keep Turn leaves \(chore.turnOwner?.displayName ?? "this child") next. Advance Rotation uses this turn, so the following child is next.")
        }
        .confirmationDialog("Mark this chore Not Needed Today?", isPresented: $confirmingNotNeeded,
                            titleVisibility: .visible) {
            Button("Not Needed Today") { markNotNeeded() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("It will not count as completed or missed. Future scheduled dates stay the same.")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chore-\(chore.configuration.title.accessibilitySlug)")
        .sensoryFeedback(.success, trigger: feedback)
        .animation(reduceMotion ? nil : .smooth(duration: 0.28), value: chore.isFullyComplete)
    }

    private var completionLabel: String {
        if chore.eligibleMembers.isEmpty { return "No eligible children" }
        if chore.isFullyComplete {
            let status = chore.notNeededMembers.isEmpty ? "Complete" : "Accounted for"
            return chore.requiredMembers.isEmpty ? "Any one: \(status)" : status
        }
        return chore.requiredMembers.isEmpty ? "Any one child needed" : "\(chore.remainingMembers.count) still needed"
    }

    private var statusLabel: String {
        if chore.isNotNeeded { return "Not needed today" }
        guard let turn = chore.turnLabel(for: actor) else { return completionLabel }
        return chore.turnOwner == nil ? turn : "\(turn) · \(completionLabel)"
    }

    @ViewBuilder
    private func memberControl(_ member: FamilyMember) -> some View {
        let state = chore.state(for: member.id)
        let nextState: DailyStateKind = state == .done ? (chore.day == chore.today || actor.role == .child ? .unmarked : .missed) : .done
        let canChange = !store.cloudIsReadOnly && !store.cloudAccessBlocked
            && PermissionService.canSetState(actor: actor, target: member.id, chore: chore, state: nextState)
        if canChange {
            HStack(spacing: 6) {
                Button { update(member, state: nextState) } label: {
                    memberLabel(member, state: state)
                }
                .buttonStyle(PressFeedbackStyle())
                .accessibilityLabel("\(member.displayName), \(chore.displayTitle), \(state.rawValue)")
                .accessibilityValue(state.rawValue)
                .accessibilityHint(state == .done ? "Tap to undo completion." : "Tap to mark done.")
                .accessibilityAddTraits(state == .done ? .isSelected : [])
                .accessibilityIdentifier(stateIdentifier(for: member))
                .contextMenu { stateActions(for: member, excluding: state) }
                .accessibilityActions { stateActions(for: member, excluding: state) }
                Menu {
                    stateActions(for: member, excluding: state)
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 20, weight: .medium))
                        .frame(width: 44, height: 44)
                        .background(AppTheme.inset, in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("More states for \(member.displayName), \(chore.displayTitle)")
                .accessibilityHint("Choose another chore state.")
                .accessibilityIdentifier(stateMenuIdentifier(for: member))
            }
        } else {
            memberLabel(member, state: state)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(member.displayName), \(chore.displayTitle), \(state.rawValue)")
                .accessibilityValue("View only")
                .accessibilityIdentifier(stateIdentifier(for: member))
        }
    }

    private func memberLabel(_ member: FamilyMember, state: DailyStateKind) -> some View {
        HStack(spacing: 6) {
            Image(systemName: state.symbolName)
                .foregroundStyle(state.tint)
                .font(.title3)
                .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(compactName(member)).font(.subheadline.weight(.medium))
                if state == .notNeeded || state == .missed {
                    Text(state == .notNeeded ? "Not needed" : "Missed").font(.caption)
                }
            }
            .foregroundStyle(.primary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(minWidth: 44, minHeight: 44)
        .background(state.isAccountedFor ? state.tint.opacity(0.14) : AppTheme.inset,
                    in: RoundedRectangle(cornerRadius: 14))
        .contentShape(RoundedRectangle(cornerRadius: 14))
    }

    private func compactName(_ member: FamilyMember) -> String {
        let first = member.displayName.split(separator: " ").first.map(String.init) ?? member.displayName
        let matches = store.snapshot.members.filter {
            $0.displayName.split(separator: " ").first.map(String.init) == first
        }
        return matches.count == 1 ? first : member.displayName
    }

    private func historicalContributionLabel(_ contribution: HistoricalContribution) -> some View {
        HStack(spacing: 6) {
            Image(systemName: contribution.state.symbolName)
                .foregroundStyle(contribution.state.tint)
                .accessibilityHidden(true)
            Text("\(contribution.member.displayName): \(contribution.state.rawValue)").font(.caption)
        }
        .foregroundStyle(AppTheme.secondaryText)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(contribution.member.displayName), earlier assignment, \(contribution.state.rawValue)")
        .accessibilityValue("View only")
        .accessibilityIdentifier("history-\(chore.configuration.title.accessibilitySlug)-\(contribution.member.displayName.accessibilitySlug)")
    }

    @ViewBuilder
    private func stateActions(for member: FamilyMember, excluding currentState: DailyStateKind) -> some View {
        ForEach(DailyStateKind.allCases.filter { state in
            state != .notNeeded && state != currentState
                && PermissionService.canSetState(actor: actor, target: member.id, chore: chore, state: state)
        }) { state in
            Button(state.rawValue, systemImage: state.symbolName) { update(member, state: state) }
        }
    }

    private func update(_ member: FamilyMember, state: DailyStateKind) {
        store.perform {
            try store.setCompletion(choreID: chore.choreID, occurrenceID: chore.occurrenceID,
                                    memberID: member.id,
                                    date: chore.day.date(in: store.calendar), state: state)
            if state == .done { feedback += 1 }
        }
    }

    private func stateIdentifier(for member: FamilyMember) -> String {
        occurrenceIdentifier(
            base: "state-\(chore.configuration.title.accessibilitySlug)-\(member.displayName.accessibilitySlug)"
        )
    }

    private func stateMenuIdentifier(for member: FamilyMember) -> String {
        occurrenceIdentifier(
            base: "state-menu-\(chore.configuration.title.accessibilitySlug)-\(member.displayName.accessibilitySlug)"
        )
    }

    private func occurrenceIdentifier(base: String) -> String {
        guard let occurrenceID = chore.occurrenceID else { return base }
        return "\(base)-\(occurrenceID.uuidString.lowercased())"
    }

    private var canMarkNotNeeded: Bool {
        actor.role == .parent && chore.isScheduledOccurrence
            && chore.day == chore.today && !chore.isNotNeeded
            && chore.completedMembers.isEmpty
            && !store.cloudIsReadOnly && !store.cloudAccessBlocked
    }

    private var canRestoreRequirement: Bool {
        actor.role == .parent && chore.isScheduledOccurrence && chore.isNotNeeded
            && chore.day == chore.today
            && !store.cloudIsReadOnly && !store.cloudAccessBlocked
    }

    private func markNotNeeded(rotation: AlternatingSkipBehavior? = nil) {
        store.perform {
            try store.markOccurrenceNotNeeded(choreID: chore.id,
                                              date: chore.day.date(in: store.calendar),
                                              alternatingSkipBehavior: rotation)
        }
    }
}

/// Keeps names at their readable size and wraps whole controls before narrowing long text.
private struct ChoreFlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrangement(width: proposal.width, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = arrangement(width: bounds.width, subviews: subviews)
        for (index, frame) in result.frames.enumerated() {
            subviews[index].place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                                  proposal: ProposedViewSize(frame.size))
        }
    }

    private func arrangement(width: CGFloat?, subviews: Subviews) -> (size: CGSize, frames: [CGRect]) {
        let available = max(0, width ?? subviews.reduce(0) { $0 + $1.sizeThatFits(.unspecified).width + spacing })
        var frames: [CGRect] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let ideal = subview.sizeThatFits(.unspecified)
            let size = subview.sizeThatFits(ProposedViewSize(width: min(ideal.width, available), height: nil))
            if x > 0 && x + size.width > available {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            rowHeight = max(rowHeight, size.height)
            x += size.width + spacing
        }
        return (CGSize(width: available, height: y + rowHeight), frames)
    }
}

struct SharedDailyList: View {
    @Environment(HouseholdStore.self) private var store
    let actor: FamilyMember
    let date: Date

    private var chores: [DailyChore] {
        ChoreRules.visibleList(store.dailyList(on: date), to: actor)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeading(
                title: store.calendar.isDate(date, inSameDayAs: store.today) ? "Today’s Chores" : "Chores for This Day",
                systemImage: "checklist"
            )
            if chores.isEmpty {
                SectionCard(tint: AppTheme.success) {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: "leaf.circle.fill")
                            .font(.title2)
                            .foregroundStyle(AppTheme.success)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Nothing expected").font(.headline)
                            Text(actor.role == .parent
                                 ? "Configure a shared weekday list to get started."
                                 : "Enjoy your day. Your family’s list has nothing for you here.")
                                .font(.subheadline)
                                .foregroundStyle(AppTheme.secondaryText)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
                }
            } else {
                ForEach(chores) { chore in ResponsibilityRow(chore: chore, actor: actor) }
            }
        }
    }
}
