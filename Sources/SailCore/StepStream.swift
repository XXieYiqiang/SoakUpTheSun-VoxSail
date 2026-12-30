import Foundation

/// One foreground planning turn. It can contain a delayed second attempt,
/// but at most one source can ever supply instructions. All transitions and
/// the sole consumer live on the main actor, including cancellation.
@MainActor final class StepStream {
    private let boundary: Boundary
    private let remaining: Int
    private let isPrivate: Bool
    private let positionOnly: Bool
    let display: UInt32?
    private let idle: Duration
    private var producer: Task<Void, Never>?
    private var wake: CheckedContinuation<Void, Never>?
    private var timer: Task<Void, Never>?
    private var active = true
    private var winner: UUID?
    private var contenders = [UUID: Task<ModelReply, Error>]()
    private var muted = Set<UUID>()
    private var sealed = false
    private var sketching = false
    // One passive cue per row. Retransmission never restarts a flight or
    // extends the deadline for the next action.
    private var aimed = Set<Int>()
    private var pulse: ContinuousClock.Instant?
    private var lastRow: ContinuousClock.Instant?
    private var intervals = [Duration]()
    private var waitingSince: ContinuousClock.Instant?
    private var group: Bool?
    private var expandable = Set<UUID>()
    private(set) var stoppedWaiting = false
    private(set) var delivered = [SailAction]()
    private(set) var dispatchBegan = false
    // A consumer may already own a streamed prefix while the producer is
    // unwinding. Publish the cause synchronously, before the last input check.
    func invalidateBeforeDispatch(_ change:UpdatedWindow) {
        guard active, usedPrefix, !finished, !dispatchBegan, delivered.isEmpty else { return }
        fail(change)
    }
    func beginDispatch() { dispatchBegan = true }
    func record(_ action: SailAction) { delivered.append(action) }
    var invalidation:UpdatedWindow? {
        guard !dispatchBegan, delivered.isEmpty, case .failure(let error) = answer else { return nil }
        return error as? UpdatedWindow
    }
    func stableTarget(from old:Snapshot, in current:Snapshot) -> Bool {
        guard group == false, items.count == 1, !superseded, !hasIssue else { return false }
        return current.matchesForecast(from:old,completed:Proposal(items,after:.observe))
    }
    private var answer: Result<Proposal,Error>?
    private(set) var items: [Instruction] = []
    private(set) var usedPrefix = false
    private(set) var enqueued = 0
    var show: (@MainActor (StepStream,Int,Spot) -> Void)?
    var onClaim: (@MainActor () -> Void)?
    var stopQuick: (@MainActor () -> Void)?
    private(set) var claimedAction = false
    // A newer spoken revision can still use an earlier independent opening,
    // but the older stream may no longer draw over the new target.
    var superseded = false
    // Preserve the ability to produce one independently validated opening.
    // A retained producer can never preview its old coordinates or hedge.
    var prefixCandidate = false
    var replyID: UUID? { isPrivate ? winner : nil }
    var finished: Bool { answer != nil }
    var hasIssue: Bool { if case .failure = answer { return true }; return false }
    var knownCount: Int {
        if case .success(let final) = answer { return final.instructions.count }
        return items.count
    }

    init(boundary: Boundary, remaining: Int, isPrivate: Bool, display: UInt32? = nil, positionOnly: Bool = false, idle: Duration = .milliseconds(500)) {
        self.display = display
        self.positionOnly = positionOnly
        self.boundary = boundary
        self.remaining = remaining
        self.isPrivate = isPrivate
        self.idle = max(.zero, idle)
    }

    func sibling() -> StepStream {
        let lane = StepStream(boundary:boundary,remaining:remaining,isPrivate:isPrivate,
                   display:display,positionOnly:positionOnly,idle:idle)
        lane.show = show
        return lane
    }

    /// Wait only until one complete eligible action or the complete proposal.
    /// The producer continues while Navigator verifies and issues input.
    func start(_ produce: @escaping @MainActor () async throws -> Proposal) async throws -> Proposal {
        try Task.checkCancellation()
        producer = Task { @MainActor [weak self] in
            do {
                try Task.checkCancellation()
                let final = try await produce()
                try Task.checkCancellation()
                self?.complete(final)
            } catch {
                self?.finish(.failure(error))
            }
        }
        return try await withTaskCancellationHandler {
            while active && answer == nil && items.isEmpty { await suspend() }
            try Task.checkCancellation()
            guard active else { throw CancellationError() }
            if let answer { return try answer.get() }
            usedPrefix = true
            let first = drain()
            var proposal = Proposal(first, after:.observe, sequence:group == true)
            proposal.privateReply = replyID
            return proposal
        } onCancel: { Task { @MainActor [weak self] in self?.cancel() } }
    }

    // Learn only from consecutive, fully decoded rows of this winner.
    // Buffered rows delivered in a single burst give no network estimate.
    private func rowArrived(at now: ContinuousClock.Instant) {
        if let lastRow {
            let gap = lastRow.duration(to: now)
            if gap >= .milliseconds(10) {
                if intervals.count == 4 { intervals.removeFirst() }
                intervals.append(gap)
            }
        }
        lastRow = max(now, lastRow ?? now)
        pulse = nil
    }

    private var rowAllowance: Duration {
        // A single operation cannot grow another row. A partially decoded
        // row or dangling delay, in contrast, deserves the full allowance.
        if group == false || items.count == 12 { return idle / 2 }
        guard pulse == nil, available == items.count, intervals.count >= 2,
              let high = intervals.max(), let low = intervals.min() else { return idle }
        return min(idle, max(idle / 3, high * 2 + (high - low)))
    }

    // Only a private winner can contribute a conversation parent after
    // the input deadline. Never delay an ordinary reply for this purpose.
    var parentAllowance: Duration {
        guard replyID != nil else { return .zero }
        guard intervals.count >= 2, let high = intervals.max() else { return .milliseconds(200) }
        return min(.milliseconds(200), max(.milliseconds(80), high * 2))
    }

    func tailDeadline(since settled: ContinuousClock.Instant) -> ContinuousClock.Instant {
        let renewed = max(settled, pulse ?? settled).advanced(by: rowAllowance)
        // A stream of incomplete fragments must not keep a task alive
        // indefinitely. Only a complete executable row starts a new wait.
        return min(renewed, settled.advanced(by: idle * 6))
    }

    // A busy main actor can process the network callback before the timer.
    // Both paths apply the same cut-off. Return the next wake time so the
    // waiter never has to recalculate either the row or parent deadline.
    @discardableResult
    private func checkDeadline(at now: ContinuousClock.Instant) -> ContinuousClock.Instant? {
        guard active, answer == nil, let waitingSince, available == enqueued else { return nil }
        let due = tailDeadline(since: waitingSince)
        if now >= due {
            stoppedWaiting = true
            sealed = true
        }
        guard stoppedWaiting else { return due }
        let parentDue = due.advanced(by: parentAllowance)
        guard now >= parentDue else { return parentDue }
        fail(ProposalError("后续动作没有及时到达。"))
        return nil
    }

    func waitForTail() async throws {
        waitingSince = .now
        defer { waitingSince = nil }
        try await withTaskCancellationHandler {
            while true {
                try Task.checkCancellation()
                guard let due = checkDeadline(at: .now) else { break }
                await suspend(until: due)
            }
            guard active else { throw CancellationError() }
            try Task.checkCancellation()
        } onCancel: { Task { @MainActor [weak self] in self?.cancel() } }
    }

    private func suspend(until deadline: ContinuousClock.Instant? = nil) async {
        if let deadline {
            timer = Task { [weak self] in
                do { try await Task.sleep(until:deadline,clock:.continuous) } catch { return }
                self?.notify()
            }
        }
        await withCheckedContinuation { wake = $0 }
    }
    private func notify() {
        timer?.cancel()
        timer = nil
        let pending = wake
        wake = nil
        pending?.resume()
    }

    /// A slow primary and the one delayed alternative have separate network
    /// lifetimes. Cancel only the losing request, never the duplex session.
    func compete(_ attempt: UUID, fetch: @escaping @MainActor @Sendable () async throws -> ModelReply)
        async throws -> ModelReply
    {
        try Task.checkCancellation()
        guard accepts(attempt), contenders[attempt] == nil else { throw CancellationError() }
        let task = Task { @MainActor in
            try Task.checkCancellation()
            return try await fetch()
        }
        contenders[attempt] = task
        defer { contenders[attempt] = nil }
        let reply = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        try Task.checkCancellation()
        // Closing the action queue still leaves a bounded window in which
        // the winning request may finish and supply its conversation parent.
        guard mayFinish(attempt) else { throw CancellationError() }
        return reply
    }

    private func elect(_ attempt: UUID, action: Bool = true) {
        guard winner == nil else { return }
        winner = attempt
        if action && !claimedAction {
            claimedAction = true
            stopQuick?()
            onClaim?()
        }
        for (other, job) in contenders where other != attempt { job.cancel() }
    }

    /// The regular final decoder can win before any row is produced.
    /// A different response can never replace a row in progress.
    func claimFinal(_ attempt: UUID, checked proposal: Proposal? = nil) throws {
        checkDeadline(at: .now)
        guard mayFinish(attempt), !sealed || stoppedWaiting else { throw CancellationError() }
        if let proposal { try validate(proposal) }
        elect(attempt, action:false)
        sealed = true
    }
    func owns(_ attempt: UUID) -> Bool { winner == attempt }
    func discardPreview(from attempt: UUID) {
        guard winner == attempt, items.isEmpty, !sealed else { return }
        winner = nil
        sketching = false
        aimed.removeAll(keepingCapacity: true)
    }
    // Sealing stops progress immediately. The same producer can still
    // supply a final reply until the separate parent deadline.
    private func mayFinish(_ attempt: UUID) -> Bool {
        active && !finished && (winner == nil || winner == attempt)
    }
    func accepts(_ attempt: UUID) -> Bool { mayFinish(attempt) && !sealed }

    /// A visible sketch selects one display-only producer. The
    /// channel then remains display-only for the rest of that response.
    func acceptPreview(_ progress: PlanProgress, from attempt: UUID) -> Bool {
        guard accepts(attempt), !Task.isCancelled else { return false }
        guard progress.isSketch else { return !sketching }
        guard items.isEmpty, !muted.contains(attempt) else { return false }
        elect(attempt)
        sketching = true
        return true
    }

    func receive(_ event: StepUpdate, from attempt: UUID, at instant: ContinuousClock.Instant = .now) {
        guard accepts(attempt), !sketching, !muted.contains(attempt), !Task.isCancelled else { return }
        checkDeadline(at: instant)
        guard !stoppedWaiting else { return }
        switch event {
        case .canExtend:
            if items.isEmpty && !positionOnly && remaining >= 12 { expandable.insert(attempt) }
        case .aim(let index,let point):
            guard group != false, index == items.count, index < min(12,remaining), point.valid,
                  aimed.insert(index).inserted else { return }
            // A speculative pointer is not an action. A stalled aim must
            // not cancel a valid row already in flight on the other path.
            // The first fully checked row (or final reply) owns dispatch.
            if index > 0 { pulse = max(instant, pulse ?? instant) }
            if !superseded && !prefixCandidate { show?(self,index,point) }
        case .more(let index):
            if group == true, index == items.count, index < min(12, remaining),
               let lastRow, instant > lastRow { pulse = max(instant, pulse ?? instant) }
        case .item(let index, let declared, let data):
            let sequence = declared || expandable.contains(attempt)
            // If the remaining budget cannot cover an arbitrary sequence,
            // wait for its full length before starting it.
            guard !sequence || remaining >= 12 else { muted.insert(attempt); return }
            do {
                guard index >= 0, index < min(12,remaining), index <= items.count,
                      group == nil || group == sequence, sequence || index == 0 else { throw mismatch }
                let step = try Self.decodeItem(data)
                if positionOnly {
                    guard index == 0, !sequence, case .direct(let item) = step,
                          case .click(_, let kind) = item.action, kind == .single || kind == .double,
                          item.target == nil, !item.needsPermission else { throw mismatch }
                }
                if index < items.count {
                    guard Self.matches(step,items[index]) else { throw mismatch }
                    return
                }
                if case .direct(let item) = step { try boundary.validate(item.action) }
                if sequence {
                    try Proposal(items + [step],sequence:true).checkSequence(prefix:true)
                } else if case .direct(let item) = step {
                    guard item.action.changesDesktop else { throw mismatch }
                    if case .sustain = item.action { throw mismatch }
                } else if case .locate(_, .click) = step {
                    // The normal OCR resolver still has to find a unique target.
                } else { throw mismatch }
                elect(attempt)
                group = sequence
                items.append(step)
                if index == 0 { PlannerTiming.receiving?.firstStep() }
                rowArrived(at: instant)
                if available > enqueued { notify() }
            } catch {
                // A response starting with annotations or a question goes
                // through the ordinary decoder. Once a prefix is accepted,
                // an invalid dependency closes the row rather than skipping it.
                muted.insert(attempt)
                if winner == attempt && !items.isEmpty { fail(error) }
            }
        }
    }

    private var mismatch: ProposalError { ProposalError("动作顺序或内容与已收到的步骤不一致。") }

    nonisolated static func decodeItem(_ data: Data) throws -> Instruction {
        guard data.count <= 96_000, String(data: data, encoding: .utf8) != nil else {
            throw ProposalError("单步动作格式无效。")
        }
        try PlanSyntax.check(data)
        guard let row = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProposalError("单步动作必须是对象。")
        }
        return try PlanDecoder.decodeStep(row)
    }

    /// Swift String == can normalize two different keystroke sequences.
    /// Wording of an explanatory 'why' is immaterial to the operation.
    static func matches(_ lhs: Instruction, _ rhs: Instruction) -> Bool {
        switch (lhs,rhs) {
        case (.direct(let a),.direct(let b)):
            guard a.action == b.action, a.target == b.target, a.needsPermission == b.needsPermission,
                  a.browserNavigation == b.browserNavigation, a.destinationWindow == b.destinationWindow,
                  a.passiveWait == b.passiveWait, a.isFinding == b.isFinding, a.replyPin == b.replyPin else { return false }
            if case .text(let x) = a.action, case .text(let y) = b.action { return x.utf8.elementsEqual(y.utf8) }
            if case .launch(let x) = a.action, case .launch(let y) = b.action { return x.utf8.elementsEqual(y.utf8) }
            return true
        case (.locate(let x, let a),.locate(let y, let b)):
            return a == b && x.utf8.elementsEqual(y.utf8)
        default: return false
        }
    }

    private var available: Int {
        // A delay is valid only between two operations. Never sleep on a
        // dangling instruction while the next response is still unknown.
        var count = items.count
        while count > 0, case .direct(let item) = items[count-1], case .pause = item.action { count -= 1 }
        return count
    }

    func drain() -> [Instruction] {
        let end = available
        guard active, end > enqueued, !hasIssue, !stoppedWaiting else { return [] }
        defer { enqueued = end }
        return Array(items[enqueued..<end])
    }

    /// Also run this before adopting a parent on the persistent response
    /// channel. A bad suffix must not become context for the next turn.
    func validate(_ proposal: Proposal) throws {
        if sketching {
            guard !proposal.sequence, !proposal.instructions.isEmpty,
                  proposal.instructions.enumerated().allSatisfy({ index,entry in
                      guard case .direct(let item) = entry else { return false }
                      switch item.action {
                      case .paint, .answer, .erase, .revise: return true
                      case .ask, .awaitChange, .zoom, .compareHistory, .inspectHistory:
                          return index == proposal.instructions.count - 1
                      case .handoff: return item.passiveWait && index == proposal.instructions.count - 1
                      default: return false
                      }
                  }) else { throw mismatch }
        }
        guard !items.isEmpty else { return }
        let endedAfterOne = !proposal.sequence && proposal.instructions.count == 1 &&
            items.count == 1 && winner.map { expandable.contains($0) } == true
        guard (proposal.sequence == group || endedAfterOne), proposal.after == .observe,
              proposal.sequence || proposal.instructions.count == 1,
              proposal.instructions.count <= remaining, proposal.instructions.count >= items.count,
              !isPrivate || proposal.privateReply == winner,
              zip(items,proposal.instructions).allSatisfy(Self.matches) else { throw mismatch }
        if proposal.sequence { try proposal.checkSequence() }
        for step in proposal.instructions {
            if case .direct(let item) = step { try boundary.validate(item.action) }
        }
    }

    private func complete(_ proposal: Proposal) {
        checkDeadline(at: .now)
        guard active, answer == nil else { return }
        do { try validate(proposal) } catch { fail(error); return }
        // A transport may omit progress frames. After validation even
        // those missing steps can inform the in-progress settle loop.
        if !items.isEmpty, !stoppedWaiting {
            items.append(contentsOf: proposal.instructions.dropFirst(items.count))
        }
        finish(.success(proposal))
    }

    func finalResult() throws -> Proposal? { try answer?.get() }

    private func finish(_ value: Result<Proposal,Error>) {
        guard active, answer == nil else { return }
        answer = value
        endProduction()
    }
    func fail(_ error: Error) {
        producer?.cancel()
        finish(.failure(error))
    }
    func cancel() {
        active = false
        show = nil
        onClaim = nil
        stopQuick?()
        stopQuick = nil
        endProduction()
    }

    // Preserve cancellation order. A failure cancels the producer before
    // publishing its result. Explicit cancellation first stops contenders.
    private func endProduction() {
        for job in contenders.values { job.cancel() }
        contenders.removeAll()
        if !active { producer?.cancel() }
        producer = nil
        notify()
    }
}

/// A speculative visual request has no driver, navigation callback or
/// execution queue. Its events can be attached once, and only to a newly
/// admitted matching instruction with a fresh observation. Keep no timers
/// or progress signals from before the handoff.
@MainActor final class PreparedSteps {
    private let words: String
    let id = UUID()
    var onFirst: (@MainActor (VisualOpening) -> Void)?
    private var source: UUID?
    private var staged: [StepUpdate] = []
    private var size = 0
    private var discard = false
    private weak var stream: StepStream?
    private var frames: (old: Snapshot, current: Snapshot)?
    var bound: Bool { stream != nil }

    // Only a complete, unambiguous first row can avoid a second lookup.
    // An aim, partial JSON, or an expandable sequence is insufficient.
    var opening: Instruction? {
        guard !discard, !bound else { return nil }
        var first: Instruction?
        for event in staged {
            switch event {
            case .item(0,false,let data):
                guard first == nil else { return nil }
                first = try? StepStream.decodeItem(data)
            case .item, .canExtend: return nil
            case .aim, .more: break
            }
        }
        return first
    }

    init(_ words: String) { self.words = words }

    func receive(_ event: StepUpdate, from id: UUID) {
        guard !discard, !Task.isCancelled, source == nil || source == id else { return }
        source = id
        if let stream, let frames {
            guard stream.accepts(id) else { return }
            switch event {
            case .aim(_, let point):
                if frames.current.changed(near:point, from:frames.old) { return }
            case .item(_, _, let payload):
                guard let instruction = try? StepStream.decodeItem(payload),
                      Self.stillMatches(instruction, before:frames.old, now:frames.current) else {
                    cancel()
                    return
                }
            case .more, .canExtend: break
            }
            stream.receive(event,from:id)
            return
        }
        // A repeated preview cannot exhaust the bounded cache or cause an
        // opening to be offered twice. Conflicting rows are checked on bind.
        if case .more = event { return }
        guard !staged.contains(event) else { return }
        if case .item(_,_,let data) = event { size += data.count }
        guard size <= 100_000, staged.count < 25 else { cancel(); return }
        staged.append(event)
        if case .item(0,false,let data) = event, let step = try? StepStream.decodeItem(data) {
            offer(step)
        }
    }

    private func offer(_ first: Instruction) {
        guard let report = onFirst, !discard, !bound, !Task.isCancelled else { return }
        onFirst = nil
        if let candidate = VisualOpening(words,first:first,request:id) { report(candidate) }
    }

    static func stillMatches(_ instruction: Instruction, before: Snapshot, now: Snapshot) -> Bool {
        guard case .direct(let step) = instruction else { return true }
        if let target = step.action.point, now.changed(near:target, from:before) { return false }
        if let pin = step.replyPin, pin.style == .ring,
           now.changed(near:pin.area.center, from:before) { return false }
        if case .drag(_,let end) = step.action, now.changed(near:end, from:before) { return false }
        return true
    }

    func bind(to active: PlanningContext, before: Snapshot) {
        guard !discard, frames == nil, !Task.isCancelled, let output = active.stepStream,
              active.trip.mode == .automatic, !active.trip.inspectionOnly, !active.verifyReceiptOnly,
              active.markReview == nil, !active.duringSpeech, active.preparedSteps == nil,
              ForecastGoal.same(active.trip.goal, words),
              active.scene.canKeepCue(from:before), active.scene.taken >= before.taken,
              !active.scene.significantlyDiffers(from:before) else { return }
        frames = (before,active.scene)
        stream = output
        let cached = staged
        staged = []
        if let source {
            for part in cached { receive(part,from:source) }
        }
    }

    func finishedGenerating(_ reply: Proposal? = nil) {
        if let reply, !reply.sequence, reply.after == .observe, reply.instructions.count == 1,
           let step = reply.instructions.first { offer(step) }
        // If the plan has already finished, adoption can rely on the
        // ordinary final decoder without publishing historical events.
        if stream == nil { close() }
    }

    /// If an accepted partial reply becomes invalid, never turn a fallback
    /// request into a second source of inputs for the same turn.
    func cancel() {
        if let stream, let source, stream.owns(source) {
            if stream.items.isEmpty { stream.discardPreview(from:source) }
            else { stream.fail(ProposalError("预判与本轮操作不再一致。")) }
        }
        close()
    }

    func close() {
        onFirst = nil
        discard = true
        frames = nil
        staged = []
        stream = nil
    }
}
