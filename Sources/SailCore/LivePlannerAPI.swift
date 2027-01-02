import Foundation

/// Adapts the navigator's in-memory task envelopes to the selected cloud protocol.
/// Use the endpoint bound to this session. Never forward envelope headers.
@MainActor public final class LivePlannerAPI: PrivateSessionTransport, StepTransport {
    nonisolated public static let model = "gpt-6.1-terra"
    nonisolated public static func settings() -> ModelSettings {
        var s = ModelSettings()
        s.enabled = true
        s.model = model
        s.inputRate = 1
        s.outputRate = 5
        s.tuning.cachedRate = 0.05
        s.tuning.first = .low
        s.tuning.subsequent = .none
        s.dailyLimit = 2000
        s.share = .picture
        return s
    }
    /// Defaults for the operator only. Standalone connection tests, other
    /// providers and explicit per-account choices keep their own settings.
    nonisolated public static func operatorSettings() -> ModelSettings {
        var s = settings()
        s.tuning.socket = true
        s.tuning.liveBackup = .automatic
        s.tuning.adaptiveJPEG = true
        s.tuning.first = .medium
        s.tuning.warmQuick = true
        return s
    }

    private typealias Map = [String: Any]
    private let key: String
    private let meter: UsageLog
    private let network: any StepTransport
    private let prices: ModelSettings
    // Both predicates resolve and validate the URL. Settings are immutable
    // for this session, while permission to reopen depends on live health.
    private let officialAPI: Bool
    private let socketEnabled: Bool
    // Copy image settings only. The in-process packet keeps its own scheme,
    // model and credential policy. Endpoints/tokens belong to this transport.
    var packetSettings:ModelSettings {
        var effective = ModelSettings.forSession()
        effective.tuning.halves = prices.tuning.halves
        effective.tuning.quality = prices.tuning.quality
        effective.tuning.adaptiveJPEG = prices.tuning.adaptiveJPEG && prices.supportsAdaptiveJPEG
        effective.maxSide = prices.maxSide
        effective.notes = prices.notes
        return effective
    }
    private var supportsResponseTools: Bool { officialAPI && prices.api == .responses }
    var canOfferMarkTools: Bool { supportsResponseTools }
    private struct Branch {
        let id: String, task: String, screen: String, goal: String, steps: Int
        let calls:[ModelReply.Call]
        let widths:[Int]
        let issues:[String:String]
        var head:PlannerConnection.Head?
        var context:PlannerDelta
        let omittedCalls:Bool
        let time = ContinuousClock.now
    }
    private var branches = [Branch]()
    private var channel = PlannerConnection()
    private var attemptSocket:Bool {
        socketEnabled && channel.health.shouldOpen(lastFailure:channel.lastFailure)
    }
    private var pace = ResponsePace()
    private var failedAt: ContinuousClock.Instant?
    private var reconnect: Task<Void,Never>?

    private func recoverTransport(idle:Bool = false) {
        guard channel.keepForCall else { return }
        if !idle { failedAt = .now }
        guard reconnect == nil, prices.tuning.warmQuick == true,
              let delay = channel.health.reopeningDelay(lastFailure:channel.lastFailure) else { return }
        // An idle replacement has no caller to drain. It only needs
        // one wakeup after the transport's own backoff. No replay or
        // generation request accompanies this handshake.
        let waits:[Duration] = idle ? [delay] :
            [max(delay,.milliseconds(250)),.milliseconds(750),.seconds(2)]
        reconnect = Task { @MainActor [weak self] in
            defer { if !Task.isCancelled { self?.reconnect = nil } }
            // Wait for cancellation to release the affected lane. Never
            // reset a connection in use or replay an earlier request.
            for wait in waits {
                do { try await Task.sleep(for:wait) } catch { return }
                guard !Task.isCancelled, let self, channel.keepForCall, !channel.ready else { return }
                prepareSpeechTransport()
                if channel.ready { return }
            }
        }
    }
    private var recoveringLane: Bool { failedAt.map { $0.duration(to:.now) < .seconds(12) } ?? false }
    private var visualLatency = ResponsePace()
    private var activeVisual = [ObjectIdentifier: PlannerTiming]()
    var slowVisualLink: Bool { visualLatency.constrained || !channel.health.usable() }
    var allowsSpeechReview: Bool {
        !recoveringLane && activeVisual.count == 1 && activeVisual.values.first?.awaitingStep == true
    }
    var visualModel: String { prices.model }
    var hedgeBlock:LatencyOutcome? {
        if !prices.tuning.liveBackup.enabled { return .backupOff }
        return meter.today.calls < prices.dailyLimit ? nil : .budgetLimit
    }
    var hedgeEnabled: Bool { hedgeBlock == nil }
    public var canHedge: Bool {
        guard hedgeEnabled else { return false }
        // Check live competition only at reservation. A queued primary,
        // overlapping visual work or a tool prefix already in flight cannot
        // justify a second bill. The final usage reservation stays authoritative.
        guard let request = activeVisual.values.first else { return true }
        return activeVisual.count == 1 && request.canBackUp()
    }
    var automaticBackup: Bool { prices.tuning.liveBackup == .automatic }
    public var hedgeDelay: Duration {
        if automaticBackup && recoveringLane { return .milliseconds(1250) }
        return prices.tuning.liveBackup.delay(using: pace)
    }
    func observedReply(after duration: Duration) {
        if prices.tuning.liveBackup == .automatic { pace.record(duration) }
    }
    /// A preopened live lane can ask for a sharp follow-up even before
    /// its first reply. Stateless requests still need full detail.
    var openingNeedsFullFrame:Bool { !officialAPI || !attemptSocket || !channel.ready }
    func needsFullFrame(parent: UUID?, task: UUID, screen: UInt32, goal: String) -> Bool {
        guard !openingNeedsFullFrame else { return true }
        guard let id = parent?.uuidString else { return false }
        guard let branch = branches.last(where: { $0.id == id }), channel.valid(branch.head),
              !branch.omittedCalls, branch.task == task.uuidString, branch.screen == String(screen),
              goal.hasPrefix(branch.goal) else { return true }
        return false
    }
    private let planningRequests = LiveRequests(width:2)
    private let decisions = LiveRequests()
    public init(
        key: String, meter: UsageLog, limits: ModelSettings? = nil,
        network: any StepTransport = PrivateTransport()
    ) throws {
        try SpeechChannel.validateKey(key)
        self.key = key
        self.meter = meter
        self.network = network
        let rates = limits ?? Self.settings()
        guard rates.enabled else { throw SailError("请先配置规划 API。") }
        _ = try rates.plannerScope()
        try rates.validate(key: key)
        var metered = rates
        if rates.tuning.priority && rates.api == .responses {
            metered.inputRate *= 2
            metered.outputRate *= 2
            metered.tuning.cachedRate *= 2
        }
        prices = metered
        officialAPI = metered.officialAPI
        socketEnabled = metered.tuning.socket && metered.acceptsSocket
    }
    convenience init(key:String, meter:UsageLog, limits:ModelSettings, network:any StepTransport,
                     connection:PlannerConnection) throws {
        try self.init(key:key,meter:meter,limits:limits,network:network)
        channel = connection
    }

    private func ticket() throws -> URLRequest {
        var outgoing = URLRequest(url:try prices.endpoint())
        outgoing.httpMethod = "POST"
        outgoing.setValue("application/json", forHTTPHeaderField:"Content-Type")
        outgoing.setValue("text/event-stream", forHTTPHeaderField:"Accept")
        outgoing.setValue("Bearer " + key, forHTTPHeaderField:"Authorization")
        return outgoing
    }

    /// The same idempotent path runs during media setup, after join and
    /// after a retired lane. It only opens the transport. The first model
    /// request must contain actual work from the active session.
    public func warmSession() { prepareSpeechTransport() }
    func prepareSpeechTransport() {
        guard officialAPI, attemptSocket else { return }
        channel.keepForCall = true
        guard prices.tuning.warmQuick == true, !channel.ready, channel.count == 0,
              activeVisual.isEmpty, meter.today.calls < prices.dailyLimit else { return }
        channel.onIdleRetirement = { [weak self] in self?.recoverTransport(idle:true) }
        try? channel.open(ticket())
    }

    public func cancelPending() {
        pace = ResponsePace()
        failedAt = nil
        reconnect?.cancel()
        reconnect = nil
        visualLatency = ResponsePace()
        activeVisual.removeAll()
        channel.keepForCall = false
        channel.onIdleRetirement = nil
        channel.reset()
        branches.removeAll()
        planningRequests.cancelAll()
        decisions.cancelAll()
    }
    public func fetch(
        _ request: URLRequest, api: ModelAPI,
        update: @escaping @MainActor @Sendable (PlanProgress) -> Void
    ) async throws -> ModelReply {
        try await perform(request, api: api, update: update, receive: nil)
    }
    public func fetchSteps(
        _ request: URLRequest, api: ModelAPI,
        update: @escaping @MainActor @Sendable (PlanProgress) -> Void,
        receive: @escaping StepReceiver
    ) async throws -> ModelReply {
        try await perform(request, api: api, update: update, receive: receive)
    }

    // The queue, connection and timeout use the same validated envelope.
    // A user utterance or a model prompt can itself contain a schema name.
    @MainActor struct Request {
        enum Kind { case visual, tool, decision }
        let kind:Kind
        let system:String
        let content:Any
        let body:[String:Any]

        init(_ request:URLRequest, api:ModelAPI, streamingSteps:Bool) throws {
            guard api == .chat, request.httpMethod == "POST", request.url == (try ModelSettings.forSession().endpoint()),
                  request.value(forHTTPHeaderField:"Authorization") == nil,
                  let data = request.httpBody, let body = try JSONSerialization.jsonObject(with:data) as? Map,
                  body["model"] as? String == "vl", let messages = body["messages"] as? [Map], messages.count == 2,
                  messages[0]["role"] as? String == "system", let system = messages[0]["content"] as? String,
                  messages[1]["role"] as? String == "user", let content = messages[1]["content"]
            else { throw SailError("规划请求格式无效。") }
            self.body = body
            self.system = system
            self.content = content
            let parts = content as? [Map]
            let format = body["response_format"] as? Map
            let schema = format?["json_schema"] as? Map
            let name = schema?["name"] as? String
            if streamingSteps || body["continuation"] != nil ||
                parts?.contains(where:{ $0["type"] as? String == "image_url" }) == true {
                kind = .visual
            } else if body["quick_tools"] as? Bool == true || name == LocalIntent.schemaName ||
                        name == SpokenValue.schemaName || name == OpenTaskReading.schemaName {
                kind = .tool
            } else {
                kind = .decision
            }
        }
    }

    private func perform(
        _ request: URLRequest, api: ModelAPI,
        update: @escaping @MainActor @Sendable (PlanProgress) -> Void,
        receive: StepReceiver?
    ) async throws -> ModelReply {
        try Task.checkCancellation()
        let envelope = try Request(request,api:api,streamingSteps:receive != nil)
        let visual = envelope.kind == .visual
        let queue = envelope.kind == .decision ? decisions : planningRequests
        let timing = PlannerTiming(visual: visual)
        if visual { activeVisual[ObjectIdentifier(timing)] = timing }
        defer { if visual { activeVisual.removeValue(forKey: ObjectIdentifier(timing)) } }
        do {
            let reply = try await queue.run { [self] in
                let start = ContinuousClock.now
                timing.admitted()
                let reply = try await send(envelope, timing: timing, update: { progress in
                    timing.received(progress)
                    update(progress)
                }, receive: receive.map { timing.forwarding($0) })
                try Task.checkCancellation()
                if visual { visualLatency.record(start.duration(to:.now)) }
                return reply
            }
            timing.finish()
            return reply
        } catch {
            timing.finish(error)
            throw error
        }
    }

    private func send(
        _ request: Request, timing: PlannerTiming,
        update: @escaping @MainActor @Sendable (PlanProgress) -> Void,
        receive: StepReceiver?
    ) async throws -> ModelReply {
        let invalid = SailError("规划请求格式无效。")
        let body = request.body, system = request.system
        var parts = [Map]()
        var images = 0
        var textBytes = system.utf8.count
        func add(_ text: String) {
            parts.append(["type": "input_text", "text": text])
            textBytes += text.utf8.count
        }
        let link = body["continuation"] as? Map
        let parent = link?["parent"] as? String
        let task = link?["task"] as? String
        let taskID = task.flatMap(UUID.init(uuidString:))
        timing.identify(task: taskID, turn: (link?["id"] as? String).flatMap(UUID.init(uuidString:)),
                        completed: link?["steps"] as? Int)
        if link?["focusUpdated"] as? Bool == true {
            LatencyTrace.record(.goalReduced,task:taskID,step:(link?["steps"] as? Int ?? 0)+1,kind:.visual)
        }
        let screen = link?["screen"] as? String
        let linked = taskID != nil && screen != nil && link?["id"] is String
        let now = ContinuousClock.now
        branches.removeAll { $0.time.duration(to: now) > .seconds(ConversationHistory.lifetime) }
        // Receipts are useful in a standalone request. The canonical input
        // arrays are useful only for the lifetime of that exact socket parent.
        for i in branches.indices {
            if let head = branches[i].head, head.expires <= now {
                branches[i].head = nil
                branches[i].context = PlannerDelta()
            }
        }
        let previous = branches.last { $0.id == parent && $0.task == task && $0.screen == screen }
        var revised = false
        var context = PlannerDelta()
        let goal = link?["request"] as? String ?? ""
        let stepCount = link?["steps"] as? Int ?? 0
        var receipt: [String]?
        // Only an exact reply match is evidence of execution. A plan's text
        // alone must never mark its actions as completed.
        func annotated(_ text: String) throws -> String {
            guard var payload = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? Map,
                let incoming = payload["goal"] as? String else { return text }
            if linked && socketEnabled { context = PlannerDelta(payload) }
            guard let previous else { return text }
            var update: Map = ["previousPlanStates": "noReceipt"]
            if let report = payload["execution"] as? Map, report["reply"] as? String == previous.id,
                let states = report["states"] as? [String], states.count <= 12,
                !states.isEmpty || !previous.calls.isEmpty && previous.calls.allSatisfy({ PlannerTools.isAside($0.name) })
            {
                receipt = states
                update["previousPlanStates"] = states
            }
            // The current packet already has the action outcomes. Identify
            // the new suffix without replaying old goal/coordinate proposals.
            if stepCount >= previous.steps {
                update["newActionCount"] = stepCount - previous.steps
            }
            revised = !previous.goal.isEmpty && !incoming.hasPrefix(previous.goal)
            if previous.goal.count >= 600 || previous.steps > stepCount {
                update["change"] = "readFullGoal"
            } else if incoming == previous.goal {
                update["change"] = "unchanged"
            } else if incoming.hasPrefix(previous.goal), !previous.goal.isEmpty {
                update["change"] = "extended"
                let extra = incoming.dropFirst(previous.goal.count)
                if extra.count <= 320 { update["added"] = String(extra) }
            } else {
                update["change"] = "revised"
            }
            payload["sinceReply"] = update
            return String(
                decoding: try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]), as: UTF8.self)
        }
        if let text = request.content as? String {
            add(try annotated(text))
        } else if let list = request.content as? [Map] {
            for item in list {
                if item["type"] as? String == "text", let text = item["text"] as? String {
                    add(try annotated(text))
                } else if item["type"] as? String == "image_url", let object = item["image_url"] as? Map,
                    let url = object["url"] as? String, url.hasPrefix("data:image/jpeg;base64,")
                {
                    images += 1
                    parts.append(["type": "input_image", "image_url": url, "detail": "high"])
                } else {
                    throw invalid
                }
            }
        } else {
            throw invalid
        }
        let plan = body["plan_first"] as? Bool == true
        let toolRequest = request.kind == .tool
        let limit = max(plan ? 3072 : 256, body["max_tokens"] as? Int ?? 1536)
        let protocolType = prices.api
        var packet: Map = [
            "model": prices.model, "instructions": system, "store": false, "stream": true,
            "input": [["role": "user", "content": parts] as Map], "max_output_tokens": limit,
        ]
        // Associate each call with just its own receipts, including the
        // explicit "skipped" state for dependencies after a fresh view.
        var hasOutputs = false
        if supportsResponseTools, let receipt, let previous,
           !previous.calls.isEmpty, let input = packet["input"] as? [Map] {
            let widths = previous.widths.isEmpty && previous.calls.count == 1 ? [receipt.count] : previous.widths
            if widths.count == previous.calls.count, widths.reduce(0,+) == receipt.count {
                var offset = 0, pairs = [Map]()
                for (call,width) in zip(previous.calls,widths) {
                    let states = width == 0 ? [PlannerTools.isAside(call.name) ? "handled" : "skipped"]
                        : Array(receipt[offset..<(offset + width)])
                    offset += width
                    var record:Map = ["states":states]
                    if let issue = previous.issues[call.id] {
                        record["issue"] = issue
                        record["repair"] = issue == "needs_observation"
                            ? "此项未执行，请基于新画面判断下一步。"
                            : "此项参数不符合工具定义。只重做未执行的部分，勿重复已发出的步骤。"
                        if width == 0 { record["states"] = ["rejected"] }
                    }
                    let output = try JSONSerialization.data(withJSONObject:record)
                    pairs.append(["type":"function_call","call_id":call.id,"name":call.name,"arguments":call.arguments])
                    pairs.append(["type":"function_call_output","call_id":call.id,"output":String(decoding:output,as:UTF8.self)])
                }
                textBytes += try JSONSerialization.data(withJSONObject:pairs).count
                packet["input"] = pairs + input
                hasOutputs = true
            }
        }
        if prices.tuning.priority && officialAPI { packet["service_tier"] = "fast" }
        let effort = plan ? prices.tuning.first : prices.tuning.subsequent
        if effort != .automatic { packet["reasoning"] = ["effort": effort.rawValue] }
        if let format = body["response_format"] as? Map {
            guard var schema = format["json_schema"] as? Map, schema["strict"] as? Bool == true else { throw invalid }
            schema["type"] = "json_schema"
            packet["text"] = ["format": schema]
        }
        let menu: PlannerTools.Menu?
        if supportsResponseTools, images == 0, link == nil,
           body["quick_tools"] as? Bool == true {
            menu = try PlannerTools.Route.quick(erase: body["quick_erase"] as? Bool == true,
                                                restore: body["quick_restore"] as? Bool == true).menu()
            packet["text"] = nil
            // The quick guide replaces the local classifier prompt entirely.
            textBytes -= system.utf8.count
        } else if supportsResponseTools, images > 0, link != nil,
                  packet["text"] == nil, let scope = body["visual_tools"] as? String,
                  let view = PlannerTools.Scope(rawValue: scope) {
            let requested = WorkspaceTools(rawValue: body["workspace_tools"] as? Int ?? 0)
            let offered = view == .screen || view == .history ? requested.intersection(.all) : []
            menu = try PlannerTools.Route.visual(view, marks: body["editable_marks"] as? Bool == true,
                                                 workspace:offered, openingOnly:body["opening_only"] as? Bool == true,
                                                 direct:body["direct_operation"] as? Bool == true,
                                                 redirect:body["alternate_route"] as? Bool == true).menu()
        } else {
            menu = nil
        }
        if let menu {
            packet["tool_choice"] = "required"
            packet["parallel_tool_calls"] = menu.parallel
            packet["instructions"] = images == 0 ? menu.guide : system + menu.guide
            textBytes += menu.byteCount
        }
        if protocolType == .chat {
            let content: [Map] = parts.map { part in
                if let image = part["image_url"] as? String {
                    return ["type": "image_url", "image_url": ["url": image]]
                }
                return ["type": "text", "text": part["text"] as? String ?? ""]
            }
            var instructions = system
            if let schema = packet["text"] {
                let format = try JSONSerialization.data(withJSONObject: schema)
                instructions += "\n只返回符合以下约束的 JSON，不要代码围栏。\n" + String(decoding: format, as: UTF8.self)
            }
            let messages: [Map] = [["role": "system", "content": instructions], ["role": "user", "content": content]]
            packet = [
                "model": prices.model, "messages": messages, "stream": true, "stream_options": ["include_usage": true],
            ]
            packet[officialAPI ? "max_completion_tokens" : "max_tokens"] = limit
            if officialAPI { packet["store"] = false }
        }
        // A WebSocket and our ephemeral HTTPS client already use different
        // transports. Reuse an idle HTTPS connection when the socket stalls.
        // Retries and simultaneous HTTP attempts need an independent path.
        let alternate = timing.alternate
        let isolateHTTP = timing.isRetry || recoveringLane || (alternate && (timing.primaryOnHTTP ||
            activeVisual.values.contains { $0 !== timing && $0.usingHTTP }))
        let socket = (!alternate || (timing.primaryOnHTTP && channel.ready)) && attemptSocket && ((taskID != nil && images > 0)
            || toolRequest)
        let contextLimit = prices.tuning.contextLimit
        let imageEstimate = images * 4096
        let standalone = packet
        var ancestor:PlannerConnection.Head?
        var acceptedHead:PlannerConnection.Head?
        if socket, !alternate, channel.ready, !revised, let previous, let candidate = previous.head,
           !previous.omittedCalls, previous.calls.isEmpty || hasOutputs,
           var input = packet["input"] as? [Map] {
            // Only factor out immutable prefixes present in this exact
            // adopted parent. Rebuild from standalone after an eviction.
            input = input.filter { $0["type"] as? String != "function_call" }
            let saved = try previous.context.trim(&input)
            if channel.valid(candidate,cost:max(0,textBytes-saved) + imageEstimate + limit,cap:contextLimit) {
                ancestor = candidate
                packet["input"] = input
                packet["instructions"] = (packet["instructions"] as? String ?? system) + PlannerDelta.instructions
            }
        }
        var outgoing = try ticket()
        let prepared = try PlannerEncoding.Request(packet, menu: menu)
        outgoing.httpBody = prepared.data
        let steps = images > 0 && link != nil && body["stream_steps"] as? Int == 1 ? receive : nil
        let reservedInput = textBytes + imageEstimate + (ancestor?.tokens ?? 0)
        let potentialWrites = officialAPI && prices.model == Self.model ? reservedInput : 0
        let ticket = try meter.reserve(
            estimate: .init(input:reservedInput,output:limit,cacheWrites:potentialWrites), settings: prices)
        var usage: ModelUsage?
        defer {
            meter.finish(ticket, usage: usage)
        }
        @MainActor @Sendable func fetchReply() async throws -> ModelReply {
            try Task.checkCancellation()
            if socket {
                do {
                    // A quick decision cannot become an adopted
                    // visual ancestor. Keep the context budget for branches.
                    let result = try await channel.fetch(outgoing,parent:ancestor,cap:contextLimit,
                                                         retainContext:linked,update:update,steps:steps,prepared:prepared,
                                                         timing:timing)
                    try Task.checkCancellation()
                    acceptedHead = result.head
                    return result.reply
                } catch ResponseChannel.Problem.lostContext {
                    // No tool or output has been delivered on this attempt.
                    try Task.checkCancellation()
                    guard ancestor != nil else { throw ResponseChannel.Problem.lostContext }
                    _ = try PlanCoordinator.current?.reserve(.repair)
                    timing.fallback(.invalid)
                    channel.discard(ancestor)
                } catch PlannerConnection.Fault.streamRejected {
                    try Task.checkCancellation()
                    _ = try PlanCoordinator.current?.reserve(.repair)
                    timing.fallback(.socketLimit, status: 400)
                } catch PlannerConnection.Fault.exhausted {
                    // Nothing was sent. A busy socket cannot block a new request.
                    timing.fallback(.blocked)
                } catch PlannerConnection.Fault.notDispatched {
                    // Only the connection owner can prove send never began.
                    // A failed send itself may already have reached the model.
                    try Task.checkCancellation()
                    timing.fallback(.network)
                }
                // No ancestor means prepared.data is already the standalone
                // request, including the exact menu and the original image.
                if ancestor != nil { outgoing.httpBody = try PlannerEncoding.encode(standalone, menu: menu) }
            }
            try Task.checkCancellation()
            timing.start(.http)
            if let client = network as? PrivateTransport {
                return try await client.fetch(outgoing, api: protocolType, update: update, steps: steps,
                                              timing: timing, isolated:isolateHTTP)
            }
            if let steps {
                return try await network.fetchSteps(outgoing, api: protocolType, update: update, receive: steps)
            }
            return try await network.fetch(outgoing, api: protocolType, update: update)
        }
        let reply: ModelReply
        do {
            if officialAPI, network is PrivateTransport, toolRequest || (linked && images > 0) {
                let interval = max(pace.interval, hedgeEnabled ? hedgeDelay : .zero)
                let firstAction = !plan && effort != .high && effort != .medium &&
                    link?["steps"] as? Int == 0 && automaticBackup
                let mode:PlannerTiming.Deadline = toolRequest ? .tool : firstAction ? .firstAction : .ordinary
                do {
                    reply = try await timing.boundSilence(interval:interval, effort:effort, planning:plan,
                                                          deadline:mode, fetchReply)
                } catch {
                    if timing.expired { recoverTransport() }
                    throw error
                }
            } else {
                reply = try await fetchReply()
            }
            if !reply.content.isEmpty { timing.firstResponse() }
        } catch let error as StatusFailure {
            if error.rejectedBeforeGeneration {
                usage = ModelUsage(input: 0, output: 0)
            }
            throw error
        }
        usage = reply.usage
        try Task.checkCancellation()
        if let task, let screen, let id = link?["id"] as? String,
            (try? PlanSyntax.check(Data(reply.content.utf8))) != nil
        {
            let omit = reply.calls.reduce(0) { $0 + $1.arguments.utf8.count } > 8000
            if omit {
                channel.discard(acceptedHead)
                acceptedHead = nil
            }
            branches.append(
                Branch(
                    id: id, task: task, screen: screen, goal: goal, steps: stepCount,
                    calls:omit ? [] : reply.calls, widths:omit ? [] : reply.callWidths,
                    issues:omit ? [:] : reply.callIssues, head:acceptedHead,
                    context:acceptedHead == nil ? PlannerDelta() : context, omittedCalls:omit))
            while branches.count > PlannerConnection.historyLimit {
                channel.discard(branches.removeFirst().head)
            }
        } else {
            channel.discard(acceptedHead)
        }
        return reply
    }
}
