import Foundation

/// Explicitly isolated experiment against the deployed, single-resource endpoint.
/// No account data, cookies, audio relay, or arbitrary video IDs are sent.
enum VPSPlaybackExperiment {
    static let testVideoID = "aqz-KE-bpKQ"
    static func supports(_ id: String) -> Bool { id == testVideoID }

    struct Reply: Decodable {
        let videoId: String
        let url: URL
        let itag: Int
        let mimeType: String
        let contentLength: Int64
        let duration: Double
        let expiresAt: Double
        let resolveMs: Int?
    }

    static func request(for videoId: String) -> URLRequest? {
        guard supports(videoId) else { return nil }
        var components = URLComponents(string: "https://m.artfish.top:8443/ytmusic/resolve")!
        components.queryItems = [URLQueryItem(name: "id", value: videoId)]
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 22)
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    static func decode(_ data: Data, videoId: String, now: Date = Date()) throws -> ResolvedStream {
        let reply = try JSONDecoder().decode(Reply.self, from: data)
        let url = reply.url
        let parameters = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func query(_ name: String) -> String? {
            let matches = parameters.filter { $0.name == name }
            return matches.count == 1 ? matches.first?.value : nil
        }
        guard supports(videoId), reply.videoId == videoId,
              reply.itag == 140, reply.mimeType.lowercased() == "audio/mp4",
              url.scheme == "https", let host = url.host?.lowercased(),
              host.hasSuffix(".googlevideo.com"), url.path == "/videoplayback",
              url.user == nil, url.password == nil, url.port == nil || url.port == 443,
              query("itag") == "140", query("mime") == "audio/mp4",
              query("clen").flatMap(Int64.init) == reply.contentLength,
              reply.contentLength > 0, reply.duration.isFinite, reply.duration > 0,
              reply.expiresAt.isFinite,
              query("expire").flatMap(Double.init) == reply.expiresAt,
              reply.expiresAt > now.timeIntervalSince1970 + 600
        else { throw MusicError.badResponse(200) }
        return ResolvedStream(
            videoId: videoId, url: url,
            userAgent: Clients.userAgent(for: url),
            itag: reply.itag, contentLength: reply.contentLength,
            duration: reply.duration, loudnessDb: nil,
            expiresAt: Date(timeIntervalSince1970: reply.expiresAt),
            source: .vpsResolver
        )
    }

    static func resolve(_ videoId: String, session: URLSession) async throws -> ResolvedStream {
        guard let request = request(for: videoId) else {
            throw MusicError.unplayable("VPS experiment: unsupported sample")
        }
        let start = ContinuousClock.now
        let (data, response) = try await session.data(for: request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw MusicError.network }
        guard http.statusCode == 200 else { throw MusicError.badResponse(http.statusCode) }
        guard http.url?.host == request.url?.host, http.url?.scheme == "https",
              http.url?.port == request.url?.port,
              http.url?.path == request.url?.path else { throw MusicError.badResponse(200) }
        let result = try decode(data, videoId: videoId)
        trace("stream resolver: VPS test sample resolved in \(start.duration(to: .now))")
        return result
    }
}
