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
