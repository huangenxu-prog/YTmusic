import Foundation

/// Owner-provided resolver credential. Never included in public source or build artifacts.
public enum VPSResolverConfiguration {
    private static let key = "ytmusic.personalVPS.token.v1"
    public static var token: String? { UserDefaults.standard.string(forKey: key) }

    @discardableResult public static func configure(token: String) -> Bool {
        guard token.utf8.count == 64,
              token.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { return false }
        UserDefaults.standard.set(token, forKey: key)
        return true
    }
}

enum VPSPlaybackExperiment {
    static let testVideoID = "aqz-KE-bpKQ"
    static func supports(_ id: String) -> Bool {
        id.utf8.count == 11 && id.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) ||
            (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }

    enum Failure: Error {
        case serviceUnavailable
    }

    struct Reply: Decodable {
        let videoId: String
        let url: URL
        let itag: Int
        let mimeType: String
        let contentLength: Int64
        let duration: Double
        let expiresAt: Double
    }

    struct Renditions: Decodable {
        let videoId: String
        let best: Reply
        let light: Reply?
    }

    static func request(for videoId: String, token: String? = nil) -> URLRequest? {
        guard supports(videoId), token != nil || videoId == testVideoID else { return nil }
        var components = URLComponents(string: "https://m.artfish.top:8443/ytmusic/resolve")!
        components.queryItems = [URLQueryItem(name: "id", value: videoId)]
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        return request
    }

    static func decodeReply(_ reply: Reply, videoId: String, now: Date) throws -> ResolvedStream {
        let url = reply.url
        let parameters = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func query(_ name: String) -> String? {
            let matches = parameters.filter { $0.name == name }
            return matches.count == 1 ? matches.first?.value : nil
        }
        guard supports(videoId), reply.videoId == videoId,
              [139, 140].contains(reply.itag), reply.mimeType.lowercased() == "audio/mp4",
              url.scheme == "https", let host = url.host?.lowercased(),
              host.hasSuffix(".googlevideo.com"), url.path == "/videoplayback",
              url.user == nil, url.password == nil, url.port == nil || url.port == 443,
              query("itag") == String(reply.itag), query("mime") == "audio/mp4",
              query("clen").flatMap(Int64.init) == reply.contentLength,
              reply.contentLength > 0, reply.duration.isFinite, reply.duration > 0,
              reply.expiresAt.isFinite,
              query("expire").flatMap(Double.init) == reply.expiresAt,
              reply.expiresAt > now.timeIntervalSince1970 + 600
        else { throw MusicError.badResponse(200) }
        return ResolvedStream(
            videoId: videoId, url: url, userAgent: Clients.userAgent(for: url),
            itag: reply.itag, contentLength: reply.contentLength,
            duration: reply.duration, loudnessDb: nil,
            expiresAt: Date(timeIntervalSince1970: reply.expiresAt),
            source: .vpsResolver
        )
    }

    static func decode(_ data: Data, videoId: String, now: Date = Date()) throws -> ResolvedStream {
        try decodeReply(JSONDecoder().decode(Reply.self, from: data), videoId: videoId, now: now)
    }

    static func decodeChoices(_ data: Data, videoId: String, now: Date = Date()) throws -> StreamResolver.Choices {
        if let pair = try? JSONDecoder().decode(Renditions.self, from: data) {
            guard pair.videoId == videoId else { throw MusicError.badResponse(200) }
            let best = try decodeReply(pair.best, videoId: videoId, now: now)
            var light = try pair.light.map { try decodeReply($0, videoId: videoId, now: now) } ?? best
            guard light.itag <= best.itag else { throw MusicError.badResponse(200) }
            light.isDataSaver = light.itag < best.itag
            return .init(best: best, light: light)
        }
        let stream = try decode(data, videoId: videoId, now: now)
        return .init(best: stream, light: stream)
    }

    static func validateStatus(_ status: Int) throws {
        switch status {
        case 200: return
        case 502, 503, 504: throw Failure.serviceUnavailable
        case 401, 403: throw MusicError.unplayable("Resolver authorization or playback denied")
        case 404, 422: throw MusicError.unplayable("No playable audio available")
        default: throw MusicError.badResponse(status)
        }
    }

    static func resolve(_ videoId: String, token: String?, session: URLSession) async throws -> StreamResolver.Choices {
        guard let request = request(for: videoId, token: token) else {
            throw MusicError.unplayable("Unsupported resolver request")
        }
        let start = ContinuousClock.now
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            if let e = error as? URLError,
               [.timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
                .dnsLookupFailed, .notConnectedToInternet].contains(e.code) {
                throw Failure.serviceUnavailable
            }
            throw MusicError.network
        }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw MusicError.network }
        guard http.url?.host == request.url?.host, http.url?.scheme == "https",
              http.url?.port == request.url?.port,
              http.url?.path == request.url?.path else { throw MusicError.badResponse(200) }
        try validateStatus(http.statusCode)
        let result = try decodeChoices(data, videoId: videoId)
        trace("stream resolver: VPS resolved in \(start.duration(to: .now))")
        return result
    }
}
