import KodaCore
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// The profiles' photos, read once and kept in memory, keyed by profile and photo version so a
/// new photo is never shown as the old one.
@MainActor
@Observable
final class ProfilePhotos {
    private let roster: ProfileRoster
    @ObservationIgnored private var cache: [UUID: (version: Int, image: PlatformImage?)] = [:]

    init(roster: ProfileRoster) {
        self.roster = roster
    }

    func photo(for profile: KodaProfile) -> PlatformImage? {
        if let hit = cache[profile.id], hit.version == profile.photoVersion { return hit.image }
        let image = (try? Data(contentsOf: roster.photoFile(for: profile.id))).flatMap(PlatformImage.init(data:))
        cache[profile.id] = (profile.photoVersion, image)
        return image
    }

    /// Store a photo for the profile, shrunk to a square 512 pixels wide; nil removes it and
    /// the profile goes back to its drawn avatar (or its account's picture).
    func setPhoto(_ data: Data?, for id: UUID) {
        guard let profile = roster.profile(id) else { return }
        let file = roster.photoFile(for: id)
        guard let data, let squared = PlatformImages.squareJPEG(data, maxSide: 512) else {
            try? FileManager.default.removeItem(at: file)
            roster.update(id) {
                $0.picture = profile.accountPhoto != nil ? .account : .drawn
                $0.photoVersion += 1
            }
            return
        }
        try? squared.write(to: file, options: .atomic)
        roster.update(id) {
            $0.picture = .photo
            $0.photoVersion += 1
        }
    }
}

/// A profile's picture: its photo, its account's picture, or its drawn avatar, which also
/// stands in while an account picture loads. An account that needs signing in again is ringed
/// in red here, so it shows from the toolbar too.
struct ProfileAvatar: View {
    let profile: KodaProfile
    var size: CGFloat
    var showsAlert = true
    @Environment(AppModel.self) private var app

    var body: some View {
        picture
            .frame(width: size, height: size)
            .overlay {
                if showsAlert, profile.isExpired {
                    Circle().strokeBorder(.red, lineWidth: max(1.5, size * 0.06))
                        .padding(-max(1.5, size * 0.06))
                }
            }
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private var picture: some View {
        switch profile.picture {
        case .photo:
            if let image = app.profilePhotos.photo(for: profile) {
                Circle().fill(.quaternary)
                    .overlay { Image(platformImage: image).resizable().scaledToFill() }
                    .clipShape(.circle)
            } else {
                KodaAvatarView(avatar: profile.avatar, size: size)
            }
        case .account:
            if let url = profile.accountPhoto {
                KodaAvatarView(avatar: profile.avatar, size: size)
                    .overlay { AccountPhoto(url: url, size: size) }
            } else {
                KodaAvatarView(avatar: profile.avatar, size: size)
            }
        case .drawn:
            KodaAvatarView(avatar: profile.avatar, size: size)
        }
    }
}

/// An account's picture from Google, faded in over the drawn avatar once it has loaded.
private struct AccountPhoto: View {
    let url: URL
    let size: CGFloat
    @Environment(\.displayScale) private var scale
    @State private var image: PlatformImage?

    var body: some View {
        ZStack {
            if let image {
                Image(platformImage: image).resizable().scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(.circle)
                    .transition(.opacity)
            }
        }
        .task(id: url) {
            let pixels = Int((size * scale).rounded(.up))
            let source = Artwork(url: url).url(pixels: max(pixels, 96))
            if let hit = ImagePipeline.shared.cached(source, pixels: pixels) {
                image = hit
                return
            }
            let loaded = await ImagePipeline.shared.image(source, pixels: pixels)
            withAnimation(.easeOut(duration: 0.2)) { image = loaded }
        }
    }
}

/// The active profile's picture.
struct AvatarView: View {
    @Environment(AppModel.self) private var app
    var size: CGFloat

    var body: some View {
        ProfileAvatar(profile: app.roster.active, size: size)
    }
}

struct ProfileToolbarButton: View {
    @Environment(AppModel.self) private var app
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            AvatarView(size: 32)
        }
        .accessibilityLabel("Profile and Settings, \(app.roster.active.displayName)")
    }
}

extension KodaProfile {
    /// What the profile is, in a line under its name.
    var subtitle: String {
        if isExpired { return String(localized: "Sign in again") }
        switch kind {
        case .youtube: return handle ?? "YouTube Music"
        case .device: return Platform.isMac ? String(localized: "On this Mac") : String(localized: "On this iPhone")
        }
    }

    var symbol: String { kind == .youtube ? "person.crop.circle.badge.checkmark" : "person.crop.circle" }
}
