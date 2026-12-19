import Foundation
import OSLog

enum ResolverDiagnostics {
    private static let logger = Logger(subsystem: "com.huangenxu.ytmusic", category: "PlaybackResolver")
    static func event(_ message: String) {
        logger.notice("\(message, privacy: .public)")
        trace(message)
    }
}

public enum StreamSource: String, Sendable, Hashable {
    case visionOS, independentExtractor, androidVR, iOS, vpsResolver, codaResolver, studioResolver

    var isShortLived: Bool { self == .codaResolver || self == .studioResolver }
}

public struct ResolvedStream: Sendable, Equatable {
    public var videoId: String
    public var url: URL
    /// The User-Agent of the client that resolved the URL; googlevideo binds a URL to its client.
    public var userAgent: String
    public var itag: Int
    public var contentLength: Int64?
    public var duration: TimeInterval?
    /// How far the track sits above YouTube's -14 LUFS target, when the format says.
    public var loudnessDb: Double?
    /// When googlevideo stops honouring the URL (its `expire` parameter).
    public var expiresAt: Date?
    /// The lighter format Data Saver picked: never kept as the song's file, which should be the best one.
    public var isDataSaver = false
    /// A progressive MP4 used only as the last playback fallback when no audio-only URL exists.
    public var isMuxed = false
    /// The resolver tier that produced this URL, used to rotate after a real playback failure.
    public var source: StreamSource = .visionOS

    func isFresh(at now: Date = Date()) -> Bool {
        guard let expiresAt else { return source != .studioResolver }
        return expiresAt.timeIntervalSince(now) > (source.isShortLived ? 4 : 10 * 60)
    }
}

/// How much audio to stream: YouTube's 128 kbps AAC, or its 48 kbps HE-AAC for metered networks.
public enum StreamQuality: String, CaseIterable, Sendable {
    case high, dataSaver
}

/// Resolves online audio in the configured provider order.
actor StreamResolver {
    private let session: URLSession
    private let identity: VisitorIdentity
    /// Both formats come from one `/player` answer, so both are kept and either is served.
    struct Choices: Sendable {
        var best: ResolvedStream
        var light: ResolvedStream

        func pick(_ quality: StreamQuality) -> ResolvedStream { quality == .high ? best : light }

        func freshPick(_ quality: StreamQuality, at now: Date = Date()) -> ResolvedStream? {
            let stream = pick(quality)
            return stream.isFresh(at: now) ? stream : nil
        }
    }

    private var cache: [String: Choices] = [:]
    private var inFlight: [String: (id: UUID, task: Task<Choices, Error>)] = [:]
    private var failedSources: [String: (Set<StreamSource>, Date)] = [:]
    private var providerConfiguration: [String] = []
    private var configurationGeneration = 0
    private var eligibility: [String: (Bool, Date)] = [:]
    private var checking: [String: Task<Bool, Never>] = [:]

    /// Return cached admissions first, then publish each completed successful check in source order.
    func eligibleSongs(_ songs: [Song], limit: Int = 16,
                       onProgress: (@MainActor @Sendable ([Song]) -> Void)? = nil) async -> [Song] {
        var seen = Set<String>()
        let candidates = Array(songs.filter { seen.insert($0.id).inserted }.prefix(limit))
        var ids = Set(candidates.filter { cachedEligibility($0.id) == true }.map(\.id))
        let pending = candidates.filter { cachedEligibility($0.id) == nil }
        if !Task.isCancelled { await onProgress?(songs.filter { ids.contains($0.id) }) }
        await withTaskGroup(of: (String, Bool).self) { group in
            for song in pending {
                group.addTask(priority: .utility) { (song.id, await self.isEligible(song)) }
            }
            for await (id, ok) in group {
                guard !Task.isCancelled else { group.cancelAll(); break }
                if ok, ids.insert(id).inserted {
                    await onProgress?(songs.filter { ids.contains($0.id) })
                }
            }
        }
        return songs.filter { ids.contains($0.id) }
    }

    private func cachedEligibility(_ id: String) -> Bool? {
        guard let value = eligibility[id], value.1 > Date() else { return nil }
        return value.0
    }

    private func isEligible(_ song: Song) async -> Bool {
        while !Task.isCancelled {
            if let cached = cachedEligibility(song.id) { return cached }
            if let existing = checking[song.id] { return await existing.value }
            if checking.count < 2 {
                let task = Task(priority: .utility) { [self] in
                    let ok: Bool
                    ok = (try? await resolve(song.id, song: song, freshPlaybackAttempt: true)) != nil
                    finishEligibility(song.id, ok: ok)
                    return ok
                }
                checking[song.id] = task
                return await task.value
            }
            if let first = checking.values.first { _ = await first.value }
        }
        return false
    }

    private func finishEligibility(_ id: String, ok: Bool) {
        checking[id] = nil
        eligibility[id] = (ok, Date().addingTimeInterval(ok ? 300 : 30))
        if eligibility.count > 1000 { eligibility = eligibility.filter { $0.value.1 > Date() } }
    }

    /// Pairing changes invalidate lower-tier results and speculative requests from the old configuration.
    /// Credentials are compared in memory only; never included in diagnostics.
    @discardableResult func synchronizeProviderConfiguration(_ values: [String]) -> Bool {
        guard providerConfiguration != values else { return false }
        providerConfiguration = values
        configurationGeneration += 1
        cache.removeAll()
        failedSources.removeAll()
        for running in inFlight.values { running.task.cancel() }
        inFlight.removeAll()
        ResolverDiagnostics.event("stream resolver: provider configuration changed; cleared prior results")
        return true
    }

    static func orderedSources(hasSong: Bool, excluding: Set<StreamSource> = []) -> [StreamSource] {
        let order: [StreamSource] = hasSong ? [.studioResolver] : []
        return order.filter { !excluding.contains($0) }
    }

    init(session: URLSession, identity: VisitorIdentity) {
        self.session = session
        self.identity = identity
    }

    func resolve(_ videoId: String, quality: StreamQuality = .high, song: Song? = nil, freshPlaybackAttempt: Bool = false) async throws -> ResolvedStream {
        guard song == nil || song?.id == videoId else { throw MusicError.unplayable("Mismatched song metadata") }
        let configGeneration = configurationGeneration
        let key = song == nil ? videoId : videoId + "|playback"
        if freshPlaybackAttempt, song != nil { resetPlaybackAttempt(videoId) }
        if let cached = cache[key] {
            if let stream = cached.freshPick(quality) {
                ResolverDiagnostics.event("stream resolver: cache hit source=\(stream.source.rawValue); expiry known=\(stream.expiresAt != nil)")
                return stream
            }
            trace("stream resolver: cached requested rendition expired or near expiry")
        } else {
            trace("stream resolver: cache miss")
        }
        if let running = inFlight[key] {
            trace("stream resolver: joining existing request")
            let choices = try await running.task.value
            guard configGeneration == configurationGeneration else { throw CancellationError() }
            return choices.pick(quality)
        }
        trace("stream resolver: requesting a new playback response")
        let requestID = UUID()
        let task = Task { try await self.fetch(videoId, song: song) }
        inFlight[key] = (requestID, task)
        defer { if inFlight[key]?.id == requestID { inFlight[key] = nil } }
        let choices = try await task.value
        guard configGeneration == configurationGeneration, inFlight[key]?.id == requestID else { throw CancellationError() }
        cache[key] = choices
        if cache.count > 200 { cache = cache.filter { $0.value.best.isFresh() } }
        return choices.pick(quality)
    }

    // Coda provides audio only. Do not invoke the native player for video.
    func resolveVideo(_ videoId: String) async throws -> VideoStream {
        throw MusicError.unplayable("Video playback is disabled in this audio-only build")
    }

    func invalidate(_ videoId: String, refusedIdentity: Bool, source actualSource: StreamSource? = nil) async {
        if let source = actualSource ?? cache[videoId + "|playback"]?.best.source ?? cache[videoId]?.best.source {
            var excluded = activeFailures(videoId)
            let order = Self.orderedSources(hasSong: actualSource != nil || cache[videoId + "|playback"] != nil)
            if let index = order.firstIndex(of: source) {
                excluded.formUnion(order[...index])
            } else {
                excluded.insert(source)
            }
            failedSources[videoId] = (excluded, Date())
            trace("stream resolver: playback failed; advance past \(source.rawValue)")
        }
        cache[videoId] = nil
        cache[videoId + "|playback"] = nil
        eligibility[videoId] = (false, Date().addingTimeInterval(30))
    }

    /// Exclusions belong to an automatic retry chain, not a new user play request.
    func resetPlaybackAttempt(_ videoId: String) {
        guard failedSources.removeValue(forKey: videoId) != nil else { return }
        let key = videoId + "|playback"
        cache[key] = nil
        inFlight.removeValue(forKey: key)?.task.cancel()
        ResolverDiagnostics.event("stream resolver: new playback cleared previous source failures")
    }

    func activeFailures(_ videoId: String) -> Set<StreamSource> {
        guard let (sources, date) = failedSources[videoId], Date().timeIntervalSince(date) < 600 else {
            failedSources[videoId] = nil
            return []
        }
        return sources
    }

    static func runOrdered(_ order: [StreamSource], attempt: @Sendable (StreamSource) async throws -> Choices?) async throws -> Choices? {
        ResolverDiagnostics.event("stream resolver: plan=" + order.map(\.rawValue).joined(separator: ","))
        for source in order {
            try Task.checkCancellation()
            let start = ContinuousClock.now
            ResolverDiagnostics.event("stream resolver: begin source=\(source.rawValue)")
            do {
                if let choices = try await attempt(source) {
                    try Task.checkCancellation()
                    ResolverDiagnostics.event("stream resolver: source=\(source.rawValue) result=resolved elapsed=\(start.duration(to: .now))")
                    return choices
                }
                ResolverDiagnostics.event("stream resolver: source=\(source.rawValue) result=unavailable elapsed=\(start.duration(to: .now))")
            } catch is CancellationError {
                try Task.checkCancellation()
                ResolverDiagnostics.event("stream resolver: source=\(source.rawValue) result=request_cancelled elapsed=\(start.duration(to: .now))")
            } catch {
                ResolverDiagnostics.event("stream resolver: source=\(source.rawValue) result=terminal elapsed=\(start.duration(to: .now))")
                throw error
            }
        }
        return nil
    }

    private func fetch(_ videoId: String, song: Song?) async throws -> Choices {
        let order = Self.orderedSources(hasSong: song != nil, excluding: activeFailures(videoId))
        if let choices = try await Self.runOrdered(order, attempt: { [self] source in
            try await self.resolveSource(source, videoId: videoId, song: song)
        }) { return choices }
        try Task.checkCancellation()
        failedSources[videoId] = nil
        throw MusicError.unplayable("No playable audio from available sources")
    }

    private func resolveSource(_ source: StreamSource, videoId: String, song: Song?) async throws -> Choices? {
        guard source == .studioResolver, let song,
              let result = try await StudioPlaybackResolver.resolve(song, session: session) else { return nil }
        return Choices(best: result, light: result)
    }

    private enum Attempt {
        case stream(Choices)
        case refused
        case unavailable(MusicError)
    }

    private func attempt(_ videoId: String, token: String) async throws -> Attempt {
        let root = try await player(videoId, token: token)
        let status = root["playabilityStatus"]["status"].string ?? ""
        if status == "LOGIN_REQUIRED" {
            trace("stream resolver: upstream login required")
            return .refused
        }
        if !status.isEmpty, status != "OK" {
            return .unavailable(.unplayable(root["playabilityStatus"]["reason"].nonEmpty))
        }
        // OK without streamingData is the bot check's other signature.
        guard root["streamingData"].exists else {
            trace("stream resolver: upstream did not provide streaming data")
            return .refused
        }
        let choices: Choices
        if let stream = Self.pickAudio(root, videoId: videoId) {
            choices = Choices(best: stream, light: Self.pickAudio(root, videoId: videoId, quality: .dataSaver) ?? stream)
        } else if let stream = ApprovedPlaybackExperiment.approvedCandidates(root, videoId: videoId, now: Date()).first {
            guard await servesLastByte(stream) == true else {
                return .unavailable(.unplayable("No playable audio"))
            }
            // The alternate format parser accepts an originally offered AAC rendition.
            // Leave its quality metadata intact; never mark it as Data Saver.
            trace("stream resolver: alternate authorized AAC format")
            return .stream(Choices(best: stream, light: stream))
        } else {
            return .unavailable(.unplayable("No playable audio"))
        }
        let stream = choices.best
        if await identity.isVetted(token) { return .stream(choices) }
        switch await servesLastByte(stream) {
        case .some(false):
            trace("stream resolver: upstream refused the audio range request")
            return .refused
        case .some(true): await identity.markVetted(token)
        case .none: break
        }
        return .stream(choices)
    }

    private func nativeFallback(
        _ videoId: String, token: String, excluding: Set<StreamSource>
    ) async throws -> Choices? {
        for client in [Clients.androidVR, Clients.iOS] {
            let source = Self.source(for: client)
            if excluding.contains(source) { continue }
            let root: JSON
            do {
                root = try await player(videoId, token: token, clientIdentity: client)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                continue
            }
            let status = root["playabilityStatus"]["status"].string ?? ""
            guard status == "OK", root["streamingData"].exists,
                  let best = Self.pickAudio(root, videoId: videoId, client: client, allowMuxed: true)
            else { continue }
            let light = Self.pickAudio(root, videoId: videoId, quality: .dataSaver, client: client, allowMuxed: true) ?? best
            trace("stream resolver: native fallback \(client.name)")
            return Choices(best: best, light: light)
        }
        return nil
    }

    private func player(
        _ videoId: String, token: String,
        clientIdentity: Clients.PlayerClient = Clients.visionOS
    ) async throws -> JSON {
        var client: [String: Any] = [
            "clientName": clientIdentity.name, "clientVersion": clientIdentity.version,
            "hl": "en", "gl": "US", "utcOffsetMinutes": 0, "visitorData": token,
        ]
        for (k, v) in clientIdentity.fields { client[k] = v }
        if let sdk = clientIdentity.androidSDKVersion { client["androidSdkVersion"] = sdk }
        var body: [String: Any] = [
            "videoId": videoId,
            "context": ["client": client],
            "contentCheckOk": true,
            "racyCheckOk": true,
        ]
        if clientIdentity.sendsPlaybackNonce {
            body["contentPlaybackNonce"] = Self.nonce(16)
            body["t"] = Self.nonce(12)
        }
        var request = URLRequest(url: URL(string: "https://youtubei.googleapis.com/youtubei/v1/player?key=\(Clients.apiKey)&prettyPrint=false")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(clientIdentity.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("2", forHTTPHeaderField: "X-Goog-Api-Format-Version")
        request.setValue(clientIdentity.id, forHTTPHeaderField: "X-YouTube-Client-Name")
        request.setValue(clientIdentity.version, forHTTPHeaderField: "X-YouTube-Client-Version")
        request.setValue("https://www.youtube.com", forHTTPHeaderField: "Origin")
        request.setValue(token, forHTTPHeaderField: "X-Goog-Visitor-Id")
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            throw MusicError.network
        }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200, let json = try? JSON(data: data) else { throw MusicError.badResponse(code) }
        return json
    }

    /// The last byte is refused under a walled token and served under a good
    /// one. Nil when the answer would prove nothing: no length, or a clip short
    /// enough to fit inside the window googlevideo serves either way.
    private func servesLastByte(_ stream: ResolvedStream) async -> Bool? {
        guard let length = stream.contentLength, length > 0, (stream.duration ?? 0) >= 120 else { return nil }
        var request = URLRequest(url: stream.url)
        request.timeoutInterval = 6
        request.setValue(stream.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("bytes=\(length - 1)-\(length - 1)", forHTTPHeaderField: "Range")
        guard let (_, response) = try? await session.data(for: request) else { return nil }
        switch (response as? HTTPURLResponse)?.statusCode {
        case 206: return true
        case 403: return false
        default: return nil
        }
    }

    /// The best AAC/M4A audio-only format of the original soundtrack, or with Data Saver the
    /// lightest. AVPlayer cannot play the Opus/WebM formats, so they are never candidates.
    static func pickAudio(
        _ root: JSON, videoId: String, quality: StreamQuality = .high,
        client: Clients.PlayerClient = Clients.visionOS, allowMuxed: Bool = false
    ) -> ResolvedStream? {
        let audioFormats = root["streamingData"]["adaptiveFormats"].array.filter {
            let mime = $0["mimeType"].string ?? ""
            return mime.hasPrefix("audio/mp4") && $0["url"].nonEmpty != nil
        }
        // A dubbed video carries several audio tracks; keep the default one.
        let originals = audioFormats.filter { $0["audioTrack"]["audioIsDefault"].bool == true }
        let candidates = originals.isEmpty ? audioFormats.filter { !$0["audioTrack"].exists } : originals
        var pool = candidates.isEmpty ? audioFormats : candidates
        var muxed = false
        if pool.isEmpty, allowMuxed {
            // ANDROID_VR sometimes exposes only progressive itag 18. It still
            // contains a native AAC track and AVPlayer can play it directly.
            pool = root["streamingData"]["formats"].array.filter {
                let mime = $0["mimeType"].string ?? ""
                return mime.hasPrefix("video/mp4") && $0["url"].nonEmpty != nil
            }
            muxed = !pool.isEmpty
        }
        let byBitrate: (JSON, JSON) -> Bool = { ($0["bitrate"].int ?? 0) < ($1["bitrate"].int ?? 0) }
        guard let best = quality == .high ? pool.max(by: byBitrate) : pool.min(by: byBitrate),
              let url = best["url"].string.flatMap(URL.init(string:)) else { return nil }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let expire = query.first { $0.name == "expire" }?.value.flatMap(Double.init).map(Date.init(timeIntervalSince1970:))
        let durationMs = best["approxDurationMs"].double
        return ResolvedStream(
            videoId: videoId,
            url: url,
            userAgent: client.userAgent,
            itag: best["itag"].int ?? 0,
            // The cache is audio-only; a muxed fallback goes straight to AVPlayer.
            contentLength: muxed ? nil : best["contentLength"].string.flatMap { Int64($0) },
            duration: durationMs.map { $0 / 1000 } ?? root["videoDetails"]["lengthSeconds"].double,
            loudnessDb: best["loudnessDb"].double,
            expiresAt: expire,
            isDataSaver: quality == .dataSaver,
            isMuxed: muxed,
            source: Self.source(for: client))
    }

    static func source(for client: Clients.PlayerClient) -> StreamSource {
        switch client.name.uppercased() {
        case "ANDROID_VR": return .androidVR
        case "IOS": return .iOS
        default: return .visionOS
        }
    }

    private static func nonce(_ length: Int) -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        return String((0..<length).map { _ in alphabet.randomElement()! })
    }
}
