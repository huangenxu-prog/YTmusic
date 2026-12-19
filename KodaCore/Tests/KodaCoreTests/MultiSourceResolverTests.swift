import Foundation
import Testing
@testable import KodaCore

private actor ResolverAttemptRecorder {
    private(set) var sources: [StreamSource] = []
    func add(_ source: StreamSource) { sources.append(source) }
}

@Suite struct MultiSourceResolverTests {
    @Test func studioUnknownExpiryAllowsOnlyImmediateAuthorizedHTTPSPlayback() throws {
        let trackData = try JSONSerialization.data(withJSONObject: [
            "source": "tx", "sourceID": "fixture-id", "title": "Fixture", "artist": "Artist"
        ])
        let track = try JSONDecoder().decode(StudioPlaybackResolver.Track.self, from: trackData)
        let now = Date(timeIntervalSince1970: 1000)
        func decode(_ url: String, ttl: Int, id: String = "fixture-id", quality: String = "128k") throws -> ResolvedStream? {
            let body = try JSONSerialization.data(withJSONObject: [
                "url": url, "track_id": id, "resolved_source": "tx", "quality": quality, "expires_in": ttl
            ])
            return StudioPlaybackResolver.decodeStream(body, track: track, videoId: "fixture", serverHost: "studio.example.com", now: now)
        }
        let result = try decode("https://cdn.example.com/audio", ttl: 0)
        let stream = try #require(result)
        #expect(stream.source == .studioResolver)
        #expect(stream.expiresAt == nil)
        #expect(!stream.isFresh(at: now))
        let rejected = try [
            decode("http://cdn.example.com/audio", ttl: 0),
            decode("https://studio.example.com/audio", ttl: 0),
            decode("https://cdn.example.com/audio", ttl: 0, id: "wrong"),
            decode("https://cdn.example.com/audio", ttl: 0, quality: "320k"),
            decode("https://cdn.example.com/audio", ttl: -1),
            decode("https://cdn.example.com/audio", ttl: 6),
            decode("https://cdn.example.com/audio", ttl: 301)
        ]
        #expect(rejected.allSatisfy { $0 == nil })
        let knownResult = try decode("https://cdn.example.com/audio", ttl: 30)
        let known = try #require(knownResult)
        #expect(known.isFresh(at: now))
    }

    @Test func pairingChangeClearsOldSourceExclusions() async {
        let session = URLSession(configuration: .ephemeral)
        let identity = VisitorIdentity(session: session, suite: UUID().uuidString)
        let resolver = StreamResolver(session: session, identity: identity)
        let initial = await resolver.synchronizeProviderConfiguration(["", "", ""])
        #expect(initial)
        await resolver.invalidate("sample-id", refusedIdentity: true, source: .vpsResolver)
        let unchanged = await resolver.synchronizeProviderConfiguration(["", "", ""])
        #expect(!unchanged)
        let before = await resolver.activeFailures("sample-id")
        #expect(!before.isEmpty)
        let changed = await resolver.synchronizeProviderConfiguration(["https://fixture.invalid/ytmusic-coda/resolve", "fixture", ""])
        #expect(changed)
        let after = await resolver.activeFailures("sample-id")
        #expect(after.isEmpty)
    }

    @Test func studioUsesPairedTLSOrigin() {
        let endpoint = URL(string: "https://fixture.invalid/ytmusic-coda/resolve")!
        #expect(StudioPlaybackResolver.studioOrigin(codaEndpoint: endpoint).absoluteString == "https://fixture.invalid")
        #expect(StudioPlaybackResolver.studioOrigin(codaEndpoint: nil).host == "115.175.77.111")
    }

    @Test func freshManualPlaybackResetsEarlierFailures() async {
        let session = URLSession(configuration: .ephemeral)
        let identity = VisitorIdentity(session: session, suite: UUID().uuidString)
        let resolver = StreamResolver(session: session, identity: identity)
        await resolver.invalidate("sample-id", refusedIdentity: true, source: .vpsResolver)
        let before = await resolver.activeFailures("sample-id")
        #expect(StreamResolver.orderedSources(hasSong: true, excluding: before) == [.visionOS])
        await resolver.resetPlaybackAttempt("sample-id")
        let after = await resolver.activeFailures("sample-id")
        #expect(after.isEmpty)
        #expect(StreamResolver.orderedSources(hasSong: true, excluding: after) == [.codaResolver, .studioResolver, .vpsResolver, .visionOS])
    }

    @Test func chineseSampleMatchesSurviveMalformedStudioRows() throws {
        for (title, artist) in [("恋人心", "魏新雨"), ("黄昏", "烟嗓船长")] {
            let data = try JSONSerialization.data(withJSONObject: [
                ["source": "kw", "sourceID": "broken"],
                ["source": "kw", "sourceID": "123", "title": title, "artist": artist],
                ["source": "kw", "sourceID": "124", "title": title, "artist": "其他歌手"]
            ])
            let rows = StudioPlaybackResolver.decodeTracks(data)
            #expect(rows.count == 2)
            #expect(rows.filter { StudioPlaybackResolver.matches($0, title: title, artist: artist) }.map(\.sourceID) == ["123"])
        }
    }

    @Test func lianRenXinRecoversAfterCancelledProviderRequest() async throws {
        // Simulated provider responses, not actual song audio or live network calls.
        let recorder = ResolverAttemptRecorder()
        let order = StreamResolver.orderedSources(hasSong: true)
        let start = ContinuousClock.now
        let result = try await StreamResolver.runOrdered(order) { source in
            await recorder.add(source)
            if source == .codaResolver { throw CancellationError() }
            if source == .studioResolver {
                let stream = ResolvedStream(videoId: "fixture", url: URL(string: "https://fixture.invalid/audio")!,
                    userAgent: "fixture", itag: 0, contentLength: nil, duration: nil,
                    loudnessDb: nil, expiresAt: nil, source: .studioResolver)
                return .init(best: stream, light: stream)
            }
            return nil
        }
        let visited = await recorder.sources
        #expect(visited == [.codaResolver, .studioResolver])
        #expect(result?.best.source == .studioResolver)
        print("FIXTURE 恋人心 order=\(visited) elapsed=\(start.duration(to: .now))")
    }

    @Test func huangHunTestsAllTiersAndStopsOnNativeDenial() async {
        let recorder = ResolverAttemptRecorder()
        let order = StreamResolver.orderedSources(hasSong: true)
        let start = ContinuousClock.now
        await #expect(throws: MusicError.botCheck) {
            try await StreamResolver.runOrdered(order) { source in
                await recorder.add(source)
                if source == .visionOS { throw MusicError.botCheck }
                return nil
            }
        }
        let visited = await recorder.sources
        #expect(visited == [.codaResolver, .studioResolver, .vpsResolver, .visionOS])
        print("FIXTURE 黄昏 order=\(visited) elapsed=\(start.duration(to: .now))")
    }

    @Test func explicitAuthorizationDenialStopsFallback() async {
        let recorder = ResolverAttemptRecorder()
        let order = StreamResolver.orderedSources(hasSong: true)
        await #expect(throws: MusicError.unplayable("Studio authorization denied")) {
            try await StreamResolver.runOrdered(order) { source in
                await recorder.add(source)
                if source == .studioResolver { throw MusicError.unplayable("Studio authorization denied") }
                return nil
            }
        }
        let visited = await recorder.sources
        #expect(visited == [.codaResolver, .studioResolver])
    }

    @Test func videoResolutionRemainsDisabled() async {
        let session = URLSession(configuration: .ephemeral)
        let identity = VisitorIdentity(session: session, suite: UUID().uuidString)
        let resolver = StreamResolver(session: session, identity: identity)
        await #expect(throws: MusicError.self) {
            try await resolver.resolveVideo("sample-id")
        }
    }

    @Test func orderedPlaybackSources() {
        #expect(StreamResolver.orderedSources(hasSong: true) == [.codaResolver, .studioResolver, .vpsResolver, .visionOS])
        #expect(StreamResolver.orderedSources(hasSong: true, excluding: [.codaResolver, .studioResolver]) == [.vpsResolver, .visionOS])
        #expect(StreamResolver.orderedSources(hasSong: false) == [.vpsResolver, .visionOS])
    }

    @Test func studioMatchingRequiresBothTitleAndArtist() throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "source": "kw", "sourceID": "123", "title": "Original Song", "artist": "Artist A / Artist B"
        ])
        let track = try JSONDecoder().decode(StudioPlaybackResolver.Track.self, from: data)
        #expect(StudioPlaybackResolver.matches(track, title: "original song", artist: "Artist B、Artist A"))
        #expect(!StudioPlaybackResolver.matches(track, title: "Original Song", artist: "Artist C"))
        #expect(!StudioPlaybackResolver.matches(track, title: "Original Song Live", artist: "Artist A / Artist B"))
    }

    @Test func clientsMapToRotationSources() {
        #expect(StreamResolver.source(for: Clients.visionOS) == .visionOS)
        #expect(StreamResolver.source(for: Clients.androidVR) == .androidVR)
        #expect(StreamResolver.source(for: Clients.iOS) == .iOS)
    }

    @Test func streamUserAgentFollowsResolvingClient() throws {
        let vision = try #require(URL(string: "https://r1.googlevideo.com/videoplayback?c=VISIONOS"))
        let vr = try #require(URL(string: "https://r1.googlevideo.com/videoplayback?c=ANDROID_VR"))
        let ios = try #require(URL(string: "https://r1.googlevideo.com/videoplayback?c=IOS"))
        let extractor = try #require(URL(string: "https://r1.googlevideo.com/videoplayback?c=ANDROID"))
        #expect(Clients.userAgent(for: vision) == Clients.visionOS.userAgent)
        #expect(Clients.userAgent(for: vr) == Clients.androidVR.userAgent)
        #expect(Clients.userAgent(for: ios) == Clients.iOS.userAgent)
        #expect(Clients.userAgent(for: extractor) == Clients.newPipeAndroidUserAgent)
    }

    @Test func nativeClientAudioKeepsItsOwnUserAgent() throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "videoDetails": ["lengthSeconds": 240],
            "streamingData": ["adaptiveFormats": [[
                "mimeType": "audio/mp4; codecs=\"mp4a.40.2\"",
                "itag": 140, "bitrate": 129000, "contentLength": "1000",
                "approxDurationMs": "240000",
                "url": "https://r1.googlevideo.com/videoplayback?expire=4102444800&c=ANDROID_VR",
            ]]],
        ])
        let root = try JSON(data: data)
        let stream = try #require(StreamResolver.pickAudio(root, videoId: "song", client: Clients.androidVR))
        #expect(stream.userAgent == Clients.androidVR.userAgent)
        #expect(stream.itag == 140)
    }

    @Test func nativeFallbackMayUseProgressiveMP4() throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "videoDetails": ["lengthSeconds": 180],
            "streamingData": ["formats": [[
                "mimeType": "video/mp4; codecs=\"avc1.42001E, mp4a.40.2\"",
                "itag": 18, "bitrate": 500000, "contentLength": "9000",
                "approxDurationMs": "180000",
                "url": "https://r1.googlevideo.com/videoplayback?expire=4102444800&c=ANDROID_VR",
            ]]],
        ])
        let root = try JSON(data: data)
        #expect(StreamResolver.pickAudio(root, videoId: "song", client: Clients.androidVR) == nil)
        let fallback = try #require(StreamResolver.pickAudio(
            root, videoId: "song", client: Clients.androidVR, allowMuxed: true
        ))
        #expect(fallback.itag == 18)
        #expect(fallback.isMuxed)
        #expect(fallback.contentLength == nil)
    }

    @Test func rangeProbeReadsWholeObjectLength() throws {
        let url = URL(string: "https://example.com")!
        let response = try #require(HTTPURLResponse(
            url: url, statusCode: 206, httpVersion: nil,
            headerFields: ["Content-Range": "bytes 0-0/987654"]
        ))
        #expect(IndependentAudioFallback.totalLength(response) == 987654)
    }
}
