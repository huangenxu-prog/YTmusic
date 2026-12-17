import KodaCore
import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(Player.self) private var player
    @State private var homePath: [Route] = []
    @State private var radioPath: [Route] = []
    @State private var libraryPath: [Route] = []
    @State private var searchPath: [Route] = []
    @Namespace private var playerTransition
    /// Now Playing's presentation, owned here rather than bound to the model: when the cover's
    /// binding comes from an @Observable model, the zoom out of the tab bar accessory finds no
    /// source view and falls back to a plain slide up (FB20772137, iOS 26.1 on). The model's
    /// `isNowPlayingPresented` mirrors it, for opening and closing from elsewhere.
    @State private var showsNowPlaying = false

    var body: some View {
        phone
    }

#if os(iOS)
    private var phone: some View {
        @Bindable var model = model
        return TabView(selection: $model.selectedTab) {
                Tab("Home", systemImage: "house.fill", value: AppTab.home) {
                    NavigationStack(path: $homePath) {
                        // A fresh Home for each profile: its own mix, picks and snapshot.
                        HomeView().id(model.roster.activeID).routeDestinations()
                    }
                }
                Tab("Radio", systemImage: "dot.radiowaves.left.and.right", value: AppTab.radio) {
                    NavigationStack(path: $radioPath) {
                        RadioView().routeDestinations()
                    }
                }
                Tab("Library", systemImage: "square.stack.fill", value: AppTab.library) {
                    NavigationStack(path: $libraryPath) {
                        LibraryView().routeDestinations()
                    }
                }
                Tab(value: AppTab.search, role: .search) {
                    NavigationStack(path: $searchPath) {
                        SearchView().routeDestinations()
                    }
                }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
        // iOS 27 made the automatic edge effect hard: an opaque band under the bars. A soft one
        // blurs content progressively instead. It applies to every scroll view below here.
        .scrollEdgeEffectStyle(.soft, for: .all)
        .modifier(MiniPlayerAccessory(isEnabled: !model.isSelectingSongs
                                      && player.current != nil) {
                MiniPlayer { showsNowPlaying = true }
                    .matchedTransitionSource(id: "player", in: playerTransition)
        })
        .fullScreenCover(isPresented: $showsNowPlaying) {
            NowPlayingView()
                .appEnvironment(model)
                .navigationTransition(.zoom(sourceID: "player", in: playerTransition))
        }
        .onChange(of: model.isNowPlayingPresented) { _, shown in showsNowPlaying = shown }
        .onChange(of: showsNowPlaying) { _, shown in model.isNowPlayingPresented = shown }
        // Now Playing opens already in the song's colours, rather than fading into them mid-zoom.
        .task(id: player.current?.artwork) { await model.nowPlayingPalette.load(player.current?.artwork) }
        .task {
            // Give launch rendering and initial account activation priority.
            await model.accountWork?.value
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled else { return }
            await player.warmRestoredSong()
        }
        .playlistPicker(whenOnTop: !showsNowPlaying)
        .sheet(isPresented: $model.isProfilePresented) { SettingsView().appEnvironment(model) }
        .onOpenURL { url in
            if !model.open(url) { model.linkError = "Koda can open links to YouTube and YouTube Music: songs, albums, playlists and artists." }
        }
        .alert("Couldn't Open Link", isPresented: Binding(get: { model.linkError != nil }, set: { if !$0 { model.linkError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.linkError ?? "")
        }
        .onChange(of: model.pendingRoute) { _, route in
            guard let route else { return }
            model.pendingRoute = nil
            switch model.selectedTab {
            case .home: homePath.append(route)
            case .radio: radioPath.append(route)
            case .library: libraryPath.append(route)
            case .search: searchPath.append(route)
            }
        }
    }
#endif
}

#if os(iOS)
/// The mini player as the tab bar's accessory; hidden while nothing is queued where the system allows it.
private struct MiniPlayerAccessory<Accessory: View>: ViewModifier {
    let isEnabled: Bool
    @ViewBuilder var accessory: () -> Accessory

    func body(content: Content) -> some View {
        if #available(iOS 26.1, *) {
            content.tabViewBottomAccessory(isEnabled: isEnabled, content: accessory)
        } else {
            content.tabViewBottomAccessory(content: accessory)
        }
    }
}
#endif
