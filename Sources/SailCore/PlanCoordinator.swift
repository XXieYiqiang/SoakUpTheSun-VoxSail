import Foundation

/// One owner per private model session. A proposal covers one logical
/// desktop step. Its allowance is shared by quick tools, vision, a hedge
/// and protocol recovery, including any part that was already prepared.
@MainActor final class PlanCoordinator {
    struct Policy: Sendable {
        var merge: Duration = .milliseconds(80)
        var maximum: Duration = .milliseconds(250)
        var firstStep: Duration = .seconds(6)

        // A late proposal can already be behind the newest verdict. In
        // the opposite order let the verdict settle inside the normal
        // coalescing interval. A long-held worker gets only a trailing look.
        // After the source quiet interval, a second independent decision
        // preserving the first step needs no further networking delay.
        func canReplace(waiting:ContinuousClock.Instant, verdict:ContinuousClock.Instant,
                        now:ContinuousClock.Instant, reconfirmed:Bool = false) -> Bool {
            guard waiting <= now, verdict <= now else { return false }
            if verdict <= waiting || reconfirmed { return true }
            let hold = waiting.duration(to:now) <= SpeechRechecks().followUp ? merge : LiveOperator.handoffWait
            return verdict.duration(to:now) >= hold
        }
    }
    enum Lane:String, Sendable { case text, visual, backup, repair, evaluation, prepared, validation }
    struct Attempt: Sendable {
        let id:UUID
        let proposal:UUID
        let lane:Lane
        let began:ContinuousClock.Instant
    }
    @MainActor final class Scope {
        let id = UUID()
        let task:UUID
        let worker:UUID
        let step:Int
        let turn:Int?
        let deadline:ContinuousClock.Instant?
        private(set) var attempts = [Attempt]()
        private(set) var validation:Attempt?
        private(set) var closed = false
        private(set) var delivered = false
        private var timeout:Task<Void,Never>?
        private var expiry = [UUID:() -> Void]()
        private var reading:(body:Data, scope:Scope, job:Task<String?,Never>)?
        private var answer:String?
        private var readingAttempt:Int?
        private var wantsScreen:SpeechRequest?
        private(set) var visualOpening = false

        // A tool model can explicitly defer to vision. Carry that fact
        // across one replacement of the same unissued opening, never its
        // arguments, its image or permission to act.
        func requestedScreen(_ request:SpeechRequest) {
            guard step == 1, turn == request.turn, request.step == 0, request.anchoredFirst,
                  request.route == .tools, request.task == nil || request.task == task,
                  request.correctionStart == nil, !request.revisedOpening, canValidate,
                  attempts.count == 1, attempts.first?.lane == .text else { return }
            wantsScreen = request
        }

        func inheritRoute(from old:Scope, for next:SpeechRequest) {
            guard let first = old.wantsScreen, old.canValidate, old.task == task,
                  old.worker == worker, old.turn == turn, turn == next.turn,
                  step == 1, next.step == 0, next.task == task, next.route == .tools,
                  next.anchoredFirst, next.preservesFirst, next.continues(first),
                  !next.revisedOpening, next.correctionStart == nil, !next.scansList else { return }
            visualOpening = true
        }

        // At most one blind read can overlap a visual attempt. A completed
        // first proposal may predict demand for this read when replaced.
        // Neither its argument nor its screen is input to the read.
        func prepareReading(_ body:Data, replacing:Bool = false,
                            work:@escaping @MainActor @Sendable () async throws -> String) -> Bool {
            guard canValidate, readingAttempt == nil, let deadline else { return false }
            if replacing {
                guard attempts.count == 1, attempts.first?.lane == .visual, expiry.isEmpty else { return false }
            } else if !attempts.isEmpty { return false }
            readingAttempt = attempts.count
            let child = Scope(task:task,worker:worker,step:step,turn:turn,deadline:deadline)
            let job = Task { [weak self] in
                let result = try? await PlanCoordinator.$current.withValue(child) {
                    try await work()
                }
                if self?.reading?.scope === child { self?.answer = result }
                return result
            }
            reading = (body,child,job)
            return true
        }

        func discardReading() {
            let previous = reading
            reading = nil
            answer = nil
            previous?.job.cancel()
            previous?.scope.close()
        }

        func useReading(_ body:Data) throws -> Task<String?,Never>? {
            guard let reading else { return nil }
            guard reading.body == body else { discardReading(); return nil }
            try reserve(.validation)
            return reading.job
        }

        func hasReading(for input:SpokenValue) -> Bool {
            guard let reading else { return false }
            return (try? input.request()) == reading.body
        }
        var preparingValue:Bool { reading != nil }
        // Use only as a capture hint. The regular admission and final
        // value check still consume this exact read before any write.
        func derived(_ input:SpokenValue,in frame:Snapshot) -> Bool {
            guard canValidate, let answer, hasReading(for:input) else { return false }
            return (try? input.check(answer,in:frame)) == .derive
        }
        var available:Bool {
            canValidate && attempts.count < 2
        }
        var canValidate:Bool {
            !closed && !delivered && validation == nil && deadline.map { .now < $0 } != false
        }
        var awaitingTool:Bool {
            guard available, attempts.count == 1, let attempt = attempts.first,
                  attempt.lane == .text else { return false }
            return expiry[attempt.id] != nil
        }
        init(task:UUID,worker:UUID,step:Int,turn:Int?,deadline:ContinuousClock.Instant?) {
            self.task = task
            self.worker = worker
            self.step = step
            self.turn = turn
            self.deadline = deadline
        }

        @discardableResult func reserve(_ lane:Lane) throws -> Attempt {
            try Task.checkCancellation()
            guard !closed, !delivered, validation == nil else { throw CancellationError() }
            if let deadline, deadline <= .now { throw URLError(.timedOut) }
            let attempt = Attempt(id:UUID(),proposal:id,lane:lane,began:.now)
            // A blind value check cannot generate an action. It has one
            // slot after proposal selection, even when both planning
            // attempts were needed. No hedge or retry can follow it.
            if lane == .validation {
                validation = attempt
                return attempt
            }
            guard attempts.count < 2 else {
                throw SailError("本步的规划请求已用完，已保留执行进度。")
            }
            if lane != .visual || readingAttempt != attempts.count { discardReading() }
            attempts.append(attempt)
            return attempt
        }

        func issued() {
            delivered = true
            discardReading()
            timeout?.cancel()
            timeout = nil
        }
        func close() {
            guard !closed else { return }
            closed = true
            discardReading()
            timeout?.cancel()
            timeout = nil
            let listeners = expiry.values
            expiry.removeAll()
            for end in listeners { end() }
        }

        /// Never wait for the losing transport to tear down. Cancellation
        /// closes its mailbox before a late parser can install a reply.
        func perform<T:Sendable>(_ lane:Lane,
            _ work:@escaping @MainActor @Sendable (Attempt) async throws -> T) async throws -> T {
            let attempt = try reserve(lane)
            let (stream,sender) = AsyncThrowingStream<T,Error>.makeStream(bufferingPolicy:.bufferingNewest(1))
            expiry[attempt.id] = { sender.finish(throwing:CancellationError()) }
            if timeout == nil, let deadline {
                timeout = Task { [weak self] in
                    do { try await Task.sleep(until:deadline,clock:.continuous) } catch { return }
                    guard let self, !self.delivered else { return }
                    self.closed = true
                    self.discardReading()
                    let listeners = self.expiry.values
                    self.expiry.removeAll()
                    for end in listeners { end() }
                }
            }
            let producer = Task {
                do {
                    try Task.checkCancellation()
                    let result = try await work(attempt)
                    try Task.checkCancellation()
                    sender.yield(result)
                    sender.finish()
                } catch { sender.finish(throwing:error) }
            }
            defer {
                producer.cancel()
                sender.finish()
                expiry[attempt.id] = nil
                if expiry.isEmpty { timeout?.cancel(); timeout = nil }
            }
            var reader = stream.makeAsyncIterator()
            do {
                let result = try await reader.next()
                try Task.checkCancellation()
                guard !closed, let result else { throw CancellationError() }
                return result
            } catch {
                try Task.checkCancellation()
                if let deadline, !delivered, .now >= deadline { throw URLError(.timedOut) }
                throw error
            }
        }
    }

    @TaskLocal static var current: Scope?
    let policy:Policy
    let forecast = SpeechForecast()
    let reviews:OpenTaskQueue
    var flights:SpeechFlights?
    // A waiter can ask for a replacement plan for one covered revision.
    // Never let the wake-up itself authorize desktop input.
    var boundaryRevision:SpeechRequest?
    // A hint expires at the next proposal. Do not retain the previous
    // candidate or a screenshot to validate a new value.
    var valuePreparation: (request:SpeechRequest, source:ReceiptTarget, page:Int?, step:Int)?
    // An input queued behind a focus click has a different step number
    // from the visual proposal. Do not let issuing the click retire this
    // independent, read-only check of the approved speech.
    var queuedReading:(request:SpeechRequest,scope:Scope,step:Int)?
    func cancelQueuedReading() {
        queuedReading?.scope.close()
        queuedReading = nil
    }
    private(set) var foreground:Scope?
    private var prepared: (turn:Int, words:String, scope:Scope)?
    init(policy:Policy = .init()) {
        self.policy = policy
        reviews = OpenTaskQueue(quiet:policy.merge,maximum:policy.maximum)
    }

    func preview(turn:Int?, words:String) -> Scope? {
        guard let turn, !words.isEmpty, flights == nil, !reviews.reviewing else { return nil }
        if let prepared, prepared.turn == turn, prepared.words.utf8.elementsEqual(words.utf8) {
            return prepared.scope
        }
        let scope = Scope(task:UUID(),worker:UUID(),step:1,turn:turn,deadline:nil)
        prepared = (turn,words,scope)
        return scope
    }

    func begin(task:UUID,worker:UUID,step:Int,turn:Int?,goal:String,retrying:Bool,deep:Bool,
               evidence:SpeechRequest? = nil) -> Scope {
        cancelQueuedReading()
        if let foreground, retrying, foreground.task == task, foreground.worker == worker,
           foreground.step == step, foreground.turn == turn { return foreground }
        let scope = Scope(task:task,worker:worker,step:step,turn:turn,
                          deadline:deep ? nil : ContinuousClock.now + policy.firstStep)
        if !retrying, !deep, let foreground, let evidence {
            scope.inheritRoute(from:foreground,for:evidence)
        }
        foreground?.close()
        if let prepared, step == 1, prepared.turn == turn, prepared.words.utf8.elementsEqual(goal.utf8) {
            for _ in prepared.scope.attempts { _ = try? scope.reserve(.prepared) }
        }
        prepared = nil
        foreground = scope
        return scope
    }

    func retireWorker() {
        cancelQueuedReading()
        boundaryRevision = nil
        valuePreparation = nil
        foreground?.close()
        foreground = nil
        flights?.cancel()
        flights = nil
        reviews.reset()
    }
    func reset() {
        retireWorker()
        prepared?.scope.close()
        prepared = nil
        forecast.reset()
    }
}
