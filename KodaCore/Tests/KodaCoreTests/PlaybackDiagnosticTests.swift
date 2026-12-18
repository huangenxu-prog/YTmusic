import Testing
@testable import KodaCore

struct PlaybackDiagnosticTests {
    @Test func resolverStagesHaveDistinctLabels() {
        let cases: [PlaybackDiagnostic] = [.loginRequired, .contentUnavailable, .noStreamingData, .noSupportedAudio, .audioRangeDenied]
        for (index, stage) in cases.enumerated() {
            #expect(PlaybackDiagnostic.message(for: stage).hasPrefix("诊断 R\(index + 1)："))
        }
    }

    @Test func mediaAndResolverHTTPAreDistinguishable() {
        #expect(PlaybackDiagnostic.message(for: MusicError.badResponse(403)).hasPrefix("诊断 R6："))
        #expect(PlaybackDiagnostic.mediaFailure(httpStatus: 403).hasPrefix("诊断 P1："))
        #expect(PlaybackDiagnostic.mediaFailure(httpStatus: -1).hasPrefix("诊断 P2："))
    }
}
