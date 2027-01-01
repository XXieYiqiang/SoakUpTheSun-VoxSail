import Foundation

/// One logical proposal with at most one late alternative. The only result
/// visible to the navigator is the first decoded plan. Each attempt gets a
/// separate request ID, usage reservation and cancellation lifetime.
@MainActor final class PlanningRace {
    typealias Moment = ContinuousClock.Instant
    private let now: @MainActor () -> Moment
    private let wait: @Sendable (Moment) async throws -> Void
    init(now: @escaping @MainActor () -> Moment = { .now },
         wait: @escaping @Sendable (Moment) async throws -> Void = { try await Task.sleep(until:$0,clock:.continuous) }) {
        self.now = now
        self.wait = wait
    }
    private enum Stage {
        case idle
        case listening(Moment)
        case paired
        case responding
        case answered
        case closed
    }
    private enum Notice<T:Sendable>: Sendable {
        case result(Result<T,Error>, alternate:Bool)
        case alarm(Moment)
    }
    private var stage = Stage.idle
    private var began: Moment?
    // A paid forecast may still be encoding at admission. Follow its
    // timing until it finishes, even if the wire opens after the handoff.
    weak var adopted: PlanningRace?
    private weak var directPrimary: PlannerTiming?
    var primary: PlannerTiming? {
        get { directPrimary ?? adopted?.directPrimary }
        set { directPrimary = newValue }
    }
    var primaryFullFrame: Bool?
    var secondary: PlannerTiming?
    private(set) var thresholdMS = 0
    private(set) var secondaryWon = false
    private(set) var firstOutput: Duration?
    var acceptingProgress:Bool {
        if case .closed = stage { return false }
        return true
    }
    func receivedOutput() {
        guard let began, firstOutput == nil else { return }
        if case .closed = stage { return }
        firstOutput = began.duration(to:now())
        stage = .responding
    }
    func activity() {
        // Status updates alone cannot slide the deadline indefinitely.
        if case .listening = stage, let began { stage = .listening(min(now(),began + .milliseconds(300))) }
    }
    func onProgress(_ progress:PlanProgress) {
        if progress.isSketch || progress.marker != nil || !progress.pins.isEmpty { receivedOutput() }
        else { activity() }
    }

    func first<T: Sendable>(
        after delay: Duration = .milliseconds(ResponsePace.minimum),
        checkSilence: Bool = false,
        temporarilyBusy: @escaping @MainActor @Sendable () -> Bool = { false },
        reserve: @escaping @MainActor @Sendable () throws -> Void,
        run: @escaping @MainActor @Sendable () async throws -> T
    ) async throws -> T {
        guard case .idle = stage else { throw CancellationError() }
        try Task.checkCancellation()
        // Give a completely silent transport a head start on the HTTP
        // handshake. Once acknowledged, use the normal generation deadline.
        let probe = checkSilence ? min(delay,.milliseconds(1850)) : delay
        let parts = probe.components
        thresholdMS = Int(parts.seconds*1000 + parts.attoseconds/1_000_000_000_000_000)
        // A cancelled transport may take seconds to finish unwinding.
        // Deliver the winning proposal immediately. Close the mailbox and
        // cancel both workers before returning control to the navigator.
        let (events, channel) = AsyncThrowingStream<Notice<T>,Error>.makeStream()
        var workers = [Task<Void,Never>]()
        var alarm:Task<Void,Never>?
        let sleep = wait
        func schedule(_ due:Moment) {
            alarm = Task {
                do {
                    try await sleep(due)
                    try Task.checkCancellation()
                    channel.yield(.alarm(due))
                } catch { channel.finish(throwing:error) }
            }
        }
        func launch(primary:Bool) {
            workers.append(Task { @MainActor [self] in
                guard !Task.isCancelled else { return }
                if primary {
                    let start = now()
                    began = start
                    stage = .listening(start)
                    schedule(start.advanced(by:probe))
                }
                // A queued alarm cannot reserve a backup after completion.
                defer { if primary, case .listening = stage { stage = .answered } }
                do {
                    let value = try await run()
                    try Task.checkCancellation()
                    channel.yield(.result(.success(value),alternate:!primary))
                } catch { channel.yield(.result(.failure(error),alternate:!primary)) }
            })
        }
        defer {
            stage = .closed
            channel.finish()
            alarm?.cancel()
            for worker in workers { worker.cancel() }
        }
        launch(primary:true)
        var live = 1
        var retryUntil: Moment?
        var failure: Error?
        for try await event in events {
            try Task.checkCancellation()
            switch event {
            case .alarm(let due):
                guard case .listening(let mostRecent) = stage else { continue }
                let silent = checkSilence && primary?.silentAfterWrite(at:now(),for:.milliseconds(1750)) == true
                let updated = mostRecent.advanced(by:silent ? probe : delay)
                if updated > due && updated > now() {
                    schedule(updated)
                    continue
                }
                // A speech decision or the tail of a cancelled producer
                // can briefly hold the slot. Do not renew that allowance.
                if temporarilyBusy() {
                    let start = now()
                    let limit = retryUntil ?? start.advanced(by:SpeechFlights.prefixLifetime)
                    retryUntil = limit
                    // The last fragment can land after the first alarm.
                    // Check when that fragment actually goes idle, leaving
                    // time for an alternative inside the original budget.
                    // A preview never owns dispatch. A checked row or
                    // cancellation still disarms the timer above.
                    if let expiry = primary?.partialExpiry, expiry > start, let began {
                        let deadline = PlanCoordinator.current?.deadline ?? began + PlanCoordinator.Policy().firstStep
                        if expiry + SpeechFlights.prefixLifetime <= deadline {
                            schedule(expiry)
                            continue
                        }
                    }
                    if start < limit {
                        let again = min(limit,start.advanced(by:.milliseconds(200)))
                        schedule(again)
                        continue
                    }
                }
                // Check and reserve on the same actor turn as admission.
                // A denied backup never invalidates a valid first attempt.
                do { try reserve() } catch { continue }
                stage = .paired
                live += 1
                launch(primary:false)
            case .result(.success(let value),let alternate):
                secondaryWon = alternate
                return value
            case .result(.failure(let error),_):
                live -= 1
                if failure == nil || failure is CancellationError { failure = error }
                if live == 0 { throw failure ?? error }
            }
        }
        try Task.checkCancellation()
        throw failure ?? CancellationError()
    }
}

/// Both workers propose data only. The navigator alone installs the winner,
/// after the losing worker has been cancelled and the run has been rechecked.
@MainActor enum FirstAction {
    enum Choice: Sendable {
        case tool(Instruction)
        case overlay(VoiceMarkRequest,only:Bool)
        case visual(Proposal)
    }
    private enum Response: Sendable {
        case shortcut(Choice?)
        case visual(Result<Proposal, Error>)
    }
    static func choose(
        stream: StepStream? = nil,
        quick: @escaping @MainActor @Sendable () async throws -> LocalIntent,
        visual: @escaping @MainActor @Sendable () async throws -> Proposal
    ) async throws -> Choice {
        try await choose(stream:stream,shortcut:{
            try await quick().instruction.map(Choice.tool)
        },visual:visual)
    }

    static func choose(
        stream:StepStream?,
        shortcut propose:@escaping @MainActor @Sendable () async throws -> Choice?,
        visual:@escaping @MainActor @Sendable () async throws -> Proposal
    ) async throws -> Choice {
        try Task.checkCancellation()
        if stream?.claimedAction == true { return .visual(try await visual()) }
        // Neither producer executes input. A slow losing transport keeps its
        // own accounting until it exits, without delaying the one consumer.
        let (results, output) = AsyncStream<Response>.makeStream()
        let shortcut = Task { @MainActor in
            guard !Task.isCancelled else { return }
            let value = try? await propose()
            output.yield(.shortcut(Task.isCancelled ? nil : value))
        }
        stream?.stopQuick = {
            shortcut.cancel()
            output.yield(.shortcut(nil))
        }
        let (retired, release) = AsyncStream<Void>.makeStream()
        let screen = Task { @MainActor in
            defer { release.finish() }
            guard !Task.isCancelled else { return }
            do {
                let plan = try await visual()
                try Task.checkCancellation()
                output.yield(.visual(.success(plan)))
            } catch {
                output.yield(.visual(.failure(error)))
            }
        }
        defer {
            stream?.stopQuick = nil
            shortcut.cancel()
            screen.cancel()
            output.finish()
        }
        var shortFinished = false
        var fallback: Result<Proposal, Error>?
        for await result in results {
            try Task.checkCancellation()
            switch result {
            case .shortcut(let choice):
                shortFinished = true
                if let choice, stream?.claimedAction != true {
                    // Revoke the visual writer before committing the other
                    // path. Cooperative cancellation releases its reservation
                    // immediately. A transport stuck in teardown cannot hold
                    // the winner beyond a single high-refresh display tick.
                    stream?.stopQuick = nil
                    stream?.cancel()
                    screen.cancel()
                    output.finish()
                    let bound = Task {
                        do { try await Task.sleep(for:.milliseconds(8)) } catch { return }
                        release.finish()
                    }
                    var completion = retired.makeAsyncIterator()
                    _ = await completion.next()
                    bound.cancel()
                    try Task.checkCancellation()
                    return choice
                }
            case .visual(.failure(let error)):
                if error is CancellationError || error is UpdatedWindow { throw error }
                fallback = .failure(error)
            case .visual(.success(let plan)):
                if !plan.waitsOnly { return .visual(plan) }
                fallback = .success(plan)
            }
            if shortFinished, let fallback { return .visual(try fallback.get()) }
        }
        throw CancellationError()
    }
}

/// One queue per session and kind of request. Cancelling an obsolete
/// prediction releases its caller immediately, even when the underlying
/// transport is slow to close. Retain the network slot and accounting until
/// the actual request ends. Never duplicate requests to fill idle slots.
@MainActor final class LiveRequests {
    typealias Operation = @MainActor @Sendable () async throws -> ModelReply
    private struct Ticket {
        let id: UUID
        let operation: Operation
        let client: CheckedContinuation<ModelReply,Error>
    }
    private struct Running {
        let id:UUID
        let job:Task<Void,Never>
        var client:CheckedContinuation<ModelReply,Error>?
    }

    private let preferLatest:Bool
    private var ready:[Ticket] = []
    private var running:[Running] = []
    private let width:Int

    init(preferLatest:Bool = false, width:Int = 3) {
        self.preferLatest = preferLatest
        self.width = max(width,1)
    }

    func run(_ operation: @escaping Operation) async throws -> ModelReply {
        try Task.checkCancellation()
        let id = UUID()
        let value = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (client:CheckedContinuation<ModelReply,Error>) in
                guard !Task.isCancelled else { client.resume(throwing:CancellationError()); return }
                if preferLatest, running.count == width, let oldest = running.first?.id {
                    cancel(oldest)
                }
                // A different client's completion can drain this queue.
                // Restore the submitting task's scope instead of inheriting
                // whichever proposal released a transport slot.
                let scope = PlanCoordinator.current
                let lease = PlanningLease.current
                let race = PlannerTiming.contest
                ready.append(Ticket(id:id,operation:{
                    try await PlanCoordinator.$current.withValue(scope) {
                        try await PlanningLease.$current.withValue(lease) {
                            try await PlannerTiming.$contest.withValue(race) {
                                guard lease?.state != .closed, scope?.closed != true,
                                      scope?.delivered != true else { throw CancellationError() }
                                return try await operation()
                            }
                        }
                    }
                },client:client))
                drain()
            }
        } onCancel: { Task { @MainActor in self.cancel(id) } }
        try Task.checkCancellation()
        return value
    }

    private func drain() {
        while running.count < width, !ready.isEmpty {
            let ticket = ready.removeFirst()
            let id = ticket.id, operation = ticket.operation
            let job = Task { [self] in
                let outcome: Result<ModelReply,Error>
                do {
                    try Task.checkCancellation()
                    let reply = try await operation()
                    try Task.checkCancellation()
                    outcome = .success(reply)
                } catch { outcome = .failure(error) }
                // A superseded quick job might already have ceded its slot.
                guard let i = running.firstIndex(where:{ $0.id == id }) else { return }
                let slot = running.remove(at:i)
                slot.client?.resume(with:outcome)
                drain()
            }
            running.append(Running(id:id,job:job,client:ticket.client))
        }
    }

    private func cancel(_ id:UUID) {
        if let i = ready.firstIndex(where:{ $0.id == id }) {
            ready.remove(at:i).client.resume(throwing:CancellationError())
            return
        }
        guard let i = running.firstIndex(where:{ $0.id == id }) else { return }
        running[i].job.cancel()
        let client = running[i].client
        if preferLatest { running.remove(at:i) }
        else { running[i].client = nil }
        client?.resume(throwing:CancellationError())
    }

    func cancelAll() {
        for ticket in ready { ticket.client.resume(throwing:CancellationError()) }
        ready.removeAll(keepingCapacity:true)
        for id in running.map(\.id) { cancel(id) }
    }
}

extension Proposal {
    var waitsOnly: Bool {
        guard instructions.count == 1, case .direct(let step) = instructions.first else { return false }
        switch step.action {
        case .awaitChange, .pause: return true
        default: return step.passiveWait
        }
    }
}

/// One observation, several admitted prefixes, one consumer. Each producer
/// owns its stream. Nothing from a losing stream enters the execution queue.
@MainActor final class SpeechFlights {
    static let prefixLifetime = Duration.milliseconds(ResponsePace.minimum / 2)
    struct Request: Sendable {
        let goal: String
        let think: Bool
        var turn: Int? = nil
        var evidence: SpeechRequest?
        // The initial task title is trimmed for display. Only the bound
        // microphone spelling may restore those bytes for a later prefix
        // check. Never normalize an incoming amendment or a literal value.
        private(set) var sourcePrefix:String?

        mutating func bindSource(_ words:String) {
            guard sourcePrefix == nil, let evidence, evidence.purpose == .plan,
                  evidence.turn == turn, !evidence.amendment, evidence.decisionSource != nil,
                  words.utf8.count == evidence.coverage.count, !goal.isEmpty,
                  words.utf8.count != goal.utf8.count, words.trimmed.utf8.elementsEqual(goal.utf8)
            else { return }
            sourcePrefix = words
        }

        /// A cumulative suffix can preserve an independently verified
        /// prefix, never its literal arguments, answer or pending submit.
        func follows(_ earlier:Request) -> Bool {
            guard let before = earlier.evidence, let after = evidence,
                  after.extendsCoverage(of:before),
                  goal.utf8.starts(with:(earlier.sourcePrefix ?? earlier.goal).utf8) else { return false }
            return true
        }

        func matches(_ other: Request) -> Bool {
            turn == other.turn && think == other.think && goal.utf8.elementsEqual(other.goal.utf8)
        }

        // Admission can represent an additional spoken turn either as an
        // appended clause or as a second goal. Treat both the same when
        // reserving a channel and when accepting its response.
        func retains(_ earlier: String) -> Bool {
            guard !SpokenSubject.changesLocation(goal,after:earlier) else { return false }
            let next = goal.replacingOccurrences(of:LiveRevision.additionSeparator,with:"，")
            let prior = earlier.replacingOccurrences(of:LiveRevision.additionSeparator,with:"，")
            return LiveRevision.ownsStep(prior, in:next)
        }
    }
    struct Winner: Sendable {
        let request: Request
        let choice: FirstAction.Choice
        let stream: StepStream?
        let prefixOnly: Bool
    }
    typealias Work = @MainActor (Request, StepStream?) async throws -> FirstAction.Choice
    private var jobs = [UUID:Task<Void,Never>]()
    private var streams = [UUID:StepStream]()
    private var order = [(id:UUID, request:Request, started:ContinuousClock.Instant)]()
    // Only a launched replacement can retire the two-version proposal.
    // Two attempts at the same wording (including a hedge) stay capped.
    private var replacement: UUID?
    private let template:StepStream?
    private var reply: CheckedContinuation<Winner, Error>?
    private let revisions = RevisionBuffer<Request>()
    private let scope:PlanCoordinator.Scope?
    private let cadence:PlanCoordinator.Policy
    private var leases = [UUID:PlanningLease]()
    private let batchTask: UUID?
    private var prefixLease: (id:UUID, timer:Task<Void,Never>)?
    private let seed: StepStream?
    private let reserve: @MainActor () throws -> Void
    private let revised: Work
    private var started = false
    private(set) var latest: Request
    var checkTarget: (@MainActor (Instruction,SpeechRequest,SpeechRequest) -> RetainedTarget?)?
    var prepareReplacementReading: (@MainActor (SpeechRequest) -> Void)?
    private(set) var verifiedTarget: RetainedTarget?

    init(_ initial:Request, stream:StepStream?, task:UUID? = nil,
         cadence:PlanCoordinator.Policy = .init(), reserve:@escaping @MainActor () throws -> Void,
         revised:@escaping Work) {
        self.cadence = cadence
        scope = PlanCoordinator.current
        batchTask = task
        latest = initial
        seed = stream
        template = stream?.sibling()
        self.reserve = reserve
        self.revised = revised
    }

    func first(_ original:@escaping Work) async throws -> Winner {
        try Task.checkCancellation()
        guard !started else { throw CancellationError() }
        started = true
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                reply = continuation
                launch(latest,original:original)
            }
        } onCancel: { Task { @MainActor in self.cancel() } }
    }

    private func canReplaceProposal(_ active:PlanCoordinator.Scope) -> Bool {
        guard active.canValidate, active.attempts.count == 2, active.attempts.last?.lane == .visual,
              let replacement, order.count == 1, let current = order.first, current.id == replacement,
              current.request.evidence == latest.evidence, jobs[replacement] != nil,
              streams[replacement]?.claimedAction != true, streams[replacement]?.superseded != true
        else { return false }
        return true
    }

    func canRevise(_ words:String,evidence:SpeechRequest,scope active:PlanCoordinator.Scope) -> Bool {
        guard reply != nil, scope === active,
              (active.available && active.attempts.count == 1) || canReplaceProposal(active),
              active.attempts.first?.lane == .visual, active.step == 1, active.turn == evidence.turn,
              active.task == evidence.task, batchTask == active.task, evidence.step == 0,
              evidence.decisionSource != nil, evidence.correctionStart == nil,
              !evidence.explicitContinuation, !evidence.scansList, !evidence.route.text,
              let before = latest.evidence, before.amendment, !before.waitsForBoundary,
              before.task == active.task, before.step == 0, before.route == evidence.route,
              !latest.think, evidence.extendsCoverage(of:before),
              words.utf8.starts(with:latest.goal.utf8), words.utf8.count > latest.goal.utf8.count,
              words.count <= LiveOperator.speechLimit, !Boundary.sensitive(words),
              !ConversationHistory.privateContent(words) else { return false }
        return true
    }

    func append(_ goal:String, think:Bool, turn:Int? = nil, speaking:Bool = false, evidence:SpeechRequest? = nil) -> Bool {
        guard reply != nil else { return false }
        let request = Request(goal: goal, think: think, turn: turn, evidence:evidence)
        if let previous = latest.turn, let turn, turn < previous { return false }
        if latest.matches(request) { return true }
        let sameTurn = turn != nil && turn == latest.turn
        let sourced = request.follows(latest)
        // Return control to the ordinary planning boundary instead of
        // spending a third attempt on the old proposal. It re-observes,
        // charges the task budget and still requires input authorization.
        if sourced, let scope, evidence?.waitsForBoundary == true, canReplaceProposal(scope) {
            return false
        }
        let legacy = evidence == nil && latest.evidence == nil
        let extending = sourced || (legacy && sameTurn && SpeechRevision.grows(goal,after:latest.goal))
        guard extending || (legacy && LiveRevision.continues(goal,after:latest.goal)),
              !Boundary.sensitive(goal), sourced || !LocalIntent.isAsideOrRefusal(goal) else { return false }
        // Keep one producer for a still valid opening. Its coordinates
        // cannot be previewed and completion clips the rest of the plan.
        let eligible = order.reversed().filter { entry in
            jobs[entry.id] != nil && streams[entry.id]?.superseded != true &&
                Self.reusable(entry.request, for:request)
        }
        let retained = eligible.first(where: { streams[$0.id]?.claimedAction == true }) ?? eligible.first
        // An obsolete worker cannot offer a result, aim or backup, even
        // while a cancellation-insensitive transport is still unwinding.
        for entry in order where entry.id != retained?.id { retire(entry.id) }
        if let retained {
            leases[retained.id]?.retainOpening()
            streams[retained.id]?.prefixCandidate = true
        }
        latest = request
        let now = ContinuousClock.now
        let start = revisions.since ?? now
        // A growing argument without a continuation verdict cannot win
        // as a prefix. Coalesce only the unsent revision during speech.
        // A real end-of-speech signal flushes it immediately.
        let quiet = sourced ? (evidence?.explicitContinuation == true ? cadence.merge : cadence.maximum)
                             : SpeechRechecks.first
        let maximum = sourced ? cadence.maximum : SpeechRechecks.quiet
        if extending && speaking && evidence?.waitsForBoundary != true && now < start + maximum {
            revisions.collect(request,from:start,now:now,quiet:quiet,
                              maximum:maximum) { [weak self] ready in
                self?.flush(ready,from:start)
            }
        } else {
            revisions.cancel()
            flush(request,from:extending ? start : nil)
        }
        return true
    }

    private static func reusable(_ previous:Request, for request:Request) -> Bool {
        if request.follows(previous) {
            // Match independentOpening before joining the producer. An
            // ineligible result must never consume a locator's deadline.
            return request.evidence?.explicitContinuation == true && previous.evidence?.waitsForBoundary != true &&
                !Boundary.sensitive(previous.goal) && previous.turn == request.turn
        }
        guard request.evidence == nil, previous.evidence == nil else { return false }
        guard !Boundary.sensitive(previous.goal), !LiveRevision.literal(previous.goal),
              !LocalIntent.isAsideOrRefusal(previous.goal) else { return false }
        if PlanningFocus.fieldExtension(request.goal,after:previous.goal) {
            return previous.turn != nil && previous.turn == request.turn && previous.think == request.think
        }
        return !SpokenContinuation.needsObject(previous.goal) &&
            !LiveOpening.unfinished(previous.goal) && request.retains(previous.goal)
    }

    func endObservationJoin() {
        let start = revisions.since
        if let next = revisions.take() { flush(next,from:start) }
    }

    private func flush(_ request:Request, from start:ContinuousClock.Instant? = nil) {
        guard reply != nil, latest.matches(request) else { return }
        if let start {
            LatencyTrace.record(.revisionBatch,LatencyTrace.ms(since:start),task:batchTask,kind:.visual)
        }
        // Quiet closes the argument batch, but a valid locator can already
        // be in flight. Its original deadline never moves with new audio.
        if let live = order.last(where: {
            jobs[$0.id] != nil && streams[$0.id]?.superseded != true &&
            Self.reusable($0.request,for:request)
        }), live.request.turn == request.turn, request.turn != nil {
            // Give a still-valid independent step a short chance to finish
            // before paying for a second view of the very same screen.
            let limit:ContinuousClock.Instant
            if request.follows(live.request) {
                // One in-flight producer plus one replaceable revision.
                // New deltas cannot move the original join deadline.
                limit = live.started + .milliseconds(ResponsePace.minimum)
            } else {
                let field = PlanningFocus.fieldExtension(request.goal,after:live.request.goal)
                limit = live.started + (field ? Self.prefixLifetime : SpeechRechecks.first)
            }
            if limit > .now {
                for entry in order where entry.id != live.id { retire(entry.id) }
                LatencyTrace.record(.planJoined,task:batchTask,kind:.visual)
                revisions.join(request,until:limit) { [weak self] in self?.flush($0) }
                return
            }
        }
        // Only one older producer can contribute the independent first
        // action. Prefer a claimed action, otherwise the most recent useful
        // producer. Its original start bounds how long it can compete with
        // the final request, including any HTTP sibling it already started.
        let now = ContinuousClock.now
        let candidates = order.reversed().filter { entry in
            let prior = entry.request
            if streams[entry.id]?.claimedAction != true &&
               entry.started.duration(to:now) >= .milliseconds(ResponsePace.minimum) { return false }
            return streams[entry.id]?.superseded != true && Self.reusable(prior,for:request)
        }
        let kept = request.evidence != nil ? nil :
            candidates.first(where:{ streams[$0.id]?.claimedAction == true }) ?? candidates.first
        for entry in order where entry.id != kept?.id { retire(entry.id) }
        if prefixLease?.id != kept?.id {
            prefixLease?.timer.cancel()
            prefixLease = nil
            if let kept {
                let id = kept.id
                let until = min(now + Self.prefixLifetime,
                                max(now + .milliseconds(150),kept.started + .milliseconds(ResponsePace.minimum)))
                let timer = Task { @MainActor [weak self] in
                    do { try await Task.sleep(until:until,clock:.continuous) } catch { return }
                    guard !Task.isCancelled, let self, self.prefixLease?.id == id else { return }
                    self.prefixLease = nil
                    if self.jobs[id] != nil { self.retire(id) }
                }
                prefixLease = (id,timer)
            }
        }
        launch(request)
    }

    private func retire(_ id:UUID) {
        leases.removeValue(forKey:id)?.close()
        streams[id]?.superseded = true
        order.removeAll { $0.id == id }
        jobs.removeValue(forKey:id)?.cancel()
        streams.removeValue(forKey:id)?.cancel()
    }

    private func launch(_ request:Request, original:Work? = nil) {
        let id = UUID()
        let stream = original != nil ? seed : template?.sibling()
        if original == nil {
            do { try reserve() } catch { cancel(); return }
            if scope?.attempts.count == 1 { replacement = id }
        }
        order.append((id,request,.now))
        streams[id] = stream
        stream?.onClaim = { [weak self] in self?.claim(id,request) }
        let lease = PlanningLease()
        leases[id] = lease
        let work = original ?? revised
        let scope = self.scope
        jobs[id] = Task { [weak self] in
            let result: Result<FirstAction.Choice,Error>
            do {
                try Task.checkCancellation()
                result = .success(try await PlanningLease.$current.withValue(lease) {
                    try await PlanCoordinator.$current.withValue(scope) {
                        try await work(request,stream)
                    }
                })
            } catch { result = .failure(error) }
            self?.complete(id,request,result)
        }
    }

    private func claim(_ id: UUID, _ request: Request) {
        guard reply != nil, jobs[id] != nil, request.matches(latest) else { return }
        for other in Array(jobs.keys) where other != id {
            retire(other)
        }
    }

    /// A new clause can leave a complete earlier movement, click or focus
    /// step actionable. An ASR correction or extending a literal cannot.
    private func independentOpening(_ choice:FirstAction.Choice, from prior:Request,
                                    stream:StepStream?) -> FirstAction.Choice? {
        let goal = prior.goal
        if latest.follows(prior) {
            guard stream?.hasIssue != true, !Boundary.sensitive(goal) else { return nil }
            let proposal:Instruction?
            switch choice {
            case .overlay:return nil
            case .tool(let item): proposal = item
            case .visual(let plan): proposal = plan.instructions.first
            }
            guard let first = proposal, case .direct(let step) = first,
                  !step.needsPermission, step.replyPin == nil, step.destinationWindow == nil else { return nil }
            guard let old = prior.evidence, let new = latest.evidence, new.continues(old) else { return nil }
            if case .text = step.action {
                // A losing text proposal is never reusable. The one
                // settled revision can verify its own spoken value while
                // the replacement planner starts from the same picture.
                if revisions.phase == .joining, case .visual = choice, new.preservesFirst,
                   new.step == 0, !latest.think, let entry = SpokenValue(step.action,spoken:latest.goal),
                   !entry.literal, !ConversationHistory.privateContent(entry.value) {
                    prepareReplacementReading?(new)
                }
                return nil
            }
            if case .launch = step.action {
                guard new.preservesFirst else { return nil }
                return .tool(first)
            }
            guard let field = checkTarget?(first,old,new) else { return nil }
            verifiedTarget = field
            return .visual(Proposal([first],after:.observe))
        }
        guard prior.evidence == nil, latest.evidence == nil else { return nil }
        let fieldOnly = PlanningFocus.fieldExtension(latest.goal,after:goal)
        guard !Boundary.sensitive(goal), !LiveRevision.literal(goal),
              fieldOnly || (!SpokenContinuation.needsObject(goal) && !LiveOpening.unfinished(goal) && latest.retains(goal)),
              !LocalIntent.isAsideOrRefusal(goal), stream?.hasIssue != true else { return nil }
        let first: Instruction
        switch choice {
        case .overlay: return nil
        case .tool(let action): first = action
        case .visual(let plan):
            guard let item = plan.instructions.first else { return nil }
            if plan.sequence {
                guard (try? plan.checkSequence(prefix:stream?.usedPrefix == true)) != nil,
                      case .direct(let step) = item, !step.needsPermission, step.replyPin == nil,
                      step.destinationWindow == nil else { return nil }
            } else if plan.instructions.count != 1 { return nil }
            first = item
        }
        guard case .direct(let step) = first, !step.needsPermission, step.replyPin == nil,
              step.destinationWindow == nil, !Boundary.sensitive(step.target ?? "") else { return nil }
        if fieldOnly {
            // Never infer field identity from coordinates alone. A submit
            // button, an unlabelled click and all text/keys remain ineligible.
            guard case .visual = choice, StepContinuity.reusableFocus(first) else { return nil }
            LatencyTrace.record(.focusReused,task:batchTask,kind:.click)
            return .visual(Proposal([first],after:.observe))
        }
        if let motion = SpeechSyntax.ViewportStep(goal), motion.canFinish {
            guard case .scroll(let lines,_) = step.action, motion.matches(lines) else { return nil }
        } else if let expected = LiveCommand.parsedScrollLines(goal) {
            guard case .scroll(let lines,_) = step.action, expected == lines else { return nil }
        }
        switch step.action {
        case .launch, .scroll, .hover, .click: break
        case .key(let key) where ["command+l","command+f","command+t","command+n"].contains(key.description): break
        default: return nil
        }
        // Clip at the producer boundary. A late second row, old parent,
        // title or completion cannot cross into the updated request.
        if case .visual = choice { return .visual(Proposal([first],after:.observe)) }
        return choice
    }

    private func complete(_ id:UUID, _ request:Request, _ result:Result<FirstAction.Choice,Error>) {
        guard jobs.removeValue(forKey:id) != nil, let reply else { return }
        order.removeAll { $0.id == id }
        leases.removeValue(forKey:id)?.close()
        let stream = streams.removeValue(forKey:id)
        if prefixLease?.id == id {
            prefixLease?.timer.cancel()
            prefixLease = nil
        }
        if !request.matches(latest) {
            guard case .success(let value) = result, stream?.superseded != true,
                  Self.reusable(request,for:latest),
                  let first = independentOpening(value,from:request,stream:stream) else {
                stream?.cancel()
                // A failed retained locator cannot hold a settled request.
                // During active speech keep its existing burst deadline.
                if revisions.phase == .joining { endObservationJoin() }
                return
            }
            self.reply = nil
            stream?.cancel()
            cancel()
            reply.resume(returning:Winner(request:request,choice:first,stream:nil,prefixOnly:true))
            return
        }
        self.reply = nil
        cancel()
        switch result {
        case .failure(let error):
            stream?.cancel()
            reply.resume(throwing:error)
        case .success(let value):
            reply.resume(returning:Winner(request:request,choice:value,stream:stream,prefixOnly:false))
        }
    }

    func cancel() {
        started = true
        prefixLease?.timer.cancel()
        prefixLease = nil
        revisions.cancel()
        for lease in leases.values { lease.close() }
        leases.removeAll()
        for job in jobs.values { job.cancel() }
        for stream in streams.values { stream.cancel() }
        jobs.removeAll()
        streams.removeAll()
        order.removeAll()
        reply?.resume(throwing:CancellationError())
        reply = nil
    }
}

/// Bounded to the pre-dispatch planner call. Never retry a driver error,
/// account failure, refusal, quota failure or a cancelled request.
struct PlanRecovery {
    private var interrupted: ContinuousClock.Instant?
    private var attempts = 0
    private var corrected = false

    var isRecovering: Bool { interrupted != nil }

    /// No competing speculative call while repairing the same observation.
    /// A newly accepted goal or valid response gets a fresh recovery window.
    mutating func schedule(_ error: Error, at now: ContinuousClock.Instant = .now) -> Duration? {
        let elapsed = interrupted?.duration(to: now) ?? .zero
        guard !(corrected && error is ProposalError),
              let pause = Self.delay(error, retries: attempts, elapsed: elapsed) else { return nil }
        if interrupted == nil { interrupted = now }
        if error is ProposalError { corrected = true }
        attempts += 1
        return pause
    }

    static func canRetry(_ error: Error) -> Bool {
        if let status = error as? StatusFailure { return status.isTransient }
        return error is ProposalError || error is TemporaryTransportFailure || TemporaryTransportFailure(error) != nil
    }
    static func delay(_ error: Error, retries: Int, elapsed: Duration = .zero) -> Duration? {
        guard canRetry(error), (0..<5).contains(retries), elapsed >= .zero else { return nil }
        // A correction carries new validation feedback. A dropped request
        // can be replayed once immediately. Pace subsequent network probes
        // from the beginning of the outage, crediting time spent in flight.
        let pause: Duration
        if error is ProposalError || retries == 0 {
            pause = .zero
        } else {
            let transport = (error as? TemporaryTransportFailure)?.code ?? (error as? URLError)?.code
            let unavailable = (error as? StatusFailure)?.code == 503 || transport == .cannotConnectToHost
            let spacing = unavailable ? 850 : 450
            let due = Duration.milliseconds(spacing * retries * retries)
            pause = max(.milliseconds(180), due - elapsed)
        }
        return elapsed + pause < .seconds(20) ? pause : nil
    }
}
