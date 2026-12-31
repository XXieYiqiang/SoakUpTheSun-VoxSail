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
    weak var primary: PlannerTiming?
    var primaryFullFrame: Bool?
    var secondary: PlannerTiming?
    private(set) var thresholdMS = 0
    private(set) var secondaryWon = false
    private(set) var firstOutput: Duration?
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
        defer { stage = .closed }
        return try await withThrowingTaskGroup(of: Notice<T>.self) { group in
            // Arm the clock from inside the primary job. Main actor queue
            // time and packet preparation are not signs of lost connectivity.
            let (origin, pulse) = AsyncStream<Moment>.makeStream(bufferingPolicy:.bufferingNewest(1))
            let attempt: @MainActor @Sendable (Bool) async -> Notice<T> = { [self] primary in
                if primary {
                    let start = now()
                    began = start
                    stage = .listening(start)
                    pulse.yield(start)
                    pulse.finish()
                }
                // Events resume the consumer on a later actor turn. An alarm
                // already queued cannot buy a twin after the primary exits.
                defer { if primary, case .listening = stage { stage = .answered } }
                do {
                    try Task.checkCancellation()
                    let value = try await run()
                    try Task.checkCancellation()
                    return .result(.success(value),alternate:!primary)
                } catch { return .result(.failure(error),alternate:!primary) }
            }
            let sleep = wait
            group.addTask { await attempt(true) }
            group.addTask {
                for await start in origin {
                    let due = start.advanced(by:probe)
                    try await sleep(due)
                    return .alarm(due)
                }
                throw CancellationError()
            }
            defer { group.cancelAll() }
            var live = 1
            var retryUntil: Moment?
            var failure: Error?
            while let event = try await group.next() {
                try Task.checkCancellation()
                switch event {
                case .alarm(let due):
                    guard case .listening(let mostRecent) = stage else { continue }
                    let silent = checkSilence && primary?.silentAfterWrite(at:now(),for:.milliseconds(1750)) == true
                    let updated = mostRecent.advanced(by:silent ? probe : delay)
                    if updated > due && updated > now() {
                        group.addTask {
                            try await sleep(updated)
                            return .alarm(updated)
                        }
                        continue
                    }
                    // A speech decision or the tail of a cancelled producer
                    // can briefly hold the slot. Recheck availability for at
                    // most one prefix lifetime. Only reserve once, below.
                    if temporarilyBusy() {
                        let start = now()
                        let limit = retryUntil ?? start.advanced(by:SpeechFlights.prefixLifetime)
                        retryUntil = limit
                        if start < limit {
                            let again = min(limit,start.advanced(by:.milliseconds(200)))
                            group.addTask {
                                try await sleep(again)
                                return .alarm(again)
                            }
                            continue
                        }
                    }
                    // Check and reserve on the same actor turn as admission.
                    // A denied backup never invalidates a valid first attempt.
                    do { try reserve() } catch { continue }
                    stage = .paired
                    live += 1
                    group.addTask { await attempt(false) }
                case .result(.success(let value),let alternate):
                    secondaryWon = alternate
                    return value
                case .result(.failure(let error),_):
                    live -= 1
                    if failure == nil || failure is CancellationError { failure = error }
                    if live == 0 { throw failure ?? error }
                }
            }
            throw failure ?? CancellationError()
        }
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
    private static let width = 3

    init(preferLatest:Bool = false) { self.preferLatest = preferLatest }

    func run(_ operation: @escaping Operation) async throws -> ModelReply {
        try Task.checkCancellation()
        let id = UUID()
        let value = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (client:CheckedContinuation<ModelReply,Error>) in
                guard !Task.isCancelled else { client.resume(throwing:CancellationError()); return }
                if preferLatest, running.count == Self.width, let oldest = running.first?.id {
                    cancel(oldest)
                }
                ready.append(Ticket(id:id,operation:operation,client:client))
                drain()
            }
        } onCancel: { Task { @MainActor in self.cancel(id) } }
        try Task.checkCancellation()
        return value
    }

    private func drain() {
        while running.count < Self.width, !ready.isEmpty {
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

        func matches(_ other: Request) -> Bool {
            turn == other.turn && think == other.think && goal.utf8.elementsEqual(other.goal.utf8)
        }

        // Only changes scheduling. A spelling never inherits permission,
        // a target or a response from the shorter observation.
        func extendsObservation(_ previous:Request) -> Bool {
            guard let turn, previous.turn == turn, previous.think == think,
                  previous.goal.count <= 180, goal.utf8.starts(with:previous.goal.utf8),
                  !LiveRevision.literal(goal), !goal.contains(where:\.isNewline),
                  previous.goal.hasAny(["查看","看看","看一下","找一下","查找","对比","比较","找出","标出","圈出","检查","定位"]),
                  !goal.hasAny(["关闭","打开","点击","按下","选择","删除","修改","切换","输入","搜索","保存","发送","提交","移动","滚动","拖动"])
            else { return false }
            let growth = String(goal.dropFirst(previous.goal.count)).trimmed
            if ExecutionFeatures.prepareFields, let view = ViewRequirement(goal), view.mark || view.comparison,
               growth.count <= 20, growth.allSatisfy({ $0.isLetter || $0.isNumber }),
               !growth.hasAny(SpeechLexicon.brakes + SpeechLexicon.links + SpeechLexicon.commands),
               !ConversationCue.cutsLiveInput(goal), !ConversationCue.hasReplacement(goal) { return true }
            return (1...2).contains(growth.count) && growth.allSatisfy(\.isLetter) &&
                !SpeechLexicon.command.begins(growth) && !SpeechLexicon.link.begins(growth)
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
    private let template:StepStream?
    private var reply: CheckedContinuation<Winner, Error>?
    private var deferred: Request?
    private var deferredSince: ContinuousClock.Instant?
    private var flushJob: Task<Void,Never>?
    private var joiningObservation = false
    private var joiningArgument = false
    private let batchTask: UUID?
    private var prefixLease: (id:UUID, timer:Task<Void,Never>)?
    private let seed: StepStream?
    private let reserve: @MainActor () throws -> Void
    private let revised: Work
    private var started = false
    private(set) var latest: Request

    init(_ initial:Request, stream:StepStream?, task:UUID? = nil, reserve:@escaping @MainActor () throws -> Void,
         revised:@escaping Work) {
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

    func append(_ goal:String, think:Bool, turn:Int? = nil, speaking:Bool = false) -> Bool {
        guard reply != nil else { return false }
        let request = Request(goal: goal, think: think, turn: turn)
        if let previous = latest.turn, let turn, turn < previous { return false }
        if latest.matches(request) { return true }
        let sameTurn = turn != nil && turn == latest.turn
        let extending = sameTurn && PlanningFocus.growing(goal,after:latest.goal)
        guard extending || LiveRevision.continues(goal,after:latest.goal),
              !Boundary.sensitive(goal), !LocalIntent.isAsideOrRefusal(goal) else { return false }
        let earlier = latest
        // Keep one producer for a still valid opening. Its coordinates
        // cannot be previewed and completion clips the rest of the plan.
        let eligible = order.reversed().filter { entry in
            jobs[entry.id] != nil && streams[entry.id]?.superseded != true &&
                Self.reusable(entry.request, for:request)
        }
        let retained = eligible.first(where: { streams[$0.id]?.claimedAction == true }) ?? eligible.first
        for (id,stream) in streams {
            stream.prefixCandidate = id == retained?.id
            if !stream.prefixCandidate { stream.superseded = true }
        }
        latest = request
        deferred = latest
        flushJob?.cancel()
        flushJob = nil
        // The first admitted plan never waits. A separate, actionable
        // clause can race it. Deltas completing one name, number or other
        // argument replace a single pending request *before* reservation.
        // A continuous speaker can still make progress without trailing silence.
        let wasJoining = joiningObservation
        joiningObservation = false
        let tail = RequestContinuity.latest(goal)
        let growth = String(goal.dropFirst(earlier.goal.count)).trimmed
        // A partial argument owns one replaceable slot, not a network request
        // per syllable. An independent clause or correction never waits here.
        let subjectGrowing = sameTurn && SpokenSubject.changing(goal,after:earlier.goal)
        let query = subjectGrowing || (extending && PlanningFocus.Search(tail) != nil)
        joiningArgument = (extending || subjectGrowing) && (query || (speaking && !wasJoining && !request.extendsObservation(earlier)
            && growth.count <= 5 && growth.allSatisfy { $0.isLetter || $0.isNumber }
            && !SpeechLexicon.command.begins(growth) && !SpeechLexicon.link.begins(growth)))
        if let kept = retained, speaking, sameTurn,
           kept.started.duration(to:.now) < Self.prefixLifetime {
            // Only the latest tail is pending. Speech cannot move this
            // deadline. A first action, a failure or quiet ends it early.
            joiningObservation = true
            let start = deferredSince ?? .now
            deferredSince = start
            scheduleFlush(at:min(kept.started.advanced(by:Self.prefixLifetime),
                                 start.advanced(by:.milliseconds(streams[kept.id]?.claimedAction == true ? 150 : 310))))
            return true
        }
        if joiningArgument && (subjectGrowing || !LiveRevision.hasFollowup(tail)) {
            let now = ContinuousClock.now
            let first = deferredSince ?? now
            deferredSince = first
            // One coalescing slot per burst, independently of the first
            // goal. The quiet callback flushes a completed object immediately.
            let useful = !jobs.isEmpty && order.contains { request.retains($0.request.goal)
                || PlanningFocus.fieldExtension(goal,after:$0.request.goal) }
            let budget = query ? (useful ? 840 : 610) : 480
            let settle = speaking && query ? (useful ? 310 : 235) : 145
            let limit = first.advanced(by:.milliseconds(budget))
            let due = min(limit,now.advanced(by:.milliseconds(settle)))
            scheduleFlush(at:due)
        } else if let inFlight = order.last(where: { entry in
                    request.retains(entry.request.goal) && !LiveOpening.unfinished(entry.request.goal)
                        && !SpokenContinuation.needsObject(entry.request.goal)
                        && !LiveRevision.literal(entry.request.goal) && !Boundary.sensitive(entry.request.goal)
                }), jobs[inFlight.id] != nil, streams[inFlight.id]?.claimedAction == true {
            // A usable first action was already claimed. Let the existing
            // producer finish the handoff before reserving a second request.
            // A malformed prefix falls through immediately in complete().
            joiningObservation = true
            let start = deferredSince ?? .now
            deferredSince = start
            scheduleFlush(at:start.advanced(by:.milliseconds(150)))
        } else if case .added = LiveRevision.compare(goal,after:earlier.goal) {
            flush()
        } else if wasJoining || (turn != nil && earlier.turn != turn) {
            // A second accepted extension closes the pair. A separate
            // turn must never inherit the preceding speaker's delay.
            flush()
        } else {
            let now = ContinuousClock.now
            let first = deferredSince ?? now
            deferredSince = first
            joiningObservation = speaking && !jobs.isEmpty && request.extendsObservation(earlier)
            let maximum = first.advanced(by:.milliseconds(480))
            let due = joiningObservation ? maximum : min(maximum,now.advanced(by:.milliseconds(150)))
            scheduleFlush(at:due)
        }
        return true
    }

    private static func reusable(_ previous:Request, for request:Request) -> Bool {
        guard !Boundary.sensitive(previous.goal), !LiveRevision.literal(previous.goal),
              !LocalIntent.isAsideOrRefusal(previous.goal) else { return false }
        if PlanningFocus.fieldExtension(request.goal,after:previous.goal) {
            return previous.turn != nil && previous.turn == request.turn && previous.think == request.think
        }
        return !SpokenContinuation.needsObject(previous.goal) &&
            !LiveOpening.unfinished(previous.goal) && request.retains(previous.goal)
    }

    private func scheduleFlush(at due:ContinuousClock.Instant) {
        flushJob = Task { [weak self] in
            do { try await Task.sleep(until:due,clock:.continuous) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.flushJob = nil
            self.flush()
        }
    }

    // End the short word-pair window as soon as its reason disappears.
    // A cancelled timer may still resume, so its cancellation check above
    // is also needed when the same speaker starts a new pair immediately.
    func endObservationJoin() {
        guard joiningObservation || joiningArgument else { return }
        joiningObservation = false
        flushJob?.cancel()
        flushJob = nil
        flush()
    }

    private func flush() {
        guard reply != nil, let request = deferred, flushJob == nil else { return }
        joiningObservation = false
        if joiningArgument, let start = deferredSince {
            LatencyTrace.record(.revisionBatch,LatencyTrace.ms(since:start),task:batchTask,kind:.visual)
        }
        joiningArgument = false
        // Quiet closes the argument batch, but a valid locator can already
        // be in flight. Its original deadline never moves with new audio.
        if let live = order.last(where: {
            jobs[$0.id] != nil && streams[$0.id]?.superseded != true &&
            PlanningFocus.fieldExtension(request.goal,after:$0.request.goal) &&
            Self.reusable($0.request,for:request)
        }), live.request.turn == request.turn, request.turn != nil {
            let limit = live.started + Self.prefixLifetime
            if limit > .now {
                for entry in order where entry.id != live.id { retire(entry.id) }
                joiningObservation = true
                LatencyTrace.record(.planJoined,task:batchTask,kind:.visual)
                scheduleFlush(at:limit)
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
        let kept = candidates.first(where:{ streams[$0.id]?.claimedAction == true }) ?? candidates.first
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
        deferred = nil
        deferredSince = nil
        launch(request)
    }

    private func retire(_ id:UUID) {
        order.removeAll { $0.id == id }
        jobs.removeValue(forKey:id)?.cancel()
        streams.removeValue(forKey:id)?.cancel()
    }

    private func launch(_ request:Request, original:Work? = nil) {
        let id = UUID()
        let stream = original != nil ? seed : template?.sibling()
        if original == nil {
            do { try reserve() } catch { cancel(); return }
        }
        order.append((id,request,.now))
        streams[id] = stream
        stream?.onClaim = { [weak self] in self?.claim(id,request) }
        let work = original ?? revised
        jobs[id] = Task { [weak self] in
            let result: Result<FirstAction.Choice,Error>
            do {
                try Task.checkCancellation()
                result = .success(try await work(request,stream))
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
    private func independentOpening(_ choice:FirstAction.Choice, from goal:String,
                                    stream:StepStream?) -> FirstAction.Choice? {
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
        let stream = streams.removeValue(forKey:id)
        if prefixLease?.id == id {
            prefixLease?.timer.cancel()
            prefixLease = nil
        }
        if !request.matches(latest) {
            guard case .success(let value) = result, stream?.superseded != true,
                  Self.reusable(request,for:latest),
                  let first = independentOpening(value,from:request.goal,stream:stream) else {
                stream?.cancel()
                if joiningObservation && !order.contains(where: { Self.reusable($0.request,for:latest) }) {
                    endObservationJoin()
                } else { flush() }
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
        joiningArgument = false
        joiningObservation = false
        flushJob?.cancel()
        flushJob = nil
        deferredSince = nil
        deferred = nil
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
