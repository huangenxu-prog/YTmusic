import Foundation

public enum StreamSource: String, Sendable, Hashable {
    case visionOS, independentExtractor, androidVR, iOS, vpsResolver, codaResolver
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
        guard let expiresAt else { return true }
        return expiresAt.timeIntervalSince(now) > (source == .codaResolver ? 4 : 10 * 60)
    }
}

/// How much audio to stream: YouTube's 128 kbps AAC, or its 48 kbps HE-AAC for metered networks.
public enum StreamQuality: String, CaseIterable, Sendable {
    case high, dataSaver
}

/// Turns a video id into a playable AAC URL.
///
/// One visionOS `/player` call under Koda's visitorData. Two refusals look
/// alike from here and need the same answer, one replacement of the token:
/// `/player` saying LOGIN_REQUIRED, and googlevideo serving the opening of the
/// file then 403 past it, which a single last-byte request catches before the
/// player is handed a URL that would stall a minute in. A replacement that is
/// refused too means the verdict is on the network, so it is not repeated.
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
    private var inFlight: [String: Task<Choices, Error>] = [:]
    private var videoCache: [String: VideoStream] = [:]
    private var failedSources: [String: (sources: Set<StreamSource>, updatedAt: Date)] = [:]
    private static let failedSourceLifetime: TimeInterval = 10 * 60

    init(session: URLSession, identity: VisitorIdentity) {
        self.session = session
        self.identity = identity
    }

    func resolve(_ videoId: String, quality: StreamQuality = .high, song: Song? = nil) async throws -> ResolvedStream {
        let key = song == nil ? videoId : videoId + "|playback"
        if let cached = cache[key] {
            if let stream = cached.freshPick(quality) {
                trace("stream resolver: cache hit; expiry known=\(stream.expiresAt != nil)")
                return stream
            }
            trace("stream resolver: cached requested rendition expired or near expiry")
        } else {
            trace("stream resolver: cache miss")
        }
        if let running = inFlight[key] {
            trace("stream resolver: joining existing request")
            return try await running.value.pick(quality)
        }
        trace("stream resolver: requesting a new playback response")
        let task = Task { try await self.fetch(videoId, song: song) }
        inFlight[key] = task
        defer { inFlight[key] = nil }
        let choices = try await task.value
        cache[key] = choices
        if cache.count > 200 { cache = cache.filter { $0.value.best.isFresh() } }
        return choices.pick(quality)
    }

    // MARK: Video

    /// A video's HLS manifest, from the same `/player` call: under the same bot check, so the same
    /// one replacement of a refused token. Cached until shortly before googlevideo stops honouring it.
    func resolveVideo(_ videoId: String) async throws -> VideoStream {
        if let cached = videoCache[videoId], cached.isFresh() { return cached }
        guard let token = await identity.current() else { throw MusicError.network }
        var stream = try await videoAttempt(videoId, token: token)
        if stream == nil {
            guard let fresh = await identity.replace(token), fresh != token else { throw MusicError.botCheck }
            stream = try await videoAttempt(videoId, token: fresh)
        }
        guard var stream else { throw MusicError.botCheck }
        // The manifest is a few KB; reading it names the qualities on offer.
        if let (data, response) = try? await session.data(from: stream.url), (response as? HTTPURLResponse)?.statusCode == 200 {
            stream.qualities = VideoStream.qualities(inMaster: String(decoding: data, as: UTF8.self))
        }
        videoCache[videoId] = stream
        if videoCache.count > 100 { videoCache = videoCache.filter { $0.value.isFresh() } }
        return stream
    }

    /// Nil for the bot check's two signatures: LOGIN_REQUIRED, and OK with nothing to stream.
    private func videoAttempt(_ videoId: String, token: String) async throws -> VideoStream? {
        let root = try await player(videoId, token: token)
        let status = root["playabilityStatus"]["status"].string ?? ""
        if status == "LOGIN_REQUIRED" { return nil }
        if !status.isEmpty, status != "OK" {
            throw MusicError.unplayable(root["playabilityStatus"]["reason"].nonEmpty)
        }
        guard let url = root["streamingData"]["hlsManifestUrl"].string.flatMap(URL.init(string:)) else { return nil }
        let expires = root["streamingData"]["expiresInSeconds"].double.map { Date().addingTimeInterval($0) }
        var stream = VideoStream(videoId: videoId, url: url, isLive: root["videoDetails"]["isLive"].bool ?? false, expiresAt: expires)
        stream.storyboard = root["storyboards"]["playerStoryboardSpecRenderer"]["spec"].string.flatMap(VideoStoryboard.init(spec:))
        return stream
    }

    func invalidate(_ videoId: String, refusedIdentity: Bool) async {
        let previousSource = cache[videoId + "|playback"]?.best.source ?? cache[videoId]?.best.source
        if let source = previousSource {
            var failure = activeFailures(for: videoId)
            failure.insert(source)
            failedSources[videoId] = (failure, Date())
            trace("stream resolver: playback failed from \(source.rawValue); rotating source")
        }
        cache[videoId] = nil
        cache[videoId + "|playback"] = nil
        if previousSource == .vpsResolver || previousSource == .codaResolver { return }
        if refusedIdentity, let token = await identity.cached {
            _ = await identity.replace(token)
        }
    }

    private func activeFailures(for videoId: String, now: Date = Date()) -> Set<StreamSource> {
        guard let failure = failedSources[videoId],
              now.timeIntervalSince(failure.updatedAt) < Self.failedSourceLifetime
        else {
            failedSources[videoId] = nil
            return []
        }
        return failure.sources
    }

    private func fetch(_ videoId: String, song: Song?) async throws -> Choices {
        let excluded = activeFailures(for: videoId)
        var refused = false
        // The personal VPS is primary once configured. Only transport/service
        // failures permit the original local route, never an access refusal.
        if let token = VPSResolverConfiguration.token, VPSPlaybackExperiment.supports(videoId), !excluded.contains(.vpsResolver) {
            do {
                return try await VPSPlaybackExperiment.resolve(videoId, token: token, session: session)
            } catch is CancellationError {
                throw CancellationError()
            } catch MusicError.unplayable(let reason) {
                // A no-format response can use the unchanged native engine; an explicit refusal cannot.
                if song == nil { throw MusicError.unplayable(reason) }
                refused = reason != "No playable audio available"
            } catch {
                if song == nil, !(error is VPSPlaybackExperiment.Failure) { throw error }
                trace("stream resolver: VPS unavailable; trying next source")
            }
        } else if VPSResolverConfiguration.token == nil, videoId == VPSPlaybackExperiment.testVideoID, song == nil {
            return try await VPSPlaybackExperiment.resolve(videoId, token: nil, session: session)
        }
        if song != nil, VPSResolverConfiguration.token != nil, !refused, !excluded.contains(.vpsResolver) {
            var failures = activeFailures(for: videoId)
            failures.insert(.vpsResolver)
            failedSources[videoId] = (failures, Date())
        }
        if let song, !excluded.contains(.codaResolver),
           let result = try await CodaPlaybackResolver.resolve(song, session: session) {
            trace("stream resolver: Coda matched an independently authorized full track")
            return Choices(best: result, light: result)
        }
        if song != nil, CodaResolverConfiguration.configuration != nil, !excluded.contains(.codaResolver) {
            var failures = activeFailures(for: videoId)
            failures.insert(.codaResolver)
            failedSources[videoId] = (failures, Date())
        }
        if refused { throw MusicError.unplayable("Resolver authorization or playback denied") }
        guard let initialToken = await identity.current() else { throw MusicError.network }
        var fallbackToken = initialToken
        var finalError: MusicError = .botCheck

        if !excluded.contains(.visionOS) {
            switch try await attempt(videoId, token: initialToken) {
            case .stream(let choices):
                return choices
            case .unavailable(let error):
                finalError = error
            case .refused:
                if let fresh = await identity.replace(initialToken), fresh != initialToken {
                    fallbackToken = fresh
                    switch try await attempt(videoId, token: fresh) {
                    case .stream(let choices):
                        return choices
                    case .unavailable(let error):
                        finalError = error
                    case .refused:
                        finalError = .botCheck
                    }
                }
            }
        }

        if !excluded.contains(.independentExtractor),
           let choices = try await IndependentAudioFallback.resolve(
               videoId, timeout: .seconds(8)
           ) {
            trace("stream resolver: independent extractor fallback")
            return choices
        }

        if let choices = try await nativeFallback(videoId, token: fallbackToken, excluding: excluded) {
            return choices
        }

        // Every source has either failed playback or failed resolution. Forget
        // the rotation so a later manual play starts a fresh cycle.
        failedSources[videoId] = nil
        throw finalError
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
