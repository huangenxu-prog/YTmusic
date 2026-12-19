import Foundation
import YouTubeKit

/// Experimental only. Never ask a second resolver to retry a refusal, a
/// missing playback grant, or a URL the primary response did not offer.
enum ApprovedPlaybackExperiment {
    static func approvedCandidates(_ response: JSON, videoId: String, now: Date) -> [ResolvedStream] {
        guard response["playabilityStatus"]["status"].string == "OK",
              response["videoDetails"]["videoId"].string == videoId else { return [] }
        let formats = response["streamingData"]["adaptiveFormats"].array + response["streamingData"]["formats"].array
        return formats.compactMap { format in
            let mime = format["mimeType"].string ?? ""
            guard mime.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("audio/mp4"),
                  let value = format["url"].nonEmpty, let url = URL(string: value),
                  url.scheme == "https", let host = url.host, host.hasSuffix(".googlevideo.com"),
                  url.user == nil, url.password == nil,
                  let itag = format["itag"].int,
                  let length = format["contentLength"].nonEmpty.flatMap({ Int64($0) }), length > 0,
                  let duration = response["videoDetails"]["lengthSeconds"].double, duration.isFinite, duration >= 120,
                  let expiry = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                      .first(where: { $0.name == "expire" })?.value.flatMap(Double.init),
                  expiry.isFinite
            else { return nil }
            let stream = ResolvedStream(videoId: videoId, url: url, userAgent: Clients.VisionOS.userAgent,
                itag: itag, contentLength: length, duration: duration, loudnessDb: format["loudnessDb"].double,
                expiresAt: Date(timeIntervalSince1970: expiry))
            return stream.isFresh(at: now) ? stream : nil
        }
    }

    static func resolve(
        _ response: JSON, videoId: String,
        reference: @Sendable (String) async throws -> Set<URL> = { id in
            let streams = try await YouTube(videoID: id, methods: [.local]).streams
            return Set(streams.filter {
                $0.includesAudioTrack && !$0.includesVideoTrack && $0.isNativelyPlayable
            }.map(\.url))
        }
    ) async throws -> ResolvedStream? {
        let candidates = approvedCandidates(response, videoId: videoId, now: Date())
        guard !candidates.isEmpty else { return nil }
        do {
            try Task.checkCancellation()
            let confirmed = try await reference(videoId)
            try Task.checkCancellation()
            return candidates.first { confirmed.contains($0.url) && $0.isFresh() }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            return nil
        }
    }
}


/// Apple-platform counterpart of the independent NewPipe tier. Keep the
/// caller's wait bounded even if the extractor is slow to acknowledge cancellation.
enum IndependentAudioFallback {
    static func resolve(
        _ videoId: String, timeout: Duration
    ) async throws -> StreamResolver.Choices? {
        try await withinBudget(timeout) {
            let streams = try await YouTube(videoID: videoId, methods: [.local]).streams
            let playable = streams.filter {
                $0.includesAudioTrack && $0.isNativelyPlayable &&
                ($0.fileExtension == .m4a || $0.fileExtension == .mp4)
            }
            let audio = playable.filter { !$0.includesVideoTrack }.sorted { bitrate($0) < bitrate($1) }
            // Like the Android playback path, use a progressive stream only if
            // no native audio-only rendition is present. It is not a download.
            guard let high = audio.last ?? playable.first(where: { $0.includesVideoTrack }) else { return nil }
            let low = audio.first ?? high
            try await high.waitUntilAvailable()
            try Task.checkCancellation()
            guard let best = resolved(high, videoId: videoId) else { return nil }
            // Don't delay the already available best rendition for a second
            // choice. A not-yet-available low rendition can safely use best.
            var light = low.availableAt <= Date() ? (resolved(low, videoId: videoId) ?? best) : best
            light.isDataSaver = light.url != best.url
            return StreamResolver.Choices(best: best, light: light)
        }
    }

    /// A structured task group must join its children at exit, even after
    /// cancelAll. Race the returned value instead, not the lifetime of work.
    static func withinBudget<Value: Sendable>(
        _ timeout: Duration,
        waitForTimeout: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        operation: @escaping @Sendable () async throws -> Value?
    ) async throws -> Value? {
        try Task.checkCancellation()
        let (results, continuation) = AsyncStream<Value>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let work = Task.detached {
            do {
                if let result = try await operation(), !Task.isCancelled {
                    continuation.yield(result)
                }
            } catch {
                // An extractor failure means the next tier can run.
            }
            continuation.finish()
        }
        let timer = Task.detached {
            do { try await waitForTimeout(timeout) } catch { return }
            continuation.finish()
        }
        defer {
            work.cancel()
            timer.cancel()
            continuation.finish()
        }
        var iterator = results.makeAsyncIterator()
        let result = await iterator.next()
        try Task.checkCancellation()
        return result
    }

    private static func bitrate(_ stream: YouTubeKit.Stream) -> Int {
        stream.averageBitrate ?? stream.bitrate ?? 0
    }

    private static func resolved(_ candidate: YouTubeKit.Stream, videoId: String) -> ResolvedStream? {
        resolvedURL(candidate.url, videoId: videoId, muxed: candidate.includesVideoTrack)
    }

    // No media request on the playback critical path. AVPlayer can open a
    // stream without a known length; the download path probes only if needed.
    static func resolvedURL(_ url: URL, videoId: String, muxed: Bool) -> ResolvedStream? {
        guard url.scheme == "https", url.user == nil, url.password == nil,
              let host = url.host, host.hasSuffix(".googlevideo.com") else { return nil }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { query.first(where: { $0.name == name })?.value }
        let length = value("clen").flatMap(Int64.init).flatMap { $0 > 0 ? $0 : nil }
        let duration = value("dur").flatMap(Double.init).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        let expiry = value("expire").flatMap(Double.init).flatMap { $0.isFinite ? Date(timeIntervalSince1970: $0) : nil }
        let stream = ResolvedStream(
            videoId: videoId, url: url, userAgent: Clients.userAgent(for: url),
            itag: value("itag").flatMap(Int.init) ?? 0,
            contentLength: muxed ? nil : length, duration: duration,
            loudnessDb: nil, expiresAt: expiry, isMuxed: muxed,
            source: .independentExtractor
        )
        return stream.isFresh() ? stream : nil
    }

    static func totalLength(_ response: HTTPURLResponse) -> Int64? {
        if let range = response.value(forHTTPHeaderField: "Content-Range"),
           let tail = range.split(separator: "/").last,
           let value = Int64(tail) {
            return value
        }
        guard response.statusCode == 200,
              let value = response.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init)
        else { return nil }
        return value
    }
}
