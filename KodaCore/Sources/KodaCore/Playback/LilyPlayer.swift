import Foundation
import MediaPlayer
import Observation
import YTMCore
import YTMAudio
import YTMPlayback

/// Compatibility facade: Koda views keep their original models and controls, while
/// YTMKit owns resolution, decoding, playback, its queue, prefetch and recovery.
@MainActor @Observable
public final class LilyPlayer {
    public typealias Phase = Player.Phase
    public typealias Mixing = Player.Mixing
    public typealias Transitions = Player.Transitions
    public typealias TimeAnchor = Player.TimeAnchor

    public private(set) var current: Song?
    public private(set) var upcoming: [QueueItem] = []
    public private(set) var phase: Phase = .idle
    public private(set) var wantsToPlay = false
    public private(set) var isBuffering = false
    public private(set) var duration: TimeInterval = 0
    public private(set) var timeAnchor = TimeAnchor(position: 0, date: .distantPast, rate: 0)
    // Lily's engine performs transitions; Koda's old mixing badge has no equivalent
    // public plan metadata. Do not fabricate a transition from wall clock time.
    public var mixing: Mixing? { nil }

    @ObservationIgnored public var audioStore: AudioStore?
    @ObservationIgnored public var onSongStarted: ((Song) -> Void)?
    @ObservationIgnored public var onListened: ((Song, TimeInterval) -> Void)?
    @ObservationIgnored public var onItemStarted: ((QueueItem) -> Void)?
    @ObservationIgnored public var onItemHeard: ((QueueItem, TimeInterval) -> Void)?
    @ObservationIgnored public var isUnwanted: ((Song) -> Bool)?
    @ObservationIgnored public var artworkLoader: (@MainActor (URL) async -> MPMediaItemArtwork?)?
    @ObservationIgnored public var animatedArtworkLoader: (@MainActor (Song) async -> [String: MPMediaItemAnimatedArtwork])?

    public let music: YouTubeMusic
    @ObservationIgnored private let api: YTMCore.YTMusic
    @ObservationIgnored private let audio: YTMAudio.AudioPlayer
    @ObservationIgnored private let engine: YTMPlayback.PlayerController
    @ObservationIgnored private let settings = YTMPlayback.SettingsStore.shared
    @ObservationIgnored private var startup: Task<Void, Never>?
    @ObservationIgnored private var commands: Task<Void, Never>?
    @ObservationIgnored private var monitor: Task<Void, Never>?
    @ObservationIgnored private var messages: Task<Void, Never>?
    @ObservationIgnored private var originals: [String: Song] = [:]
    @ObservationIgnored private var occurrenceIDs: [Int: UUID] = [:]
    @ObservationIgnored private var lastHeard: (UUID, Double, Date)?
    @ObservationIgnored private var startedOccurrence: UUID?
    @ObservationIgnored private var errorMessage: String?
    @ObservationIgnored private var account: AccountSession?
    @ObservationIgnored private var accountError: String?

    public init(music: YouTubeMusic, storageDirectory: URL? = nil) {
        self.music = music
        let api = YTMCore.YTMusic(auth: YTMCore.GoogleAuth.transient())
        let audio = YTMAudio.AudioPlayer(proxy: { _ in })
        self.api = api
        self.audio = audio
        self.engine = YTMPlayback.PlayerController(api: api, audio: audio)
        startup = Task { [weak self] in
            guard let self else { return }
            await self.refreshAccount(notify: false)
            await self.engine.start()
            // Account watch reporting remains with the original app.
            self.settings.value.youtubeHistory = false
            self.sync()
        }
        messages = Task { [weak self, toasts = engine.toasts] in
            for await message in toasts {
                guard let self else { return }
                // The controller also reports non-fatal notices; don't stop sound for these.
                self.errorMessage = message
                self.sync()
            }
        }
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.sync()
                try? await Task.sleep(for: .milliseconds(self.wantsToPlay ? 250 : 800))
            }
        }
    }

    isolated deinit {
        startup?.cancel()
        commands?.cancel()
        monitor?.cancel()
        messages?.cancel()
    }

    public var autoplay: Bool {
        get { settings.value.autoplay }
        set { settings.value.autoplay = newValue }
    }
    public var normalizesVolume: Bool {
        get { settings.value.normalise != .off }
        set { settings.value.normalise = newValue ? .normal : .off }
    }
    public var cachesWhileStreaming: Bool {
        get { settings.value.audioCacheBytes > 0 }
        set { settings.value.audioCacheBytes = newValue ? 500_000_000 : 0 }
    }
    public var crossfades: Bool {
        get { settings.value.crossfade }
        set { settings.value.crossfade = newValue }
    }
    public var crossfadeDuration: TimeInterval {
        get { settings.value.crossfadeSeconds }
        set { settings.value.crossfadeSeconds = newValue }
    }
    public var autoMix: Bool {
        get { settings.value.automix }
        set { settings.value.automix = newValue }
    }
    public var transitions: Transitions {
        get { autoMix ? .autoMix : crossfades ? .crossfade : .off }
        set {
            settings.value.automix = newValue == .autoMix
            settings.value.crossfade = newValue == .crossfade
        }
    }
    public var equalizer: EqualizerPreset {
        get {
            guard settings.value.equaliserEnabled else { return .off }
            return EqualizerPreset.allCases.first { $0.gains == settings.value.equaliserGains } ?? .off
        }
        set {
            settings.value.equaliserGains = newValue.gains
            settings.value.equaliserEnabled = newValue != .off
        }
    }
    public var unmeteredQuality: StreamQuality {
        get { settings.value.quality == .high ? .high : .dataSaver }
        set { settings.value.quality = newValue == .high ? .high : .low }
    }
    public var meteredQuality: StreamQuality {
        get { settings.value.meteredQuality == .high ? .high : .dataSaver }
        set { settings.value.meteredQuality = newValue == .high ? .high : .low }
    }
    public var isShuffled: Bool { settings.value.shuffle != .off }
    public var repeatMode: RepeatMode { RepeatMode(rawValue: settings.value.repeatMode.rawValue) ?? .off }
    public var isMuted: Bool {
        get { settings.value.muted }
        set { settings.value.muted = newValue }
    }
    public var volume: Float = 1 {
        didSet { audio.fade = min(1, max(0, volume)) }
    }
    public var stopsAtEndOfSong: Bool {
        get { engine.sleepTimer == .endOfSong }
        set { engine.setSleepTimer(newValue ? .endOfSong : nil) }
    }

    public func warmRestoredSong() async { await startup?.value }
    public func position(at date: Date = Date()) -> TimeInterval {
        engine.currentTime
    }

    public func play(_ songs: [Song], startAt index: Int = 0, shuffled: Bool = false) {
        guard songs.indices.contains(index) else { return }
        let tracks = remember(songs)
        enqueue { player in
            player.engine.setShuffle(shuffled ? .on : .off)
            player.engine.play(tracks, startAt: index, shuffle: shuffled)
        }
    }
    public func startRadio(from song: Song) {
        let track = remember([song])[0]
        enqueue { $0.engine.startRadio(from: track) }
    }
    public func playNext(_ songs: [Song]) {
        let tracks = remember(songs)
        enqueue { $0.engine.playNext(tracks) }
    }
    public func addToQueue(_ songs: [Song]) {
        let tracks = remember(songs)
        enqueue { $0.engine.addToQueue(tracks) }
    }
    public func togglePlayPause(from source: String = "unnamed caller") { enqueue { $0.engine.togglePlayPause() } }
    public func resume() { enqueue { $0.engine.setPaused(false) } }
    public func pause(from source: String = "unnamed caller") { enqueue { $0.engine.setPaused(true) } }
    public func next() { enqueue { $0.engine.next() } }
    public func previous() { enqueue { $0.engine.previous() } }
    public func seek(to seconds: TimeInterval) { enqueue { $0.engine.seek(to: seconds) } }
    public func skip(by seconds: TimeInterval) { enqueue { $0.engine.skip(by: seconds) } }
    public func setShuffle(_ on: Bool) { enqueue { $0.engine.setShuffle(on ? .on : .off) } }
    public func cycleRepeat() { enqueue { $0.engine.cycleRepeat() } }
    public func setRepeat(_ mode: RepeatMode) {
        enqueue { $0.engine.setRepeat(YTMCore.RepeatMode(rawValue: mode.rawValue) ?? .off) }
    }
    public func jump(to id: UUID) {
        enqueue { player in
            guard let index = player.index(for: id) else { return }
            player.engine.jump(to: index)
        }
    }
    public func remove(_ id: UUID) {
        enqueue { player in
            guard let index = player.index(for: id) else { return }
            player.engine.removeFromQueue(atOffsets: IndexSet(integer: index))
        }
    }
    public func moveUpcoming(fromOffsets source: IndexSet, toOffset destination: Int) {
        enqueue { player in
            let base = (player.engine.queue.currentIndex ?? -1) + 1
            player.engine.moveQueue(fromOffsets: IndexSet(source.map { $0 + base }), toOffset: destination + base)
        }
    }
    public func clearUpcoming() { enqueue { $0.engine.clearUpcoming() } }
    public func jumpToTransition(lead: TimeInterval = 10) {
        seek(to: max(0, duration - crossfadeDuration - lead))
    }
    public func persistQueueNow() { engine.persistSession() }

    private func enqueue(_ action: @escaping @MainActor (LilyPlayer) -> Void) {
        let previous = commands
        commands = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            await self.startup?.value
            guard !Task.isCancelled else { return }
            self.errorMessage = nil
            await self.refreshAccount()
            guard self.accountError == nil else {
                self.phase = .failed(self.accountError ?? "Account unavailable")
                return
            }
            action(self)
            self.sync()
        }
    }

    /// Only the existing app's explicitly authorized session is shared. Never import an
    /// unrelated Lily account; signed-out playback stays signed out.
    private func refreshAccount(notify: Bool = true) async {
        let active = await music.accounts.active
        if active?.profileID == account?.profileID && active?.cookies == account?.cookies { return }
        if account?.profileID != active?.profileID { engine.setPaused(true) }
        for login in await api.auth.accounts { await api.auth.remove(login.id) }
        account = active
        accountError = nil
        if let active {
            let cookies = active.cookies.cookies.compactMap {
                HTTPCookie(properties: [.name: $0.name, .value: $0.value, .domain: ".youtube.com", .path: "/", .secure: "TRUE"])
            }
            do { try await api.auth.signIn(cookies: cookies) }
            catch { accountError = error.localizedDescription; engine.setPaused(true) }
        }
        if notify { await engine.accountDidChange() }
    }

    /// Called by the host once its profile activation finishes.
    public func accountChanged() async {
        await startup?.value
        await refreshAccount()
        sync()
    }

    private func remember(_ songs: [Song]) -> [YTMCore.Track] {
        songs.map { song in
            originals[song.id] = song
            return Self.track(song)
        }
    }
    static func track(_ song: Song) -> YTMCore.Track {
        let artists = song.artists.isEmpty && !song.artistLine.isEmpty ? [ArtistRef(id: nil, name: song.artistLine)] : song.artists
        return YTMCore.Track(id: song.id, title: song.title,
            artists: artists.map { YTMCore.ArtistRef(id: $0.id, name: $0.name) },
            album: song.album.map { YTMCore.AlbumRef(id: $0.id, name: $0.title) },
            duration: song.duration.flatMap { $0.isFinite && $0 >= 0 && $0 < Double(Int.max) ? Int($0) : nil },
            thumbnail: song.artwork?.url.absoluteString, isVideo: song.isVideo)
    }
    private func song(_ track: YTMCore.Track) -> Song {
        if let original = originals[track.id] { return original }
        return Song(id: track.id, title: track.title, artistLine: track.artistNames,
                    artists: track.artists.map { ArtistRef(id: $0.id, name: $0.name) },
                    album: track.album.map { AlbumRef(id: $0.id, title: $0.name) },
                    duration: track.duration.map(Double.init),
                    artwork: track.thumbnail.flatMap { URL(string: $0) }.map { Artwork(url: $0) },
                    isVideo: track.isVideo)
    }
    private func occurrence(_ entry: YTMPlayback.Queue<YTMCore.Track>.Entry) -> QueueItem {
        let id = occurrenceIDs[entry.id] ?? UUID()
        occurrenceIDs[entry.id] = id
        return QueueItem(song: song(entry.item), id: id)
    }
    private func index(for id: UUID) -> Int? {
        engine.queue.entries.firstIndex { occurrenceIDs[$0.id] == id }
    }

    private func sync() {
        let queue = engine.queue
        let ids = Set(queue.entries.map(\.id))
        occurrenceIDs = occurrenceIDs.filter { ids.contains($0.key) }
        let item = queue.currentIndex.map { occurrence(queue.entries[$0]) }
        let next = Array(queue.entries.dropFirst((queue.currentIndex ?? -1) + 1)).map { occurrence($0) }
        let song = engine.current.map { self.song($0) }
        if current != song { current = song }
        if upcoming != next { upcoming = next }
        if wantsToPlay != engine.isPlaying { wantsToPlay = engine.isPlaying }
        if isBuffering != engine.isBuffering { isBuffering = engine.isBuffering }
        if duration != engine.duration { duration = engine.duration }
        let nextPhase: Phase
        if let accountError { nextPhase = .failed(accountError) }
        else if current == nil { nextPhase = .idle }
        else if engine.isBuffering { nextPhase = .loading }
        else if engine.stream != nil { nextPhase = .ready }
        else if let errorMessage, !engine.isPlaying { nextPhase = .failed(errorMessage) }
        else { nextPhase = .loading }
        if phase != nextPhase { phase = nextPhase }
        let now = Date()
        let position = engine.currentTime
        let sounding = wantsToPlay && phase == .ready && !isBuffering
        if sounding || timeAnchor.rate != 0 || timeAnchor.position != position {
            timeAnchor = TimeAnchor(position: position, date: now, rate: sounding ? 1 : 0)
        }
        if sounding, let item {
            if startedOccurrence != item.id {
                startedOccurrence = item.id
                onSongStarted?(item.song)
                onItemStarted?(item)
            }
            if let last = lastHeard, last.0 == item.id {
                let elapsed = now.timeIntervalSince(last.2)
                let advanced = position - last.1
                if elapsed > 0, elapsed < 2, advanced > 0, advanced <= elapsed * 1.6 {
                    onListened?(item.song, advanced)
                    onItemHeard?(item, advanced)
                }
            }
            lastHeard = (item.id, position, now)
        } else { lastHeard = nil }
    }
}
