import Foundation

/// Reuses MusicX-Studio's published metadata and authorized playback API.
enum StudioPlaybackResolver {
    static let platforms = ["kw", "kg", "wy", "tx"]
    static let base = URL(string: "https://115.175.77.111")!

    /// Verify the first bytes of the authorized HTTPS resource, without downloading the track.
    static func mediaReachable(_ stream: ResolvedStream, session: URLSession) async -> Bool {
        guard stream.source == .studioResolver, stream.url.scheme == "https" else { return false }
        var request = URLRequest(url: stream.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6)
        request.httpShouldHandleCookies = false
        request.setValue(stream.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("bytes=0-511", forHTTPHeaderField: "Range")
        do {
            let (bytes, response) = try await session.bytes(for: request)
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse,
                  [200, 206].contains(http.statusCode),
                  http.url?.scheme == "https", http.url?.host == stream.url.host else { return false }
            var iterator = bytes.makeAsyncIterator()
            var prefix: [UInt8] = []
            for _ in 0..<12 {
                guard let byte = try await iterator.next() else { break }
                prefix.append(byte)
            }
            return acceptsMediaPrefix(prefix, mime: http.mimeType)
        } catch { return false }
    }

    static func acceptsMediaPrefix(_ bytes: [UInt8], mime: String?) -> Bool {
        guard bytes.count >= 4 else { return false }
        let ascii = String(decoding: bytes, as: UTF8.self).lowercased()
        guard !ascii.hasPrefix("<"), !ascii.hasPrefix("{"), !ascii.hasPrefix("[") else { return false }
        let type = (mime ?? "").lowercased()
        if type.hasPrefix("audio/") { return true }
        return (type == "application/octet-stream" || type == "video/mp4" || type.isEmpty) &&
            (bytes.starts(with: [0x49, 0x44, 0x33]) ||
             bytes.starts(with: [0x66, 0x4c, 0x61, 0x43]) ||
             (bytes[0] == 0xff && bytes[1] & 0xe0 == 0xe0) ||
             (bytes.count >= 8 && Array(bytes[4..<8]) == [0x66, 0x74, 0x79, 0x70]))
    }

    struct Track: Decodable, Sendable {
        let source: String
        let sourceID: String
        let title: String
        let artist: String
        let album: String?
        let albumID: String?
        let duration: Double?
        let songId: String?
        let strMediaMid: String?
        let albumMid: String?
        let hash: String?

        enum CodingKeys: String, CodingKey {
            case source, sourceID, title, artist, album, albumID, duration, songId, strMediaMid, albumMid, hash
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            func string(_ key: CodingKeys) -> String? {
                if let s = try? c.decode(String.self, forKey: key) { return s }
                if let n = try? c.decode(Int64.self, forKey: key) { return String(n) }
                return nil
            }
            source = try c.decode(String.self, forKey: .source)
            sourceID = try c.decode(String.self, forKey: .sourceID)
            title = try c.decode(String.self, forKey: .title)
            artist = try c.decode(String.self, forKey: .artist)
            album = string(.album)
            albumID = string(.albumID)
            duration = (try? c.decode(Double.self, forKey: .duration)) ?? string(.duration).flatMap(Double.init)
            songId = string(.songId)
            strMediaMid = string(.strMediaMid)
            albumMid = string(.albumMid)
            hash = string(.hash)
        }
    }

    private struct OptionalTrack: Decodable {
        let value: Track?
        init(from decoder: Decoder) { value = try? Track(from: decoder) }
    }

    static func decodeTracks(_ data: Data) -> [Track] {
        (try? JSONDecoder().decode([OptionalTrack].self, from: data))?.compactMap(\.value) ?? []
    }

    private struct Reply: Decodable {
        let url: URL
        let track_id: String
        let resolved_source: String
        let quality: String
        let expires_in: Int
    }

    private static func normalized(_ text: String) -> String {
        let value = text.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        return String(String.UnicodeScalarView(value.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }))
    }

    private static func artistKeys(_ text: String) -> [String] {
        text.replacingOccurrences(of: " feat. ", with: "/", options: .caseInsensitive)
            .replacingOccurrences(of: " & ", with: "/")
            .components(separatedBy: CharacterSet(charactersIn: "/,、，"))
            .map(normalized).filter { !$0.isEmpty }.sorted()
    }

    static func matches(_ track: Track, title: String, artist: String) -> Bool {
        let wantedTitle = normalized(title)
        let wantedArtists = artistKeys(artist)
        return !wantedTitle.isEmpty && !wantedArtists.isEmpty &&
            normalized(track.title) == wantedTitle && artistKeys(track.artist) == wantedArtists
    }

    private static func request(_ path: [String], query: [URLQueryItem], session: URLSession, timeout: TimeInterval) async throws -> Data? {
        let endpoint = path.reduce(base) { $0.appendingPathComponent($1) }
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else { return nil }
        components.queryItems = query
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await session.data(for: request)
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse, http.url == url else {
                ResolverDiagnostics.event("Studio result=invalid_response_origin")
                return nil
            }
            ResolverDiagnostics.event("Studio operation=\(path.contains("content") ? "search" : "playback") http=\(http.statusCode)")
            if http.statusCode == 401 || http.statusCode == 403 {
                throw MusicError.unplayable("Studio authorization denied")
            }
            guard http.statusCode == 200, data.count <= 2_000_000 else { return nil }
            return data
        } catch is CancellationError {
            try Task.checkCancellation()
            ResolverDiagnostics.event("Studio result=request_cancelled")
            return nil
        } catch let error as MusicError {
            throw error
        } catch {
            try Task.checkCancellation()
            ResolverDiagnostics.event("Studio result=transport_error code=\((error as? URLError)?.code.rawValue ?? -1)")
            return nil
        }
    }

    private static func tracks(platform: String, title: String, artist: String, session: URLSession) async throws -> [Track] {
        let keyword = String((title + " " + artist).prefix(128))
        let query = [URLQueryItem(name: "operation", value: "search"),
                     URLQueryItem(name: "platform", value: platform),
                     URLQueryItem(name: "keyword", value: keyword),
                     URLQueryItem(name: "page", value: "1"),
                     URLQueryItem(name: "limit", value: "20")]
        let start = ContinuousClock.now
        guard let data = try await request(["api","v1","content"], query: query, session: session, timeout: 8) else {
            ResolverDiagnostics.event("Studio search platform=\(platform) result=unavailable elapsed=\(start.duration(to: .now))")
            return []
        }
        let rows = decodeTracks(data)
        let matched = rows.filter {
            $0.source == platform && $0.sourceID.range(of: platform == "wy" ? "^[1-9][0-9]{0,18}$" : "^[A-Za-z0-9_-]{1,128}$", options: .regularExpression) != nil &&
            matches($0, title: title, artist: artist)
        }
        ResolverDiagnostics.event("Studio search platform=\(platform) rows=\(rows.count) matches=\(matched.count) elapsed=\(start.duration(to: .now))")
        return matched
    }

    private static func resolveTrack(_ track: Track, videoId: String, session: URLSession) async throws -> ResolvedStream? {
        var query = [URLQueryItem(name: "quality", value: "128k"),
                     URLQueryItem(name: "title", value: track.title),
                     URLQueryItem(name: "artist", value: track.artist)]
        for (key, value) in [("album", track.album), ("album_id", track.albumID), ("duration", track.duration.map { String($0) }),
                             ("song_number", track.songId), ("media_mid", track.strMediaMid), ("album_mid", track.albumMid), ("track_hash", track.hash)] {
            if let value, !value.isEmpty { query.append(URLQueryItem(name: key, value: value)) }
        }
        guard let data = try await request(["api","v1","playback",track.source,track.sourceID], query: query, session: session, timeout: 12) else { return nil }
        return decodeStream(data, track: track, videoId: videoId, serverHost: base.host)
    }

    /// Studio returns 0 when an authorized URL has no declared expiry. Use it for
    /// immediate playback only; it is never eligible for future cache reuse.
    static func decodeStream(_ data: Data, track: Track, videoId: String, serverHost: String?, now: Date = Date()) -> ResolvedStream? {
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data),
              reply.track_id == track.sourceID, reply.resolved_source == track.source, reply.quality == "128k",
              (reply.expires_in == 0 || (7...300).contains(reply.expires_in)), let host = reply.url.host?.lowercased(),
              reply.url.scheme == "https", reply.url.user == nil, reply.url.password == nil,
              reply.url.port == nil || reply.url.port == 443, reply.url.fragment == nil,
              host != serverHost, host.contains("."), host.range(of: "^[0-9.]+$", options: .regularExpression) == nil,
              !host.hasSuffix(".local"), !host.hasSuffix(".internal"), !host.hasSuffix(".localhost"), !host.hasSuffix(".test")
        else { return nil }
        let duration = track.duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        return ResolvedStream(videoId: videoId, url: reply.url, userAgent: "MusicXStudio-YTmusic/1.0",
                              itag: 0, contentLength: nil, duration: duration, loudnessDb: nil,
                              expiresAt: reply.expires_in == 0 ? nil : now.addingTimeInterval(Double(reply.expires_in) - 2), source: .studioResolver)
    }

    // A previously verified platform track can be reused to request a fresh authorized
    // address. Never store the address here or reuse a failed authorization.
    private actor MatchCache {
        struct Entry: Sendable {
            let track: Track
            let expires: Date
        }
        private var entries: [String: Entry] = [:]

        func get(_ key: String) -> Track? {
            guard let entry = entries[key], entry.expires > Date() else {
                entries[key] = nil
                return nil
            }
            return entry.track
        }

        func put(_ track: Track, key: String) {
            if entries.count >= 1000 {
                entries = entries.filter { $0.value.expires > Date() }
                if entries.count >= 1000 { entries.removeAll(keepingCapacity: true) }
            }
            entries[key] = Entry(track: track, expires: Date().addingTimeInterval(3600))
        }

        func remove(_ key: String) { entries[key] = nil }
    }

    private static let matchesCache = MatchCache()

    static func resolve(_ song: Song, session: URLSession) async throws -> ResolvedStream? {
        guard !song.title.isEmpty, !song.artistLine.isEmpty else { return nil }
        let title = song.title, artist = song.artistLine
        let key = song.id + "|" + title + "|" + artist
        var attemptedSource: String?
        if let track = await matchesCache.get(key) {
            if let stream = try await resolveTrack(track, videoId: song.id, session: session),
               await mediaReachable(stream, session: session) {
                return stream
            }
            await matchesCache.remove(key)
            attemptedSource = track.source
        }
        let candidates = try await withThrowingTaskGroup(of: [Track].self) { group in
            for platform in platforms {
                group.addTask { try await tracks(platform: platform, title: title, artist: artist, session: session) }
            }
            var result: [Track] = []
            for try await rows in group { result.append(contentsOf: rows) }
            return result
        }
        // The existing Studio platform order; at most one exact match per platform.
        let selected = platforms.compactMap { platform in candidates.first(where: { $0.source == platform }) }
        for track in selected where track.source != attemptedSource {
            try Task.checkCancellation()
            let start = ContinuousClock.now
            if let stream = try await resolveTrack(track, videoId: song.id, session: session),
               await mediaReachable(stream, session: session) {
                await matchesCache.put(track, key: key)
                ResolverDiagnostics.event("Studio playback platform=\(track.source) result=resolved elapsed=\(start.duration(to: .now))")
                return stream
            }
            ResolverDiagnostics.event("Studio playback platform=\(track.source) result=unavailable elapsed=\(start.duration(to: .now))")
        }
        return nil
    }
}
