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
        guard let (endpoint, token) = CodaResolverConfiguration.configuration else {
            ResolverDiagnostics.event("Coda result=not_configured")
            return nil
        }
        guard !song.title.isEmpty, !song.artistLine.isEmpty else {
            ResolverDiagnostics.event("Coda result=missing_metadata")
            return nil
        }
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 7)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "videoId": song.id, "title": song.title, "artist": song.artistLine
        ])
        do {
            let (data, response) = try await session.data(for: request)
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse, http.url == endpoint else {
                ResolverDiagnostics.event("Coda result=invalid_response_origin")
                return nil
            }
            ResolverDiagnostics.event("Coda http=\(http.statusCode)")
            guard http.statusCode == 200, data.count <= 16384,
                  let reply = try? JSONDecoder().decode(Reply.self, from: data) else {
                return nil
            }
            guard reply.status == "ok" else {
                ResolverDiagnostics.event("Coda result=not_available")
                return nil
            }
            guard reply.videoId == song.id,
                  reply.publicFullTrackVerified == true,
                  let url = reply.url, let host = url.host?.lowercased(),
                  url.scheme == "https", url.user == nil, url.password == nil,
                  url.port == nil || url.port == 443,
                  let ttl = reply.expiresIn, (6...30).contains(ttl)
            else {
                ResolverDiagnostics.event("Coda result=invalid_or_unverified_rendition")
                return nil
            }
            let qqHosts = ["isure.stream.qqmusic.qq.com", "dl.stream.qqmusic.qq.com",
                           "ws.stream.qqmusic.qq.com", "streamoc.music.tc.qq.com",
                           "aqqmusic.tc.qq.com", "sjy6.stream.qqmusic.qq.com"]
            guard (reply.platform == "tx" && qqHosts.contains(host)) ||
                  (reply.platform == "wy" && (host.hasSuffix(".music.126.net") || host.hasSuffix(".music.163.com")))
            else { return nil }
            let seconds = reply.duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
            let expires = Date().addingTimeInterval(Double(ttl) - 2)
            guard expires.timeIntervalSinceNow > 4 else { return nil }
            return ResolvedStream(videoId: song.id, url: url, userAgent: "MusicXStudio-Coda-Pilot/0.1",
                                  itag: 0, contentLength: nil, duration: seconds,
                                  loudnessDb: nil, expiresAt: expires, source: .codaResolver)
        } catch {
            try Task.checkCancellation()
            ResolverDiagnostics.event("Coda result=transport_error code=\((error as? URLError)?.code.rawValue ?? -1)")
            return nil
        }
    }
}
