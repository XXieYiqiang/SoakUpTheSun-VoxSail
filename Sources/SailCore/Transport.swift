import Foundation
import os

/// One per physical connection. Keep the callback timestamp, not the
/// potentially much later time the main actor renders the trace.
final class SocketClock: Sendable {
    let id = UUID()
    let created = ContinuousClock.now
    private let state = OSAllocatedUnfairLock(initialState:ContinuousClock.Instant?.none)
    var opened: ContinuousClock.Instant? { state.withLock { $0 } }
    func didOpen() {
        let stamp = ContinuousClock.now
        state.withLock { if $0 == nil { $0 = stamp } }
        let ms = LatencyTrace.ms(since:created)
        Task { @MainActor [id] in LatencyTrace.record(.socketOpen,ms,kind:.socket,connection:id) }
    }
}

public protocol ServiceTransport: Sendable {
    func fetch(_ request: URLRequest, api: ModelAPI, update: @escaping @MainActor @Sendable (PlanProgress) -> Void)
        async throws -> ModelReply
}

/// Distinct from a URLSession transport. In particular, a missing model pack
/// must never turn into a network request or a lookup of stored credentials.
public protocol OnDeviceTransport: ServiceTransport {
    /// Starts the verified local runtime, without sending a prompt or a frame.
    @MainActor func prepareLocally() async throws
    @MainActor func shutdown()
    @MainActor func cancelPending()
}

extension OnDeviceTransport {
    @MainActor public func prepareLocally() async throws {}
    @MainActor public func cancelPending() { shutdown() }
}

/// Session-scoped planner envelopes stay internal. Cancelling a planning job leaves media alive.
public protocol PrivateSessionTransport: ServiceTransport {
    @MainActor func cancelPending()
    @MainActor var canHedge: Bool { get }
    @MainActor var hedgeDelay: Duration { get }
}

extension PrivateSessionTransport {
    @MainActor public var canHedge: Bool { false }
    @MainActor public var hedgeDelay: Duration { .milliseconds(ResponsePace.minimum) }
}

/// Preserve the reason for a fresh planner turn without leaking the
/// request URL, query, credential or underlying error into the UI.
struct TemporaryTransportFailure: LocalizedError, Sendable {
    let code:URLError.Code
    init?(_ error:Error) {
        guard let value = error as? URLError,
              [.timedOut,.cannotConnectToHost,.networkConnectionLost].contains(value.code) else { return nil }
        code = value.code
    }
    // WebSocket receive can report a raw socket error. Restrict this
    // conversion to the wire, never reinterpret a local driver/file error.
    init?(socket error: POSIXError) {
        switch error.code {
        case .ETIMEDOUT: code = .timedOut
        case .ECONNREFUSED: code = .cannotConnectToHost
        case .ECONNRESET, .ECONNABORTED, .ENOTCONN, .EPIPE: code = .networkConnectionLost
        default: return nil
        }
    }
    var errorDescription:String? {
        switch code {
        case .timedOut: return "模型响应超时。未执行不完整的步骤。"
        case .cannotConnectToHost: return "连接不到模型服务，请检查网络及服务地址。"
        default: return "模型连接中断，未执行不完整的步骤。"
        }
    }
}

public struct StatusFailure: LocalizedError, Equatable, Sendable {
    public var code: Int
    public init(_ code: Int) { self.code = code }
    // Retrying an ambiguous delivery and releasing its usage estimate are
    // mutually exclusive. In particular 429 is not a transient disconnect.
    private enum Handling { case retryable, rejected, uncertain }
    private var handling: Handling {
        switch code {
        case 408, 500, 502, 503, 504: .retryable
        case 400, 401, 402, 403, 404, 413, 422, 429: .rejected
        default: .uncertain
        }
    }
    var isTransient: Bool { handling == .retryable }
    var rejectedBeforeGeneration: Bool { handling == .rejected }
    public var errorDescription: String? {
        switch code {
        case 300...399: return "服务返回了重定向。为保护密钥和画面，未跟随。"
        case 400, 422: return "模型拒绝了请求（\(code)）。请核对接口、模型名称、图片支持和流式设置。"
        case 401, 403: return "服务未授权（\(code)）。请检查当前服务的 API 密钥或模型权限。"
        case 402: return "服务余额不足，已停止请求。"
        case 404: return "没有找到接口或模型。请核对基础地址及模型名称。"
        case 413: return "画面过大。请降低图像尺寸或仅分享识别文字。"
        case 429: return "服务限流或额度不足。请稍后重试并检查账户。"
        case 500...599: return "模型服务暂时不可用（\(code)）。请稍后重试。"
        default: return "请求失败（HTTP \(code)）。"
        }
    }
}

final class NoRedirects: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    private let timing: PlannerTiming?
    private let handshake: SocketClock?
    init(timing: PlannerTiming? = nil, handshake: SocketClock? = nil) {
        self.timing = timing
        self.handshake = handshake
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didOpenWithProtocol protocolName: String?) {
        handshake?.didOpen()
    }

    // Reduce metrics on the delegate queue. Never retain URLs, headers or bodies.
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard let timing, let tx = metrics.transactionMetrics.last else { return }
        func span(_ stage:LatencyStage, _ a:Date?, _ b:Date?) -> (LatencyStage,Int)? {
            guard let a, let b, b >= a else { return nil }
            return (stage,Int((b.timeIntervalSince(a)*1000).rounded()))
        }
        let values = [
            span(.requestDNS,tx.domainLookupStartDate,tx.domainLookupEndDate),
            span(.requestConnect,tx.connectStartDate,tx.connectEndDate),
            span(.requestTLS,tx.secureConnectionStartDate,tx.secureConnectionEndDate),
            span(.requestUpload,tx.requestStartDate,tx.requestEndDate),
            span(.requestWait,tx.requestEndDate,tx.responseStartDate)
        ].compactMap { $0 }
        let reused = tx.isReusedConnection
        Task { @MainActor in timing.networkIntervals(values,reused:reused) }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

public final class PrivateTransport: StepTransport, @unchecked Sendable {
    private let session: URLSession
    public convenience init() { self.init(protocolClasses: nil) }
    init(protocolClasses: [AnyClass]?) {
        let cfg = URLSessionConfiguration.ephemeral
        if let protocolClasses { cfg.protocolClasses = protocolClasses }
        cfg.httpCookieStorage = nil
        cfg.httpShouldSetCookies = false
        cfg.urlCache = nil
        cfg.urlCredentialStorage = nil
        cfg.timeoutIntervalForRequest = 40
        cfg.timeoutIntervalForResource = 100
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.httpMaximumConnectionsPerHost = 2
        session = URLSession(configuration: cfg, delegate: NoRedirects(), delegateQueue: nil)
    }
    deinit { session.invalidateAndCancel() }
    public func fetch(
        _ request: URLRequest, api: ModelAPI, update: @escaping @MainActor @Sendable (PlanProgress) -> Void
    )
        async throws -> ModelReply
    {
        try await fetch(request,api:api,update:update,steps:nil)
    }
    public func fetchSteps(_ request:URLRequest, api:ModelAPI,
                           update:@escaping @MainActor @Sendable (PlanProgress)->Void,
                           receive:@escaping StepReceiver) async throws -> ModelReply {
        try await fetch(request,api:api,update:update,steps:receive)
    }
    func fetch(_ request:URLRequest, api:ModelAPI,
               update:@escaping @MainActor @Sendable (PlanProgress)->Void,
               steps:StepReceiver?, timing:PlannerTiming? = nil, isolated:Bool = false) async throws -> ModelReply {
        do {
            try Task.checkCancellation()
            let dedicated = isolated ? URLSession(configuration:session.configuration, delegate:NoRedirects(), delegateQueue:nil) : nil
            defer { dedicated?.invalidateAndCancel() }
            let (stream, response) = try await (dedicated ?? session).bytes(for: request, delegate: timing.map { NoRedirects(timing:$0) })
            let transfer = stream.task
            defer { transfer.cancel() }
            return try await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try await consume(stream,response:response,request:request,api:api,update:update,steps:steps,timing:timing)
            } onCancel: { transfer.cancel() }
        } catch let error as URLError {
            timing?.failedNetwork()
            throw Self.connectionError(error)
        }
    }

    private func consume(_ stream:URLSession.AsyncBytes, response:URLResponse, request:URLRequest, api:ModelAPI,
                         update:@escaping @MainActor @Sendable (PlanProgress)->Void,
                         steps:StepReceiver?, timing:PlannerTiming?) async throws -> ModelReply {
        if let http = response as? HTTPURLResponse {
            timing?.receivedHTTP(http.statusCode)
            timing?.serverTime(http.value(forHTTPHeaderField:"openai-processing-ms"))
        }
        guard let http = response as? HTTPURLResponse, http.url == request.url else { throw StatusFailure(302) }
        guard (200..<300).contains(http.statusCode) else { throw StatusFailure(http.statusCode) }
        guard http.expectedContentLength <= 8_000_000 else { throw SailError("回复超出安全长度。") }
        let isSSE = http.mimeType?.lowercased() == "text/event-stream"
        var tools = Set<String>()
        var actFormat = PlannerTools.ActFormat.original
        if api == .responses, let data = request.httpBody, data.range(of:Data("\"tool_choice\"".utf8)) != nil,
           let packet = try JSONSerialization.jsonObject(with:data) as? [String:Any],
           packet["tool_choice"] as? String == "required", let offered = packet["tools"] as? [[String:Any]] {
            actFormat = PlannerTools.ActFormat(offered)
            tools = Set(offered.compactMap { $0["name"] as? String })
        }
        if !isSSE {
            var data = Data()
            for try await byte in stream {
                if data.isEmpty { timing?.firstEvent(); timing?.generatedContent() }
                data.append(byte)
                if data.count % 4096 == 0 {
                    try Task.checkCancellation()
                    timing?.contentAdvanced()
                }
                guard data.count <= 2_000_000 else { throw SailError("回复过长，请开启流式传输或缩短回答。") }
            }
            try Task.checkCancellation()
            return try ReplyAccumulator.full(data, api: api, tools:tools, actFormat:actFormat)
        }
        var accumulator = ReplyAccumulator(api: api, tools:tools, actFormat:actFormat)
        var reader = StepReader()
        var line = Data()
        var event = ""
        var bytes = 0
        var last = 0.0
        var generated = false
        // Count before buffering lines. An endpoint cannot grow an endless line in memory.
        for try await byte in stream {
            bytes += 1
            guard bytes <= 8_000_000, line.count < 1_000_000 else { throw SailError("回复超出安全长度。") }
            if byte != 10 {
                line.append(byte)
                continue
            }
            try Task.checkCancellation()
            if line.last == 13 { line.removeLast() }
            guard let value = String(data: line, encoding: .utf8) else { throw SailError("回复不是有效的 UTF-8 文本。") }
            line.removeAll(keepingCapacity: true)
            if value.hasPrefix("data:") {
                if !event.isEmpty { event += "\n" }
                event += String(value.dropFirst(5)).trimmed
            } else if value.isEmpty && !event.isEmpty {
                timing?.firstEvent()
                let delta = try accumulator.accept(event: event)
                if !generated, accumulator.hasGeneratedContent {
                    generated = true
                    timing?.generatedContent()
                } else if delta?.isEmpty == false { timing?.contentAdvanced() }
                if let steps {
                    for item in accumulator.steps(delta,reader:&reader) {
                        try Task.checkCancellation()
                        await steps(item)
                    }
                }
                event = ""
                if accumulator.complete { break }
                let elapsed = ProcessInfo.processInfo.systemUptime
                if (!accumulator.text.isEmpty || accumulator.hasDrawing)
                    && elapsed - last >= (accumulator.text.utf8.count < 1500 ? 0.023 : 0.13)
                {
                    last = elapsed
                    await update(accumulator.progress)
                }
            }
        }
        try Task.checkCancellation()
        if !event.isEmpty && line.isEmpty { try accumulator.accept(event: event) }
        return try accumulator.finish()
    }

    static func connectionError(_ error: URLError) -> Error {
        if Task.isCancelled || error.code == .cancelled { return CancellationError() }
        if let temporary = TemporaryTransportFailure(error) { return temporary }
        switch error.code {
        case .cannotFindHost, .notConnectedToInternet: return SailError("连接不到模型服务，请检查网络及服务地址。")
        case .serverCertificateUntrusted, .secureConnectionFailed, .serverCertificateHasBadDate,
             .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot:
            return SailError("无法验证模型服务的安全连接。")
        case .userAuthenticationRequired:
            return SailError("模型服务要求验证身份，请检查密钥及模型权限。")
        default: return SailError("网络请求中断（\(error.code.rawValue)），本次没有执行新动作。")
        }
    }
}
