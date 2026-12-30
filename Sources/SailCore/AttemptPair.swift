import Foundation

/// Optional latency policy. One quiet primary request may trigger a second
/// request with the exact same payload and scope. The pair can yield at most
/// one validated proposal. Losing tasks can settle their own bills, nothing else.
@MainActor final class AttemptPair {
    private let client: ServiceTransport
    private let meter: UsageLog
    private let request: URLRequest
    private let settings: ModelSettings
    private let packet: ModelPacket
    private let authorize: @MainActor @Sendable () throws -> Void
    private let preview: @MainActor (PlanProgress) -> Void
    private var reply: CheckedContinuation<Proposal, Error>?
    private var jobs = [Task<Void, Never>]()
    private var timer: Task<Void, Never>?
    private var visible: Int?
    private var outstanding = 0
    private var started = false
    private let stream: StepStream?
    private let task: UUID?
    private let reason: LatencyStage?

    init(
        client: ServiceTransport, meter: UsageLog, request: URLRequest, settings: ModelSettings, packet: ModelPacket,
        authorize: @escaping @MainActor @Sendable () throws -> Void,
        preview: @escaping @MainActor (PlanProgress) -> Void, stream: StepStream? = nil,
        task: UUID? = nil, reason: LatencyStage? = nil
    ) {
        self.client = client
        self.meter = meter
        self.request = request
        self.settings = settings
        self.packet = packet
        self.authorize = authorize
        self.preview = preview
        self.stream = stream
        self.task = task
        self.reason = reason
    }
    func run() async throws -> Proposal {
        try Task.checkCancellation()
        guard !started else { throw CancellationError() }
        started = true
        return try await withTaskCancellationHandler(
            operation: {
                try await withCheckedThrowingContinuation { continuation in
                    reply = continuation
                    do { try start(0) } catch {
                        finish(.failure(error))
                        return
                    }
                }
            }, onCancel: { Task { @MainActor in self.finish(.failure(CancellationError())) } })
    }
    private func armBackup() {
        let delay = settings.tuning.retryDelay
        guard delay > 0, reply != nil, stream?.superseded != true, stream?.prefixCandidate != true else { return }
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
            let attempt = UUID()
            guard let self, !Task.isCancelled, reply != nil, outstanding == 1, visible == nil,
                  stream?.superseded != true, stream?.prefixCandidate != true, stream?.claimedAction != true,
                  stream?.accepts(attempt) != false else { return }
            // The original can still supply a useful prefix. An obsolete
            // prefix never gets an additional request or a budget debit.
            do {
                try authorize()
                try start(1, attempt: attempt)
            } catch { return }
        }
    }
    private func start(_ index: Int, attempt: UUID = UUID()) throws {
        try Task.checkCancellation()
        let id = try meter.reserve(estimate: packet.estimate, settings: settings)
        outstanding += 1
        jobs.append(
            Task { [self] in
                do {
                    try Task.checkCancellation()
                    if index == 0 { armBackup() }
                    let update: @MainActor @Sendable (PlanProgress) -> Void = { [weak self] progress in
                        guard let self, reply != nil, !Task.isCancelled,
                              stream?.acceptPreview(progress,from:attempt) != false else { return }
                        timer?.cancel()
                        if visible == nil || stream?.owns(attempt) == true { visible = index }
                        if visible == index { preview(progress) }
                    }
                    let response: ModelReply
                    let launch: LatencyStage? = index == 0 ? reason : .backup
                    if let stream, let source = client as? any StepTransport {
                        response = try await stream.compete(attempt) { [request,settings,task] in
                            try await PlannerTiming.fetch(source, request, api: settings.api,
                                                          task: task, turn: attempt, reason: launch,
                                                          update: update, receive: { [weak self] part in
                                guard let self, self.reply != nil, stream.accepts(attempt) else { return }
                                stream.receive(part,from:attempt)
                                if stream.owns(attempt) {
                                    self.timer?.cancel()
                                    self.visible = index
                                }
                            })
                        }
                    } else {
                        response = try await PlannerTiming.fetch(client, request, api: settings.api,
                                                                 task: task, turn: attempt, reason: launch,
                                                                 update: update)
                    }
                    meter.finish(id, usage: response.usage)
                    try Task.checkCancellation()
                    let valid = try packet.decode(response.content)
                    try stream?.claimFinal(attempt,checked:valid)
                    finish(.success(valid))
                } catch {
                    let noCharge = (error as? StatusFailure)?.rejectedBeforeGeneration == true
                    meter.finish(id, usage: noCharge ? ModelUsage(input: 0, output: 0) : nil)
                    outstanding -= 1
                    guard reply != nil else { return }
                    if stream?.owns(attempt) == true { finish(.failure(error)); return }
                    if visible == index {
                        visible = nil
                        preview(PlanProgress(""))
                    }
                    if outstanding == 0 { finish(.failure(error)) }
                }
            })
    }
    private func finish(_ outcome: Result<Proposal, Error>) {
        guard let waiting = reply else { return }
        reply = nil
        timer?.cancel()
        timer = nil
        for job in jobs { job.cancel() }
        jobs = []
        waiting.resume(with: outcome)
    }
}
