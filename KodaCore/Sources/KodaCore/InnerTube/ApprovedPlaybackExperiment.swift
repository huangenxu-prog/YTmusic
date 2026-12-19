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


/// Apple-platform equivalent of the Android resolver's independent NewPipe tier.
/// YouTubeKit performs its own watch-page, player-client and signature extraction;
/// this code only selects a native AAC stream and supplies the metadata Koda's cache needs.
enum IndependentAudioFallback {
    private struct TimedOut: Error {}

    static func resolve(
        _ videoId: String, session: URLSession, timeout: Duration
    ) async throws -> StreamResolver.Choices? {
        let streams: [YouTubeKit.Stream]
        do {
            streams = try await withThrowingTaskGroup(of: [YouTubeKit.Stream].self) { group in
                group.addTask {
                    try await YouTube(videoID: videoId, methods: [.local]).streams
                }
                group.addTask {
                    try await Task.sleep(for: timeout)
                    throw TimedOut()
                }
                guard let first = try await group.next() else { throw TimedOut() }
                group.cancelAll()
                return first
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            return nil
        }

        let audio = streams.filter {
            $0.includesAudioTrack && !$0.includesVideoTrack &&
            $0.isNativelyPlayable && ($0.fileExtension == .m4a || $0.fileExtension == .mp4)
        }
        guard !audio.isEmpty else { return nil }
        let ordered = audio.sorted { bitrate($0) < bitrate($1) }
        guard let high = await resolved(ordered.last!, videoId: videoId, session: session) else { return nil }
        let low = await resolved(ordered.first!, videoId: videoId, session: session) ?? high
        var light = low
        light.isDataSaver = low.url != high.url
        return StreamResolver.Choices(best: high, light: light)
    }

    private static func bitrate(_ stream: YouTubeKit.Stream) -> Int {
        stream.averageBitrate ?? stream.bitrate ?? 0
    }

    private static func resolved(
        _ candidate: YouTubeKit.Stream, videoId: String, session: URLSession
    ) async -> ResolvedStream? {
        do {
            try await candidate.waitUntilAvailable()
            var request = URLRequest(url: candidate.url)
            request.timeoutInterval = 6
            request.setValue(Clients.userAgent(for: candidate.url), forHTTPHeaderField: "User-Agent")
            request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
            let (_, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  http.statusCode == 206 || http.statusCode == 200 else { return nil }
            let length = totalLength(http)
            guard let length, length > 0 else { return nil }
            let query = URLComponents(url: candidate.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let expiry = query.first(where: { $0.name == "expire" })?.value
                .flatMap(Double.init).map(Date.init(timeIntervalSince1970:))
            return ResolvedStream(
                videoId: videoId, url: candidate.url,
                userAgent: Clients.userAgent(for: candidate.url),
                itag: query.first(where: { $0.name == "itag" })?.value.flatMap(Int.init) ?? 0,
                contentLength: length,
                duration: nil, loudnessDb: nil, expiresAt: expiry,
                source: .independentExtractor
            )
        } catch {
            return nil
        }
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
