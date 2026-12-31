import Foundation

/// A single Responses lane per active task. Never cross tasks, endpoints, or
/// credentials. A transport error never replays a possibly accepted request.
@MainActor final class ResponseChannel {
    enum Problem: Error { case lostContext }
    /// Keep only a validated status and closed categories. The provider's
    /// message and request identifiers may contain private user data.
    struct Rejection: LocalizedError {
        let status: Int?
        let requiresRotation: Bool
        let streamRefused: Bool

        init?(_ event: [String:Any], raw: String) {
            guard event["type"] as? String == "error",
                  let detail = event["error"] as? [String:Any],
                  (try? PlanSyntax.check(Data(raw.utf8))) != nil else { return nil }
            let code = detail["code"] as? String
            // Missing context is handled by Receiver, which knows whether
            // the request had a parent and whether output has already begun.
            guard code != "previous_response_not_found" else { return nil }
            status = (event["status"] as? Int).flatMap { (400...599).contains($0) ? $0 : nil }
            requiresRotation = code == "websocket_stream_limit_reached" || code == "websocket_connection_limit_reached"
            streamRefused = code == "websocket_stream_limit_reached" && status == 400
                && detail["type"] as? String == "invalid_request_error" && detail["param"] as? String == "stream_id"
                && event.keys.allSatisfy { ["type","status","error","stream_id","event_id","request_id"].contains($0) }
        }

        var errorDescription: String? {
            if requiresRotation { return "规划连接已达上限。为避免重复操作，本次未重发，下次将使用新连接。" }
            if let status { return StatusFailure(status).errorDescription }
            return "规划服务返回错误，本次未重发。"
        }
    }
    struct Parent: Equatable, Sendable {
        let id: String
        let tokens: Int
        let growth: Int?
        let nonce: UUID
        func lifetime(cap: Int) -> Duration {
            ResponseChannel.idleLifetime(tokens: tokens, cap: cap, growth: growth)
        }
    }
    struct Turn: Sendable {
        var reply: ModelReply
        var parent: Parent?
    }
    private var connection: PlannerSocket?
    private var scope: URLRequest?
    private var owner: UUID?
    private var expiry: Task<Void, Never>?
    private var expiresAt: ContinuousClock.Instant?
    private var inFlight: UUID?
    private var lastActivity = ContinuousClock.now
    private var pendingParent: Parent?
    private(set) var previous: Parent?
    deinit {
        expiry?.cancel()
        connection?.close()
    }
    func reset() {
        expiry?.cancel()
        expiry = nil
        expiresAt = nil
        connection?.close()
        connection = nil
        scope = nil
        pendingParent = nil
        previous = nil
        owner = nil
        inFlight = nil
    }
    func begin(task: UUID, cost: ModelUsage, cap: Int) -> Parent? {
        if task != owner || expired { reset() }
        if let previous, !Self.fits(tokens: previous.tokens, input: cost.input, output: cost.output, cap: cap) {
            reset()
        }
        return previous
    }
    private var expired: Bool { expiresAt.map { $0 <= .now } ?? false }

    nonisolated static func fits(tokens: Int, input: Int, output: Int = 0, cap: Int) -> Bool {
        tokens >= 0 && tokens < cap && input >= 0 && output >= 0
            && input <= cap - tokens && output <= cap - tokens - input
    }

    // The first turn is the only sample until a continuation completes.
    // Weight the idle window by how many more turns of that size would fit.
    // This is only retention. Admission always checks the actual next quote.
    nonisolated static func idleLifetime(tokens: Int, cap: Int, growth: Int? = nil) -> Duration {
        guard tokens >= 0, tokens < cap else { return .zero }
        let free = Double(cap - tokens)
        let turn = Double(max(1, growth ?? tokens))
        return .seconds(45 * free / (free + turn))
    }

    nonisolated static func sameScope(_ current: URLRequest, _ candidate: URLRequest) -> Bool {
        current.url == candidate.url && current.value(forHTTPHeaderField: "Authorization")
            == candidate.value(forHTTPHeaderField: "Authorization")
    }
    func commit(_ parent: Parent?, cap: Int) {
        guard inFlight == nil, connection != nil, previous == nil, pendingParent == parent else { return }
        pendingParent = nil
        guard let parent else { reset(); return }
        let lifetime = parent.lifetime(cap: cap)
        guard lifetime > .zero else { reset(); return }
        previous = parent
        endAfterIdle(lifetime)
    }
    private func endAfterIdle(_ lifetime: Duration) {
        expiry?.cancel()
        let deadline = ContinuousClock.now + lifetime
        expiresAt = deadline
        expiry = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            if let self, expiresAt == deadline, inFlight == nil { reset() }
        }
    }
    nonisolated static func handshake(_ source: URLRequest) throws -> URLRequest {
        guard let url = source.url,
            var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
            parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil
        else {
            throw SailError("长连接地址无效。")
        }
        guard url.absoluteString == "https://api.openai.com/v1/responses",
            let auth = source.value(forHTTPHeaderField: "Authorization"), auth.hasPrefix("Bearer "),
            auth.utf8.count > 7, auth.utf8.dropFirst(7).allSatisfy({ (33...126).contains($0) })
        else { throw SailError("此服务不能使用长连接。") }
        parts.scheme = "wss"
        guard let endpoint = parts.url else { throw SailError("无法建立长连接。") }
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue(auth, forHTTPHeaderField: "Authorization")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        return request
    }
    nonisolated static func envelope(_ content: Data, previous: String?, lane: String? = nil,
                                     prepared: PlannerEncoding.Request? = nil) throws -> String {
        let invalid = SailError("长连接不支持当前请求。")
        guard content.count <= 10_000_000 else { throw invalid }
        var body: [String: Any]
        if let prepared {
            // Never attach a sibling request's schema or tool permissions.
            guard prepared.data == content else { throw invalid }
            body = prepared.fields
        } else {
            guard let decoded = try JSONSerialization.jsonObject(with: content) as? [String: Any] else { throw invalid }
            body = decoded
        }
        guard body["store"] as? Bool == false, body["input"] != nil, body["model"] != nil else { throw invalid }
        for name in ["background", "stream", "stream_options", "previous_response_id", "stream_id"] {
            body.removeValue(forKey: name)
        }
        body["type"] = "response.create"
        if let previous { body["previous_response_id"] = previous }
        if let lane { body["stream_id"] = lane }
        return String(
            decoding: try PlannerEncoding.encode(body, menu: prepared?.menu), as: UTF8.self)
    }
    nonisolated static func missing(_ event: String) -> Bool {
        guard event.utf8.count < 32000, event.contains("previous_response_not_found") else { return false }
        let data = Data(event.utf8)
        guard (try? PlanSyntax.check(data)) != nil,
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            root["type"] as? String == "error", let error = root["error"] as? [String: Any]
        else { return false }
        return error["code"] as? String == "previous_response_not_found"
    }
    /// One instance per request, regardless of how its frames are routed.
    /// A missing ancestor is recoverable only before any generated content,
    /// delivered step or preview. The owner decides how to recover.
    @MainActor struct Receiver {
        private var result: ReplyAccumulator
        private var reader = StepReader()
        private var started = false
        private var lastPreview = 0.0
        private let nonce: UUID
        private let parentTokens: Int?
        private let retainContext: Bool
        private let timing: PlannerTiming?
        private let update: @MainActor (PlanProgress) -> Void
        private let steps: StepReceiver?

        init(nonce: UUID, parentTokens: Int?, tools: Set<String>, actFormat:PlannerTools.ActFormat = .original,
             retainContext: Bool = true,
             timing: PlannerTiming? = nil, update: @escaping @MainActor (PlanProgress) -> Void,
             steps: StepReceiver?) {
            self.nonce = nonce
            self.parentTokens = parentTokens
            self.retainContext = retainContext
            self.timing = timing
            self.update = update
            self.steps = steps
            result = ReplyAccumulator(api: .responses, tools: tools, actFormat:actFormat)
        }

        mutating func accept(_ event: String, current: () -> Bool, onMissing: () -> Void = {}) throws -> Turn? {
            func checkOwner() throws {
                try Task.checkCancellation()
                guard current() else { throw CancellationError() }
            }
            timing?.firstEvent()
            if !started, parentTokens != nil, ResponseChannel.missing(event) {
                onMissing()
                throw Problem.lostContext
            }
            let delta = try result.accept(event: event)
            if !started, result.hasGeneratedContent {
                started = true
                timing?.generatedContent()
            } else if delta?.isEmpty == false { timing?.contentAdvanced() }
            if let steps {
                for step in result.steps(delta, reader: &reader) {
                    try checkOwner()
                    started = true
                    steps(step)
                }
            }
            guard result.complete else {
                if !result.text.isEmpty || result.hasDrawing {
                    let now = ProcessInfo.processInfo.systemUptime
                    if now - lastPreview > (result.text.utf8.count < 1500 ? 0.023 : 0.12) {
                        try checkOwner()
                        started = true
                        update(result.progress)
                        lastPreview = now
                    }
                }
                return nil
            }
            try checkOwner()
            let reply = try result.finish()
            var parent: Parent?
            if retainContext, let id = result.finalID, let usage = reply.usage,
               (1...180).contains(id.utf8.count), id.utf8.allSatisfy({ (33...126).contains($0) }) {
                let total = usage.input + usage.output
                let growth = total - (parentTokens ?? 0)
                parent = Parent(id: id, tokens: total, growth: growth > 0 ? growth : nil, nonce: nonce)
            }
            return Turn(reply: reply, parent: parent)
        }
    }

    func fetch(_ request: URLRequest, task: UUID, parent: Parent?, update: @escaping @MainActor (PlanProgress) -> Void,
               steps: StepReceiver? = nil, tools: Set<String> = [])
        async throws -> Turn
    {
        try Task.checkCancellation()
        guard inFlight == nil, let buf = request.httpBody else { throw SailError("另一个任务正在使用此连接。") }
        let handshake = try Self.handshake(request)
        if task != owner || expired || scope.map({ !Self.sameScope($0, handshake) }) == true { reset() }
        if let parent, previous != parent || connection == nil { throw Problem.lostContext }
        let payload = try Self.envelope(buf, previous: parent?.id)
        try Task.checkCancellation()
        expiry?.cancel()
        expiresAt = nil
        pendingParent = nil
        previous = nil
        if connection == nil {
            connection = PlannerSocket(handshake, reportsHandshakeStatus: false)
            scope = handshake
            owner = task
        }
        guard let socket = connection else { throw SailError("无法建立长连接。") }
        let nonce = UUID()
        inFlight = nonce
        lastActivity = .now
        let safety = Task { [weak self] in
            while let last = self?.lastActivity, self?.inFlight == nonce {
                do { try await Task.sleep(until: last + PlannerSocket.inactivityLimit, clock: .continuous) } catch { return }
                if let self, inFlight == nonce, lastActivity == last { reset(); return }
            }
        }
        defer {
            safety.cancel()
            if inFlight == nonce { inFlight = nil }
        }
        do {
            let turn = try await withTaskCancellationHandler(
                operation: {
                    try await socket.send(payload)
                    var receiver = Receiver(nonce: nonce, parentTokens: parent?.tokens, tools: tools,
                                            update: update, steps: steps)
                    // This channel also counts whitespace-only messages,
                    // which the Responses event parser intentionally skips.
                    var received = 0
                    while true {
                        try Task.checkCancellation()
                        let text = try await socket.next()
                        try Task.checkCancellation()
                        guard nonce == inFlight, task == owner else { throw CancellationError() }
                        lastActivity = .now
                        received += 1
                        guard received <= 18000 else { throw SailError("回复超出安全长度。") }
                        if let turn = try receiver.accept(text, current: { nonce == inFlight }) { return turn }
                    }
                }, onCancel: { socket.interrupt() })
            try Task.checkCancellation()
            guard nonce == inFlight else { throw CancellationError() }
            // The caller still has to validate the proposal. Bound this
            // uncommitted socket as well if validation or cancellation wins.
            pendingParent = turn.parent
            endAfterIdle(.seconds(45))
            return turn
        } catch {
            if inFlight == nonce { reset() }
            if Task.isCancelled { throw CancellationError() }
            if error is Problem || error is SailError || error is ProposalError || error is CancellationError { throw error }
            if let temporary = TemporaryTransportFailure(error) { throw temporary }
            throw SailError("模型长连接中断，未执行未完成的步骤。请检查网络或关闭长连接后重试。")
        }
    }
}
