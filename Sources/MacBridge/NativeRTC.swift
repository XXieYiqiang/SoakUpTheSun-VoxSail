#if VOX_RTC && canImport(VoxRTC)
import Foundation
import CoreGraphics
import SailCore
import VoxRTC

/// The C adapter borrows a byte pointer only for the synchronous call.
/// Preserve its status code so each queue can apply its own error policy.
private extension Data {
    func withRTCBytes(_ consume: (UnsafePointer<UInt8>?, Int) -> Int32) -> Int32 {
        withUnsafeBytes { consume($0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
    }
}

/// The callback can run on either of the network threads. It copies bytes
/// before returning and never calls AppKit. Removal invalidates late events
/// even if a different peer is being negotiated for the same conversation.
private final class RTCMailboxes: @unchecked Sendable {
    static let shared = RTCMailboxes()
    private let lock = NSLock()
    private var next: UInt64 = 1
    private var sinks = [UInt64: AsyncStream<RTCSignal>.Continuation]()

    func add(_ stream: AsyncStream<RTCSignal>.Continuation) -> UInt64 {
        lock.withLock {
            let id = next
            next += 1
            sinks[id] = stream
            return id
        }
    }

    func remove(_ id: UInt64) {
        lock.withLock { sinks.removeValue(forKey:id) }?.finish()
    }

    func deliver(_ id: UInt64, _ signal: RTCSignal) -> Int32 {
        guard let sink = lock.withLock({ sinks[id] }) else { return 0 }
        if case .enqueued = sink.yield(signal) { return 1 }
        // Lost data channel messages can include stop or correction. Do not
        // interpret an incomplete stream as an uninterrupted command.
        remove(id)
        return 0
    }
}

enum RTCSignal: Sendable {
    case offer(String, partial: Bool)
    case route, secure, channel, accepted
    case message(Data)
    case rejected, disconnected, noRoute, iceGap, peerGap, channelLost
}

private let receiveRTC: VSReceive = { id, code, bytes, count in
    let signal: RTCSignal
    switch Int(code) {
    case VS_RTC_OFFER, VS_RTC_PARTIAL_OFFER:
        guard let bytes, (1..<120_000).contains(count),
              let text = String(bytes:UnsafeBufferPointer(start:bytes,count:count),encoding:.utf8) else { return 0 }
        signal = .offer(text, partial:Int(code) == VS_RTC_PARTIAL_OFFER)
    case VS_RTC_ROUTE: signal = .route
    case VS_RTC_CONNECTED: signal = .secure
    case VS_RTC_OPEN: signal = .channel
    case VS_RTC_ACCEPTED: signal = .accepted
    case VS_RTC_TEXT:
        guard let bytes, (1..<180_000).contains(count) else { return 0 }
        signal = .message(Data(bytes:bytes,count:count))
    case VS_RTC_REJECTED: signal = .rejected
    case VS_RTC_NO_ROUTE: signal = .noRoute
    case VS_RTC_ICE_GAP: signal = .iceGap
    case VS_RTC_PEER_GAP: signal = .peerGap
    case VS_RTC_CHANNEL_LOST: signal = .channelLost
    case VS_RTC_FAILED: signal = .disconnected
    default: return 0
    }
    return RTCMailboxes.shared.deliver(id,signal)
}

/// All C calls are nonblocking, bounded queue operations. The object owns
/// the handle through the last concurrent send; stop invalidates it at once.
final class NativeRTC: @unchecked Sendable {
    private let raw: OpaquePointer
    private let token: UInt64
    let events: AsyncStream<RTCSignal>
    private let encoder = NativeScreenEncoder()

    init() throws {
        let (events, input) = AsyncStream<RTCSignal>.makeStream(bufferingPolicy:.bufferingOldest(128))
        let id = RTCMailboxes.shared.add(input)
        guard let peer = vs_rtc_create(id, receiveRTC) else {
            RTCMailboxes.shared.remove(id)
            throw SailError("原生通话组件无法初始化。")
        }
        self.events = events
        raw = peer
        token = id
    }

    deinit {
        RTCMailboxes.shared.remove(token)
        vs_rtc_destroy(raw)
    }

    func stop() {
        vs_rtc_stop(raw)
        RTCMailboxes.shared.remove(token)
        Task { [encoder] in await encoder.close() }
    }

    func offer() async throws -> (sdp: String, partial: Bool) {
        let timeout = Task { [weak self] in
            do { try await Task.sleep(for:.seconds(6)) } catch { return }
            self?.stop()
        }
        defer { timeout.cancel() }
        // No remote description is installed yet. All subsequent signals are
        // consumed in order by the one event reader in MediaPeer.
        var iterator = events.makeAsyncIterator()
        guard case .offer(let sdp,let partial) = await iterator.next() else {
            try Task.checkCancellation()
            throw SailError("生成原生通话连接参数失败。")
        }
        return (sdp,partial)
    }

    func answer(_ sdp: String) throws {
        let accepted = Data(sdp.utf8).withRTCBytes { vs_rtc_answer(raw, $0, $1) }
        if accepted != 1 { throw SailError("媒体应答未能提交。") }
    }

    func confirm() throws {
        guard vs_rtc_confirm(raw) == 1 else { throw SailError("媒体通道未就绪，麦克风未启动。") }
    }

    func send(_ message:String) throws {
        let delivered = Data(message.utf8).withRTCBytes { vs_rtc_message(raw, $0, $1) }
        guard delivered == 1 else { throw SailError("实时数据通道已断开。") }
    }

    /// Reading the native flag consumes a pending PLI/FIR. Do this even
    /// when the local cadence already requested an independent picture.
    private func consumeKeyRequest(forced: Bool) -> Bool {
        vs_rtc_needs_idr(raw) != 0 || forced
    }

    func sendFrame(_ data:Data,refresh:Bool) async throws {
        let frame = try await encoder.encode(data, refresh: consumeKeyRequest(forced: refresh))
        _ = try enqueueVideo(frame)
    }

    var videoDemand: LiveFilm.Demand {
        switch vs_rtc_video_ready(raw) {
        case -1: return .queued
        case 1: return .keyFrame
        default: return .normal
        }
    }

    func prepareScreen(_ image:CGImage, refresh:Bool) async throws -> Data {
        try await encoder.encode(image, refresh: consumeKeyRequest(forced: refresh))
    }

    /// Synchronous handoff. No suspension between the last focus check and
    /// submitting this exact frame to the current connection.
    func enqueueVideo(_ frame:Data) throws -> Bool {
        try Task.checkCancellation()
        let result = frame.withRTCBytes { vs_rtc_h264(raw, $0, $1) }
        if result < 0 { throw SailError("无法发送屏幕画面。") }
        return result == 1
    }

    func beginAudio() throws -> UInt64 {
        let epoch = vs_rtc_begin_audio(raw)
        guard epoch != 0 else { throw SailError("音频上行未就绪。") }
        return epoch
    }
    func mute(_ epoch:UInt64) { vs_rtc_mute(raw,epoch) }
    func submit(_ packet: Data, epoch: UInt64) throws -> Int {
        let depth = packet.withRTCBytes { vs_rtc_opus(raw, epoch, $0, $1) }
        guard depth >= 0 else {
            if depth == -3 { throw NativeVoiceFailure.backlog }
            throw NativeVoiceFailure.interrupted
        }
        return Int(depth)
    }
    var sent: (Int,Int) { (Int(vs_rtc_sent(raw,0)),Int(vs_rtc_sent(raw,1))) }
}
#endif
