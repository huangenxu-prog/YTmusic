import Foundation
import Testing
@testable import KodaCore

@Suite struct ApprovedPlaybackExperimentTests {
    let song = "fixture-song"
    let supplied = "https://r1.googlevideo.com/videoplayback?expire=4102444800"
    func response(status: String = "OK", id: String = "fixture-song", location: String? = nil,
                  mime: String = "audio/mp4; codecs=\"mp4a.40.2\"", key: String = "formats") throws -> JSON {
        let data = try JSONSerialization.data(withJSONObject: [
            "playabilityStatus": ["status": status],
            "videoDetails": ["videoId": id, "lengthSeconds": 240],
            "streamingData": [key: [[
                "mimeType": mime, "itag": 140,
                "contentLength": "32000", "url": location ?? supplied,
            ]]],
        ])
        return try JSON(data: data)
    }

    @Test func explicitDenialAndWrongSongNeverProduceAStream() throws {
        for (status, id) in [("LOGIN_REQUIRED", song), ("UNPLAYABLE", song), ("", song), ("OK", "other-song")] {
            let result = ApprovedPlaybackExperiment.resolve(try response(status: status, id: id), videoId: song)
            #expect(result == nil)
        }
    }

    @Test func staleUnapprovedAndUnsupportedCandidatesAreRejected() throws {
        for location in ["https://r1.googlevideo.com/videoplayback?expire=1", "https://example.org/video?expire=4102444800"] {
            #expect(ApprovedPlaybackExperiment.resolve(try response(location: location), videoId: song) == nil)
        }
        let unknownCodec = try response(mime: "audio/mp4; codecs=\"opus\"")
        #expect(ApprovedPlaybackExperiment.resolve(unknownCodec, videoId: song) == nil)
    }

    @Test func parserComparisonRetainsNormalPathAndRecoversOnlyAnOfferedURL() throws {
        let normal = try response(key: "adaptiveFormats")
        let variant = try response(mime: " Audio/MP4 ; codecs=\"mp4a.40.2\"", key: "formats")
        let url = try #require(URL(string: supplied))
        #expect(StreamResolver.pickAudio(normal, videoId: song)?.url == url)
        #expect(StreamResolver.pickAudio(variant, videoId: song) == nil)
        #expect(ApprovedPlaybackExperiment.resolve(variant, videoId: song)?.url == url)
    }

    @Test func freshnessUsesTheRequestedRendition() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let url = try #require(URL(string: supplied))
        let best = ResolvedStream(videoId: song, url: url, userAgent: "",
            itag: 140, contentLength: nil, duration: nil, loudnessDb: nil,
            expiresAt: now.addingTimeInterval(1_200))
        var light = best
        light.isDataSaver = true
        light.expiresAt = now.addingTimeInterval(-1)
        let choices = StreamResolver.Choices(best: best, light: light)
        #expect(choices.freshPick(.high, at: now) == best)
        #expect(choices.freshPick(.dataSaver, at: now) == nil)

        light.expiresAt = now.addingTimeInterval(600)
        #expect(StreamResolver.Choices(best: best, light: light).freshPick(.dataSaver, at: now) == nil)
        light.expiresAt = now.addingTimeInterval(601)
        #expect(StreamResolver.Choices(best: best, light: light).freshPick(.dataSaver, at: now) == light)
    }
}
