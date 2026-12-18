import Foundation

/// Experimental format compatibility using only the original approved response.
/// Normalize container metadata without issuing another resolver request.
enum ApprovedPlaybackExperiment {
    static func approvedCandidates(_ response: JSON, videoId: String, now: Date) -> [ResolvedStream] {
        guard response["playabilityStatus"]["status"].string == "OK",
              response["videoDetails"]["videoId"].string == videoId else { return [] }
        let streams = response["streamingData"]
        let formats = streams["adaptiveFormats"].array + streams["formats"].array
        return formats.compactMap { format in
            let mime = (format["mimeType"].string ?? "").split(separator: ";").map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }
            guard mime.first == "audio/mp4",
                  mime.dropFirst().contains(where: { $0.hasPrefix("codecs=") && $0.contains("mp4a.") && !$0.contains(",") }),
                  !format["audioTrack"].exists || format["audioTrack"]["audioIsDefault"].bool == true,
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

    static func resolve(_ response: JSON, videoId: String, now: Date = Date()) -> ResolvedStream? {
        approvedCandidates(response, videoId: videoId, now: now).first
    }
}
