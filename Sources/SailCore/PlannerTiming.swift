import Foundation
import os

/// One logical request, including a possible socket-to-HTTP fallback.
/// Queue and total start at enqueue. Response and step start at dispatch.
@MainActor final class PlannerTiming {
    // Bound only while forwarding an individual step to its existing consumer.
    @TaskLocal static var receiving: PlannerTiming?
    // Copy at enqueue. The worker that eventually drains this request might
    // have inherited a different task's context.
    @TaskLocal private static var extra: (turn: UUID, stage: LatencyStage)?
    private var origin = PlannerTiming.extra

    private let request = UUID()
    private let queued = ContinuousClock.now
    private let category: LatencyKind
    private var task: UUID?
    private var turn: UUID?
    private var nextStep: Int?
    private var queueMS: Int?
    private var building: ContinuousClock.Instant?
    private var sent: ContinuousClock.Instant?
    private var transport: LatencyKind?
    private var responseAt: ContinuousClock.Instant?
    private var accepted = false
    private var ended = false
    // URLSession runs off the main actor. Copy only the status and failure
    // class, without another actor hop in the response stream.
    private nonisolated let http = OSAllocatedUnfairLock(initialState: (status: Int?.none, network: false))

    private struct WireTimes: Sendable {
        var event: ContinuousClock.Instant?
        var content: ContinuousClock.Instant?
        var lastContent: ContinuousClock.Instant?
        var serverMS: Int?
    }
    private nonisolated let wire = OSAllocatedUnfairLock(initialState: WireTimes())
    private var eventLogged = false
    private var contentLogged = false
    private var firstAccepted: ContinuousClock.Instant?
    @TaskLocal static var contest: PlanningRace?
    @TaskLocal private static var preparation: Int?
    private let packetMS = PlannerTiming.preparation
    private weak var arbitration = PlannerTiming.contest
    private var won = false
    func reportWin() {
        guard !won else { return }
        won = true
        record(.backupWon,step:nextStep)
    }
    var alternate: Bool { origin?.stage == .backup && origin?.turn == turn }
    // Decide before start() consumes the attempt label. A backup of an
    // HTTP fallback should not queue behind that same connection pool.
    var usingHTTP: Bool { transport == .http && !ended }
    var primaryOnHTTP: Bool { alternate && arbitration?.primary?.transport == .http }
    var isRetry: Bool { origin?.stage == .retry && origin?.turn == turn }
    private(set) var expired = false
    enum Deadline {
        case ordinary, tool, firstAction
        func quietWindow(_ interval: Duration) -> Duration {
            switch self {
            case .ordinary: return max(.seconds(6),interval * 2)
            case .tool: return min(.seconds(3),max(.milliseconds(1500),interval))
            case .firstAction: return min(.seconds(6),max(.seconds(3),interval + .seconds(1)))
            }
        }
    }

    // Bound silence on a live visual request, not total generation time.
    // No timer touches a shared socket or cancels a different request.
    func boundSilence(interval:Duration, effort:ThinkingLevel, planning:Bool, deadline mode:Deadline = .ordinary,
                      _ send:@escaping @MainActor @Sendable () async throws -> ModelReply) async throws -> ModelReply {
        try Task.checkCancellation()
        let quiet = mode.quietWindow(interval)
        let extra:Duration = mode == .tool ? .seconds(1) : effort == .high ? .seconds(24) :
            (planning || effort == .medium ? .seconds(12) : .seconds(4))
        // Closing the result channel is the deadline. A stalled system
        // transport may unwind much later and must never publish a reply.
        let (results, sink) = AsyncThrowingStream<ModelReply,Error>.makeStream()
        let work = Task { @MainActor in
            do {
                try Task.checkCancellation()
                let response = try await send()
                try Task.checkCancellation()
                sink.yield(response)
                sink.finish()
            } catch { sink.finish(throwing:error) }
        }
        let timer = Task { @MainActor [weak self] in
            var deadline = ContinuousClock.now + quiet
            while !Task.isCancelled {
                do { try await Task.sleep(until:deadline,clock:.continuous) } catch { return }
                guard let self, !ended, !accepted, !work.isCancelled else { return }
                let sent = self.sent ?? queued
                let events = wire.withLock { $0 }
                // An acknowledgement buys generation time once. Only new
                // content can extend the idle deadline of a partial row.
                deadline = events.lastContent.map { $0 + quiet } ??
                    (sent + quiet + (events.event != nil ? extra : .zero))
                if deadline > .now { continue }
                expired = true
                sink.finish(throwing:URLError(.timedOut))
                work.cancel()
                return
            }
        }
        defer { timer.cancel(); work.cancel(); sink.finish() }
        var iterator = results.makeAsyncIterator()
        let result = try await iterator.next()
        try Task.checkCancellation()
        if expired { throw URLError(.timedOut) }
        guard let result else { throw CancellationError() }
        return result
    }

    func hedgeSkipped(_ cause: LatencyOutcome) {
        record(.backupSkipped, sent.map { LatencyTrace.ms(since:$0) }, outcome:cause)
    }

    // All milestones are relative to this attempt, never another socket lane.
    // The caller can cancel before a complete response or even before headers.
    nonisolated func firstEvent() {
        let first = wire.withLock { times -> Bool in
            guard times.event == nil else { return false }
            times.event = .now
            return true
        }
        if first { Task { @MainActor in if !ended { milestones(nil) } } }
    }
    nonisolated func serverTime(_ value: String?) {
        guard let value, let n = Double(value), (0...600_000).contains(n) else { return }
        wire.withLock { $0.serverMS = Int(n.rounded()) }
    }
    private var handshake: SocketClock?
    private var written: ContinuousClock.Instant?
    private var handshakeRecorded = false
    private var writeCompleted = false
    // A local write alone is not an acknowledgement. Until the first event,
    // a silent WebSocket may be holding the entire request behind an outage.
    func silentAfterWrite(at now:ContinuousClock.Instant, for duration:Duration) -> Bool {
        guard !ended, writeCompleted, transport == .socket, let sent,
              sent.duration(to:now) >= duration else { return false }
        return wire.withLock { $0.event == nil && $0.content == nil }
    }

    func socketWritten() {
        guard !ended, transport == .socket, let sent else { return }
        writeCompleted = true
        written = .now
        record(.socketWrite, LatencyTrace.ms(since:sent))
    }
    func networkIntervals(_ values: [(LatencyStage,Int)], reused:Bool = false) {
        if reused { record(.httpReused,kind:.http) }
        for (stage,ms) in values { record(stage,ms,kind:.http) }
    }
    private func milestones(_ outcome: LatencyOutcome?) {
        guard let sent else { return }
        let times = wire.withLock { $0 }
        func elapsed(_ a:ContinuousClock.Instant, _ b:ContinuousClock.Instant) -> Int {
            let parts = a.duration(to:b).components
            return max(0,Int(parts.seconds*1000 + parts.attoseconds/1_000_000_000_000_000))
        }
        if let handshake, !handshakeRecorded, let opened = handshake.opened {
            handshakeRecorded = true
            record(.handshakeWait,elapsed(sent,opened))
        }
        if outcome != nil, let written, let event = times.event, event >= written {
            record(.writeToEvent, elapsed(written,event))
        }
        if let event = times.event, !eventLogged {
            eventLogged = true
            record(.firstEvent,elapsed(sent,event))
        }
        if let content = times.content, !contentLogged {
            contentLogged = true
            record(.firstGenerated,elapsed(sent,content))
            if let event = times.event { record(.eventToContent,elapsed(event,content)) }
        }
        guard let outcome else { return }
        if let ms = times.serverMS { record(.reportedServer,ms) }
        if let content = times.content, let firstAccepted {
            record(.contentToStep,elapsed(content,firstAccepted))
        } else if times.content == nil && responseAt == nil {
            record(.noContent,LatencyTrace.ms(since:sent),outcome:outcome == .ok ? .unchanged : outcome)
        }
    }

    init(visual: Bool) {
        category = visual ? .visual : .text
        if visual, let arbitration {
            if origin?.stage == .backup { arbitration.secondary = self }
            else { arbitration.primary = self }
        }
    }

    /// Standalone transports have no LiveRequests queue. Only measure the
    /// actual transport call, after any budget or stream admission checks.
    static func direct(task: UUID?, turn: UUID, kind: LatencyKind, reason: LatencyStage?) -> PlannerTiming {
        let timing = PlannerTiming(visual: true)
        timing.task = task
        timing.turn = turn
        timing.origin = reason.map { (turn, $0) }
        timing.start(kind)
        return timing
    }

    static func fetch(_ client: any ServiceTransport, _ request: URLRequest, api: ModelAPI,
                      task: UUID?, turn: UUID, reason: LatencyStage?, packetMS:Int? = nil,
                      update: @escaping @MainActor @Sendable (PlanProgress) -> Void,
                      receive: StepReceiver? = nil) async throws -> ModelReply {
        func send(_ timing: PlannerTiming?) async throws -> ModelReply {
            try await $preparation.withValue(packetMS) { try await dispatch(timing) }
        }
        func dispatch(_ timing: PlannerTiming?) async throws -> ModelReply {
            let progress: @MainActor @Sendable (PlanProgress) -> Void = { event in
                timing?.received(event)
                update(event)
            }
            let steps = receive.map { timing?.forwarding($0) ?? $0 }
            if let http = client as? PrivateTransport, let timing {
                return try await http.fetch(request, api: api, update: progress, steps: steps, timing: timing)
            }
            if let steps, let stream = client as? any StepTransport {
                return try await stream.fetchSteps(request, api: api, update: progress, receive: steps)
            }
            return try await client.fetch(request, api: api, update: progress)
        }
        if client is any PrivateSessionTransport || client is any OnDeviceTransport {
            guard let reason, client is LivePlannerAPI else { return try await send(nil) }
            return try await $extra.withValue((turn, reason)) { try await send(nil) }
        }
        let timing = direct(task: task, turn: turn, kind: .http, reason: reason)
        do {
            let reply = try await send(timing)
            if !reply.content.isEmpty { timing.firstResponse() }
            timing.finish()
            return reply
        } catch {
            timing.finish(error)
            throw error
        }
    }

    func admitted() {
        queueMS = LatencyTrace.ms(since: queued)
        building = .now
    }

    // Reuse the envelope already decoded by the planner, including for large frames.
    func identify(task: UUID?, turn: UUID?, completed: Int?) {
        self.task = task
        self.turn = turn
        if let completed, (0..<Int.max).contains(completed) { nextStep = completed + 1 }
        if let packetMS { record(.packetBuild,packetMS,kind:category) }
        if let arbitration, arbitration.primary === self, arbitration.thresholdMS > 0 {
            record(.backupArmed,arbitration.thresholdMS,outcome:.started,step:nextStep)
        }
        record(.requestQueue, queueMS, kind: category)
        queueMS = nil
    }

    func start(_ kind: LatencyKind, rotated: Bool = false, handshake: SocketClock? = nil) {
        guard !ended else { return }
        transport = kind
        if let building { record(.requestBuild, LatencyTrace.ms(since: building), kind: category) }
        building = nil
        self.handshake = handshake
        sent = .now
        if let handshake, let sent {
            record(handshake.opened.map { $0 <= sent } == true ? .socketReused : .socketJoined)
        }
        if let origin, origin.turn == turn {
            record(origin.stage, outcome: .started)
            self.origin = nil
        }
        if rotated { record(.socketRotation) }
        record(.requestStart, outcome: .started)
    }

    func fallback(_ reason: LatencyOutcome, status: Int? = nil) {
        guard !ended else { return }
        record(.fallback, LatencyTrace.ms(since: sent ?? building ?? queued), outcome: reason, kind: .socket, status: status)
        if sent != nil { building = .now }
        milestones(reason)
        handshake = nil
        written = nil
        writeCompleted = false
        handshakeRecorded = false
        wire.withLock { $0 = WireTimes() }
        eventLogged = false
        contentLogged = false
        sent = nil
    }

    nonisolated func receivedHTTP(_ code: Int) { http.withLock { $0.status = code } }
    nonisolated func failedNetwork() { http.withLock { $0.network = true } }

    // This flag also works with diagnostics off. A partial tool argument is
    // evidence of generation, not yet a usable preview or an accepted step.
    nonisolated func generatedContent() {
        wire.withLock {
            $0.lastContent = .now
            if $0.content == nil { $0.content = $0.lastContent }
        }
        Task { @MainActor in if !ended { milestones(nil) } }
    }
    nonisolated func contentAdvanced() {
        wire.withLock { $0.lastContent = .now }
    }
    var awaitingStep: Bool { sent != nil && !ended && !expired && !accepted }
    // A partial argument is useful while bytes are arriving. It is not
    // an action and must not disarm recovery for a stalled connection.
    var partialExpiry:ContinuousClock.Instant? {
        guard awaitingStep, let last = wire.withLock({ $0.lastContent }) ?? responseAt else { return nil }
        return last + SpeechFlights.prefixLifetime
    }

    func canBackUp(at now:ContinuousClock.Instant = .now) -> Bool {
        awaitingStep && (partialExpiry.map { $0 <= now } ?? true)
    }

    func received(_ progress: PlanProgress) {
        if !progress.headline.isEmpty || !progress.pins.isEmpty || progress.marker != nil {
            firstResponse()
        }
    }

    func firstResponse() {
        guard !ended, responseAt == nil, let sent else { return }
        responseAt = .now
        record(.firstResponse, LatencyTrace.ms(since: sent))
    }

    func forwarding(_ receive: @escaping StepReceiver) -> StepReceiver {
        { [self] event in
            guard !expired, !ended, !Task.isCancelled else { return }
            if case .item = event {
                Self.$receiving.withValue(self) { receive(event) }
            } else {
                if case .aim(_, let point) = event, point.valid { firstResponse() }
                receive(event)
            }
        }
    }

    // Called only after the stream has accepted an eligible row.
    func firstStep() {
        guard !ended, !accepted, let sent else { return }
        firstResponse()
        if arbitration?.secondary === self { reportWin() }
        firstAccepted = .now
        accepted = true
        record(.firstStep, LatencyTrace.ms(since: sent), step: nextStep)
    }

    func finish(_ error: Error? = nil) {
        guard !ended else { return }
        ended = true
        let info = http.withLock { $0 }
        let result: LatencyOutcome
        if let error {
            if error is CancellationError || Task.isCancelled { result = .cancelled }
            else if let rejection = error as? ResponseChannel.Rejection {
                result = rejection.requiresRotation ? .socketLimit : .rejected
            } else if let failure = error as? StatusFailure {
                switch failure.code {
                case 408, 504: result = .timeout
                case 400...499: result = .rejected
                default: result = .failed
                }
            } else if let code = (error as? TemporaryTransportFailure)?.code ?? (error as? URLError)?.code {
                result = code == .timedOut ? .timeout : code == .cancelled ? .cancelled : .network
            } else if info.network || (error as? PlannerConnection.Fault) == .disconnected {
                result = .network
            } else if error is ProposalError || error is DecodingError || error is ResponseChannel.Problem {
                result = .invalid
            } else { result = .failed }
        } else { result = .ok }
        if let queueMS {
            record(.requestQueue, queueMS, kind: category)
        } else if building == nil, sent == nil {
            record(.requestQueue, LatencyTrace.ms(since: queued), outcome: result, kind: category)
        }
        if let building { record(.requestBuild, LatencyTrace.ms(since: building), outcome: result, kind: category) }
        // PrivateTransport also uses 302 for an unverified response URL.
        // Only a directly observed HTTP response can substantiate that code.
        let failure = (error as? StatusFailure)?.code ?? (error as? ResponseChannel.Rejection)?.status
        let status = info.status ?? (failure == 302 ? nil : failure)
        if result == .timeout, !accepted, let sent {
            let stage:LatencyStage = wire.withLock { $0.event == nil } ? .waitingForEvent : .waitingForStep
            record(stage,LatencyTrace.ms(since:sent),outcome:.timeout)
        }
        milestones(result)
        record(.requestEnd, LatencyTrace.ms(since: queued), outcome: result, status: status)
    }

    private func record(_ stage: LatencyStage, _ ms: Int? = nil, outcome: LatencyOutcome = .ok,
                        kind: LatencyKind? = nil, step: Int? = nil, status: Int? = nil) {
        LatencyTrace.record(stage, ms, outcome: outcome, task: task, turn: turn, request: request,
                            step: step, kind: kind ?? transport ?? category, status: status, connection:handshake?.id)
    }
}
