import Foundation

/// One owner per private model session. A proposal covers one logical
/// desktop step. Its allowance is shared by quick tools, vision, a hedge
/// and protocol recovery, including any part that was already prepared.
@MainActor final class PlanCoordinator {
    struct Policy: Sendable {
        var merge: Duration = .milliseconds(80)
        var maximum: Duration = .milliseconds(250)
        var firstStep: Duration = .seconds(6)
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
            attempts.append(attempt)
            return attempt
        }

        func issued() {
            delivered = true
            timeout?.cancel()
            timeout = nil
        }
        func close() {
            guard !closed else { return }
            closed = true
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

    func begin(task:UUID,worker:UUID,step:Int,turn:Int?,goal:String,retrying:Bool,deep:Bool) -> Scope {
        if let foreground, retrying, foreground.task == task, foreground.worker == worker,
           foreground.step == step, foreground.turn == turn { return foreground }
        foreground?.close()
        let scope = Scope(task:task,worker:worker,step:step,turn:turn,
                          deadline:deep ? nil : ContinuousClock.now + policy.firstStep)
        if let prepared, step == 1, prepared.turn == turn, prepared.words.utf8.elementsEqual(goal.utf8) {
            for _ in prepared.scope.attempts { _ = try? scope.reserve(.prepared) }
        }
        prepared = nil
        foreground = scope
        return scope
    }

    func retireWorker() {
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
