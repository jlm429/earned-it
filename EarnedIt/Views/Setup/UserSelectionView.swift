import SwiftUI

struct UserSelectionView: View {
    @Environment(HouseholdStore.self) private var store
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var invitationCode = ""
    @State private var redeeming = false
    @State private var scanning = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 24) {
                    Text("Who’s using Earned It?")
                        .font(.title.bold()).multilineTextAlignment(.center)
                    Text(store.household?.name ?? "Family").foregroundStyle(AppTheme.secondaryText)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: dynamicTypeSize.isAccessibilitySize ? 260 : 140), spacing: 16)], spacing: 16) {
                        ForEach(store.profiles) { member in
                            Button { store.perform { try store.selectProfile(member.id) } } label: {
                                VStack(spacing: 10) {
                                    AvatarView(user: member, size: 72)
                                    Text(member.displayName).font(.headline).foregroundStyle(.primary)
                                    Text(member.role.title).font(.subheadline).foregroundStyle(AppTheme.secondaryText)
                                }
                                .multilineTextAlignment(.center)
                                .padding(18).frame(maxWidth: .infinity, minHeight: 154)
                                .background(ThemedSurface(tint: member.role == .parent ? AppTheme.accent : AppTheme.success))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Continue as \(member.displayName), \(member.role.title)")
                            .accessibilityIdentifier("user-card-\(member.displayName.accessibilitySlug)")
                        }
                    }
                    if store.profiles.isEmpty {
                        invitationAccess
                    }
                    if ChoreSyncStatus.isVisible(in: store) { ChoreSyncStatus() }
                }
                .padding(20)
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
            }
            .refreshable { await store.refresh() }
            .background(AppTheme.canvas)
            .navigationTitle("Profiles")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink {
                        HouseholdSettingsView()
                    } label: {
                        Label("Settings", systemImage: "gearshape")
                    }
                    .accessibilityIdentifier("profile-settings")
                }
            }
            .sheet(isPresented: $scanning) {
                InvitationScannerSheet { payload in
                    if let credential = InvitationCredential(text: payload) { invitationCode = credential.code }
                    redeem(payload)
                }
            }
            .accessibilityIdentifier("profile-selection")
        }
    }

    private var invitationAccess: some View {
        SectionCard {
            VStack(alignment: .leading, spacing: 14) {
                Label("Finish joining", systemImage: "person.crop.circle.badge.checkmark")
                    .font(.title2.bold())
                Text("Enter or scan the one-time code a parent created for this profile. You cannot choose a different role or family member here.")
                TextField("XXXX-XXXX-XX", text: $invitationCode)
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .textContentType(.oneTimeCode)
                    .font(.body.monospaced())
                    .accessibilityIdentifier("connected-invitation-code")
                if store.currentRequest != nil {
                    Text("A request from an older app version is still pending. A parent can approve it, or send a new invitation code.")
                        .font(.footnote)
                        .foregroundStyle(AppTheme.secondaryText)
                }
                VStack(spacing: 10) {
                    Button("Use Invitation") { redeem(invitationCode) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .frame(maxWidth: .infinity)
                        .disabled(redeeming || InvitationCode.normalized(invitationCode) == nil)
                        .accessibilityIdentifier("redeem-connected-invitation")
                    Button("Scan", systemImage: "qrcode.viewfinder") { scanning = true }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                        .frame(maxWidth: .infinity)
                        .disabled(redeeming)
                }
                if redeeming { ProgressView("Checking invitation…") }
            }
        }
    }

    private func redeem(_ text: String) {
        guard !redeeming else { return }
        redeeming = true
        Task {
            defer { redeeming = false }
            do { try await store.redeemInvitation(text) }
            catch { store.errorMessage = error.localizedDescription }
        }
    }
}
