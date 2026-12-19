import Foundation
import Testing
@testable import KodaCore

@Suite struct VPSPlaybackExperimentTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let videoId = "aqz-KE-bpKQ"

    func body(id: String = "aqz-KE-bpKQ", host: String = "r1.googlevideo.com",
              expiry: Int = 1_800_003_600, itag: Int = 140, length: Int = 100000) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "videoId": id,
            "url": "https://\(host)/videoplayback?itag=140&mime=audio%2Fmp4&clen=100000&expire=\(expiry)&c=VISIONOS",
            "itag": itag, "mimeType": "audio/mp4", "contentLength": length,
            "duration": 123.4, "expiresAt": expiry, "resolveMs": 2700
        ])
    }

    @Test func onlyKnownSampleUsesEndpoint() throws {
        let request = try #require(VPSPlaybackExperiment.request(for: videoId))
        #expect(request.url?.absoluteString == "https://m.artfish.top:8443/ytmusic/resolve?id=aqz-KE-bpKQ")
        #expect(request.httpShouldHandleCookies == false)
        #expect(VPSPlaybackExperiment.request(for: "other-video") == nil)
    }

    @Test func validResponsePreservesMetadata() throws {
        let stream = try VPSPlaybackExperiment.decode(body(), videoId: videoId, now: now)
        #expect(stream.source == .vpsResolver)
        #expect(stream.itag == 140)
        #expect(stream.contentLength == 100000)
        #expect(stream.duration == 123.4)
        #expect(stream.expiresAt == Date(timeIntervalSince1970: 1_800_003_600))
        #expect(!stream.isDataSaver)
    }

    @Test func rejectsWrongVideoHostExpiryAndMetadata() throws {
        for data in [
            try body(id: "wrong-id"),
            try body(host: "googlevideo.com.example.org"),
            try body(expiry: 1_800_000_500),
            try body(itag: 139),
            try body(length: 2)
        ] {
            #expect(throws: MusicError.self) {
                try VPSPlaybackExperiment.decode(data, videoId: videoId, now: now)
            }
        }
    }
}
