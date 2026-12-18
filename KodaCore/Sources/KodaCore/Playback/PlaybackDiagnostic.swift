import Foundation

enum PlaybackDiagnostic: Error, Sendable {
    case loginRequired
    case contentUnavailable
    case noStreamingData
    case noSupportedAudio
    case audioRangeDenied

    static func message(for error: Error) -> String {
        if let diagnostic = error as? PlaybackDiagnostic {
            switch diagnostic {
            case .loginRequired: return "诊断 R1：YouTube 要求登录，未下发可播音轨。"
            case .contentUnavailable: return "诊断 R2：YouTube 说这条内容无法播放。"
            case .noStreamingData: return "诊断 R3：上游返回了歌曲信息，但没给音轨。"
            case .noSupportedAudio: return "诊断 R4：上游给了音轨，但未找到可用的 AAC 音频。"
            case .audioRangeDenied: return "诊断 R5：拿到了音轨，但服务器拒绝了音频分段请求。"
            }
        }
        switch error as? MusicError {
        case .badResponse(let status) where (400...599).contains(status):
            return "诊断 R6：获取音轨时 HTTP \(status)。"
        case .network, .rateLimited:
            return "诊断 R7：获取音轨时网络未完成或被限流。"
        default:
            return "诊断 R0：播放准备失败。"
        }
    }

    static func mediaFailure(httpStatus: Int?) -> String {
        if let code = httpStatus, (400...599).contains(code) {
            return "诊断 P1：已取得音轨，播放器请求返回 HTTP \(code)。"
        }
        return "诊断 P2：已取得音轨，但播放器未能继续读取。"
    }
}
