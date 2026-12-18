import Foundation
import Testing
@testable import KodaCore

/// Opt-in: one stream through the real muted Player, no downloaded-state reuse.
/// The caller keeps exact song IDs private and compares stable and experimental
/// code in fresh processes. Log only classifications; never log stream URLs.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["KODA_EXACT_PLAYBACK"] == "1"))
struct ExactPlaybackProbe {
    @Test func classifyStartup() async throws {
        let raw = try #require(ProcessInfo.processInfo.environment["KODA_EXACT_VIDEO"])
        let valid = raw.utf8.count == 11 && raw.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) ||
                (48...57).contains($0) || $0 == 45 || $0 == 95
        }
        try #require(valid, "Expected an exact video ID")

        let suite = "koda.exact-playback." + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let player = Player(music: YouTubeMusic(defaultsSuite: suite))
        defer { player.stop() }
        player.isMuted = true
        player.autoplay = false
        player.play([Song(id: raw, title: "Playback sample", artistLine: "")])
        let deadline = ContinuousClock.now.advanced(by: .seconds(25))
        var streamReachedPlayer = false
        while ContinuousClock.now < deadline {
            streamReachedPlayer = streamReachedPlayer || player.phase == .ready
            if player.current?.id == raw && streamReachedPlayer && player.position() >= 2 {
                print("KODA_EXACT_RESULT=audio-advanced")
                return
            }
            if case .failed(let message) = player.phase {
                let verdict: String
                if message.hasPrefix("YouTube is refusing playback") { verdict = "upstream-refused" }
                else if streamReachedPlayer { verdict = "player-failed" }
                else { verdict = "failed-before-audio" }
                print("KODA_EXACT_RESULT=" + verdict)
                return
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        print("KODA_EXACT_RESULT=" + (streamReachedPlayer ? "player-timeout" : "resolver-timeout"))
    }
}
