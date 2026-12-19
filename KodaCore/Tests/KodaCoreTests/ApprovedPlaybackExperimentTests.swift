import Foundation
import Testing
@testable import KodaCore

@Suite struct ApprovedPlaybackExperimentTests {
    let song = "fixture-song"
    let supplied = "https://r1.googlevideo.com/videoplayback?expire=4102444800"
    func response(status: String = "OK", id: String = "fixture-song", location: String? = nil) throws -> JSON {
        let data = try JSONSerialization.data(withJSONObject: [
            "playabilityStatus": ["status": status],
            "videoDetails": ["videoId": id, "lengthSeconds": 240],
            "streamingData": ["formats": [[
                "mimeType": "audio/mp4; codecs=\"mp4a.40.2\"", "itag": 140,
                "contentLength": "32000", "url": location ?? supplied,
            ]]],
        ])
        return try JSON(data: data)
    }

    actor Probe {
        private(set) var calls = 0
        func resolve(_ url: URL) -> Set<URL> { calls += 1; return [url] }
    }

    @Test func explicitDenialAndWrongSongNeverRunTheAlternate() async throws {
        let probe = Probe(), target = try #require(URL(string: supplied))
        for (status, id) in [("LOGIN_REQUIRED", song), ("UNPLAYABLE", song), ("", song), ("OK", "other-song")] {
            let result = try await ApprovedPlaybackExperiment.resolve(response(status: status, id: id), videoId: song) { _ in
                await probe.resolve(target)
            }
            #expect(result == nil)
        }
        #expect(await probe.calls == 0)
    }

    @Test func staleOrUnapprovedURLsAreRejected() async throws {
        let probe = Probe(), other = try #require(URL(string: "https://r2.googlevideo.com/another?a=1"))
        let expired = try response(location: "https://r1.googlevideo.com/videoplayback?expire=1")
        let expiredResult = try await ApprovedPlaybackExperiment.resolve(expired, videoId: song) { _ in
            await probe.resolve(other)
        }
        #expect(expiredResult == nil)
        #expect(await probe.calls == 0)
        let mismatch = try await ApprovedPlaybackExperiment.resolve(response(), videoId: song) { _ in
            await probe.resolve(other)
        }
        #expect(mismatch == nil)
        #expect(await probe.calls == 1)
    }

    @Test func referenceMayConfirmOnlyTheOriginalRendition() async throws {
        let url = try #require(URL(string: supplied))
        let result = try await ApprovedPlaybackExperiment.resolve(response(), videoId: song) { _ in [url] }
        #expect(result?.url == url)
        #expect(result?.itag == 140)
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

@Suite struct IndependentAudioFallbackBudgetTests {
    @Test func successfulValueReturnsImmediately() async throws {
        let value: Int? = try await IndependentAudioFallback.withinBudget(.seconds(60)) { 42 }
        #expect(value == 42)
    }

    actor BlockingExtractor {
        private var pending: CheckedContinuation<Void, Never>?
        func block(_ entered: AsyncStream<Void>.Continuation) async {
            await withCheckedContinuation { continuation in
                pending = continuation
                entered.yield(())
                entered.finish()
            }
        }
        func isBlocked() -> Bool { pending != nil }
        func release() {
            pending?.resume()
            pending = nil
        }
    }

    @Test func timeoutDoesNotJoinUncooperativeExtractor() async throws {
        let gate = BlockingExtractor()
        let (entered, signal) = AsyncStream<Void>.makeStream()
        // A watchdog only prevents a regression from hanging CI indefinitely.
        let watchdog = Task.detached {
            do { try await Task.sleep(for: .seconds(60)) } catch { return }
            await gate.release()
        }
        defer { watchdog.cancel() }
        let value: Int? = try await IndependentAudioFallback.withinBudget(.milliseconds(80), waitForTimeout: { _ in
            // Trigger the deadline only after work has entered the blocking
            // section. No comparison against a loaded CI runner's wall clock.
            var iterator = entered.makeAsyncIterator()
            _ = await iterator.next()
        }) {
            await gate.block(signal)
            return 7
        }
        let blocked = await gate.isBlocked()
        await gate.release()
        #expect(value == nil)
        #expect(blocked)
    }

    @Test func URLMetadataAndMuxedPlayback() throws {
        let url = try #require(URL(string: "https://r1.googlevideo.com/videoplayback?itag=140&clen=120000&dur=200.4&expire=4102444800"))
        let audio = try #require(IndependentAudioFallback.resolvedURL(url, videoId: "fixture", muxed: false))
        #expect(audio.itag == 140)
        #expect(audio.contentLength == 120000)
        #expect(audio.duration == 200.4)
        #expect(audio.source == .independentExtractor)
        let muxed = try #require(IndependentAudioFallback.resolvedURL(url, videoId: "fixture", muxed: true))
        #expect(muxed.isMuxed)
        #expect(muxed.contentLength == nil)
        let unknownLength = try #require(URL(string: "https://r1.googlevideo.com/videoplayback?itag=140"))
        #expect(IndependentAudioFallback.resolvedURL(unknownLength, videoId: "fixture", muxed: false) != nil)
    }
}
