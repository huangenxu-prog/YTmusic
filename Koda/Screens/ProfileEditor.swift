import KodaCore
import PhotosUI
import SwiftUI

// MARK: - Avatar editor

/// Choosing a drawn avatar: each option is drawn as the avatar it would make, so the row of
/// choices previews the result rather than naming it.
struct AvatarEditor: View {
    @Binding var avatar: KodaAvatar
    var swatch: CGFloat = 52
    @State private var rolls = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            row("Shape", count: KodaAvatar.shapes, selected: avatar.shapeIndex) { $0.shape = $1 }
            row("Colour", count: KodaAvatar.colors, selected: avatar.colorIndex, name: { KodaAvatar.colorways[$0].name }) { $0.color = $1 }
            row("Eyes", count: KodaAvatar.eyeStyles, selected: avatar.eyesIndex) { $0.eyes = $1 }
            row("Mouth", count: KodaAvatar.mouths, selected: avatar.mouthIndex) { $0.mouth = $1 }
            row("Extra", count: KodaAvatar.extras, selected: avatar.extraIndex, name: { $0 == 0 ? "None" : "Extra \($0)" }) { $0.extra = $1 }
            HStack {
                Toggle("Rosy Cheeks", isOn: $avatar.blush)
                    .fixedSize()
                Spacer()
                Button("Surprise Me", systemImage: "dice") {
                    rolls += 1
                    withAnimation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.7)) { avatar = .random() }
                }
                .buttonStyle(.glass)
                .sensoryFeedback(.impact(weight: .light), trigger: rolls)
            }
        }
    }

    private func row(_ title: String, count: Int, selected: Int, name: ((Int) -> String)? = nil,
                     _ apply: @escaping (inout KodaAvatar, Int) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(String(localized: String.LocalizationValue(title)))
                .font(.scaled(.subheadline).weight(.semibold))
                .foregroundStyle(.secondary)
            ScrollView(.horizontal) {
                HStack(spacing: 10) {
                    ForEach(0..<count, id: \.self) { index in
                        let option = { var a = avatar; apply(&a, index); return a }()
                        Button {
                            withAnimation(.snappy(duration: 0.2)) { apply(&avatar, index) }
                        } label: {
                            KodaAvatarView(avatar: option, size: swatch)
                                .padding(4)
                                .overlay {
                                    Circle().strokeBorder(Color.accentColor, lineWidth: 2.5)
                                        .opacity(index == selected ? 1 : 0)
                                }
                                .contentShape(.circle)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(name?(index) ?? "\(title) \(index + 1)") of \(count)")
                        .accessibilityAddTraits(index == selected ? .isSelected : [])
                    }
                }
                .padding(.vertical, 2)
            }
            .scrollIndicators(.hidden)
            .sensoryFeedback(.selection, trigger: selected)
        }
    }
}

// MARK: - Editing a profile

/// One profile's name and picture, its account, and deleting it. A Form, shown in a sheet on
/// the iPhone; the Mac's Settings has its own pane with the same parts.
struct ProfileEditorView: View {
    let profileID: UUID
    var showsAccount = true
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var avatar = KodaAvatar()
    @State private var photo: PhotosPickerItem?
    @State private var confirmSignOut = false

    private var profile: KodaProfile? { app.roster.profile(profileID) }

    var body: some View {
        NavigationStack {
            if let profile {
                form(profile)
            }
        }
        .onAppear {
            guard let profile else { return }
            name = profile.name
            avatar = profile.avatar
        }
    }

    private func form(_ profile: KodaProfile) -> some View {
        Form {
            Section {
                VStack(spacing: 12) {
                    ProfileAvatar(profile: profile, size: 112)
                        .animation(.snappy, value: profile)
                    TextField("Name", text: $name)
                        .font(.scaled(.title2).weight(.semibold))
                        .multilineTextAlignment(.center)
                        .textContentType(.name)
                        .submitLabel(.done)
                        .onSubmit(saveName)
                    Text(profile.subtitle)
                        .font(.scaled(.subheadline))
                        .foregroundStyle(profile.isExpired ? .red : .secondary)
                }
                .frame(maxWidth: .infinity)
                .listRowBackground(Color.clear)
            }

            Section("Picture") {
                Picker("Picture", selection: Binding(get: { profile.picture }, set: { choose($0, for: profile) })) {
                    Text("Koda Face").tag(KodaProfile.Picture.drawn)
                    Text("Photo").tag(KodaProfile.Picture.photo)
                    if profile.accountPhoto != nil { Text("Google").tag(KodaProfile.Picture.account) }
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
                switch profile.picture {
                case .drawn:
                    AvatarEditor(avatar: $avatar)
                        .padding(.vertical, 6)
                case .photo:
                    PhotosPicker(app.profilePhotos.photo(for: profile) == nil ? "Choose Photo…" : "Choose Another Photo…",
                                 selection: $photo, matching: .images)
                case .account:
                    Text("Your Google account's picture. It changes when you change it on Google.")
                        .font(.scaled(.footnote))
                        .foregroundStyle(.secondary)
                }
            }

            if showsAccount { AccountSection(profile: profile, confirmSignOut: $confirmSignOut) }

        }
        .navigationTitle("Edit Profile")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done", systemImage: "checkmark") {
                    saveName()
                    dismiss()
                }
            }
        }
        .onChange(of: avatar) { _, avatar in app.roster.update(profileID) { $0.avatar = avatar } }
        .onChange(of: photo) { _, item in
            guard let item else { return }
            Task {
                let data = try? await item.loadTransferable(type: Data.self)
                app.profilePhotos.setPhoto(data, for: profileID)
                photo = nil
            }
        }
    }

    private func saveName() {
        app.roster.update(profileID) { $0.name = name.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    private func choose(_ picture: KodaProfile.Picture, for profile: KodaProfile) {
        app.roster.update(profileID) { $0.picture = picture }
    }
}

/// The profile's YouTube Music account: signing in, the account it is signed in to, and
/// signing out, which keeps the profile and everything in it on this device.
struct AccountSection: View {
    let profile: KodaProfile
    @Binding var confirmSignOut: Bool
    @Environment(AppModel.self) private var app

    var body: some View {
        Section {
            if profile.isSignedIn {
                LabeledContent("YouTube Music", value: profile.handle ?? profile.displayName)
                if profile.isExpired {
                    NavigationLink("Sign In Again") { YouTubeSignInView(into: profile.id) }
                } else if profile.id == app.roster.activeID {
                    Button {
                        app.syncAccount(force: true)
                    } label: {
                        LabeledContent("Sync Library Now") {
                            if app.isSyncingAccount { ProgressView() }
                        }
                    }
                    .disabled(app.isSyncingAccount)
                }
                Toggle("Add Plays to YouTube History", isOn: Binding(
                    get: { profile.sendsPlaysToYouTube },
                    set: { on in app.roster.update(profile.id) { $0.sendsPlaysToYouTube = on } }))
                Button("Sign Out…", role: .destructive) { confirmSignOut = true }
            } else {
                NavigationLink("Sign In to YouTube Music") { YouTubeSignInView(into: profile.id) }
            }
        } header: {
            Text("Account")
        } footer: {
            Text(profile.isSignedIn
                 ? String(localized: "Home and your library follow your YouTube Music account. With YouTube history on, songs you play for 15 seconds appear in your history on YouTube Music and shape its recommendations; nothing is sent while Koda's listening history is off.")
                 : String(localized: "Sign in to bring your YouTube Music likes, playlists and Home to this profile. Everything already here stays."))
        }
        .confirmationDialog("Sign out of YouTube Music?", isPresented: $confirmSignOut, titleVisibility: .visible) {
            Button("Sign Out", role: .destructive) { app.signOut(profile.id) }
        } message: {
            Text("“\(profile.displayName)” stays on this device with its likes, playlists and history.")
        }
    }
}
