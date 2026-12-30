import Foundation
import SailCore

/// A local preference only. Choose before creating the offer. A second
/// transport would require another authenticated and potentially billable call.
public enum CallTransport: String, Codable, Sendable {
    case system, native

    public static var nativeAvailable: Bool {
        #if VOX_RTC && canImport(VoxRTC)
        true
        #else
        false
        #endif
    }

    func selected(operating: Bool, video: Bool, omni: Bool) -> Self {
        guard self == .native, Self.nativeAvailable, operating, video, !omni else { return .system }
        return .native
    }

    var kind: LatencyKind { self == .native ? .native : .webKit }

    var routeFailure: String {
        switch self {
        case .system: "实时服务已应答，但系统媒体线路未连通。请重试或切换网络。"
        case .native: "原生媒体线路未连通。请在「对话设置」中将媒体通道切回「系统」后重试。"
        }
    }
}

/// Phase progress is monotonic for timeouts, but the current transport can
/// be lost. A start packet, even a valid one, is not a microphone permit.
struct CaptureTransport {
    private(set) var media = false
    private(set) var events = false
    private var closed = false
    var suspended = false

    mutating func connected() { if !closed { media = true } }
    mutating func opened() { if !closed { events = true } }
    mutating func disconnect() {
        closed = true
        media = false
        events = false
    }
    func permitsCapture(session: Bool) -> Bool { session && media && events && !closed && !suspended }
}

/// One answer, one peer. Network selection can take several seconds before
/// WebKit sends its first DTLS packet. Count forward progress only once.
struct MediaHandshake {
    enum Phase: Int {
        case route, encryption, channel, session

        var stage: LatencyStage {
            switch self {
            case .route: .rtcRoute
            case .encryption: .rtcHandshake
            case .channel: .rtcEvents
            case .session: .rtcSession
            }
        }

        var allowance: Duration {
            switch self {
            case .route, .encryption: .seconds(16)
            case .channel, .session: .seconds(10)
            }
        }

        var timeout: String {
            switch self {
            case .route: CallTransport.system.routeFailure
            case .encryption: "已选定媒体线路，但加密握手超时。请稍后重试或切换网络。"
            case .channel: "媒体连接已加密，但事件通道未打开。请重新连接。"
            case .session: "事件通道已打开，实时服务未发出通话开始信号。请重新连接。"
            }
        }
    }

    struct Expired: LocalizedError {
        let phase: Phase
        let route: CallTransport
        init(phase: Phase, route: CallTransport = .system) {
            self.phase = phase
            self.route = route
        }
        var message: String { phase == .route ? route.routeFailure : phase.timeout }
        var errorDescription: String? { message }
    }

    private let limit: ContinuousClock.Instant
    private(set) var phase: Phase = .route
    private(set) var since: ContinuousClock.Instant
    var deadline: ContinuousClock.Instant { min(limit, since.advanced(by: phase.allowance)) }

    init(at now: ContinuousClock.Instant = .now) {
        since = now
        limit = now.advanced(by: .seconds(32))
    }

    /// WebKit can coalesce notifications, or report ICE again after DTLS.
    /// No network state alone authorizes sending microphone or screen data.
    mutating func advance(to next: Phase, at now: ContinuousClock.Instant = .now) -> Bool {
        guard next.rawValue > phase.rawValue, now >= since, now < deadline else { return false }
        phase = next
        since = now
        return true
    }
}
