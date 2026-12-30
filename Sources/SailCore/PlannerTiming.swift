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
    private var responded = false
    private var accepted = false
    private var ended = false
    // URLSession runs off the main actor. Copy only the status and failure
    // class, without another actor hop in the response stream.
    private nonisolated let http = OSAllocatedUnfairLock(initialState: (status: Int?.none, network: false, generated: false))

    init(visual: Bool) { category = visual ? .visual : .text }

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
                      task: UUID?, turn: UUID, reason: LatencyStage?,
                      update: @escaping @MainActor @Sendable (PlanProgress) -> Void,
                      receive: StepReceiver? = nil) async throws -> ModelReply {
        func send(_ timing: PlannerTiming?) async throws -> ModelReply {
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
        record(.requestQueue, queueMS, kind: category)
        queueMS = nil
    }

    func start(_ kind: LatencyKind, rotated: Bool = false) {
        guard !ended else { return }
        transport = kind
        if let building { record(.requestBuild, LatencyTrace.ms(since: building), kind: category) }
        building = nil
        sent = .now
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
        sent = nil
    }

    nonisolated func receivedHTTP(_ code: Int) { http.withLock { $0.status = code } }
    nonisolated func failedNetwork() { http.withLock { $0.network = true } }

    // This flag also works with diagnostics off. A partial tool argument is
    // evidence of generation, not yet a usable preview or an accepted step.
    nonisolated func generatedContent() { http.withLock { $0.generated = true } }
    var awaitingOutput: Bool {
        sent != nil && !responded && !ended && !http.withLock { $0.generated }
    }

    func received(_ progress: PlanProgress) {
        if !progress.headline.isEmpty || !progress.pins.isEmpty || progress.marker != nil {
            firstResponse()
        }
    }

    func firstResponse() {
        guard !ended, !responded, let sent else { return }
        responded = true
        record(.firstResponse, LatencyTrace.ms(since: sent))
    }

    func forwarding(_ receive: @escaping StepReceiver) -> StepReceiver {
        { [self] event in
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
        record(.requestEnd, LatencyTrace.ms(since: queued), outcome: result, status: status)
    }

    private func record(_ stage: LatencyStage, _ ms: Int? = nil, outcome: LatencyOutcome = .ok,
                        kind: LatencyKind? = nil, step: Int? = nil, status: Int? = nil) {
        LatencyTrace.record(stage, ms, outcome: outcome, task: task, turn: turn, request: request,
                            step: step, kind: kind ?? transport ?? category, status: status)
    }
}
