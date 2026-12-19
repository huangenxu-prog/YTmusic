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

    @Test func validIdentifiersAndAuthorization() throws {
        let request = try #require(VPSPlaybackExperiment.request(for: videoId))
        #expect(request.url?.absoluteString == "https://m.artfish.top:8443/ytmusic/resolve?id=aqz-KE-bpKQ")
        #expect(request.httpShouldHandleCookies == false)
        #expect(VPSPlaybackExperiment.request(for: "other-video") == nil)
        let paired = try #require(VPSPlaybackExperiment.request(for: "ZU_Q978h6YM", token: "fixture"))
        #expect(paired.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
        #expect(VPSPlaybackExperiment.request(for: "bad/id", token: "fixture") == nil)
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
    @Test func onlyTransportFailuresPermitFallback() throws {
        for status in [401, 403, 404, 422, 429] {
            #expect(throws: MusicError.self) { try VPSPlaybackExperiment.validateStatus(status) }
        }
        for status in [502, 503, 504] {
            #expect(throws: VPSPlaybackExperiment.Failure.self) { try VPSPlaybackExperiment.validateStatus(status) }
        }
    }

    @Test func acceptsTwoRenditions() throws {
        let high = try JSONSerialization.jsonObject(with: body()) as! [String: Any]
        var low = high
        low["itag"] = 139
        low["url"] = (high["url"] as! String).replacingOccurrences(of: "itag=140", with: "itag=139")
        let data = try JSONSerialization.data(withJSONObject: ["videoId": videoId, "best": high, "light": low])
        let result = try VPSPlaybackExperiment.decodeChoices(data, videoId: videoId, now: now)
        #expect(result.best.itag == 140)
        #expect(result.light.itag == 139)
        #expect(result.light.isDataSaver)
    }
}
