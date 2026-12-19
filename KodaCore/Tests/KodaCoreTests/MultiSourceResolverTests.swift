import Foundation
import Testing
@testable import KodaCore

@Suite struct MultiSourceResolverTests {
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
