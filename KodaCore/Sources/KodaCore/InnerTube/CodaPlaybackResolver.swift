import Foundation

public enum CodaResolverConfiguration {
    private static let key = "ytmusic.coda.configuration.v1"
    static var configuration: (URL, String)? {
        guard let values = UserDefaults.standard.stringArray(forKey: key), values.count == 2,
              let url = URL(string: values[0]) else { return nil }
        return (url, values[1])
    }
    @discardableResult public static func configure(endpoint: String, token: String) -> Bool {
        guard let url = URL(string: endpoint), url.scheme == "https",
              url.host != nil, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil,
              url.path.hasSuffix("/ytmusic-coda/resolve"),
              token.utf8.count == 64,
              token.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { return false }
        UserDefaults.standard.set([endpoint, token], forKey: key)
        return true
    }
}

enum CodaPlaybackResolver {
    private struct Reply: Decodable {
        let status: String
        let videoId: String
        let url: URL?
        let platform: String?
        let duration: Double?
        let expiresIn: Int?
        let publicFullTrackVerified: Bool?
    }

    static func resolve(_ song: Song, session: URLSession) async throws -> ResolvedStream? {
        guard let (endpoint, token) = CodaResolverConfiguration.configuration,
              !song.title.isEmpty, !song.artistLine.isEmpty,
              !song.isVideo, let duration = song.duration, duration.isFinite, duration > 0
        else { return nil }
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 7)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "videoId": song.id, "title": song.title, "artist": song.artistLine,
            "duration": duration, "album": song.album?.title ?? ""
        ])
        let started = Date()
        do {
            let (data, response) = try await session.data(for: request)
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  http.url == endpoint, data.count <= 16384,
                  let reply = try? JSONDecoder().decode(Reply.self, from: data),
                  reply.status == "ok", reply.videoId == song.id,
                  reply.publicFullTrackVerified == true,
                  let url = reply.url, let host = url.host?.lowercased(),
                  url.scheme == "https", url.user == nil, url.password == nil,
                  url.port == nil || url.port == 443,
                  let seconds = reply.duration, seconds.isFinite, abs(seconds - duration) <= 4,
                  let ttl = reply.expiresIn, (6...30).contains(ttl)
            else { return nil }
            let qqHosts = ["isure.stream.qqmusic.qq.com", "dl.stream.qqmusic.qq.com",
                           "ws.stream.qqmusic.qq.com", "streamoc.music.tc.qq.com",
                           "aqqmusic.tc.qq.com", "sjy6.stream.qqmusic.qq.com"]
            guard (reply.platform == "tx" && qqHosts.contains(host)) ||
                  (reply.platform == "wy" && (host.hasSuffix(".music.126.net") || host.hasSuffix(".music.163.com")))
            else { return nil }
            let expires = started.addingTimeInterval(Double(ttl))
            guard expires.timeIntervalSinceNow > 4 else { return nil }
            return ResolvedStream(videoId: song.id, url: url, userAgent: "MusicXStudio-Coda-Pilot/0.1",
                                  itag: 0, contentLength: nil, duration: seconds,
                                  loudnessDb: nil, expiresAt: expires, source: .codaResolver)
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            return nil
        }
    }
}
