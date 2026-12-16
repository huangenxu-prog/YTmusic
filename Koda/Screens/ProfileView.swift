import KodaCore
import PhotosUI
import SwiftUI

/// The listener's page: who they are on this phone and what they have been playing.
struct ProfileView: View {
    @Environment(AppModel.self) private var app
    @Environment(Library.self) private var library
    @Environment(\.dismiss) private var dismiss
    @State private var editing = false
    @State private var showsSettings = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 28) {
                    header
                    VStack(alignment: .leading, spacing: 12) {
                        SectionHeader(title: "Profiles")
                        ProfilesGrid()
                    }
                    .padding(.horizontal, 20)
                }
                .padding(.vertical, 12)
            }
            .background { ProfileGlow() }
            .routeDestinations()
            .navigationTitle("Profile")
            .scrollEdgeEffectStyle(.soft, for: .all)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Settings", systemImage: "gearshape") { showsSettings = true }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark") { dismiss() }
                }
            }
            #endif
            .sheet(isPresented: $showsSettings) { SettingsView().appEnvironment(app) }
            .sheet(isPresented: $editing) { ProfileEditorView(profileID: app.roster.activeID).appEnvironment(app) }
        }
    }

    // MARK: Header

    private var header: some View {
        let profile = app.roster.active
        return VStack(spacing: 12) {
            Button { editing = true } label: {
                ProfileAvatar(profile: profile, size: 112)
                    .overlay(alignment: .bottomTrailing) {
                        Image(systemName: "pencil")
                            .font(.scaled(.footnote).weight(.semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 32, height: 32)
                            .glassEffect(.regular.interactive(), in: .circle)
                    }
                    .shadow(color: .black.opacity(0.2), radius: 16, y: 8)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Edit Profile")

            VStack(spacing: 2) {
                Text(profile.displayName).font(.scaled(.title).bold())
                Text(profile.subtitle)
                    .font(.scaled(.subheadline).weight(.medium))
                    .foregroundStyle(profile.isExpired ? .red : .secondary)
            }

        }
        .frame(maxWidth: .infinity)
        .padding(.top, 8)
    }
}

/// A soft wash of the accent colour behind the profile header.
private struct ProfileGlow: View {
    var body: some View {
        RadialGradient(colors: [Color.accentColor.opacity(0.35), .clear], center: .top, startRadius: 0, endRadius: 420)
            .frame(height: 460)
            .frame(maxHeight: .infinity, alignment: .top)
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}
