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
    var waitsForBoundary = false
    var preservesFirst = false
    var anchoredFirst = false
    var scansList = false
    // An unfinished correction with conflicting, high current scores is
    // eligible for a single read-only review of the new microphone bytes.
    // This is an offset into the displayed transcript, not a new authority.
    var correctionStart: Int?

    func correction(in words:String) -> String? {
        guard let start = correctionStart, start >= 0, start < words.utf8.count else { return nil }
        return String(bytes:words.utf8.dropFirst(start),encoding:.utf8)
    }
    // Kept separate from route and planner input. Telemetry only.
    package var measuredSelection: FirstToolSelection?
    package var decisionSource: String?
    var interruptedThrough = 0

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
    }
    private(set) var continuity: Continuity?
    private var rolling: (request:SpeechRequest, signal:LiveDecision.Speech)?
    var hasAmendment:Bool { rolling != nil }
    var preservingFirst:Bool { rolling?.request.preservesFirst == true }
    var pendingFirst:SpeechRequest? {
        guard !invalid, !veto, let next = rolling?.request, next.preservesFirst,
              next.purpose == .extend, next.revision > closedThrough else { return nil }
        return next
    }
    mutating func updateContext(_ progress:SpeechDecision.Progress, executing:Bool) {
        guard let next = rolling?.request, next.correctionStart != nil else { return }
        if (next.task != nil && !executing) || progress.task != next.task || progress.step != next.step {
            rolling = nil
            reason = "correctionSuperseded"
        }
    }
    func hasContinuation(for task:UUID) -> Bool {
        guard let (next, _) = rolling else { return false }
        return next.task == task && next.explicitContinuation && next.purpose == .extend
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
        if turn != span.turn {
            turn = span.turn
            initialTask = task
            identity = UUID()
            began = now
            lastDecision = 0
            lastClaim = 0
            prior = nil
            rolling = nil
            prefixEnd = 0
            closedThrough = 0
            interruptedThrough = 0
            invalid = false
            pending = pending.filter { $0.value.turn == turn && now < $0.value.expires }
        }
        request = nil
        if span.fragments.last?.formatting != true { rolling = nil }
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
        continuity = nil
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
                         canPlan: Bool, pendingArgument: Bool, provisional: Bool = false, paused: Bool = false,
                         executing:Bool = false, completed:Bool = false,
                         repair:Bool = false, correctionStart:Int? = nil) -> Verdict {
        guard !invalid, turn == span.turn, let item = span.fragment(source),
              item.revision > closedThrough, item.revision > lastDecision, item.revision > lastClaim,
              let began else { reason = "superseded"; return .ignore }
        if item.formatting, signal?.stage == .background || signal == nil {
            reason = "separator"
            return .ignore
        }
        guard let end = span.contentEnd, item.revision >= end.revision else {
            reason = "earlierSpelling"
            return .ignore
        }
        lastDecision = item.revision
        request = nil
        rolling = nil
        continuity = nil
        if repair || !canPlan || signal == nil || signal?.revision == .refining || signal?.stage == .background ||
            signal?.revision == .unchanged || signal?.revision == .observation ||
            signal?.firstIntact.map({ $0 < floor }) == true ||
            (prior?.anchoredFirst == true && signal?.firstIntact == nil && signal?.revision != .independent) ||
            (signal?.scores.addressed ?? 0) < floor {
            interruptedThrough = item.revision
        }
        guard let signal, signal.vocabulary == .current, canPlan,
              span.intact, span.revision >= item.revision,
              item.arrived.duration(to:now) < LiveOperator.chatterLifetime else {
            veto = true
            reason = canPlan ? "missingEvidence" : "closed"
            return .decline
        }
        guard signal.stage != .background, signal.revision != .unchanged else {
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
        let disputed = correctionStart != nil && signal.stage == .unfinished &&
            !veto && signal.scores.actionable >= floor && (attached || independent || responding) &&
            end.bytes.upperBound > prefixEnd && !pendingArgument && !provisional
        guard signal.ready(at:floor) || disputed else {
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
        guard !pendingArgument else {
            reason = "waitingForArgument"
            return .prepare
        }
        // "Keep" is relative to an uninterrupted foreground admission.
        // Without one it cannot start or revive an action.
        if signal.revision == .independent {
            guard let prior, prior.id == identity, prior.turn == turn,
                  prior.revision > interruptedThrough, prior.revision > closedThrough,
                  prior.purpose != .observe, prior.purpose != .repair,
                  prior.step == 0, progress.step == 0, prior.task == nil || prior.task == progress.task,
                  progress.task != nil, executing, !repair else {
                reason = "noIndependentStep"
                return .collect
            }
        }
        guard end.revision > lastClaim else { reason = "covered"; return .ignore }
        let purpose: SpeechRequest.Purpose
        if disputed && independent {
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
        if let prior, claim.anchoredFirst, prior.anchoredFirst, prior.revision > interruptedThrough,
           prior.revision > closedThrough, prior.id == identity, prior.turn == turn,
           prior.purpose == .plan || prior.purpose == .extend, claim.amendment, executing,
           progress.task != nil, prior.task == nil || prior.task == progress.task,
           prior.step == 0, progress.step == 0 {
            claim.preservesFirst = true
        } else {
            claim.preservesFirst = signal.revision == .independent && claim.amendment && !repair
        }
        claim.explicitContinuation = signal.revision == .supplement || claim.preservesFirst
        claim.scansList = signal.revision == .scan
        if disputed { claim.correctionStart = prior?.correctionStart ?? correctionStart }
        claim.decisionSource = source
        claim.interruptedThrough = interruptedThrough
        if !claim.amendment, purpose == .plan { claim.measuredSelection = signal.selection }
        // A cumulative ready score describes the *first* executable
        // step. Repeating it does not request that step again. Keep the
        // latest covered argument separately from the issued prefix.
        // A different tool recommendation alone is not a new step.
        let cumulative = (signal.revision == nil && signal.stage == .ready &&
            (signal.route == prior?.route || (executing && prior?.purpose != .observe))) ||
            (claim.scansList && prior?.scansList == true)
        // If a veto has retired the old first step, the next independently
        // positive decision needs a fresh proposal. Never carry the old
        // target across that gap or force the new proposal to wait for quiet.
        let restart = claim.anchoredFirst && executing && claim.step == 0 &&
            prior?.anchoredFirst == true && lastClaim <= interruptedThrough &&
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
        if (!paused && (disputed || incremental)) || (disputed && responding) {
            rolling = (claim,signal)
            reason = disputed ? "correctionPending" : "amendmentBuffered"
            return .updated
        }
        publish(claim)
        reason = purpose == .resolve ? "needsContext" : (signal.revision?.rawValue ?? "directed")
        return .offer(claim)
    }

    private mutating func publish(_ next:SpeechRequest) {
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
                                  now:ContinuousClock.Instant, planningOnly:Bool = false) -> (SpeechRequest,LiveDecision.Speech)? {
        guard let (covered,signal) = coveredAmendment(turn:turn,span:span,now:now) else { return nil }
        var current = covered
        current.waitsForBoundary = planningOnly
        publish(current)
        reason = "amendmentReady"
        return (current,signal)
    }
}
