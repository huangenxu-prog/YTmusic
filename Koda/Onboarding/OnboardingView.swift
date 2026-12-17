import KodaCore
import SwiftUI

struct OnboardingView: View {
    enum Start: Identifiable {
        case taste, genres
        var id: Self { self }
    }

    enum Page: Hashable {
        case genres, deck, done
    }

    let start: Start
    @State private var taste: TasteModel
    @State private var preview: TastePreview
    @State private var path: [Page] = []
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss

    init(start: Start, music: YouTubeMusic, library: Library) {
        self.start = start
        _taste = State(initialValue: TasteModel(music: music, library: library))
        _preview = State(initialValue: TastePreview(music: music))
    }

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                switch start {
                case .taste: TasteArtistsPage(taste: taste, next: { path.append(.genres) }, skip: finish)
                case .genres: TasteGenresPage(taste: taste, next: finish, skip: finish, editingOnly: true)
                }
            }
            .navigationDestination(for: Page.self) { page in
                switch page {
                case .genres:
                    TasteGenresPage(taste: taste, next: {
                        path.append(taste.picked.isEmpty && taste.genres.isEmpty ? .done : .deck)
                    }, skip: finish)
                case .deck:
                    TasteDeckPage(taste: taste, preview: preview, next: { path.append(.done) }, skip: finish)
                case .done:
                    OnboardingDonePage(taste: taste, finish: finish)
                }
            }
        }
        .task { if start == .taste { await taste.start() } }
        .frame(minWidth: Platform.isMac ? 560 : nil, minHeight: Platform.isMac ? 680 : nil)
    }

    private func finish() {
        preview.stop()
        // Home was built before these picks; build it again from them.
        if start == .taste { Task { await app.loadHome(app.home) } }
        dismiss()
    }
}

// MARK: - Done

private struct OnboardingDonePage: View {
    let taste: TasteModel
    let finish: () -> Void
    @State private var appeared = false

    var body: some View {
        VStack(spacing: 18) {
            Spacer()
            Image(systemName: "checkmark.seal.fill")
                .font(.scaledSystem(size: 72))
                .foregroundStyle(.tint)
                .symbolRenderingMode(.hierarchical)
                .symbolEffect(.bounce, value: appeared)
                .accessibilityHidden(true)
            Text("Taste Updated")
                .font(.scaled(.largeTitle).bold())
            Text(summary)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Spacer()
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .safeAreaBar(edge: .bottom) {
            OnboardingButton("Done", action: finish)
        }
        .navigationBarBackButtonHidden()
        .onAppear { appeared = true }
    }

    private var summary: String {
        var parts: [String] = []
        if !taste.picked.isEmpty { parts.append(taste.picked.count == 1 ? String(localized: "1 artist") : String(localized: "\(taste.picked.count) artists")) }
        if !taste.genres.isEmpty { parts.append(taste.genres.count == 1 ? String(localized: "1 genre") : String(localized: "\(taste.genres.count) genres")) }
        if taste.kept > 0 { parts.append(taste.kept == 1 ? String(localized: "1 song") : String(localized: "\(taste.kept) songs")) }
        guard !parts.isEmpty else { return String(localized: "Home fills in as you listen. You can pick artists any time in Settings.") }
        return String(localized: "Home is built from \(ListFormatter.localizedString(byJoining: parts)), and gets better the more you listen.")
    }
}

// MARK: - Shared

/// The one prominent way on at the foot of a page.
struct OnboardingButton: View {
    let title: String
    let action: () -> Void

    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(String(localized: String.LocalizationValue(title))).font(.scaled(.headline)).frame(maxWidth: .infinity)
        }
        .buttonStyle(.glassProminent)
        .controlSize(.extraLarge)
        .padding(.horizontal, 32)
        .padding(.bottom, 8)
        .frame(maxWidth: 520)
    }
}

/// A page's title and what it asks, at the top of its scroll view.
struct OnboardingHeader: View {
    let title: String
    let detail: String

    var body: some View {
        VStack(spacing: 8) {
            Text(String(localized: String.LocalizationValue(title)))
                .font(.scaled(.largeTitle).bold())
                .multilineTextAlignment(.center)
            Text(String(localized: String.LocalizationValue(detail)))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 24)
        .padding(.top, 8)
        .frame(maxWidth: .infinity)
    }
}
