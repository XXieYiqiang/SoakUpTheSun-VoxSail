import Foundation

/// Immutable planning evidence. No model can supply a task identifier, an
/// input receipt or executable arguments in a transcript decision.
package struct SpeechRequest: Sendable, Equatable {
    package enum Purpose: Sendable { case plan, extend, resolve, repair, observe }
    package let id: UUID
    package let turn: Int
    package fileprivate(set) var revision: Int
    package let purpose: Purpose
    package let route: PlanningRoute
    package let coverage: Range<Int>
    package let prefixBytes: Int
    package let task: UUID?
    package let step: Int
    package let issuedAt: ContinuousClock.Instant
    package let receivedAt: ContinuousClock.Instant
    package var amendment: Bool { prefixBytes > 0 }
    package var explicitContinuation = false
    // A model handoff can prepare the argument alongside the screen.
    // A worker pulling a growing prefix should only request the screen.
    enum Preview: Sendable { case worker, notified }
    var preview: Preview?
    var waitsForBoundary: Bool { preview != nil }
    // A transcript timer can start planning without certifying microphone
    // silence. Delivery gets one merge window, shared with capture and
    // planning, to drain a newer revision already in transit.
    var inferredEnd: ContinuousClock.Instant?
    // Planning may start either side of the pause timer. Both kinds of
    // amendment still need the live source to attest the input boundary,
    // including after a focus change or a slow driver call.
    var requiresBoundaryCheck: Bool { waitsForBoundary || inferredEnd != nil }

    // Replacing a discarded proposal can overlap a read of the new
    // words with the next frame. Never carry over the proposed string.
    var canPrepareReplacementValue: Bool {
        guard purpose == .extend, amendment, step == 0, !checksCompletion, !checksPause,
              !editorOnly, !scansList, correctionStart == nil, !revisedOpening else { return false }
        return (!explicitContinuation && !preservesFirst) ||
            (explicitContinuation && preservesFirst && anchoredFirst)
    }

    // A scored extension can arrive before or after the transcript timer.
    // The timer alone never proves that the microphone is quiet.
    fileprivate mutating func inferBoundary(at now:ContinuousClock.Instant) {
        guard purpose == .extend, amendment, !explicitContinuation, !anchoredFirst,
              !waitsForBoundary, correctionStart == nil else { return }
        inferredEnd = now
    }
    var applicationSpelling: SpeechEnvelope.ApplicationSpelling?
    var selectedApplication:String?
    var selection: LocalIntent.Selection?
    var preservesFirst = false
    var anchoredFirst = false
    enum Effect: String, Sendable { case unspecified, operation, fresh }
    var effect: Effect = .unspecified
    // The model retired an admitted opening before delivery. This scopes
    // speculative restarts and blind reads, never authorization.
    var revisedOpening = false
    var scansList = false
    // An unmatched ASR quote leaves the extent of any literal unknown.
    // A visual model may locate an editor, never submit on this evidence.
    var editorOnly = false
    // An unfinished correction with conflicting, high current scores is
    // eligible for a single read-only review of the new microphone bytes.
    // This is an offset into the displayed transcript, not a new authority.
    var correctionStart: Int?
    // An earlier interruption and a later positive vote disagree. The
    // latter can start a read-only assessment, never resume an old task.
    var checksPause = false
    // A conflicting verdict may request an independent reading of the
    // whole utterance. Neither the prefix nor its scores can authorize it.
    enum Completion: Sendable, Equatable {
        case unchanged
        case reassess(floor:Double)
    }
    var completion: Completion?
    var checksCompletion: Bool { completion != nil }

    func correction(in words:String) -> String? {
        guard let start = correctionStart, start >= 0, start < words.utf8.count else { return nil }
        return String(bytes:words.utf8.dropFirst(start),encoding:.utf8)
    }
    // Kept separate from route and planner input. Telemetry only.
    package var measuredSelection: FirstToolSelection?
    package var decisionSource: String?
    var interruptedThrough = 0

    // Some sessions do not provide a continuity score. A ready decision
    // still authorizes new planning, never reuse of the old first step.
    fileprivate var readyWithoutContinuity = false
    var authorizesPlan: Bool {
        (anchoredFirst || readyWithoutContinuity) && !revisedOpening && !requiresBoundaryCheck && !editorOnly &&
            !scansList && correctionStart == nil && !checksPause && !checksCompletion
    }
    var currentOpening: Bool { anchoredFirst && authorizesPlan }

    func continues(_ previous:SpeechRequest) -> Bool {
        !previous.waitsForBoundary && explicitContinuation && extendsCoverage(of:previous)
    }

    // Growing coverage warrants a fresh check. Only a distinct explicit
    // continuation verdict can retain an already planned operation.
    func extendsCoverage(of previous:SpeechRequest) -> Bool {
        purpose == .extend && id == previous.id && turn == previous.turn &&
            previous.revision > interruptedThrough &&
            revision > previous.revision && coverage.lowerBound == previous.coverage.lowerBound &&
            prefixBytes >= previous.coverage.upperBound && coverage.upperBound > prefixBytes
    }
}

/// Source association is scoped to one Live connection. Audio timestamps
/// describe capture, not the order in which the network returned answers.
struct SpeechTimeline {
    struct Sample: Equatable {
        let start: Int?
        let end: Int?
        let bytes: Int
        let fingerprint: Int
        init(_ text: String, start: Int?, end: Int?) {
            self.start = start
            self.end = end
            bytes = text.utf8.count
            var hasher = Hasher()
            for byte in text.utf8 { hasher.combine(byte) }
            fingerprint = hasher.finalize()
        }
    }
    enum Arrival { case original, duplicate, conflict, full }
    private var samples = [String: Sample]()
    private struct Held {
        let verdict: LiveDecision
        let expires: ContinuousClock.Instant
        let turn: Int
    }
    private var pending = [String: Held]()
    private var matched: LiveDecision?
    // A keyed, positive vote on the opening can still say that the
    // argument is unfinished. Keep only that source for one independent
    // completeness check. It is never an admission or a dispatch permit.
    private var unsettled: (source:String, signal:LiveDecision.Speech, task:UUID)?
    private var lastDecision = 0
    private var lastClaim = 0
    private var prior: SpeechRequest?
    // A still-open tail cannot grant a new request. A separate, explicit
    // same-step vote can protect the original, already admitted head.
    struct Continuity: Sendable, Equatable {
        let head: SpeechRequest
        let task: UUID
        let revision: Int
        let until: ContinuousClock.Instant
        // A vote about the prefix alone cannot validate a location, a
        // shortcut or a payload. Only an already selected app is eligible.
        var activationOnly = false
    }
    private(set) var continuity: Continuity?
    // A weaker score after a posted operation can request a read of
    // its outcome. It cannot admit a suffix or re-open that operation.
    private var deliveredTail:(revision:Int, owner:SpeechDecision.Progress)?
    func checksDelivery(of revision:Int, progress:SpeechDecision.Progress) -> Bool {
        !invalid && !veto && deliveredTail?.revision == revision &&
            deliveredTail?.owner == progress && lastClaim > max(closedThrough,interruptedThrough)
    }
    // A proactive notification has no transcript of its own. Associate
    // it with exactly one existing suffix. Either answer may arrive first.
    private struct Notice {
        let id:String
        let owner:SpeechDecision.Progress
        let revision:Int
        let until:ContinuousClock.Instant
        var spoken = false
    }
    private var notice:Notice?
    private var rolling: (request:SpeechRequest, signal:LiveDecision.Speech)?
    var hasAmendment:Bool { rolling != nil }
    // A ready score for a longer spelling carries the same operation.
    // Only the unsolicited amendment is collected. The worker may still
    // pull an independent next step, and cancellation always wins.
    var cumulativeUpdate:Bool {
        guard let (next,signal) = rolling, next.purpose == .extend, next.amendment,
              next.task != nil, !next.checksPause, !next.checksCompletion,
              !next.scansList, next.correctionStart == nil else { return false }
        return signal.stage == .ready && (signal.revision == nil || signal.revision == .independent) &&
            !signal.requiresFreshEffect
    }
    func canReviewCorrection(_ next:SpeechRequest,for task:UUID) -> Bool {
        guard let prior, prior.id == next.id, prior.turn == next.turn,
              prior.purpose == .plan, prior.step == 0, prior.task == nil || prior.task == task,
              prior.revision > closedThrough, next.revision > prior.revision,
              next.task == task, next.step == 0, next.purpose == .repair, next.amendment,
              next.correctionStart != nil, !next.checksPause, !next.checksCompletion,
              next.coverage.lowerBound == prior.coverage.lowerBound,
              next.prefixBytes == prior.coverage.upperBound else { return false }
        return true
    }
    var preservingFirst:Bool { rolling?.request.preservesFirst == true }
    // An explicit continuation and the opening receipt can cross in
    // flight. In either order only the last scored range may stay open.
    func hasScoredRemainder(_ span:SpeechEnvelope, progress:SpeechDecision.Progress,
                            at now:ContinuousClock.Instant) -> Bool {
        guard !invalid, !veto, span.intact, span.turn == turn, let task = progress.task,
              task == span.admittedOwner, progress.step > 0,
              lastClaim > max(closedThrough,interruptedThrough) else { return false }
        if let (next,signal) = coveredAmendment(turn:turn,span:span,now:now) {
            return signal.revision == .independent && next.purpose == .extend &&
                next.task == task && next.step == progress.step
        }
        guard let request, request.task == task, request.purpose == .extend,
              request.preservesFirst, request.step == 0, progress.step == 1,
              request.revision == span.revision, request.revision == lastClaim,
              request.coverage == span.effectiveBytes,
              request.receivedAt.duration(to:now) < SpeechCadence.associationLimit else { return false }
        return true
    }
    // After a receipt, one idle worker can use a longer scored range
    // to plan the next step. Another preview needs another receipt.
    var pendingProgress:SpeechRequest? {
        guard !invalid, !veto, let (next, signal) = rolling, let prior,
              next.step > prior.step, prior.revision > closedThrough,
              next.task != nil, prior.task == nil || next.task == prior.task,
              next.extendsCoverage(of:prior), !next.explicitContinuation,
              signal.stage == .ready, signal.revision == nil || signal.revision == .independent,
              next.correctionStart == nil, !next.scansList else { return nil }
        return next
    }
    var pendingFirst:SpeechRequest? {
        guard !invalid, !veto, let (next, signal) = rolling,
              next.purpose == .extend, next.revision > closedThrough else { return nil }
        if !next.preservesFirst {
            // A complete newer range may be planned without any claim
            // that the old target survived. Never promote it to a keep.
            guard let prior, prior.step == 0, next.step == 0, !prior.amendment,
                  prior.purpose == .plan, prior.revision > closedThrough,
                  !next.explicitContinuation, !next.scansList, next.correctionStart == nil,
                  next.extendsCoverage(of:prior), signal.stage == .ready, signal.revision == nil
            else { return nil }
        }
        return next
    }
    // Finishing an early action and its reply retires the worker, not the
    // microphone. Only the same receipt may anchor an independently scored
    // suffix. No execution permission survives the transition.
    private(set) var answeredOpening:SpeechDecision.Progress?
    // A reliability disagreement revokes reuse. It can leave the worker
    // eligible for one fresh plan of the complete utterance, never its
    // previous proposal. A semantic veto revokes both.
    private var reconsiderOpening:SpeechDecision.Progress?
    mutating func updateContext(_ progress:SpeechDecision.Progress, executing:Bool,
                                completed:Bool = false, answeredOpening:Bool = false) {
        if !completed || self.answeredOpening != progress { self.answeredOpening = nil }
        if !executing || reconsiderOpening != progress { reconsiderOpening = nil }
        if completed, answeredOpening, progress.task != nil, !invalid, !veto,
           let prior, prior.turn == turn, prior.id == identity, prior.step == 0,
           prior.purpose == .plan || prior.purpose == .extend, prior.revision > max(closedThrough,interruptedThrough),
           prior.task == nil || prior.task == progress.task, !prior.checksPause, !prior.checksCompletion,
           prior.correctionStart == nil, !prior.scansList {
            self.answeredOpening = progress
        }
        if !executing || notice?.owner != progress { notice = nil }
        if !executing || unsettled?.task != progress.task { unsettled = nil }
        guard let (next,signal) = rolling else { return }
        if signal.revision == .independent, next.step > 0 || next.revisedOpening,
           (!executing && self.answeredOpening != progress) || progress.task != next.task || progress.step != next.step {
            rolling = nil
            reason = "continuationSuperseded"
            return
        }
        guard next.correctionStart != nil else { return }
        if (next.task != nil && !executing) || progress.task != next.task || progress.step != next.step {
            rolling = nil
            reason = "correctionSuperseded"
        }
    }
    func hasContinuation(for task:UUID) -> Bool {
        guard let (next, _) = rolling else { return false }
        return next.task == task && next.explicitContinuation && next.purpose == .extend
    }
    mutating func expectNotice(_ id:String, owner:SpeechDecision.Progress,
                               span:SpeechEnvelope, at now:ContinuousClock.Instant) -> Bool {
        guard !invalid, !veto, let prior, prior.turn == turn, owner.task != nil,
              prior.task == nil || prior.task == owner.task, prior.revision > closedThrough,
              span.intact, span.turn == turn, let end = span.contentEnd, end.revision > lastClaim,
              end.arrived.duration(to:now) < LiveOperator.chatterLifetime else { return false }
        if notice?.spoken != true {
            notice = Notice(id:id,owner:owner,revision:span.revision,until:now + LiveOperator.handoffWait)
        }
        return true
    }
    mutating func receiveNotice(_ verdict:LiveDecision, at now:ContinuousClock.Instant) -> Bool {
        guard var current = notice, current.id == verdict.delegation_id else { return false }
        guard !current.spoken, now < current.until else { return true }
        switch verdict.delegation {
        case .target(.spokenStep), .target(.spokenGoal):
            current.spoken = true
            notice = current
        default: notice = nil
        }
        return true
    }
    func canPrepare(_ owner:SpeechDecision.Progress, span:SpeechEnvelope, at now:ContinuousClock.Instant) -> Bool {
        guard let notice, notice.spoken, now < notice.until, notice.owner == owner,
              notice.revision == span.revision, !span.awaitingCoverage, let prior,
              let (next,signal) = coveredAmendment(turn:turn,span:span,now:now),
              next.task == owner.task, next.step == owner.step, next.extendsCoverage(of:prior),
              next.correctionStart == nil, !next.checksPause, !next.scansList,
              signal.stage == .ready, signal.revision == nil else { return false }
        return true
    }
    private var prefixEnd = 0
    private var closedThrough = 0
    private var interruptedThrough = 0
    private var identity = UUID()
    private var turn = 0
    private var initialTask:UUID?
    private var began: ContinuousClock.Instant?
    private(set) var request: SpeechRequest?
    private(set) var reason: String?
    private(set) var veto = false
    private(set) var invalid = false

    mutating func register(_ id: String, text: String, start: Int?, end: Int?) -> Arrival {
        let sample = Sample(text,start:start,end:end)
        if let previous = samples[id] {
            if previous == sample { return .duplicate }
            pending[id] = nil
            return .conflict
        }
        // Fail closed at a connection boundary. Evicting an ID in a live
        // connection would permit a delayed duplicate to gain new authority.
        guard samples.count < Self.connectionLimit else { return .full }
        samples[id] = sample
        return .original
    }

    static let connectionLimit = 32_768
    func known(_ id: String) -> Bool { samples[id] != nil }

    mutating func deferDecision(_ verdict: LiveDecision, turn: Int, now: ContinuousClock.Instant) {
        guard let source = verdict.source_event_id, (1...350).contains(source.count),
              !known(source), !invalid || self.turn != turn else { return }
        pending = pending.filter { now < $0.value.expires }
        guard pending[source] == nil else { return }
        guard pending.count < 64 else { reason = "unmatchedLimit"; return }
        pending[source] = Held(verdict:verdict,expires:now + SpeechCadence.associationLimit,turn:turn)
        reason = "waitingForSource"
    }

    mutating func advance(_ span: SpeechEnvelope, at now: ContinuousClock.Instant, task:UUID? = nil) {
        continuity = nil
        notice = nil
        if turn != span.turn || span.fragments.last?.formatting != true { deliveredTail = nil }
        if turn != span.turn {
            turn = span.turn
            initialTask = task
            identity = UUID()
            began = now
            lastDecision = 0
            lastClaim = 0
            prior = nil
            answeredOpening = nil
            reconsiderOpening = nil
            rolling = nil
            prefixEnd = 0
            closedThrough = 0
            interruptedThrough = 0
            invalid = false
            pending = pending.filter { $0.value.turn == turn && now < $0.value.expires }
        }
        request = nil
        if span.fragments.last?.formatting != true { rolling = nil; unsettled = nil }
        reason = nil
        veto = false
        matched = nil
        if let source = span.fragments.last?.source, let pre = pending.removeValue(forKey:source),
           pre.turn == turn, now < pre.expires { matched = pre.verdict }
        if !span.intact { invalidateSource() }
    }

    mutating func takeMatched() -> LiveDecision? {
        defer { matched = nil }
        return matched
    }
    mutating func close(through revision: Int = 0) {
        answeredOpening = nil
        reconsiderOpening = nil
        continuity = nil
        notice = nil
        unsettled = nil
        closedThrough = max(closedThrough,revision)
        pending.removeAll(keepingCapacity:true)
        matched = nil
        request = nil
        rolling = nil
        veto = true
    }
    mutating func invalidateSource() {
        close()
        invalid = true
        reason = "sourceConflict"
    }

    enum Verdict {
        case ignore, collect, decline, prepare, updated, offer(SpeechRequest)
    }

    /// A full verdict supersedes earlier classifications in its byte
    /// interval. Only an append of formatting may preserve the previous end.
    /// Later words always need their own verdict.
    mutating func assess(_ signal: LiveDecision.Speech?, source: String, span: SpeechEnvelope,
                         progress: SpeechDecision.Progress, floor: Double, at now: ContinuousClock.Instant,
                         canPlan: Bool, pendingArgument: Bool, openQuote:Bool = false,
                         provisional: Bool = false, paused: Bool = false,
                         executing:Bool = false, completed:Bool = false,
                         repair:Bool = false, correctionStart:Int? = nil, checksPause:Bool = false,
                         applicationNames:Set<String> = []) -> Verdict {
        guard !invalid, turn == span.turn, let item = span.fragment(source),
              item.revision > closedThrough, item.revision > lastDecision, item.revision > lastClaim,
              let began else { reason = "superseded"; return .ignore }
        if item.formatting, signal?.stage == .background || signal == nil ||
            (span.contentEnd?.revision ?? 0) <= lastClaim {
            reason = "separator"
            return .ignore
        }
        guard let end = span.contentEnd, item.revision >= end.revision else {
            reason = "earlierSpelling"
            return .ignore
        }
        lastDecision = item.revision
        unsettled = nil
        request = nil
        rolling = nil
        continuity = nil
        deliveredTail = nil
        let uninterrupted = lastClaim > max(closedThrough, interruptedThrough)
        // The model's first-intact score concerns an unissued opening.
        // Once this exact task has advanced, the same "keep" describes
        // the remainder. It cannot retain an action or reopen a closed turn.
        let answered = completed && answeredOpening == progress &&
            prior.map { $0.receivedAt.duration(to:now) < LiveOperator.chatterLifetime } == true
        let afterOpening = (executing || answered) && progress.step > 0 && progress.task != nil &&
            span.admittedOwner == progress.task && prior?.step == 0
        // An utterance can start inside an existing task. Its first
        // unissued step is relative to that admission, not step zero of
        // the whole conversation. Accept the scored remainder only for
        // the current owner. It cannot re-authorize any previous input.
        let extending = executing && progress.step > 0 && progress.task != nil &&
            span.admittedOwner == progress.task && prior.map {
                $0.task == progress.task && $0.purpose == .extend && $0.step > 0 &&
                $0.step <= progress.step && $0.explicitContinuation && !$0.amendment &&
                $0.correctionStart == nil && !$0.checksPause && !$0.checksCompletion && !$0.scansList
            } == true
        let remaining = (afterOpening || extending) && signal?.revision == .independent
        let interrupted = repair || !canPlan || signal == nil || signal?.revision == .refining ||
            signal?.stage == .background || signal?.revision == .unchanged || signal?.revision == .observation ||
            (signal?.scores.addressed ?? 0) < floor
        let startsExtension = prior == nil && lastClaim == 0 && progress.step > 0 &&
            progress.task != nil && signal?.revision == .supplement
        let weak = !remaining && !startsExtension && signal?.firstIntact.map({ $0 < floor }) == true
        let missing = prior?.anchoredFirst == true && signal?.firstIntact == nil && signal?.revision != .independent
        if interrupted || weak || missing { interruptedThrough = item.revision }
        if interrupted || missing || checksPause || correctionStart != nil || signal?.revision != .independent {
            reconsiderOpening = nil
        } else if weak, uninterrupted, executing, progress.step == 0, let task = progress.task,
                  task == span.admittedOwner, signal?.stage == .ready, !item.formatting,
                  let prior, prior.id == identity, prior.turn == turn, prior.step == 0, prior.anchoredFirst,
                  !prior.editorOnly, !prior.scansList, prior.correctionStart == nil,
                  prior.purpose == .plan || prior.purpose == .extend, prior.task == nil || prior.task == task {
            reconsiderOpening = progress
        }
        guard let signal, signal.vocabulary == .current, canPlan,
              span.intact, span.revision >= item.revision,
              item.arrived.duration(to:now) < LiveOperator.chatterLifetime else {
            veto = true
            reason = canPlan ? "missingEvidence" : "closed"
            return .decline
        }
        // Scope the two decisions independently. The first-step score is
        // needed to authorize new work. A lower score on a longer source
        // does not cancel an already authorized opening when the model
        // explicitly attests that its destination has not changed.
        let unissued = signal.scores.addressed >= floor &&
            !pendingArgument && !repair && correctionStart == nil && !checksPause &&
            uninterrupted && executing && progress.task != nil && progress.step == 0 &&
            prior?.id == identity && prior?.step == 0 && prior?.purpose == .plan &&
            (prior?.task == nil || prior?.task == progress.task) &&
            !item.formatting && end.bytes.upperBound > prefixEnd
        let keepsOpening = unissued && !openQuote && !provisional && !signal.requiresFreshEffect &&
            (signal.firstIntact ?? 0) >= floor && signal.stage == .ready &&
            (signal.revision == nil || signal.revision == .independent) &&
            progress.task == span.admittedOwner && prior?.currentOpening == true && prior?.effect != .fresh
        if keepsOpening, signal.scores.actionable < floor, let prior, let task = progress.task {
            // No request, new goal, or correction. Expire on the next
            // microphone packet, even if its verdict is still in flight.
            continuity = Continuity(head:prior,task:task,revision:span.revision,
                                    until:item.arrived + SpeechCadence.associationLimit,activationOnly:true)
            reason = "openingUnchanged"
            return .collect
        }
        let completion: SpeechRequest.Completion?
        if unissued, signal.revision == .unchanged, signal.stage == .unfinished, signal.scores.actionable >= floor {
            completion = .unchanged
        } else if unissued, !provisional, signal.stage == .ready, signal.revision == nil,
                  signal.scores.actionable < floor, item.revision > interruptedThrough {
            completion = .reassess(floor:floor)
        } else { completion = nil }
        guard signal.stage != .background, signal.revision != .unchanged || completion != nil else {
            reason = signal.revision?.rawValue ?? "background"
            veto = true
            return .decline
        }
        veto = signal.scores.addressed < floor || signal.revision == .observation
        // A pause never adds confidence. With two positive *current* scores
        // and a contrary refining verdict, verify the same-turn tail once.
        // A new source can supersede a review that was still on the wire.
        let attached = executing && progress.task != nil && prior?.id == identity &&
            prior?.purpose != .observe && lastClaim > closedThrough &&
            (prior?.correctionStart == nil || prior?.task != progress.task)
        let newTurn = prior == nil && lastClaim == 0 && closedThrough == 0 && initialTask == progress.task
        let responding = newTurn && executing && progress.task != nil
        let independent = newTurn && progress.task == nil
        let disputed = completion != nil || correctionStart != nil && signal.stage == .unfinished &&
            !veto && signal.scores.actionable >= floor && (attached || independent || responding) &&
            end.bytes.upperBound > prefixEnd && !pendingArgument && !provisional
        guard signal.ready(at:floor) || disputed else {
            if !veto, signal.stage == .ready, signal.revision == nil, signal.scores.actionable < floor,
               !provisional, !repair, !checksPause, !pendingArgument, correctionStart == nil,
               executing, progress.task != nil, !item.formatting, end.bytes.upperBound > prefixEnd,
               let prior, prior.id == identity, prior.turn == turn, prior.step + 1 == progress.step,
               prior.task == nil || prior.task == progress.task,
               prior.purpose == .plan || prior.purpose == .extend,
               prior.revision > max(closedThrough,interruptedThrough) {
                deliveredTail = (end.revision,progress)
            }
            if !veto, !repair, !provisional, !pendingArgument, correctionStart == nil,
               !paused, executing, signal.stage == .unfinished, signal.revision == nil,
               signal.scores.actionable >= floor, (signal.firstIntact ?? 0) >= floor,
               let prior, prior.anchoredFirst, prior.id == identity, prior.turn == turn,
               prior.revision > max(closedThrough,interruptedThrough),
               prior.purpose == .plan || prior.purpose == .extend,
               let task = progress.task, prior.task == nil || prior.task == task,
               prior.step == 0, progress.step == 0, item.bytes.upperBound > prefixEnd {
                continuity = Continuity(head:prior,task:task,revision:span.revision,
                                        until:item.arrived + SpeechCadence.associationLimit)
            }
            // A tool prefix can be completed by the transcript alone.
            // A screen plan still needs its scene and delivery evidence,
            // including when the user just repeats the delivered step.
            if !veto, !repair, !provisional, !pendingArgument, !openQuote, !checksPause,
               correctionStart == nil, executing, signal.stage == .unfinished, signal.revision == nil,
               signal.scores.actionable >= floor, !item.formatting, !signal.requiresFreshEffect,
               lastClaim > max(closedThrough,interruptedThrough), end.bytes.upperBound > prefixEnd,
               let owner = progress.task, owner == span.admittedOwner, let prior,
               prior.route == .tools, prior.id == identity, prior.task == nil || prior.task == owner,
               prior.purpose == .plan || prior.purpose == .extend,
               prior.correctionStart == nil, !prior.checksPause, !prior.editorOnly,
               !prior.scansList, !prior.checksCompletion {
                unsettled = (source,signal,owner)
            }
            reason = signal.revision?.rawValue ?? (signal.stage == .unfinished ? "incomplete" : "belowThreshold")
            return .collect
        }
        // Generic ready can accompany an acknowledgement with no
        // actionable target. Do not consume the first-step slot while
        // preparing the frame for its completion.
        if provisional {
            reason = "awaitingTarget"
            return .collect
        }
        // A missing punctuation token is not proof that the user intended
        // to dictate an action. Keep the original bytes and require a scored
        // visual opening. A following value needs its own independent read.
        let opening = prior == nil && lastClaim == 0 && progress.task == nil
        let following = prior?.editorOnly == true && progress.task != nil &&
            progress.task == span.admittedOwner && uninterrupted && (executing || answered)
        let editorOnly = openQuote && !repair && !checksPause && !disputed &&
            signal.stage == .ready && signal.ready(at:floor) &&
            ((signal.revision == nil && signal.route == .visual) ||
             (following && signal.revision == .independent)) &&
            (signal.firstIntact ?? 0) >= floor && (opening || following)
        guard !pendingArgument, !openQuote || editorOnly else {
            reason = "waitingForArgument"
            return .prepare
        }
        // An explicit keep with a contrary continuity score cannot save
        // the pending operation. At the boundary a complete new vote may
        // send the whole source for fresh planning, with no reused target.
        let replan = signal.revision == .independent && reconsiderOpening == progress &&
            executing && signal.firstIntact != nil && !item.formatting && !openQuote &&
            signal.stage == .ready && signal.ready(at:floor) && end.bytes.upperBound > prefixEnd &&
            prior.map { $0.receivedAt.duration(to:now) < LiveOperator.chatterLifetime } == true
        if signal.revision == .independent {
            guard let prior, prior.id == identity, prior.turn == turn,
                  prior.revision > interruptedThrough || replan, prior.revision > closedThrough,
                  prior.purpose != .observe, prior.purpose != .repair,
                  (prior.step == 0 && progress.step == 0) || remaining, prior.task == nil || prior.task == progress.task,
                  progress.task != nil, executing || remaining, !repair else {
                reason = "noIndependentStep"
                return .collect
            }
        }
        guard end.revision > lastClaim else { reason = "covered"; return .ignore }
        let purpose: SpeechRequest.Purpose
        if checksPause {
            guard independent, !repair, prior == nil, !pendingArgument, !provisional,
                  signal.stage == .ready, signal.revision == nil, signal.ready(at:floor),
                  (signal.firstIntact ?? 0) >= floor else {
                reason = "interruption"
                veto = true
                return .decline
            }
            purpose = .resolve
        } else if disputed && independent {
            purpose = .resolve
        } else if repair || disputed {
            purpose = .repair
        } else {
            switch signal.revision {
            case .observation: purpose = .observe
            case .supplement: purpose = progress.task == nil ? .resolve : .extend
            default: purpose = lastClaim == 0 ? .plan : .extend
            }
        }
        var claim = SpeechRequest(id:identity,turn:turn,revision:span.revision,purpose:purpose,route:signal.route,
                                  coverage:span.effectiveBytes.lowerBound..<item.bytes.upperBound,prefixBytes:prefixEnd,
                                  task:progress.task,step:progress.step,issuedAt:began,receivedAt:now)
        // Both the earlier proposal and the covering verdict must name
        // the same still-authorized first step. A correction, a different
        // task or even one recorded effect ends this reuse opportunity.
        claim.anchoredFirst = (signal.firstIntact ?? 0) >= floor && signal.stage == .ready &&
            signal.revision == nil && !repair
        claim.readyWithoutContinuity = signal.firstIntact == nil && signal.stage == .ready &&
            signal.revision == nil && signal.ready(at:floor) && !repair && !disputed
        if let prior, purpose == .extend, executing, progress.step == 0, prior.step == 0,
           prior.id == identity, prior.turn == turn, prior.task == nil || prior.task == progress.task,
           prior.revision > closedThrough, signal.stage == .ready, signal.revision == nil {
            claim.revisedOpening = prior.revisedOpening ||
                (prior.anchoredFirst && prior.revision <= interruptedThrough)
        }
        if let prior, claim.anchoredFirst, prior.anchoredFirst, prior.revision > interruptedThrough,
           prior.revision > closedThrough, prior.id == identity, prior.turn == turn,
           prior.purpose == .plan || prior.purpose == .extend, claim.amendment, executing,
           progress.task != nil, prior.task == nil || prior.task == progress.task,
           prior.step == 0, progress.step == 0 {
            claim.preservesFirst = true
        } else {
            claim.preservesFirst = signal.revision == .independent && progress.step == 0 &&
                claim.amendment && !repair && !replan
        }
        claim.explicitContinuation = signal.revision == .supplement || claim.preservesFirst
        if purpose != .observe && !checksPause && !disputed {
            if signal.requiresFreshEffect { claim.effect = .fresh }
            else if signal.route.text { claim.effect = .operation }
            if let prior, prior.id == identity, prior.turn == turn,
               prior.task == nil || prior.task == progress.task, claim.amendment,
               prior.revision > interruptedThrough, !repair,
               claim.preservesFirst || claim.anchoredFirst || signal.revision == .supplement {
                if prior.effect == .fresh || claim.effect == .unspecified { claim.effect = prior.effect }
            }
        }
        if claim.anchoredFirst, claim.step == 0, !claim.revisedOpening, !openQuote, !disputed,
           !checksPause, !signal.requiresFreshEffect {
            claim.applicationSpelling = span.applicationSpelling
            if signal.activatesApplication, purpose == .plan, progress.task == nil, !claim.amendment,
               !pendingArgument, !provisional, !editorOnly {
                claim.selectedApplication = span.terminalApplication(in:applicationNames)
            }
        }
        claim.scansList = signal.revision == .scan
        claim.editorOnly = editorOnly
        if replan { claim.revisedOpening = true }
        if let completion {
            claim.completion = completion
            claim.anchoredFirst = false
            claim.preservesFirst = false
            claim.explicitContinuation = false
            claim.correctionStart = 0
        } else if checksPause {
            claim.checksPause = true
            claim.correctionStart = 0
            claim.anchoredFirst = false
        } else if disputed { claim.correctionStart = prior?.correctionStart ?? correctionStart }
        claim.decisionSource = source
        claim.interruptedThrough = interruptedThrough
        if !claim.amendment, purpose == .plan { claim.measuredSelection = signal.selection }
        // A cumulative ready score describes the *first* executable
        // step. Repeating it does not request that step again. Keep the
        // latest covered argument separately from the issued prefix.
        // A different tool recommendation alone is not a new step.
        let cumulative = remaining || replan || (signal.revision == nil && signal.stage == .ready &&
            (signal.route == prior?.route || (executing && prior?.purpose != .observe))) ||
            (claim.scansList && prior?.scansList == true)
        // The first interruption can replace the old proposal immediately.
        // Further fluctuations in the same unissued opening only replace
        // the covered amendment. An interrupted proposal can never win
        // across the gap, including when the verdict later turns positive.
        let restart = claim.anchoredFirst && executing && claim.step == 0 &&
            prior?.anchoredFirst == true && prior?.revisedOpening != true &&
            lastClaim <= interruptedThrough &&
            interruptedThrough < item.revision
        // A posted step increments progress. It does not, by itself,
        // request a new plan for every subsequent word. The worker pulls
        // the latest covered addition when its current step settles.
        // A terminal reply can finish while the microphone is still
        // extending this clause. The reply increments the step count but
        // does not split this single source into a series of new tasks.
        let afterReply = completed && claim.task != nil && prior.map {
            $0.purpose == .extend && $0.id == identity && claim.step > $0.step &&
            $0.revision > interruptedThrough && $0.receivedAt.duration(to:now) < SpeechRechecks.quiet
        } == true
        let sameTask = claim.explicitContinuation && prior?.explicitContinuation == true &&
            claim.task == prior?.task && (executing || afterReply || claim.step == prior?.step)
        let incremental = claim.amendment && !repair && !restart && (cumulative || sameTask || claim.preservesFirst)
        // A correction of another turn must recheck the live owner at
        // the pause boundary, including when the verdict arrives late.
        // A pause inside an unfinished utterance can still be superseded by
        // a later, unambiguous verdict. Do not start a competing review yet.
        if (!paused && (disputed || incremental || checksPause)) || (disputed && responding) {
            rolling = (claim,signal)
            // A ready decision can both extend the argument and confirm an
            // already-planned, independent opening. Do not consume the tail
            // or turn the vote itself into a new request.
            if !paused, !disputed, !checksPause, !pendingArgument, !provisional,
               claim.preservesFirst, claim.anchoredFirst, !claim.revisedOpening,
               claim.correctionStart == nil, !claim.editorOnly, !claim.scansList,
               let task = claim.task, let prior, prior.revision > max(closedThrough,interruptedThrough),
               !prior.requiresBoundaryCheck, prior.effect != .fresh, claim.effect != .fresh {
                continuity = Continuity(head:prior,task:task,revision:span.revision,
                                        until:item.arrived + SpeechCadence.associationLimit,activationOnly:true)
            }
            reason = disputed || checksPause ? "correctionPending" : "amendmentBuffered"
            return .updated
        }
        if paused { claim.inferBoundary(at:now) }
        publish(claim)
        reason = purpose == .resolve ? "needsContext" : (signal.revision?.rawValue ?? "directed")
        return .offer(claim)
    }

    func canCheckTail(in span:SpeechEnvelope, progress:SpeechDecision.Progress) -> Bool {
        guard !invalid, !veto, rolling == nil, request == nil, let unsettled, let prior,
              prior.id == identity, prior.turn == turn, prior.revision == lastClaim,
              lastClaim > max(closedThrough,interruptedThrough), prior.step <= progress.step,
              span.intact, span.turn == turn, let owner = progress.task, owner == span.admittedOwner,
              unsettled.task == owner, prior.task == nil || prior.task == owner,
              let end = span.contentEnd, end.source == unsettled.source,
              end.revision == lastDecision, end.bytes.upperBound > prefixEnd,
              prior.coverage.lowerBound == span.effectiveBytes.lowerBound else { return false }
        return true
    }

    /// The reviewer supplies a relation and completeness, never speech
    /// bytes, task identity or a desktop action. Bind to the latest exact
    /// spelling. A superseding packet or ownership change wins the race.
    mutating func confirmTail(in span:SpeechEnvelope, progress:SpeechDecision.Progress,
                              reading:OpenTaskReading, at now:ContinuousClock.Instant)
        -> (SpeechRequest, LiveDecision.Speech)? {
        guard reading.relation == .extend, reading.complete == true, reading.gesture == nil,
              reading.candidate == nil, !reading.submitEntry, reading.reviewedEffect == nil,
              !reading.planFirst || reading.route == .automatic, reading.route != .parallel,
              (reading.selection != nil) == (reading.route == .tools),
              canCheckTail(in:span,progress:progress), let unsettled, let prior,
              let began, let end = span.contentEnd,
              end.arrived.duration(to:now) < LiveOperator.chatterLifetime else { return nil }
        var next = SpeechRequest(id:identity,turn:turn,revision:span.revision,purpose:.extend,
            route:reading.route,coverage:span.effectiveBytes,prefixBytes:prefixEnd,
            task:progress.task,step:progress.step,issuedAt:began,receivedAt:now)
        next.decisionSource = unsettled.source
        next.selection = reading.selection
        next.effect = prior.effect == .fresh ? .fresh : (reading.route.text ? .operation : prior.effect)
        next.interruptedThrough = interruptedThrough
        next.inferBoundary(at:now)
        publish(next)
        reason = "confirmedTail"
        return (next,unsettled.signal)
    }

    private mutating func publish(_ next:SpeechRequest) {
        unsettled = nil
        answeredOpening = nil
        reconsiderOpening = nil
        notice = nil
        lastClaim = next.revision
        prior = next
        prefixEnd = next.coverage.upperBound
        request = next
        rolling = nil
    }

    func coveredAmendment(turn:Int, span:SpeechEnvelope,
                          now:ContinuousClock.Instant) -> (SpeechRequest,LiveDecision.Speech)? {
        guard let (next,signal) = rolling, !invalid, !veto, turn == self.turn,
              next.turn == turn, next.id == identity, next.revision > lastClaim,
              next.revision > closedThrough, span.intact,
              let end = span.contentEnd, next.coverage.upperBound >= end.bytes.upperBound,
              next.receivedAt.duration(to:now) < LiveOperator.chatterLifetime else { return nil }
        var current = next
        current.revision = span.revision
        return (current,signal)
    }

    mutating func finishAmendment(turn:Int, span:SpeechEnvelope,
                                  now:ContinuousClock.Instant, preview:SpeechRequest.Preview? = nil,
                                  inferredEnd:Bool = false) -> (SpeechRequest,LiveDecision.Speech)? {
        guard let (covered,signal) = coveredAmendment(turn:turn,span:span,now:now) else { return nil }
        var current = covered
        current.preview = preview
        // A preview of the remainder cannot reuse the delivered opening.
        if current.waitsForBoundary && current.step > 0 {
            current.anchoredFirst = false
            current.preservesFirst = false
        }
        if inferredEnd { current.inferBoundary(at:now) }
        publish(current)
        reason = "amendmentReady"
        return (current,signal)
    }
}
