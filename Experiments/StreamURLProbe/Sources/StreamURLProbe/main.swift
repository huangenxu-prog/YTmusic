import Foundation
import YouTubeKit

// Public Blender Foundation control, not a track that returned LOGIN_REQUIRED.
let publicSample = "aqz-KE-bpKQ"
do {
    let streams = try await YouTube(videoID: publicSample, methods: [.local]).streams
    let audioURLs = Set(streams.filter {
        $0.includesAudioTrack && !$0.includesVideoTrack &&
        $0.url.scheme == "https" && $0.url.host != nil && $0.url.user == nil && $0.url.password == nil
    }.map(\.url))
    let nativeAudio = Set(streams.filter {
        audioURLs.contains($0.url) && $0.isNativelyPlayable
    }.map(\.url))
    print("URL_PROBE audio_addresses=\(audioURLs.count) native_audio_addresses=\(nativeAudio.count)")
} catch {
    // Never print a signed URL, session value or server response body.
    print("URL_PROBE extraction_failed type=\(String(reflecting: type(of: error)))")
}
