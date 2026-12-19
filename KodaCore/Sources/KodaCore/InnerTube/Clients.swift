import Foundation

/// The InnerTube identities Koda speaks as. Versions go stale after a few
/// months (HTTP 400 on browse is the symptom); bump them together, from the
/// bootstrap HTML of music.youtube.com and www.youtube.com.
enum Clients {
    /// The public key every YouTube web client embeds. Not a secret: it is in
    /// YouTube's own JavaScript and names only the client type.
    static let apiKey = "AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8"

    /// Sent wherever Koda speaks as a web client; must look plausible against the versions below.
    static let browserUserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"

    static let webVersion = "2.20260903.01.00"
    static let webRemixVersion = "1.20260901.12.00"

    /// The stream client: one `/player` call under Koda's own visitorData,
    /// plain URLs on every format, whole files served in ranges.
    /// [verified October 2026: AAC itags 139/140 with URLs, no cipher]
    enum VisionOS {
        static let name = "VISIONOS"
        static let version = "1.02"
        static let id = "101"
        static let userAgent = "com.google.visionos.youtube/1.02(RealityDevice14,1; U; CPU visionOS 25_6_0 like Mac OS X; GB)"
        static let fields: [String: String] = [
            "clientScreen": "WATCH",
            "platform": "MOBILE",
            "deviceMake": "Apple",
            "deviceModel": "RealityDevice14,1",
            "osName": "visionOS",
            "osVersion": "25.6.0.23O471",
        ]
    }
}


extension Clients {
    struct PlayerClient: Sendable {
        let name: String
        let version: String
        let id: String
        let userAgent: String
        let fields: [String: String]
        let androidSDKVersion: Int?
        let sendsPlaybackNonce: Bool
    }

    static let visionOS = PlayerClient(
        name: VisionOS.name, version: VisionOS.version, id: VisionOS.id,
        userAgent: VisionOS.userAgent, fields: VisionOS.fields,
        androidSDKVersion: nil, sendsPlaybackNonce: true
    )

    /// Last-resort native client used by the Android resolver before iOS.
    static let androidVR = PlayerClient(
        name: "ANDROID_VR", version: "1.65.10", id: "28",
        userAgent: "com.google.android.apps.youtube.vr.oculus/1.65.10 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip",
        fields: [
            "deviceMake": "Oculus",
            "deviceModel": "Quest 3",
            "osName": "Android",
            "osVersion": "12L",
        ],
        androidSDKVersion: 32, sendsPlaybackNonce: false
    )

    /// Tried after ANDROID_VR for videos that client does not expose.
    static let iOS = PlayerClient(
        name: "IOS", version: "21.02.3", id: "5",
        userAgent: "com.google.ios.youtube/21.02.3 (iPhone16,2; U; CPU iOS 18_1_0 like Mac OS X)",
        fields: [
            "deviceMake": "Apple",
            "deviceModel": "iPhone16,2",
            "osName": "iPhone",
            "osVersion": "18.1.0.22B83",
        ],
        androidSDKVersion: nil, sendsPlaybackNonce: true
    )

    static let newPipeAndroidUserAgent =
        "com.google.android.youtube/21.03.36 (Linux; U; Android 15; GB) gzip"

    /// googlevideo binds many URLs to the client named by their c= query item.
    static func userAgent(for url: URL, fallback: String = browserUserAgent) -> String {
        let client = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first(where: { $0.name == "c" })?.value?.uppercased()
        switch client {
        case "VISIONOS": return visionOS.userAgent
        case "ANDROID_VR": return androidVR.userAgent
        case "IOS": return iOS.userAgent
        case "ANDROID", "ANDROID_TESTSUITE", "ANDROID_MUSIC": return newPipeAndroidUserAgent
        default: return fallback
        }
    }
}
