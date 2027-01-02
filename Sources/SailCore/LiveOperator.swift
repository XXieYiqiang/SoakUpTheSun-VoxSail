import Foundation

/// Correlate a decision with exactly one microphone revision. No model-generated
/// text, delegation or output caption can supply the words for a desktop task.
public struct LiveOperator {
    public enum Effect: Equatable {
        case none, ready, stop
        case warning(String)
        case words(Int, String)
        case caption(String)
        case declined(Int)
        case prepare(Int, String)
        case admit(Int, Int, String, Bool)
        /// Requires a contextual decision before a task can own it.
        case review(Int, Int, String, Bool)
        case delegation(String)
        case awaitHandoff(String)
        case observe(planFirst: Bool)
    }
    public static let advisor = "gpt-6-luna"
    public static let handoffWait: Duration = .milliseconds(500)
    static var decisionDelegation: [String: Any] {
        let route = LiveDecision.Question.target.definition(planning:true)
        return ["type": "decisions", "decisions": ["model": advisor, "questions": [route]] as [String: Any]]
    }
    static func trigger(planning: Bool, measuringSelection:Bool = false, continuity:Bool = false,
                        activation:Bool = false) -> [String: Any] {
        let keys: [LiveDecision.Question] = planning ? [.userRequest, .firstStep, .stage] : [.userRequest, .firstStep]
        var questions = keys.map { $0.definition(planning:planning,activation:activation && continuity && !measuringSelection) }
        if planning, measuringSelection { questions.append(FirstToolSelection.question) }
        else if planning, continuity { questions.append(LiveDecision.continuityQuestion) }
        return LiveDecision.trigger(questions)
    }
    private struct Event: Decodable {
        struct Session: Decodable {
            let id: String
            let store: Bool?
        }
        struct Delegation: Decodable {
            let id: String
            let target: String
        }
        let type: String
        let session: Session?
        let event_id: String?
        let delta: String?
        let start_ms: Int?
        let end_ms: Int?
        let delegation: Delegation?
    }
    private struct Packet: Decodable {
        let envelope: Event
        let decision: LiveDecision?

        init(from decoder: Decoder) throws {
            let envelope = try Event(from: decoder)
            self.envelope = envelope
            // A malformed decision is not a broken media channel.
            decision = envelope.type == "decision.event" ? (try? LiveDecision(from: decoder)) : nil
        }
    }

    private typealias SpeechKey = SpeechDecision.Key
    private var speech = SpeechDecision()
    private var planningSignal: LiveDecision.Speech?
    private var openRoute: PlanningRoute?
    package var planningRoute: PlanningRoute { openRoute ?? planningSignal?.route ?? .automatic }
    package var modelReady: Bool { planningSignal != nil }
    package var allowsForecast: Bool {
        vocabulary != .current || (modelReady && !speech.needsObject &&
            (planningRoute != .automatic || !speech.settlingClause))
    }
    private var envelope = SpeechEnvelope()
    private var timeline = SpeechTimeline()
    private var modelStream = false
    package var request: SpeechRequest? { modelStream ? timeline.request : nil }
    package func coversWholeTurn(_ evidence:SpeechRequest, spoken:String) -> Bool {
        modelStream && !timeline.invalid && request == evidence && evidence.coverage.lowerBound == 0 &&
            envelope.coversCurrentSpelling(evidence,spoken:spoken)
    }
    package func matchesDiscardedPrefix(_ prefix:String, for evidence:SpeechRequest, spoken:String) -> Bool {
        modelStream && !timeline.invalid && request == evidence &&
            envelope.matchesDiscardedPrefix(prefix,for:evidence,spoken:spoken)
    }
    package var usesModelStream: Bool { modelStream }
    package var trailingSeparator: Bool {
        modelStream && !timeline.invalid && envelope.intact && envelope.fragments.last?.formatting == true &&
            SpeechEnvelope.displayTail(words,after:committed)
    }
    package enum Refusal { case background, repeated, interrupted, unverified }
    package private(set) var refusal:Refusal?
    package var pendingAmendment: Bool { modelStream && timeline.hasAmendment }
    package var collectingAmendment: Bool { modelStream && !quiet && timeline.cumulativeUpdate }
    // Packet ownership still follows every revision, including whitespace.
    // Only the deadline for merging plans follows the last content token.
    package var continuationAt:ContinuousClock.Instant? {
        guard modelStream, envelope.turn == turn, envelope.intact, let end = envelope.contentEnd else { return nil }
        return end.arrived + SpeechRechecks.continuation
    }
    package var preservingFirst:Bool { modelStream && timeline.preservingFirst }
    package var pendingFirst:SpeechRequest? { modelStream ? timeline.pendingFirst : nil }
    package var pendingProgress:SpeechRequest? { modelStream ? timeline.pendingProgress : nil }
    /// A task control may arrive in several deltas after an admitted
    /// clause. Only the complete, delimited suffix can withdraw that job.
    /// Never interpret a quoted value or part of an application label.
    package var withdrawsActiveTask: Bool {
        guard modelStream, quiet, !closed, handback == nil, speech.executing, !speech.answering,
              !committed.isEmpty, words.utf8.starts(with:committed.utf8),
              let rest = String(bytes:words.utf8.dropFirst(committed.utf8.count),encoding:.utf8),
              let first = rest.first(where:{ !$0.isWhitespace }), SpeechLexicon.separators.contains(first)
        else { return false }
        let syntax = SpeechSyntax(SpeechLexicon.controlSpelling(words))
        guard !syntax.reported, !syntax.incompleteQuote else { return false }
        let cue = rest.trimmingCharacters(in:SpeechLexicon.edge.union(.whitespacesAndNewlines))
        return ConversationCue.recognize(cue) == .decline || ConversationCue.stopsTask(cue)
    }
    package var canPrepareInput: Bool { ready && !closed && decisions && vocabulary == .current }
    package var unresolvedSpeech: Bool {
        modelStream && !timeline.veto && (speech.collecting || speech.id != nil) && words != committed
    }
    package mutating func takeMatchedDecision(at now: ContinuousClock.Instant = .now) -> Effect {
        guard ready, !closed, modelStream, let verdict = timeline.takeMatched() else { return .none }
        return route(verdict,now:now,automaticAfterPause:true)
    }
    package mutating func invalidateAudio() {
        guard modelStream else { return }
        timeline.invalidateSource()
        invalidate()
        openVeto = true
    }
    package var heldConnector:Bool {
        guard let resumeSpelling, resumeSpelling.text.hasPrefix(committed) else { return false }
        return SpeechEnvelope.linking(String(resumeSpelling.text.dropFirst(committed.count)))
    }

    /// Facts supplied by the local conversation. They cannot come from a
    /// caption, remote decision, screen image or another task's transcript.
    package mutating func updateSpeechContext(task: UUID?, step: Int, phase: TravelPhase,
                                             automatic: Bool, reviewing: Bool, selecting: Bool = false,
                                             applicationNames:Set<String> = [], answeredOpening:Bool = false) {
        let previous = speech.progress
        let finishedDuringSpeech = answeredOpening && modelStream && !quiet && !openVeto &&
            speech.executing && !speech.answering && speech.permitsModelRequest &&
            previous.task == task && envelope.admittedOwner == task
        if previous.task != task || previous.step != step || !automatic || reviewing ||
            [.paused,.stopped,.failed,.approval,.guiding,.question].contains(phase) {
            motionOwner = nil
            pendingScope = nil
        }
        if envelope.awaitingCoverage && (previous.task != task || step < previous.step || reviewing ||
            !automatic || [.failed,.paused,.stopped,.approval,.guiding].contains(phase)) {
            invalidate()
            words = ""
            quiet = true
        }
        envelope.synchronize(task:task,phase:phase,enabled:automatic && !reviewing)
        speech.receive(.context(.init(task: task, step: step, phase: phase,
                                      automatic: automatic, reviewing: reviewing, selecting: selecting,
                                      applicationNames:applicationNames)))
        timeline.updateContext(speech.progress,executing:speech.executing && !speech.answering && speech.permitsModelRequest,
                               completed:speech.completed && speech.permitsModelRequest,
                               answeredOpening:finishedDuringSpeech)
        if let anchor = pending?.anchor, (anchor.owner != speech.progress || !automatic || reviewing) {
            cancelHandoff()
        } else if previous.task != task || (previous.step != step && pending?.relation != .request) {
            cancelHandoff()
        }
        if previous != speech.progress || !automatic || reviewing {
            planningSignal = nil
            openRoute = nil
            splitLink = nil
            prefixDecision = nil
        }
        if previous.task != task || !automatic || reviewing || [.failed,.stopped,.paused].contains(phase) {
            if !(previous.task == nil && task != nil && phase.active && topic?.turn == turn && automatic && !reviewing) {
                topic = nil
            }
            topicEligible = false
            followsSearchLead = false
            resumeSpelling?.repair = nil
            repairLink = nil
        }
    }

    private struct VoiceAnchor {
        let owner: SpeechDecision.Progress
        let heard: ContinuousClock.Instant
        let revision: Int
        let span: SpeechDecision.SpokenStart
        let words: String

        // A later syllable can close a boundary, but cannot add a new
        // object to a command that was already sent for classification.
        enum Extension {
            case partialLink
            case independent(String)
        }
        func continuation(in current: String) -> Extension? {
            let expected: String
            switch span {
            case .focus: return nil
            case .whole:
                if LiveRevision.waitingForLink(after:words,in:current) { return .partialLink }
                expected = LiveRevision.rawHead(words[...])
            case .opening(let first): expected = first
            }
            guard let head = LiveRevision.separatedStep(in:current),
                  head.utf8.elementsEqual(expected.utf8) else { return nil }
            return .independent(head)
        }
    }
    private struct Pending {
        let id: String
        // Each notification has its own reply id, but notifications for
        // the same revision share one timer and one execution receipt.
        var unanswered: [String:ContinuousClock.Instant]
        let deadline: ContinuousClock.Instant
        let transcript: SpeechKey?
        let relation: SpeechDecision.Relation?
        let speechExpiry: ContinuousClock.Instant?
        let anchor: VoiceAnchor?
    }
    private var pending: Pending?
    private var displaced: Pending?
    private var visualPace = HandoffPace()
    private var speechPace = HandoffPace()
    public var handoffDeadline: ContinuousClock.Instant? { pending?.deadline }
    // Non-nil only on the event that won this microphone revision. Keep
    // transcript binding separate from which mechanism made the decision.
    package private(set) var activeDecisionAt: ContinuousClock.Instant?
    private var focusRevision: SpeechKey?

    /// Replacing a different subject resolves its previous wait. Repeated
    /// notifications for the same voice revision never replace one another.
    public mutating func displacedHandoff(allowSpeech:Bool) -> Effect {
        guard let old = displaced else { return .none }
        displaced = nil
        return fallback(for: old, allowSpeech: allowSpeech)
    }

    public static func enoughForQuick(_ phrase:String, withMarks:Bool) -> Bool {
        var left = withMarks ? 2 : 3
        for c in phrase where c.isLetter || c.isNumber {
            left -= 1
            if left == 0 { return true }
        }
        return false
    }

    // An incomplete verb can arm a local opening, but cannot yet supply
    // an object to a paid text or visual forecast.
    package static func canPreview(_ phrase: String) -> Bool {
        !SpokenContinuation.preamble(phrase) && !SpokenContinuation.needsObject(phrase)
            && !SpokenContinuation.growingRefinement(phrase) && !SpokenSubject.pendingLocation(phrase)
    }

    /// Look at the current spelling while its own verdict is in flight.
    /// This channel can only open an inert forecast. It cannot authorize
    /// the next clause or revive a rejected spelling.
    public func draftForLook(_ number:Int) -> String? {
        guard number == turn, ready, !closed, !speech.holdingArgument, addressedDraft, latest != nil,
              leadingContext.isEmpty, Self.canPreview(words), !LiveRevision.literal(words),
              !LocalIntent.isAsideOrRefusal(words), !Boundary.sensitive(words),
              !ConversationCue.hasReplacement(words), !words.trimmed.isEmpty else { return nil }
        return words
    }
    package func canPrepareScreen(_ text:String, for number:Int) -> Bool {
        guard draftForLook(number) == words, committed.isEmpty, speech.waiting != nil,
              !SpeechSyntax(text).negative,
              !SpokenContinuation.previewMissingQualifier(text) else { return false }
        let reading = SpeechDecision.Reading(text,context:.init())
        // An addressed utterance can fund a read-only draft. A local
        // recognizer is needed only to take a shortcut, never to ask Terra.
        return reading.plannerCandidate || (reading.canRevisit && reading.scope == .reversible)
    }
    private var lastInput: ContinuousClock.Instant?
    private var heardAt: SpeechDecision.Progress?
    private var observedPause: SpeechKey?
    private var previewed: SpeechKey?
    private var cadence = SpeechCadence()
    package var payloadInterval: Duration? {
        !quiet && speech.streamingLookup ? cadence.payloadInterval : nil
    }
    package var argumentInterval: Duration? {
        if let payloadInterval { return payloadInterval }
        guard speech.holdingArgument else { return nil }
        // With no leading verb there is no packet history for the new
        // breath yet. Don't submit a lone initial syllable as a full term.
        // A bare ordinal can precede a target class. Use the existing
        // clause review rather than launching a short-lived visual plan
        // on the lexical timer. A named target or terminator releases it.
        // Refinements can span a longer pause than a single lexical item.
        // The initial independent action is still admitted immediately.
        if speech.settlingClause { return SpeechRechecks.first }
        if speech.revising { return committed.isEmpty ? SpeechRechecks.first : SpeechRechecks.quiet }
        if ScreenReference.bareOrdinal(words) { return SpeechRechecks.first }
        let gap = cadence.argumentInterval
        return followsSearchLead && words.trimmed.count <= 2 ? max(.milliseconds(340),gap) : gap
    }
    package mutating func closeArgument(for number:Int) -> Effect {
        guard ready, !closed, turn == number, speech.holdingArgument, payloadInterval == nil,
              let key = speech.id, key.revision == revision else { return .none }
        // Only this spelling's own affirmative decision can release it.
        // If still in transit the normal route will see the elapsed gap.
        observedPause = key
        guard addressedDraft, words == directed,
              case .admit(let plan) = speech.receive(.look(paused:true)) else { return .none }
        return admitted(think:plan)
    }
    package var rechecks: SpeechRechecks {
        cadence.rechecks(terminal: words.last.map { "。！!".contains($0) } == true)
    }

    /// A shorter look is reserved for a single, already directed, reversible
    /// clause. Unjudged text and corrections keep the normal safety window.
    package var canReviewEarly: Bool {
        guard ready, !closed, !quiet, speech.canReviewEarly, !LiveRevision.hasFollowup(words) else { return false }
        return words.trimmed.last.map { "。！!".contains($0) } == true &&
            ViewRequirement(words)?.singleScreen == true
    }
    private let decisions: Bool
    private let measuringSelection: Bool
    private let allowContinuity: Bool
    private let allowActivation: Bool
    // A negotiated connection starts with its own vocabulary. A compatible
    // reader may infer it once, only from a correlated, complete decision.
    private var vocabulary: LiveDecision.Vocabulary?
    private let id: String
    private var seen = Set<String>()
    // A comma or full stop can arrive ahead of the verdict for the
    // preceding word. Only equivalent spellings can share a decision.
    private var equivalentIDs = Set<String>()
    // Some Live peers omit source IDs. Never attach a free-floating
    // decision when another verdict (even on an older turn) could own it.
    private var unanswered = [String:ContinuousClock.Instant]()
    private var overflow:ContinuousClock.Instant?
    // Keep offsets into the live spelling, not a full growing string per
    // syllable. Non-append revisions retire all offsets from the old text.
    private var versions = [String:(length:Int,revision:Int,owner:SpeechDecision.Progress,heard:ContinuousClock.Instant)]()
    private var nextTrim: ContinuousClock.Instant?
    private var prefixDecision: (words: String, revision: Int, plan: Bool, heard: ContinuousClock.Instant)?
    // Retain at most one already scored clause across a split conjunction.
    // The request may move on while the rest of the word is in flight.
    private struct SplitLink {
        let head: String
        let revision: Int
        let owner: SpeechDecision.Progress
        let decision: LiveDecision.Speech?
        let plan: Bool
        let heard: ContinuousClock.Instant
    }
    private var splitLink: SplitLink?
    public var scoredOpening: String? { prefixDecision?.words }
    public var scoredEffort: Bool { prefixDecision?.plan ?? false }
    public var scoredRevision: Int { prefixDecision?.revision ?? 0 }
    package var scoredAt: ContinuousClock.Instant? { prefixDecision?.heard }
    public var awaitingVerdict: Bool { speech.id != nil }
    package var collectingFragment: Bool { speech.collecting || envelope.awaitingCoverage }
    package var hasAssessment: Bool { speech.assessed || prefixDecision != nil || focusRevision != nil }
    package var draftPlanFirst: Bool? {
        guard ready, !closed, !envelope.awaitingCoverage, speech.id?.turn == turn,
              speech.id?.revision == revision, directed == words else { return nil }
        return speech.assessedPlan
    }
    public static let speechLimit = 8000
    public static let chatterLifetime = Duration.seconds(8)

    private mutating func trimUnknown(_ now:ContinuousClock.Instant) {
        if let overflow, overflow.duration(to:now) >= Self.chatterLifetime { self.overflow = nil }
        guard let limit = nextTrim, now >= limit else { return }
        var deadline: ContinuousClock.Instant?
        for (id,received) in unanswered {
            let until = received.advanced(by:Self.chatterLifetime)
            if until <= now {
                unanswered[id] = nil
                versions[id] = nil
                equivalentIDs.remove(id)
            } else {
                deadline = min(deadline ?? until,until)
            }
        }
        nextTrim = deadline
    }

    private mutating func track(_ token:String, now:ContinuousClock.Instant, suppressed: Bool = false) {
        trimUnknown(now)
        if unanswered.count >= 256 {
            overflow = now
            unanswered.removeAll()
            versions.removeAll()
            equivalentIDs.removeAll()
            nextTrim = nil
        }
        if nextTrim == nil { nextTrim = now.advanced(by:Self.chatterLifetime) }
        unanswered[token] = now
        if !suppressed { versions[token] = (words.utf8.count, revision, speech.progress, now) }
    }

    private mutating func source(for verdict:LiveDecision, now:ContinuousClock.Instant) -> String? {
        if let kind = verdict.source_event_type, kind != LiveDecision.transcript { return nil }
        if let token = verdict.source_event_id {
            guard !token.isEmpty else { return nil }
            if token != latest { trimUnknown(now) }
            unanswered.removeValue(forKey:token)
            return token
        }
        trimUnknown(now)
        guard overflow == nil, let latest, unanswered[latest] != nil,
              unanswered.keys.allSatisfy({ $0 == latest || equivalentIDs.contains($0) })
        else { return nil }
        unanswered.removeAll()
        return latest
    }

    // A late verdict owns just its intact first clause. The new
    // decision remains outstanding, even while that clause is running.
    public mutating func takeScoredOpening(for number:Int, words text:String) -> Bool {
        guard ready, !closed, turn == number, let prefix = scoredOpening, prefix == text,
              admittedPrefix == nil, latest != nil || speech.collecting, words.hasPrefix(prefix),
              speech.canClaimPrefix(prefix) else { return false }
        prefixDecision = nil
        splitLink = nil
        committed = prefix
        envelope.admit(prefix,owner:speech.progress.task)
        admittedPrefix = prefix
        return true
    }
    private var latest: String? { speech.waiting }
    public private(set) var addressedDraft = false
    public private(set) var scores: VoiceLog.Scores?
    private var end: Int?
    private var lastTimedEnd: Int?
    private var turn = 0, revision = 0
    private var motionOwner: SpeechDecision.Progress?
    // Numeric-only deltas for this event. No audio, text or remote IDs.
    package private(set) var assessedRevision: Int?
    package var spellingRevision: Int { revision }
    package var sourceLength: Int { envelope.raw.count }
    package var draftLength: Int { words.count }
    package var draftSpelling: String { words }
    package var admittedLength: Int { committed.count }
    package var waitingOnCoverage: Bool { modelStream ? timeline.invalid : envelope.awaitingCoverage }
    // Source media time only. Never substitute arrival or a later syllable.
    package var heardSpan:TimeInterval? {
        guard let start = turnStartMS, let end, start >= 0, end > start else { return nil }
        return Double(end-start)/1000
    }
    package private(set) var turnStartMS: Int?
    package private(set) var turnOnset: TimeInterval?
    private var quiet = true
    static func handbackPause(stopping: Bool) -> Duration {
        SpeechRechecks.quiet + (stopping ? SpeechRechecks.first : .zero)
    }
    private struct Handback {
        let at: ContinuousClock.Instant
        let uptime: TimeInterval
        let stopping: Bool
        var interrupted: ContinuousClock.Instant?

        func accepts(_ now: ContinuousClock.Instant, onset: TimeInterval?, mediaGap: Int?) -> Bool {
            guard now >= at else { return false }
            // A delayed transcript with contiguous source audio is still
            // the old utterance even after a long transport stall.
            if let mediaGap, mediaGap <= SpeechRechecks.quietMS { return false }
            if let onset {
                guard uptime.isFinite, onset.isFinite, onset > uptime else { return false }
                // Both a distinct recording interval and a fresh local run
                // can establish a restart sooner than the untimed fallback.
                if mediaGap != nil {
                    let elapsed = Duration.seconds(min(12, onset - uptime))
                    return elapsed <= at.duration(to: now)
                        && elapsed >= (stopping ? SpeechRechecks.first : SpeechRechecks.first / 2)
                }
            }
            // With no matching local onset, a pause must also be visible on
            // the arrival clock. A blocked word restarts that quiet check.
            guard at.duration(to: now) >= LiveOperator.handbackPause(stopping: stopping) else { return false }
            return interrupted.map { $0.duration(to: now) >= SpeechRechecks.quiet } ?? true
        }
    }
    private var handback: Handback?
    public mutating func handBack(now:ContinuousClock.Instant = .now, stopping:Bool = false,
                                  uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        // Repeated user touches cannot downgrade a still-pending stop.
        let stopped = stopping || handback?.stopping == true
        handback = Handback(at: now, uptime: uptime, stopping: stopped)
        lastLookup = nil
        invalidate()
        words = ""
        quiet = true
        turnStartMS = nil
        turnOnset = nil
        scores = nil
    }
    private var closed = false
    private var warnedAt = [String:ContinuousClock.Instant]()
    // Never expose message, param, IDs, or arbitrary server values in UI/logs.
    private mutating func issue(_ data: Data, sessionError: Bool, now: ContinuousClock.Instant) throws -> Effect {
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String:Any]
        let error = body?["error"] as? [String:Any]
        let codes = [error?["code"], error?["type"], body?["code"]].compactMap { $0 as? String }
        var fatal = sessionError || !ready || error?["fatal"] as? Bool == true || body?["fatal"] as? Bool == true ||
            error?["recoverable"] as? Bool == false || body?["recoverable"] as? Bool == false
        let reason: String
        if codes.contains(where: ["invalid_api_key","authentication_error","permission_denied","permission_error","unauthorized"].contains) {
            reason = "密钥或权限无效"; fatal = true
        } else if codes.contains(where: ["insufficient_quota","billing_hard_limit_reached"].contains) {
            reason = "可用额度不足"; fatal = true
        } else if codes.contains(where: ["session_expired","session_closed","session_not_found","session_timeout"].contains) {
            reason = "会话已失效"; fatal = true
        } else if codes.contains("model_not_found") {
            reason = "模型不可用"; fatal = true
        } else if codes.contains(where: ["rate_limit_exceeded","rate_limit_error"].contains) {
            reason = "请求频率受限"
        } else if codes.contains("invalid_request_error") {
            reason = "有一条请求未被接受"
        } else if codes.contains("server_error") {
            reason = "服务端处理出错"
        } else {
            reason = sessionError ? "会话出错" : "返回未分类错误"
        }
        // An error event is not a closed media transport. Coalesce repeated
        // notices but keep the current speech and its request identity.
        if fatal {
            invalidate()
            closed = true
            ready = false
            throw SailError("实时 API " + reason + "，已停止共享。")
        }
        if let last = warnedAt[reason], last.duration(to:now) < .seconds(5) { return .none }
        warnedAt[reason] = now
        // A rejected progress note must not erase a pending speech verdict.
        // Never replay the note or infer a click/approval from the error.
        return .warning("实时 API " + reason + "，仍在通话。")
    }
    private var words = "", caption = ""
    private var captionEnd = -1
    public private(set) var ready = false
    private var admittedPrefix: String?
    // A positively classified verb still waiting for its own object.
    private var argumentHead: String?
    // Addressed but unfinished speech can outlive the short utterance.
    // A declined tail must not be resurrected by the next positive delta.
    private var directed = ""
    private var committed = ""
    private var followsSearchLead = false
    private var carry = ""
    private var burst = ""
    public private(set) var leadingContext = ""

    // Tie a bare annotation to a directed, unspent observation from the
    // preceding breath. Keep the admitted spelling intact for correlation.
    package func resolvingSelection(_ text:String) -> String {
        guard !leadingContext.isEmpty, committed.trimmed == text.trimmed,
              !envelope.awaitingCoverage, repairLink == nil,
              RequestContinuity.refersToSelection(text),
              let subject = ViewRequirement.annotationSubject(leadingContext) else { return text }
        return subject + "，" + text
    }
    // The user may name a topic in one breath and ask for the lookup
    // in the next. Keep a single adjacent referent, not an executable
    // transcript. A second reference cannot renew the lifetime.
    private struct Topic {
        let turn:Int
        let at:ContinuousClock.Instant
        let value:String
    }
    private var topic:Topic?
    private var topicEligible = false
    package private(set) var subjectContext:String?
    private var referencedTopic:String? {
        guard let topic, topic.turn + 1 == turn, let lastInput,
              topic.at.duration(to:lastInput) < Self.chatterLifetime,
              leadingContext.isEmpty, committed.isEmpty, repairLink == nil,
              !speech.isAnswer(words), SpokenSubject.refersToLookup(words),
              SpokenSubject.refersToLookup(envelope.raw) else { return nil }
        return topic.value
    }
    package var pendingLookupReference:Bool {
        quiet && addressedDraft && words == directed && referencedTopic != nil
    }
    // The location has no executable object of its own. The navigator
    // must bind it to the preceding lookup on the exact same task.
    package struct ScopeCorrection {
        let owner:SpeechDecision.Progress
        let location:String
        let key:SpeechDecision.Key
        var confirmed:Bool
    }
    private var lastLookup: (turn:Int, at:ContinuousClock.Instant)?
    private var openVeto = false
    package private(set) var openAdmission:OpenSpeech?

    // The microphone is the only source of the pending words. A hidden
    // rejection, missing interval or detached suffix must not be repaired
    // with a visual model's interpretation of the screen.
    package var openSpeech:OpenSpeech? {
        guard let signal = openReview, !signal.retainOnly else { return nil }
        return signal
    }

    package var openReview:OpenSpeech? {
        // A local continuity vote carries no planning or handoff rights.
        // It can only attest an existing, independently verified target.
        let retaining = modelStream && !quiet && scores != nil
        let vote = retaining || (modelStream && scores != nil && timeline.continuity?.activationOnly == true)
            ? timeline.continuity : nil
        // A withheld decision still belongs to the last spoken fragment.
        // Formatting can follow it without another vote. The public claim
        // below keeps the full revision so a late answer cannot cross it.
        let source = modelStream ? envelope.contentEnd?.revision : revision
        guard ready, !closed, vocabulary == .current, handback == nil, !openVeto,
              !timeline.invalid, !timeline.hasAmendment || vote != nil, !trailingSeparator,
              let owner = speech.progress.task, pendingScope == nil, !envelope.missingSource,
              !envelope.awaitingCoverage, !words.isEmpty, words != committed,
              envelope.coversActive(words),
              committed.isEmpty || words.utf8.starts(with:committed.utf8),
              envelope.turn == turn, envelope.revision == revision,
              let source, let key = speech.openKey(words,revision:source,readOnly:modelStream,continuityOnly:vote != nil),
              key.turn == turn else { return nil }
        // One unscored spelling may use a read-only review if Live is
        // delayed. When Live is responding, an incomplete argument can
        // prepare the picture without buying a new request per syllable.
        let checksTail = modelStream && speech.executing && !speech.answering &&
            timeline.canCheckTail(in:envelope,progress:speech.progress)
        let allowance:Duration
        if checksTail, !quiet, let deadline = continuationAt {
            // Count the time already spent obtaining the keyed verdict.
            // The ordinary input boundary remains independent of this read.
            allowance = max(.zero,ContinuousClock.now.duration(to:deadline))
        } else if modelStream, !quiet, scores == nil, !committed.isEmpty,
                  envelope.intact, envelope.contentEnd?.source != nil {
            allowance = cadence.argumentInterval
        } else { allowance = .zero }
        return OpenSpeech(task:owner,step:speech.progress.step,turn:turn,revision:revision,
                          words:words,prefix:committed,quiet:quiet,awaitingVerdict:modelStream && scores == nil,
                          reviewAllowance:allowance,retainOnly:retaining || vote?.activationOnly == true,checksTail:checksTail,
                          checksDelivery:modelStream && quiet && scores != nil &&
                            timeline.checksDelivery(of:source,progress:speech.progress),continuity:vote)
    }

    // Navigator has matched a completed, idle desktop step. Retire only
    // the quiet source it reviewed. Keep later speech eligible for Live.
    package mutating func retireRepetition(_ reading:OpenTaskReading, for claim:OpenSpeech) -> Bool {
        guard modelStream, claim.quiet, !claim.checksDelivery, !claim.awaitingVerdict,
              claim.step > 0, !claim.prefix.isEmpty, unresolvedSpeech, openSpeech == claim,
              reading.relation == .duplicate, !reading.planFirst, reading.gesture == nil,
              reading.candidate == nil, reading.selection == nil, reading.complete != true,
              !reading.submitEntry, reading.reviewedEffect == nil else { return false }
        invalidate()
        return true
    }

    package func reviewedDelivery(_ reading:OpenTaskReading, for claim:OpenSpeech) -> Bool? {
        guard claim.checksDelivery, claim.quiet, unresolvedSpeech, openSpeech == claim,
              reading.gesture == nil, !reading.planFirst, reading.relation == .incomplete,
              let effect = reading.reviewedEffect else { return nil }
        return effect == .result
    }

    package mutating func acceptOpen(_ reading:OpenTaskReading, for claim:OpenSpeech) -> Effect {
        // A speculative reading may supply a verified location after
        // admission. It never grants scope to a new unscored argument.
        guard !claim.checksDelivery, reading.reviewedEffect == nil,
              let current = openSpeech, current.sameSource(claim),
              let lastInput, lastInput.duration(to:.now) < Self.chatterLifetime else { return .none }
        if modelStream, current.checksTail, current.quiet, claim.quiet, !claim.awaitingVerdict,
           reading.relation == .aside, reading.complete == false, reading.gesture == nil,
           speech.permitsModelRequest, speech.executing, !speech.answering {
            // A withdrawn or incidental suffix cannot release a proposal
            // for the prefix. Use the normal hold and keep its receipts.
            timeline.close(through:revision)
            openVeto = true
            planningSignal = nil
            addressedDraft = false
            refusal = .interrupted
            routingReason = "tailDeclined"
            speech.receive(.clear)
            return .declined(turn)
        }
        guard reading.relation == .extend || reading.relation == .correct else { return .none }
        if modelStream {
            if current.checksTail, current.quiet, claim.quiet, !claim.awaitingVerdict,
               !withdrawsActiveTask, speech.permitsModelRequest, speech.executing, !speech.answering,
               let (request,signal) = timeline.confirmTail(in:envelope,progress:speech.progress,
                                                           reading:reading,at:.now) {
                routingReason = timeline.reason
                openRoute = reading.route
                return publishRequest(request,signal:signal,planFirst:reading.planFirst)
            }
            // Navigator has staged the matching read-only locator. The
            // transcript token stays available for a late keyed verdict.
            routingReason = "contextPrepared"
            return .prepare(turn,words)
        }
        guard speech.acceptsOpen(words,revision:revision,change:reading.relation == .correct) else { return .none }
        // A second semantic assessment can establish continuity, never
        // accelerate an open argument, repair, or an unaddressed new turn.
        if !quiet {
            guard !committed.isEmpty, reading.relation == .extend,
                  !speech.holdingArgument, LiveRevision.ownsStep(committed,in:words),
                  speech.hasDirectAssessment || (reading.gesture != nil && speech.permitsOpenHead(words))
            else { return .none }
        }
        guard scores == nil || (scores?.addressed ?? 0) >= SpeechDecision.audienceFloor else { return .none }
        let effect = admitted(think:reading.planFirst || speech.assessedPlan == true)
        if case .admit = effect {
            openAdmission = current
            openRoute = reading.route
        }
        return effect
    }
    private var pendingScope:ScopeCorrection?
    package private(set) var admittedScope:ScopeCorrection?

    private mutating func finishScope() -> Effect {
        guard quiet, let scope = pendingScope, scope.confirmed,
              scope.owner == speech.progress, scope.key == speech.collectingID,
              scope.key.turn == turn, scope.key.revision == revision else { return .none }
        let accepted = admitted(think:true)
        if case .admit = accepted { admittedScope = scope }
        return accepted
    }

    // A rejected interjection is not part of the goal. Carry only a
    // relationship, never the text, through the next adjacent noun.
    private var repairLink:(owner:UUID,cue:RepairCue)?
    package var repairOwner:UUID? { repairLink?.owner }
    /// A bare retraction or a low-confidence noun is context only. Expose
    /// a stronger link solely for the admitted replacement after a separate
    /// connective, while the original task still owns the speech context.
    package var explicitReplacementOwner:UUID? {
        guard let link = repairLink, link.cue == .connective, link.owner == speech.progress.task,
              leadingContext.isEmpty, let scores,
              scores.addressed >= SpeechDecision.audienceFloor,
              scores.actionable >= SpeechDecision.audienceFloor else { return nil }
        return link.owner
    }
    private enum RepairCue {
        case marker, connective

        static func parse(_ raw:String, following:Self?) -> Self? {
            guard raw.count <= 12, !raw.hasAny(["？","?","「","“","”","」"]) else { return nil }
            let w = raw.normalized.trimmingCharacters(in:SpeechLexicon.edge)
            if following == .marker && ["是","就","就是","应该是","我是说","我说的是"].contains(w) {
                return .connective
            }
            guard w.captures(#"(?:噢|哦|呃|哎|啊|诶|嗯)(?:不|不对|不是)|(?:不对|说错了|我说错了|不是这个)(?:[,，]?(?:是|就|就是|应该是))?"#) != nil
            else { return nil }
            return .marker
        }
    }
    // If the latest delta was refused, rewind to the last directed
    // position. This is text context only, never permission to act.
    private struct SpellingRemainder {
        let text: String
        let task: UUID?
        let isBrake: Bool
        var possibleSubject:String?
        var requestPrefix:String?
        var prefixEnd:Int?
        var prefixAt:ContinuousClock.Instant?
        var repair:RepairCue?
    }
    private var resumeSpelling: SpellingRemainder?
    private var unfinishedSpeech: String {
        guard !envelope.awaitingCoverage, !directed.isEmpty, directed.hasPrefix(committed) else { return "" }
        return String(directed.dropFirst(committed.count)).trimmed
    }
    public init(id: String, decisions: Bool = true, afterTurn:Int = 0, currentProtocol: Bool = false,
                planningPercent:Int = 70, measuringSelection:Bool = false, allowContinuity:Bool = true,
                allowActivation:Bool = false) {
        self.measuringSelection = currentProtocol && decisions && measuringSelection
        self.allowContinuity = currentProtocol && decisions && allowContinuity && !measuringSelection
        self.allowActivation = self.allowContinuity && allowActivation
        speech.planningFloor = Double(min(100,max(50,planningPercent))) / 100
        vocabulary = currentProtocol ? .current : nil
        turn = max(0,afterTurn)
        self.id = id
        self.decisions = decisions
    }

    private mutating func admitted(think: Bool, proactive: ContinuousClock.Instant? = nil) -> Effect {
        guard !envelope.awaitingCoverage, vocabulary != .current || !envelope.missingSource else { return .none }
        let context = leadingContext
        let repair = repairLink
        let reference = referencedTopic
        let evidence = topicEligible && context.isEmpty && repair == nil && !speech.isAnswer(words)
            && (committed.isEmpty || (topic?.turn == turn && words.hasPrefix(committed)))
            ? SpokenSubject.topic(in:envelope.raw,endingWith:words) : nil
        let signal = planningSignal
        let continuation = signal?.revision == .supplement ? openSpeech : nil
        if signal?.revision == .supplement && continuation == nil {
            routingReason = "needsContext"
            return .review(turn,revision,words,true)
        }
        invalidate()
        planningSignal = signal
        openAdmission = continuation
        if let evidence, let lastInput {
            topic = Topic(turn:turn,at:lastInput,value:evidence)
            topicEligible = true
        }
        subjectContext = evidence ?? reference
        activeDecisionAt = proactive
        leadingContext = context
        if repair != nil, context.isEmpty, SpeechAct(words) == .request, !Boundary.sensitive(words),
           !LiveRevision.literal(words), !ConversationCue.cutsLiveInput(words) {
            repairLink = repair
        }
        addressedDraft = true
        admittedPrefix = words
        committed = words
        if let lastInput, vocabulary == .current, SearchSurface.unqualified(words) {
            lastLookup = (turn,lastInput)
        } else { lastLookup = nil }
        motionOwner = nil
        envelope.admit(words,owner:speech.progress.task)
        if SpokenContinuation.slot(words) != nil { argumentHead = words }
        return .admit(turn, revision, words, think || subjectContext != nil)
    }

    /// The old two-score protocol inferred a continuation from a pause.
    /// A staged session always needs the verdict for the new spelling.
    public mutating func lookAfterPause(for number: Int) -> Effect {
        guard vocabulary == .legacy, number == turn, ready, !closed, !speech.holdingArgument,
              latest != nil, let admittedPrefix,
              LiveRevision.continues(words, after:admittedPrefix),
              LiveRevision.compare(words, after:admittedPrefix) == .replaced,
              speech.canFinishSpelling(words)
        else { return .none }
        return admitted(think:true)
    }

    /// A directed fragment may already identify a complete, reversible
    /// opening. Never promote a refusal, a timer, or a superseded spelling.
    public var canOfferOpening: Bool {
        ready && !closed && !quiet && addressedDraft && (vocabulary != .current || modelReady) &&
            (speech.canOfferOpening || (focusRevision != nil && focusRevision == speech.id))
    }

    // A collecting verdict has no general admission key. Keep a single
    // token until the browser accepts focus or another event arrives.
    package var hasSearchLead: Bool {
        ready && !closed && !quiet && committed.isEmpty &&
            focusRevision != nil && focusRevision == speech.collectingID
    }

    package mutating func focusedLead(for number:Int, words text:String) -> Effect {
        guard hasSearchLead, turn == number, words.utf8.elementsEqual(text.utf8) else { return .none }
        return admitted(think:false,proactive:activeDecisionAt)
    }

    /// A longer spelling of the same search lead settles the pending
    /// revision. No second shortcut is needed, even after the trip ends.
    package mutating func refreshFocusedSearch(for number: Int, words text: String) -> Effect {
        guard ready, !closed, turn == number, speech.canOfferOpening, text == words,
              !committed.isEmpty, SpokenContinuation.opensSearchField(committed),
              SpokenContinuation.opensSearchField(text) else { return .none }
        return admitted(think: false)
    }

    public mutating func takeOpening(for number: Int, words text: String) -> Effect {
        guard canOfferOpening, number == turn, words == text else { return .none }
        return admitted(think:false,proactive:activeDecisionAt)
    }

    /// Visual questions omit the wake word. Recheck the original spelling
    /// against the conversation before claiming both sides in one turn.
    public mutating func claimVisual(_ opening: VisualOpening, for question: DuplexConversation.ScreenQuestion,
                                     turn number: Int, conversation: inout DuplexConversation?) -> Bool {
        guard canOfferOpening, number == turn,
              let current = conversation?.screenQuestion(words, mode: .automatic),
              current.words.utf8.elementsEqual(question.words.utf8),
              conversation?.admitVisual(opening, for: question) == true else { return false }
        _ = admitted(think: false)
        return true
    }

    // An addressed request can get another look even below the immediate
    // threshold. Never turn an unscored change or an explicit wait into input.
    /// A worker that has consumed its input may pull the most recent
    /// *explicit* continuation. Repeated ready scores for a growing
    /// argument cannot use this path, even with a waiting worker.
    package mutating func takeContinuation(for task:UUID, turn number:Int, planningOnly:Bool = false) -> Effect {
        guard modelStream, number == turn, speech.progress.task == task,
              timeline.hasContinuation(for:task) else { return .none }
        return releaseAmendment(preview:planningOnly ? .worker : nil)
    }

    @MainActor package mutating func resumeWorker(for task:UUID, turn number:Int, model:ModelPlanner) -> Effect {
        let replacement = model.plans.boundaryRevision
        model.plans.boundaryRevision = nil
        if let replacement {
            let pending = speech.progress.step == 0 ? pendingFirst : pendingProgress
            guard replacement == pending, replacement.task == task, turn == number,
                  !quiet, !speech.answering, speech.executing, speech.progress.task == task,
                  speech.progress.step == replacement.step, model.isPrivateSession, !envelope.awaitingCoverage,
                  let (_, signal) = timeline.coveredAmendment(turn:turn,span:envelope,now:.now),
                  signal.stage == .ready,
                  signal.revision == nil || (replacement.step > 0 && signal.revision == .independent),
                  signal.ready(at:speech.planningFloor) else { return .none }
            return releaseAmendment(preview:.worker)
        }
        return takeContinuation(for:task,turn:number)
    }

    /// Advance one scored revision in the foreground queue. This only
    /// starts planning. The input boundary must still attest this turn.
    @MainActor package mutating func planAmendment(for task:UUID,model:ModelPlanner,planning:Bool,
                                                  reviewCorrection:Bool = false) -> Effect {
        guard ready, !closed, !quiet, modelStream, !openVeto, handback == nil,
              speech.permitsModelRequest, speech.executing, !speech.answering,
              speech.progress.task == task, speech.progress.step == 0, model.isPrivateSession,
              let (next,signal) = timeline.coveredAmendment(turn:turn,span:envelope,now:.now),
              next.task == task else { return .none }
        // A decision conflict can be reviewed during the pause. Do not
        // release its action until the same voice boundary is confirmed.
        if next.checksCompletion, signal.revision == .unchanged {
            return releaseAmendment(preview:.worker)
        }
        if reviewCorrection, !planning, signal.revision == .refining,
           timeline.canReviewCorrection(next,for:task) {
            return releaseAmendment(preview:.worker)
        }
        guard planning, signal.stage == .ready, signal.revision == nil,
              let scope = model.plans.foreground, scope.task == task,
              model.plans.flights?.canRevise(words,evidence:next,scope:scope) == true else { return .none }
        return releaseAmendment(preview:.worker)
    }

    private mutating func releaseAmendment(preview:SpeechRequest.Preview? = nil, inferredEnd:Bool = false) -> Effect {
        guard ready, !closed, handback == nil, speech.permitsModelRequest, !openVeto,
              let (request, signal) = timeline.finishAmendment(turn:turn,span:envelope,now:.now,
                                                               preview:preview,inferredEnd:inferredEnd)
        else { return .none }
        routingReason = timeline.reason
        return publishRequest(request, signal:signal)
    }

    public mutating func reconsiderSpeech(for number:Int, paused:Bool, localEnd:Bool = false) -> Effect {
        if modelStream {
            guard paused, quiet || localEnd, number == turn else { return .none }
            return releaseAmendment(inferredEnd:!localEnd)
        }
        guard ready, !closed, number == turn, !envelope.awaitingCoverage,
              payloadInterval == nil else { return .none }
        if pendingScope != nil { return finishScope() }
        if !paused, vocabulary == .current, let scores,
           min(scores.addressed,scores.actionable) < speech.planningFloor { return .none }
        // A general early look must not overtake the argument timer of
        // an action already in progress. Explicitly completed clauses do
        // not reach this state.
        if paused, !quiet, speech.revising, speech.holdingArgument, !committed.isEmpty { return .none }
        if paused, directed == words, addressedDraft {
            if speech.hasDeferredPlan,
               case .admit(let plan) = speech.receive(.look(paused:true)) {
                return admitted(think:plan)
            }
            if speech.canUseSelection(words) { return admitted(think:true) }
            if referencedTopic != nil, speech.corroboratedRequest(referencingTopic:true,liveHandoff:false) {
                return admitted(think:true)
            }
            // A resolved correction may still look incomplete to the raw
            // text parser. Ask only the verdict that owns this exact revision.
            if ConversationCue.revisedRequest(words) != nil,
               case .admit(let plan) = speech.receive(.look(paused:true)) {
                return admitted(think:plan)
            }
            if let head = argumentHead, speech.canFinishArgument(words,after:head) {
                return admitted(think:true)
            }
        }
        guard Self.canPreview(words) else {
            // A quiet qualifier can itself be the final noun. A preview
            // cannot issue it, and a missing/unfinished verdict cannot
            // inherit a prior command's authorization.
            if paused, addressedDraft, directed == words, SpokenContinuation.growingRefinement(words),
               !SpokenContinuation.describesPriorNoun(words),
               case .admit(let plan) = speech.receive(.look(paused:true)) {
                return admitted(think:plan)
            }
            return .none
        }
        if paused {
            observedPause = speech.id
            let result = lookAfterPause(for:number)
            if result != .none { return result }
        }
        // New spelling arrived while Luna was still deciding. It can
        // prepare a frame but cannot inherit the preceding input authority.
        if !paused, latest != nil, addressedDraft, admittedPrefix == nil, !quiet,
           let key = speech.id, previewed != key,
           !LiveRevision.literal(words), !LocalIntent.isAsideOrRefusal(words),
           !Boundary.sensitive(words), !ScreenReference.isIncomplete(words) {
            previewed = key
            return .prepare(turn,words)
        }
        guard addressedDraft, case .admit(let plan) = speech.receive(.look(paused: paused)) else { return .none }
        return admitted(think: plan)
    }

    public func unseenClause(for number:Int) -> String? {
        guard ready, !closed, number == turn, latest != nil, !envelope.awaitingCoverage, let admittedPrefix,
              LiveRevision.continues(words,after:admittedPrefix),
              case .added(let tail) = LiveRevision.compare(words,after:admittedPrefix),
              !LocalIntent.isAsideOrRefusal(tail), !LiveRevision.literal(tail),
              !Boundary.sensitive(words), !ScreenReference.isIncomplete(tail) else { return nil }
        return words
    }

    /// A qualifier can finish the object of an admitted visual request
    /// without being an independently executable clause. Only use this
    /// spelling for a read-only look, on the same task, after the pause.
    package func visualRefinement(for number:Int, task:UUID) -> String? {
        // A completed assessment consumes its pending event ID. Requiring
        // both would make this branch unreachable.
        guard number == turn, ready, !closed, quiet, !committed.isEmpty,
              speech.canInspectRefinement(for:task), directed == words,
              !speech.needsObject, Self.canPreview(words), leadingContext.isEmpty,
              LiveRevision.continues(words,after:committed),
              LiveRevision.compare(words,after:committed) == .replaced,
              ScreenReference.requestsAnnotation(committed), ScreenReference.requestsAnnotation(words),
              !ConversationCue.cutsLiveInput(words,since:committed) else { return nil }
        return words
    }

    public mutating func cancelObservation() {
        if pending?.transcript == nil { cancelHandoff() }
    }

    package var canExtendBreath:Bool {
        guard !quiet, !closed, ready, !words.isEmpty else { return false }
        let syntax = SpeechSyntax(words)
        return syntax.brake == nil && !syntax.negative && !ConversationCue.requestsPause(words)
            && (addressedDraft || heldConnector || !committed.isEmpty || speech.collecting)
    }
    // A correction without its own complete replacement has no authority.
    // Report it once after the final pause, while still accepting new audio.
    package var unreviewedTail: Bool {
        guard ready, !closed, !words.isEmpty, words != committed else { return false }
        return envelope.awaitingCoverage || speech.collecting || speech.id != nil || waitingForRepair
    }
    package var waitingForRepair:Bool {
        guard !closed, ready, quiet, !words.isEmpty, committed != words,
              !speech.isAnswer(words), !Boundary.sensitive(words),
              speech.id != nil || speech.collecting || resumeSpelling?.isBrake == true else { return false }
        let parsed = SpeechSyntax(SpeechLexicon.controlSpelling(words))
        guard !parsed.reported, !parsed.negative, !parsed.incompleteQuote, parsed.brake != nil else { return false }
        return !parsed.replacement || speech.needsObject
    }
    public mutating func markQuiet() { quiet = true }
    public mutating func cancelHandoff() { pending = nil; displaced = nil }
    // Expire the decision token independently of the short-lived, directed
    // context. A takeover or explicit rejection always clears both.
    public mutating func expireSpeechToken() {
        let fragment = unfinishedSpeech
        let context = leadingContext
        invalidate()
        directed = fragment
        leadingContext = context
    }
    private func possibleExtension(of head:String) -> Bool {
        ExecutionFeatures.reconnectSpeech && !head.isEmpty && words.hasPrefix(head) &&
            SpokenSubject.unfinishedValue(words,in:envelope.raw,following:head)
    }

    private mutating func declineTail(preservingHead:Bool = false, possibleSubject:String? = nil) {
        let kept = committed
        let link = words.hasPrefix(kept) && SpeechEnvelope.linking(String(words.dropFirst(kept.count)))
        let checkpoint = preservingHead && (kept.isEmpty || link || possibleExtension(of:kept)) ? words :
            (directed != words && directed.hasPrefix(kept) ? directed : kept)
        // Keep the grammatical scope of a rejected interruption within
        // this breath. Dropping a negator turns its verb into a command.
        // Never restore an earlier positive instruction from a declined tail.
        let scope = SpeechLexicon.controlSpelling(words)
        let syntax = SpeechSyntax(scope)
        let fragment = syntax.brake.flatMap { range -> String? in
            // A spoken correction just outside a closed quote is still
            // operative. Carry the brake only, never the rejected value.
            guard !syntax.replacement, !syntax.reported, !syntax.incompleteQuote else { return nil }
            return String(scope[range.lowerBound...])
        }
        let previousEnvelope = envelope
        let previousMotion = motionOwner
        // A classifier may reject a packet ending midway through a
        // function word. Keep only the incomplete prefix, never an action
        // or object. Its complement must come from adjacent audio.
        let prefix = kept.isEmpty && checkpoint.isEmpty && fragment == nil && vocabulary == .current
            ? SpokenContinuation.requestPrefix(words) : nil
        var retainedEnvelope = previousEnvelope
        if kept.isEmpty, checkpoint.isEmpty, fragment == nil, !syntax.negative, !syntax.reported,
           !syntax.incompleteQuote, !preservingHead {
            retainedEnvelope.excludeGreeting(words,retaining:prefix)
        }
        let priorSelection = preservingHead && fragment == nil && kept.isEmpty && SpokenContinuation.preamble(words)
            ? ViewRequirement.annotationSubject(leadingContext) : nil
        let previousTopic = topic
        let eligible = topicEligible
        invalidate()
        // A single packet verdict retires its action, not the whole
        // acoustic segment. Explicit breaks still clear the referent.
        if fragment == nil, !syntax.negative, !syntax.reported, !syntax.incompleteQuote {
            topicEligible = eligible
            topic = previousTopic
            motionOwner = previousMotion
        }
        envelope = retainedEnvelope
        if let priorSelection { leadingContext = priorSelection }
        if !preservingHead || fragment != nil { envelope.retire() }
        committed = kept
        resumeSpelling = SpellingRemainder(text: fragment ?? checkpoint, task: speech.progress.task,
                                         isBrake: fragment != nil,
                                         possibleSubject:fragment == nil && kept.isEmpty ? possibleSubject : nil,
                                         requestPrefix:prefix,prefixEnd:end,prefixAt:lastInput)
    }
    public mutating func invalidate() {
        timeline.close(through:revision)
        planningSignal = nil
        openRoute = nil
        pendingScope = nil
        admittedScope = nil
        openAdmission = nil
        openVeto = false
        motionOwner = nil
        topic = nil
        subjectContext = nil
        topicEligible = false
        followsSearchLead = false
        envelope.retire()
        observedPause = nil
        previewed = nil
        directed = ""
        leadingContext = ""
        repairLink = nil
        carry = ""
        burst = ""
        committed = ""
        argumentHead = nil
        resumeSpelling = nil
        admittedPrefix = nil
        equivalentIDs.removeAll()
        versions.removeAll()
        prefixDecision = nil
        splitLink = nil
        focusRevision = nil
        activeDecisionAt = nil
        addressedDraft = false
        speech.receive(.clear)
        cancelHandoff()
    }
    // Live may finish a previously addressed, low-actionability turn.
    // Timeout alone never promotes unjudged speech.
    public mutating func expire(_ id: String, now: ContinuousClock.Instant = .now, allowSpeech: Bool = false) -> Effect {
        guard let pending, pending.id == id, now >= pending.deadline else { return .none }
        self.pending = nil
        if let expiry = pending.speechExpiry, now >= expiry { return .none }
        if pending.transcript == nil { visualPace.missed() } else { speechPace.missed() }
        return fallback(for: pending, allowSpeech: allowSpeech)
    }

    private mutating func fallback(for handoff: Pending, allowSpeech: Bool) -> Effect {
        guard let key = handoff.transcript else { return .observe(planFirst: false) }
        guard allowSpeech, key == speech.id, speech.assessed else { return .none }
        return reconsiderSpeech(for: key.turn, paused: false)
    }

    // The keyed assessment can arrive before the proactive notification.
    // Bind the notification to that exact outstanding spelling, even if
    // the original transcript token has already been consumed.
    private var canPairHandoff:Bool {
        guard vocabulary == .current, payloadInterval == nil, addressedDraft, words == directed,
              committed.isEmpty, leadingContext.isEmpty, repairLink == nil,
              let key = speech.id, key.turn == turn, key.revision == revision,
              !LiveRevision.literal(words), !ConversationCue.cutsLiveInput(words) else { return false }
        return speech.corroboratedRequest(referencingTopic:referencedTopic != nil,liveHandoff:true)
    }

    private mutating func prepareNotifiedStep(at now:ContinuousClock.Instant) -> Effect {
        guard modelStream, !quiet, speech.executing, !speech.answering,
              timeline.canPrepare(speech.progress,span:envelope,at:now) else { return .none }
        // Planning still uses the keyed verdict. Never treat a delegation
        // as the end of speech or approval to send the stored action.
        return releaseAmendment(preview:.notified)
    }

    private mutating func resolve(_ verdict: LiveDecision, now: ContinuousClock.Instant) -> Effect {
        if modelStream, timeline.receiveNotice(verdict,at:now) {
            return prepareNotifiedStep(at:now)
        }
        guard let id = verdict.delegation_id, verdict.source_event_id == nil, verdict.source_event_type == nil,
              let started = pending?.unanswered.removeValue(forKey:id), let handoff = pending else { return .none }
        if handoff.unanswered.isEmpty { pending = nil }
        if let expiry = handoff.speechExpiry, now >= expiry { return .none }
        guard let answer = verdict.delegation, vocabulary == nil || answer.vocabulary == vocabulary else { return .none }
        vocabulary = answer.vocabulary
        let plan: Bool
        let wait: Bool
        switch answer {
        case .target(.hold): return .none
        case .target(.spokenStep), .target(.spokenGoal):
            // A delegation is a wake-up hint. It has no two-score source.
            if modelStream { return .none }
            guard let anchor = handoff.anchor, let key = handoff.transcript,
                  now < handoff.deadline, key.turn == turn, anchor.owner == speech.progress else { return .none }
            speechPace.record(started.duration(to:now))
            if let scope = pendingScope, key == scope.key, anchor.revision == revision,
               anchor.words.utf8.elementsEqual(words.utf8), scope.owner == anchor.owner {
                pendingScope?.confirmed = true
                return finishScope()
            }
            if case .target(.spokenGoal) = answer { plan = true } else { plan = false }
            if key == speech.id, anchor.revision == revision, anchor.span == .whole,
               anchor.words.utf8.elementsEqual(words.utf8), canPairHandoff {
                return admitted(think:true,proactive:anchor.heard)
            }
            let result = startSpoken(anchor, key:key, plan:plan)
            if result != .none || splitLink?.revision == anchor.revision { pending = nil }
            return result
        case .target(.pageReady), .target(.pageReview):
            guard handoff.transcript == nil else { return .none }
            if case .target(.pageReview) = answer { plan = true } else { plan = false }
            wait = false
        case .legacy(let oldPlan, let oldWait):
            plan = oldPlan
            wait = oldWait
        }
        let elapsed = started.duration(to:now)
        if handoff.transcript == nil {
            if now >= handoff.deadline { visualPace.missed() } else { visualPace.record(elapsed) }
        } else if handoff.transcript == speech.id {
            if now >= handoff.deadline { speechPace.missed() } else { speechPace.record(elapsed) }
        }
        // A visual refusal remains passive even when delivered after timeout.
        // For directed speech it changes effort, not the address decision.
        if wait && handoff.transcript == nil { return .none }
        if wait || now >= handoff.deadline {
            return fallback(for: handoff, allowSpeech: true)
        }
        guard let key = handoff.transcript else { return .observe(planFirst:plan) }
        guard key == speech.id, !words.trimmed.isEmpty,
              case .admit(let acceptedPlan) = speech.receive(.delegation(words, plan: plan))
        else { return .none }
        if case .legacy = answer { scores = nil }
        return admitted(think: acceptedPlan)
    }

    /// A completed voice route and a keyed fragment can arrive in either
    /// order. Both claim the same local revision through admitted() or
    /// takeScoredOpening(). Neither supplies text to the other.
    private mutating func startSpoken(_ anchor: VoiceAnchor, key: SpeechKey, plan: Bool) -> Effect {
        let same = key == speech.id
        guard latest != nil || (!same && speech.collecting && revision > anchor.revision) else { return .none }
        let first: String
        if same {
            guard anchor.revision == revision, anchor.words.utf8.elementsEqual(words.utf8),
                  let usable = speech.spokenStart(words), usable == anchor.span else { return .none }
            switch usable {
            case .whole:
                return admitted(think:plan, proactive:anchor.heard)
            case .focus:
                guard !plan, !quiet, admittedPrefix == nil, leadingContext.isEmpty else { return .none }
                focusRevision = key
                directed = words
                addressedDraft = true
                activeDecisionAt = anchor.heard
                return .prepare(turn,words)
            case .opening(let head):
                first = head
            }
        } else {
            guard admittedPrefix == nil, committed.isEmpty, leadingContext.isEmpty else { return .none }
            switch anchor.continuation(in:words) {
            case .partialLink:
                guard speech.canClaimPrefix(anchor.words,reversibleOnly:true) else { return .none }
                splitLink = SplitLink(head:anchor.words,revision:anchor.revision,owner:anchor.owner,
                                      decision:nil,plan:plan,heard:anchor.heard)
                return .none
            case .independent(let head):
                guard speech.canClaimPrefix(head,reversibleOnly:true) else { return .none }
                first = head
            case nil: return .none
            }
        }
        guard admittedPrefix == nil, committed.isEmpty, leadingContext.isEmpty else { return .none }
        if same {
            speech.closeSpelling()
            directed = first
            addressedDraft = true
            activeDecisionAt = anchor.heard
        }
        prefixDecision = (first, anchor.revision, plan, anchor.heard)
        return .prepare(turn,first)
    }

    private func handoffAllowance(for key: SpeechKey?, at now: ContinuousClock.Instant) -> Duration {
        guard key != nil else {
            return quiet && speech.waitingForScreen ? visualPace.allowance : Self.handoffWait
        }
        // Never advance a speech timeout ahead of the ordinary safe early
        // look measured from the *latest* word. Typing, input, ambiguous and
        // unjudged requests do not participate in the shorter wait.
        guard speech.hasDirectAssessment, canReviewEarly, let early = rechecks.early, let lastInput else {
            return Self.handoffWait
        }
        let left = now.duration(to:lastInput.advanced(by:early))
        return min(Self.handoffWait, max(speechPace.allowance, left))
    }

    // This is a reason code for a single event, never another authorization.
    package private(set) var routingReason: String?

    private static func hasInterruption(_ text:String) -> Bool {
        let syntax = SpeechSyntax(SpeechLexicon.controlSpelling(text))
        return syntax.negative || syntax.brake != nil || syntax.replacement
    }

    /// One decision path for automatic, keyed Live sessions. An offer is
    /// planning evidence only. The executor rechecks the full dependency
    /// and the target immediately before committing a side effect.
    private mutating func modelDecision(_ verdict: LiveDecision, signal: LiveDecision.Speech?,
                                        now: ContinuousClock.Instant, automatic: Bool) -> Effect {
        guard verdict.source_event_type == nil || verdict.source_event_type == LiveDecision.transcript,
              let source = verdict.source_event_id, !source.isEmpty else { return .none }
        guard timeline.known(source) else {
            guard automatic, signal != nil, handback == nil, speech.permitsModelRequest else { return .none }
            timeline.deferDecision(verdict,turn:quiet ? turn + 1 : turn,now:now)
            routingReason = timeline.reason
            return .none
        }
        guard let item = envelope.fragment(source), item.assessedThrough == nil else {
            routingReason = "retiredSource"
            return .none
        }
        assessedRevision = item.revision
        envelope.assessed(source,signal:signal)
        unanswered[source] = nil
        versions[source] = nil
        let control = SpeechLexicon.controlSpelling(words)
        let syntax = SpeechSyntax(control)
        let refused = LocalIntent.explicitRefusal(words)
        let explicitRefusal = syntax.reported || syntax.negative || refused
        let replacement = ConversationCue.hasReplacement(words)
        let brake = !speech.answering && (explicitRefusal || syntax.brake != nil) && !replacement
        // A brake with a new clause can refer to a prior task in terms
        // the local grammar does not know. Require an addressed, ready
        // verdict AND a separate, grounded correction before planning it.
        let repair = brake && !explicitRefusal && speech.progress.task != nil &&
            signal?.revision != .observation && signal?.ready(at:speech.planningFloor) == true &&
            syntax.brake.map { control[$0.upperBound...].contains { !$0.isWhitespace && !$0.isPunctuation } } == true
        let correction = signal?.revision == .refining ||
            (signal?.stage == .unfinished && signal?.revision == nil && syntax.brake != nil)
        let mayReviewCorrection = speech.executing ||
            (speech.progress.task == nil && committed.isEmpty && replacement)
        let correctionStart = correction && mayReviewCorrection && !speech.answering &&
            !explicitRefusal && words.utf8.starts(with:committed.utf8) &&
            words.utf8.count > committed.utf8.count ? committed.utf8.count : nil
        let withdrawn = (brake && !repair && correctionStart == nil) || ConversationCue.recognize(words) == .stop
        // A complete pause must stop delivery. In a new, unbound turn
        // the same token may later be part of a longer sentence. Only a
        // current, explicit first-step vote can request clarification of
        // that conflict. Never apply the vote to an active or paused task.
        let pause = ConversationCue.requestsPause(words)
        let checksPause = withdrawn && !pause && !refused && !syntax.reported && !speech.answering &&
            committed.isEmpty && speech.progress.task == nil && signal?.stage == .ready &&
            signal?.revision == nil && signal?.ready(at:speech.planningFloor) == true &&
            (signal?.firstIntact ?? 0) >= speech.planningFloor && !syntax.incompleteQuote &&
            syntax.brake.map { span in
                ConversationCue.recognize(String(control[span])) == .pause &&
                control[..<span.lowerBound].contains { !$0.isWhitespace && !$0.isPunctuation } &&
                control[span.upperBound...].contains { !$0.isWhitespace && !$0.isPunctuation }
            } == true
        let allowed = automatic && speech.permitsModelRequest && (!withdrawn || checksPause) && handback == nil &&
            !words.trimmed.isEmpty && !pause
        // Acknowledgements alone never stand in for a user confirmation.
        // The model may consider the whole phrase once the object arrives.
        let emptyResponse = !speech.answering && (SpokenContinuation.preamble(words) ||
            SpeechLexicon.acknowledgement(words))
        // Keep literal integrity and acknowledgements as execution
        // constraints. Do not apply another parser to a model's route.
        let openQuote = syntax.incompleteQuote
        let quotedOnly = openQuote && control.trimmed.first.map {
            QuoteScanner.pairs[$0] != nil || QuoteScanner.pairs.values.contains($0)
        } == true
        let pendingArgument = (openQuote && (quotedOnly || speech.answering || explicitRefusal || brake)) ||
            (!speech.answering && SpeechLexicon.acknowledgement(words))
        // Picking a tool does not supply a missing target. An address
        // alone may prepare the surface but cannot occupy an intent.
        let opening = signal?.revision == nil && signal?.stage == .ready && !speech.answering && committed.isEmpty
        let provisional = opening && (emptyResponse ||
            (signal?.route == .automatic && SpokenContinuation.incompleteHead(words)))
        let directTarget = !speech.answering && !explicitRefusal && !replacement &&
            syntax.brake == nil && !syntax.literal
        let outcome = timeline.assess(signal,source:source,span:envelope,progress:speech.progress,
                                      floor:speech.planningFloor,at:now,canPlan:allowed,
                                      pendingArgument:pendingArgument,openQuote:openQuote,provisional:provisional,paused:quiet,
                                      executing:speech.executing && !speech.answering,completed:speech.completed,
                                      repair:repair,correctionStart:correctionStart,checksPause:checksPause,
                                      applicationNames:directTarget ? speech.applicationNames : [])
        routingReason = timeline.reason
        if case .ignore = outcome { return .none }
        scores = signal?.scores
        openVeto = timeline.veto
        cancelHandoff()
        switch outcome {
        case .ignore: return .none
        case .decline:
            if withdrawn || pause {
                refusal = .interrupted
            } else if allowed, signal?.revision == .unchanged, (signal?.scores.addressed ?? 0) >= speech.planningFloor {
                refusal = .repeated
            } else if allowed, let signal, signal.stage == .background {
                // This stage covers both withdrawals and unrelated speech.
                // A positively addressed veto cannot release a prior worker.
                // Keep its receipts available for a later, explicit revision.
                refusal = signal.scores.addressed >= speech.planningFloor ? .interrupted : .background
            } else {
                refusal = .unverified
            }
            if signal?.stage == .background, committed.isEmpty, emptyResponse {
                envelope.excludeGreeting(words,retaining:SpokenContinuation.requestPrefix(words))
            }
            planningSignal = nil
            addressedDraft = false
            speech.receive(.clear)
            return .declined(turn)
        case .collect:
            planningSignal = nil
            addressedDraft = !openVeto
            speech.withholdSpelling()
            return .none
        case .prepare:
            planningSignal = signal
            addressedDraft = true
            speech.withholdSpelling()
            return .prepare(turn,words)
        case .updated:
            // Keep the target frozen while a cumulative argument is
            // growing. Explicit continue_task remains an immediate offer.
            planningSignal = signal
            addressedDraft = true
            speech.withholdSpelling()
            return prepareNotifiedStep(at:now)
        case .offer(let request):
            return publishRequest(request,signal:signal)
        }
    }

    private mutating func publishRequest(_ request:SpeechRequest, signal:LiveDecision.Speech?, planFirst:Bool = false) -> Effect {
        planningSignal = signal
        addressedDraft = true
        let prefix = committed
        if let owner = request.task, request.purpose == .extend, !speech.answering {
            openAdmission = OpenSpeech(task:owner,step:request.step,turn:turn,revision:revision,
                                       words:words,prefix:prefix,quiet:quiet)
        } else { openAdmission = nil }
        committed = words
        admittedPrefix = words
        directed = words
        envelope.admit(words,owner:speech.progress.task)
        speech.receive(.clear)
        if request.purpose == .resolve || request.correctionStart != nil { return .review(turn,revision,words,true) }
        return .admit(turn,revision,words,planFirst || signal?.planFirst == true)
    }

    // Live may timestamp only the last slice of a multi-syllable delta.
    // Keep a scored remainder on its original clock only while that same
    // microphone run and task are still active. The next bytes still need
    // their own decision. A missing source, pause or takeover always wins.
    private func continuesCapture(_ event:Event, gap:Int, at now:ContinuousClock.Instant,
                                  matches:(TimeInterval,TimeInterval) -> Bool) -> Bool {
        guard gap > SpeechRechecks.quietMS, Duration.milliseconds(gap) < SpeechCadence.associationLimit,
              !quiet, !openVeto, !speech.answering, speech.permitsModelRequest,
              speech.executing || (speech.completed && timeline.answeredOpening == speech.progress),
              timeline.hasScoredRemainder(envelope,progress:speech.progress,at:now),
              event.event_id != nil, let onset = turnOnset, let origin = turnStartMS,
              let start = event.start_ms, let finish = event.end_ms, finish > start, start > origin
        else { return false }
        return matches(onset,Double(finish-origin)/1000)
    }

    /// For automatic sessions the byte stream is the sole transcript.
    /// Background results retire their own proposal without splicing words.
    private mutating func appendModelSpeech(_ event: Event, delta: String, boundary: Bool, sameCapture:Bool,
                                            now: ContinuousClock.Instant, restarting: Bool,
                                            claimOnset: (Int?) -> TimeInterval?) -> Effect {
        if boundary {
            guard !delta.trimmed.isEmpty else { return .none }
            // Preserve only unbound verdicts for the arriving turn.
            let pending = timeline
            let lastContext = unresolvedSpeech && !Boundary.sensitive(words) &&
                !ConversationHistory.privateContent(words) && !ConversationCue.cutsLiveInput(words) &&
                (lastInput?.duration(to:now) ?? .seconds(10)) < Self.chatterLifetime ? words : ""
            invalidate()
            leadingContext = lastContext
            timeline = pending
            turn += 1
            revision = 0
            turnStartMS = event.start_ms
            if !restarting { turnOnset = claimOnset(event.start_ms) }
        }
        let punctuation = SpeechEnvelope.separator(delta)
        let old = boundary ? "" : words
        guard old.count + delta.count <= Self.speechLimit else {
            invalidateAudio()
            quiet = true
            routingReason = "sourceLimit"
            return .declined(turn)
        }
        revision += 1
        if !boundary { envelope.joinSplitAddress(delta:delta,start:event.start_ms) }
        envelope.append(turn:turn,revision:revision,delta:delta,end:event.end_ms,at:now,
                        source:event.event_id,start:event.start_ms,sameCapture:sameCapture)
        words = envelope.activeSpelling
        timeline.advance(envelope,at:now,task:speech.progress.task)
        cadence.append(start:event.start_ms,end:event.end_ms,at:now,boundary:boundary,punctuation:punctuation)
        if !trailingSeparator { quiet = false }
        end = event.end_ms
        if let end { lastTimedEnd = end }
        lastInput = now
        openAdmission = nil
        if !punctuation {
            cancelHandoff()
            heardAt = speech.progress
            scores = nil
            addressedDraft = false
            planningSignal = nil
            openRoute = nil
            openVeto = false
            speech.receive(.spelling(SpeechKey(turn:turn,revision:revision),event.event_id ?? "",
                                      extending:!committed.isEmpty))
        } else if let source = event.event_id {
            speech.receive(.punctuation(source,sentenceEnd:false))
        }
        if timeline.invalid {
            openVeto = true
            routingReason = timeline.reason
            speech.receive(.clear)
        }
        return .words(turn,words)
    }

    private mutating func route(_ verdict: LiveDecision, now: ContinuousClock.Instant,
                                automaticAfterPause: Bool) -> Effect {
        routingReason = "unbound"
        let result = verdict.speech(planning:decisions,accepting:vocabulary,measuringSelection:measuringSelection,
                                    allowContinuity:allowContinuity,allowActivation:allowActivation)
        if modelStream || (speech.automaticSession && vocabulary == .current && revision == 0) {
            return modelDecision(verdict,signal:result,now:now,automatic:automaticAfterPause || revision == 0)
        }
        // An unkeyed handoff, manual verdict or malformed frame must not
        // consume the only outstanding transcript. A keyed refusal still
        // closes its own spelling so a later reply cannot reverse it.
        // Legacy two-score sessions can infer a single unambiguous source.
        // The current protocol needs a microphone ID. Leave the actual
        // token live for a keyed result or a separately anchored handoff.
        if result?.vocabulary == .current, verdict.source_event_id == nil || envelope.missingSource {
            return .none
        }
        guard result != nil || verdict.source_event_id != nil,
              let source = source(for: verdict, now: now), latest != nil || speech.collecting else { return .none }
        assessedRevision = envelope.fragments.last(where: { $0.source == source })?.revision
        envelope.assessed(source,signal:result)
        if source != latest && !equivalentIDs.contains(source) {
            routingReason = "earlierSpelling"
            guard let prior = versions.removeValue(forKey:source),
                  prior.owner == speech.progress, prior.revision < revision,
                  prior.length <= words.utf8.count,
                  let prefix = String(bytes:words.utf8.prefix(prior.length),encoding:.utf8)
            else { return .none }
            // This result owns the head itself, not just its growing tail.
            // Even a refusal must retire a still-unspent proposal for it.
            if pending?.anchor?.revision == prior.revision { cancelHandoff() }
            if splitLink?.revision == prior.revision { splitLink = nil }
            guard let result else { return .none }
            if result.stage == .background, result.vocabulary == .current,
               prefix.count > committed.count, !SpeechEnvelope.linking(String(prefix.dropFirst(committed.count))),
               !Self.hasInterruption(prefix) {
                // An out-of-order classification of a greeting or filler
                // has no command span to revoke. Never put the first real
                // words behind a coverage gap with an empty object.
                if committed.isEmpty, directed.isEmpty,
                   envelope.completesAddress(head: prefix, revision: prior.revision, spelling: words) ||
                   SpokenContinuation.preamble(prefix) || SpeechLexicon.acknowledgement(prefix) {
                    return .none
                }
                let head = directed.count > committed.count ? directed : committed
                envelope.withhold(after:head,through:prior.revision,progress:speech.progress,signal:result,now:now)
                cancelHandoff()
                prefixDecision = nil
                splitLink = nil
                addressedDraft = false
                return .none
            }
            guard !envelope.awaitingCoverage else { return .none }
            return preparePrefix(prefix, revision:prior.revision, decision:result, heard:prior.heard)
        }
        if let result { vocabulary = result.vocabulary }

        guard latest != nil else { return .none }
        prefixDecision = nil
        versions.removeValue(forKey:source)
        for id in equivalentIDs { versions.removeValue(forKey:id) }
        equivalentIDs.removeAll()
        scores = result?.scores
        openVeto = result == nil || result?.revision == .unchanged || result?.revision == .observation ||
            result?.stage == .background || (result?.scores.addressed ?? 0) < SpeechDecision.audienceFloor
        if automaticAfterPause, let lastLookup, lastLookup.turn + 1 == turn,
           lastLookup.at.duration(to:now) < Self.chatterLifetime,
           let result, speech.canCorrectScope(result), committed.isEmpty, leadingContext.isEmpty,
           !envelope.awaitingCoverage, let key = speech.id, key.revision == revision,
           let place = SpokenSubject.correctedLocation(words) {
            // A refining score alone never authorizes a correction. A
            // separate positive voice route must claim this exact revision.
            speech.withholdSpelling()
            pendingScope = ScopeCorrection(owner:speech.progress,location:place,key:key,
                                           confirmed:result.revision == nil)
            routingReason = "scopeCorrection"
            cancelHandoff()
            addressedDraft = false
            versions.removeAll()
            return finishScope()
        }
        if let result, result.withholdsAction {
            // Preserve the media cursor for the next packet, but retire
            // every older spelling and any unkeyed delegation at this one.
            _ = speech.receive(.verdict(result,words))
            routingReason = result.revision?.rawValue
            cancelHandoff()
            splitLink = nil
            focusRevision = nil
            addressedDraft = false
            versions.removeAll()
            return .none
        }
        let head = directed.count > committed.count ? directed : committed
        let declinedObject = vocabulary == .current && !head.isEmpty && words.hasPrefix(head) && words != head &&
            (result == nil || result?.stage == .background) &&
            !SpeechEnvelope.linking(String(words.dropFirst(head.count))) &&
            !Self.hasInterruption(words)
        if declinedObject || envelope.awaitingCoverage {
            // Hold the original spelling in place. A new final, keyed
            // judgment must cover the whole object before normal scoring.
            if declinedObject {
                envelope.withhold(after:head,through:revision,progress:speech.progress,signal:result,now:now)
            }
            guard let result, envelope.confirm(words,source:source,signal:result,progress:speech.progress,now:now) else {
                routingReason = "awaitingCoverage"
                cancelHandoff()
                splitLink = nil
                addressedDraft = false
                versions.removeAll()
                speech.receive(.clear)
                return .none
            }
        }
        if let result, result.ready(at:speech.planningFloor), !openVeto,
           !envelope.missingSource, envelope.coversActive(words) {
            planningSignal = result
        } else { planningSignal = nil }
        let opening = planningSignal.flatMap { speech.independentLaunch(words,signal:$0) }
        let outcome = speech.receive(.verdict(result, words))
        switch outcome {
        case .none: routingReason = "resolved"
        case .collect: routingReason = "incomplete"
        case .prepare: routingReason = speech.holdingArgument ? "growingArgument" : (speech.needsObject ? "missingObject" : "pendingEvidence")
        case .admit: routingReason = "directed"
        case .decline:
            if let result, SpeechDecision.directed(result) {
                routingReason = SpeechAct(words) == .interruption ? "repairOpen" : "scope"
            } else { routingReason = result == nil ? "invalid" : "notDirected" }
        }
        // A newer unfinished continuation does not veto a separate first
        // step whose own verdict is still crossing the network.
        if !speech.collecting {
            versions.removeAll()
            splitLink = nil
        }
        // A fully identified application is independent of a following
        // incomplete site or search term. Only the prefix owns this score.
        if let opening, admittedPrefix == nil, committed.isEmpty, leadingContext.isEmpty,
           repairLink == nil, automaticAfterPause, let result {
            directed = words
            addressedDraft = true
            prefixDecision = (opening, revision, result.planFirst, lastInput ?? now)
            speech.closeSpelling()
            cancelHandoff()
            return .prepare(turn,opening)
        }
        switch outcome {
        case .none: return .none
        case .decline:
            // A bare repair marker is neither a new task nor a refusal of
            // the following words. Keep syntax for contiguous audio, with
            // the old decision and every outstanding fast path invalidated.
            if automaticAfterPause, let result, SpeechDecision.directed(result),
               !speech.isAnswer(words), SpeechAct(words) == .interruption,
               !Boundary.sensitive(words), !LocalIntent.isAsideOrRefusal(words),
               let cut = SpeechSyntax(words).brake,
               SpeechLexicon.revisions.contains(String(words[cut])),
               !SpeechSyntax(words).reported {
                // Keep a head only for a narrowly scoped query edit.
                // A negation, a new imperative or a detached breath must
                // never re-admit the old action as part of the next request.
                let prefix = words[..<cut.lowerBound]
                let retainLookup = prefix.count <= 480 && !String(prefix).hasAny(SpeechLexicon.brakes) &&
                    SpokenSubject.inRequest(String(prefix))?.isLookup == true &&
                    !LiveRevision.hasFollowup(String(prefix))
                let spelling = retainLookup ? words : String(words[cut.lowerBound...])
                invalidate()
                resumeSpelling = SpellingRemainder(text:spelling,task:speech.progress.task,isBrake:true)
                routingReason = "repairPending"
                return .none
            }
            let subject = result?.stage == .background && (result?.scores.addressed ?? 0) >= 0.9 &&
                !directed.isEmpty && words.hasPrefix(directed) && SpokenContinuation.possibleSetting(words)
            let cue = automaticAfterPause && committed.isEmpty && speech.progress.task != nil &&
                result?.stage == .background && (result?.scores.addressed ?? 0) >= SpeechDecision.audienceFloor
                ? RepairCue.parse(words,following:repairLink?.cue) : nil
            let connector = result?.stage == .background && words.hasPrefix(committed)
                && SpeechEnvelope.linking(String(words.dropFirst(committed.count)))
            let pendingNoun = automaticAfterPause && topicEligible &&
                (committed.isEmpty || possibleExtension(of:committed)) &&
                leadingContext.isEmpty && repairLink == nil && !speech.isAnswer(words) &&
                result?.vocabulary == .current && result?.stage == .unfinished &&
                ((result?.scores.addressed ?? 1) < SpeechDecision.audienceFloor || ExecutionFeatures.reconnectSpeech) &&
                (SpokenSubject.unfinishedValue(words,in:envelope.raw,following:directed) ||
                 possibleExtension(of:committed))
            if pendingNoun { routingReason = "unfinishedValue" }
            declineTail(preservingHead:pendingNoun || connector || SpeechDecision.grammaticalPrefix(result,text:words),
                        possibleSubject:subject ? words : nil)
            if resumeSpelling?.isBrake == false { resumeSpelling?.repair = cue }
            return .declined(turn)
        case .collect:
            directed = words
            addressedDraft = true
            if pending?.anchor?.continuation(in:words) == nil { cancelHandoff() }
            if automaticAfterPause, !quiet, committed.isEmpty, admittedPrefix == nil,
               leadingContext.isEmpty, repairLink == nil, let result,
               let key = speech.searchLead(words,signal:result) {
                focusRevision = key
                return .prepare(turn,words)
            }
            if automaticAfterPause && quiet && argumentHead != nil {
                return reconsiderSpeech(for:turn,paused:true)
            }
            return .none
        case .admit(let plan):
            // Live may combine deltas, so there may never be a result for
            // the head alone. Never issue the dangling object as a command.
            if admittedPrefix == nil, committed.isEmpty, leadingContext.isEmpty,
               let result, result.stage == .ready || result.stage == .needsPlan,
               let first = LiveRevision.firstBeforeFragment(words),
               speech.canClaimPrefix(first,signal:result,reversibleOnly:true) {
                directed = words
                addressedDraft = true
                prefixDecision = (first, revision, plan, lastInput ?? now)
                speech.closeSpelling()
                cancelHandoff()
                return .prepare(turn,first)
            }
            return admitted(think: plan)
        case .prepare:
            if automaticAfterPause, !speech.holdingArgument, let result, !committed.isEmpty,
               envelope.accepted == committed, speech.mayAttachModifier(words),
               envelope.supplement(words,signal:result,progress:speech.progress,now:now) {
                return admitted(think:result.planFirst)
            }
            admittedPrefix = nil
            directed = words
            addressedDraft = true
            if let result, result.vocabulary == .current, result.scores.actionable >= 0.60,
               SpokenContinuation.slot(words) != nil { argumentHead = words }
            if speech.needsObject && !canPairHandoff { cancelHandoff() }
        }
        // A timer may have fired before the answer arrived.
        if automaticAfterPause && (quiet || (observedPause != nil && observedPause == speech.id)) {
            let effect = reconsiderSpeech(for: turn, paused: true)
            if effect != .none { return effect }
        }
        return .prepare(turn, words)
    }

    // A late answer can prepare its own intact clause. It cannot authorize
    // the tail, change its effort or replace an active trigger.
    private mutating func preparePrefix(_ earlier: String, revision: Int,
                                        decision: LiveDecision.Speech, heard: ContinuousClock.Instant) -> Effect {
        guard decision.vocabulary != .current || decision.ready(at:speech.planningFloor),
              revision > scoredRevision, SpeechDecision.directed(decision), decision.stage != .unfinished, !earlier.isEmpty,
              earlier.count > committed.count, speech.collecting || earlier.count > directed.count,
              !LocalIntent.isAsideOrRefusal(words), !Boundary.sensitive(words) else { return .none }
        if LiveRevision.waitingForLink(after:earlier,in:words) {
            if admittedPrefix == nil, committed.isEmpty, leadingContext.isEmpty,
               decision.stage == .ready || decision.stage == .needsPlan,
               speech.canClaimPrefix(earlier,signal:decision,reversibleOnly:true) {
                splitLink = SplitLink(head:earlier,revision:revision,owner:speech.progress,
                                      decision:decision,plan:decision.planFirst,heard:heard)
            }
            return .none
        }
        guard admittedPrefix == nil, committed.isEmpty, leadingContext.isEmpty,
              !LiveOpening.unfinished(earlier), ConversationCue.recognize(earlier) == nil,
              LiveRevision.permitsLateOpening(earlier,in:words),
              speech.canClaimPrefix(earlier, signal:decision, reversibleOnly:true) else { return .none }
        // A late result cannot direct the active draft or change its score.
        // Pass just the judged spelling to the opener, never to a tail preview.
        prefixDecision = (earlier, revision, decision.planFirst, heard)
        return .prepare(turn,earlier)
    }

    private mutating func resolveSplitLink(at now: ContinuousClock.Instant) {
        guard let candidate = splitLink else { return }
        splitLink = nil
        guard candidate.owner == speech.progress, candidate.heard.duration(to:now) < Self.chatterLifetime,
              admittedPrefix == nil, committed.isEmpty, leadingContext.isEmpty else { return }
        if LiveRevision.waitingForLink(after:candidate.head,in:words) {
            splitLink = candidate
            return
        }
        guard let head = LiveRevision.separatedStep(in:words),
              head.utf8.elementsEqual(LiveRevision.rawHead(candidate.head[...]).utf8),
              speech.canClaimPrefix(head, signal:candidate.decision,reversibleOnly:true) else { return }
        if candidate.decision == nil { activeDecisionAt = candidate.heard }
        prefixDecision = (head, candidate.revision, candidate.plan, candidate.heard)
    }

    public mutating func consume(_ data: Data, now: ContinuousClock.Instant = .now,
                                 automaticAfterPause: Bool = false) throws -> Effect {
        try consume(data, now: now, automaticAfterPause: automaticAfterPause, claimOnset: { _ in nil })
    }

    package mutating func consume(_ data: Data, now: ContinuousClock.Instant = .now,
                                  automaticAfterPause: Bool = false,
                                  matchesCapture: (TimeInterval,TimeInterval) -> Bool = { _,_ in false },
                                  claimOnset: (Int?) -> TimeInterval?) throws -> Effect {
        activeDecisionAt = nil
        focusRevision = nil
        routingReason = nil
        refusal = nil
        assessedRevision = nil
        guard !closed else { return .none }
        guard data.count < 180000, let packet = try? JSONDecoder().decode(Packet.self, from: data) else {
            throw SailError("通话事件格式错误。")
        }
        let e = packet.envelope
        if e.type == LiveDecision.transcript || e.type == "decision.event" {
            do { try PlanSyntax.check(data) }
            catch {
                routingReason = "malformedEvidence"
                if e.type == LiveDecision.transcript { invalidateAudio(); return .declined(turn) }
                return .none
            }
        }
        // Only the microphone transcript and typed verdicts are eligible.
        // Do not serialize packets, captions, auth, screen frames or prompts.
        if let token = e.event_id {
            guard !token.isEmpty, token.count <= 350 else { return .none }
            if e.type == LiveDecision.transcript, let delta = e.delta, vocabulary == .current {
                switch timeline.register(token,text:delta,start:e.start_ms,end:e.end_ms) {
                case .duplicate: return .none
                case .full:
                    throw SailError("本次连接的语音事件已达上限，请重新连线。")
                case .conflict:
                    routingReason = "sourceConflict"
                    guard envelope.fragment(token) != nil else { return .none }
                    invalidateAudio()
                    return .declined(turn)
                case .original: break
                }
            }
            guard seen.count < 2 * SpeechTimeline.connectionLimit else {
                throw SailError("本次连接的事件已达上限，请重新连线。")
            }
            guard seen.insert(token).inserted else { return .none }
        }
        switch e.type {
        case "session.started":
            guard !ready, e.session?.id == id, e.session?.store != true else { throw SailError("实时会话身份不匹配。") }
            ready = true
            return .ready
        case "session.closed":
            ready = false
            invalidate()
            closed = true
            return .stop
        case "error", "session.error":
            return try issue(data, sessionError:e.type == "session.error", now:now)
        default: break
        }
        guard ready else { return .none }
        switch e.type {
        case LiveDecision.transcript, "session.output_transcript.delta":
            guard let delta = e.delta, !delta.isEmpty,
                  (e.start_ms ?? 0) >= 0, (e.end_ms ?? Int.max) >= (e.start_ms ?? 0)
            else { return .none }
            if e.type == "session.output_transcript.delta" {
                if let finish = e.end_ms, finish < captionEnd { return .none }
                if let start = e.start_ms, captionEnd >= 0, start - captionEnd > 1200 { caption = "" }
                if let finish = e.end_ms { captionEnd = finish }
                caption = String((caption + delta).suffix(500))
                return .caption(caption)
            }
            // Correlation uses event IDs. The media clock, when available,
            // describes the recording independently of delivery jitter.
            if let lastTimedEnd, let finish = e.end_ms, finish < lastTimedEnd { return .none }
            // A verdict on the previous utterance, a trailing syllable and
            // a video delegation cannot reacquire control after a real touch.
            let restarting = handback != nil
            if let handback {
                guard delta.count <= Self.speechLimit, delta.contains(where:{ $0.isLetter || $0.isNumber }) else {
                    track(e.event_id ?? UUID().uuidString, now:now, suppressed:true)
                    return .none
                }
                let gap = lastTimedEnd.flatMap { end -> Int? in
                    if let start = e.start_ms { return start - end }
                    // End-only evidence can rule out a pause, never prove one.
                    if let finish = e.end_ms, finish - end <= SpeechRechecks.quietMS { return finish - end }
                    return nil
                }
                // A known tail must not consume a queued onset belonging to
                // a later utterance, even when the previous clock is missing.
                let onset = (gap ?? Int.max) > SpeechRechecks.quietMS ? claimOnset(e.start_ms) : nil
                let brake = ConversationCue.recognize(delta) == .stop
                if brake || !handback.accepts(now, onset: onset, mediaGap: gap) {
                    if let finish = e.end_ms { lastTimedEnd = finish }
                    self.handback?.interrupted = now
                    // Its delayed unkeyed verdict must not attach to the
                    // next command. Never record a recoverable spelling.
                    track(e.event_id ?? UUID().uuidString, now: now, suppressed: true)
                    if brake {
                        // Deliver only the local stop cue. No pending speech
                        // key, forecast or delegation can reuse this turn.
                        turn += 1
                        return .words(turn, delta)
                    }
                    return .none
                }
                turnOnset = onset
                self.handback = nil
            }
            let age = lastInput.map { $0.duration(to:now) } ?? .zero
            // A timer can release a waiting action while the next delta is
            // in transit. Contiguous media still belongs to this utterance,
            // unless control was handed back, sealed, expired or withdrawn.
            let boundary: Bool
            let mediaGap: Int? = end.flatMap { prior in
                guard let finish = e.end_ms, finish > prior, age < Self.chatterLifetime else { return nil }
                if let start = e.start_ms, start >= prior { return start - prior }
                // An end-only clock can prove continuity, not a pause.
                return finish - prior <= SpeechRechecks.quietMS ? finish - prior : nil
            }
            let detachedFragment = !modelStream && speech.collecting && !speech.canJoinAudio && committed.isEmpty
            let detachedRemainder = resumeSpelling.map { $0.task != speech.progress.task } ?? false
            if detachedFragment || detachedRemainder {
                // A task change, review or takeover invalidates the unfinished
                // fragment even when the audio is contiguous.
                boundary = true
            } else if let mediaGap, !words.isEmpty, modelStream || speech.id != nil || speech.canJoinAudio ||
                      !committed.isEmpty || envelope.awaitingCoverage || heldConnector || resumeSpelling?.isBrake == true {
                boundary = mediaGap > SpeechRechecks.quietMS
            } else {
                boundary = quiet || (e.start_ms.flatMap { start in end.map { start - $0 > SpeechRechecks.quietMS } }
                    ?? (age > SpeechRechecks.quiet)) || age >= Self.chatterLifetime
            }
            let sameCapture = boundary && modelStream && automaticAfterPause && !restarting &&
                age < SpeechCadence.associationLimit && !SpeechEnvelope.separator(delta) &&
                mediaGap.map { continuesCapture(e,gap:$0,at:now,matches:matchesCapture) } == true
            if (boundary && !sameCapture) || revision == 0 {
                modelStream = speech.automaticSession && vocabulary == .current
            }
            if modelStream {
                return appendModelSpeech(e,delta:delta,boundary:boundary && !sameCapture,sameCapture:sameCapture,now:now,
                                         restarting:restarting,claimOnset:claimOnset)
            }
            let punctuation = !boundary && !words.trimmed.isEmpty &&
                !LiveRevision.literal(words) && delta.allSatisfy { $0 == " " || "，,。".contains($0) }
            if boundary && delta.trimmed.isEmpty {
                track(e.event_id ?? UUID().uuidString, now:now, suppressed:true)
                return .none
            }
            if !punctuation {
                equivalentIDs.removeAll()
                // Only an unjudged voice proposal can still own an earlier
                // clause. A legacy effort hint belongs to its exact words.
                if pending?.anchor == nil || vocabulary == .legacy || speech.assessed { cancelHandoff() }
            }
            var contribution = delta
            let mediaAge = (e.start_ms ?? 0) - (end ?? 0)
            if !punctuation {
                observedPause = nil
                heardAt = speech.progress
            }
            cadence.append(start:e.start_ms, end:e.end_ms, at:now, boundary:boundary, punctuation:punctuation)
            lastInput = now
            quiet = false
            if boundary {
                let previous = unfinishedSpeech
                let context = leadingContext
                // A locally closed turn can still have a late negated verb.
                // Carry only its brake, never an old executable prefix.
                let scope: String? = {
                    guard !detachedRemainder, let held = resumeSpelling, held.isBrake,
                          (mediaGap ?? Int.max) <= SpeechRechecks.quietMS,
                          let cut = SpeechSyntax(held.text).brake else { return nil }
                    return String(held.text[cut.lowerBound...])
                }()
                let retain = !detachedFragment && !detachedRemainder && age < Self.chatterLifetime && mediaAge < 8000
                    && !previous.isEmpty && !Boundary.sensitive(previous)
                    && !LocalIntent.isAsideOrRefusal(previous) && !LiveRevision.literal(previous)
                    && !ConversationCue.hasReplacement(previous) && ConversationCue.recognize(previous) == nil
                let adjacent = topic
                let searchLead = !committed.isEmpty && SpokenContinuation.opensSearchField(committed)
                invalidate()
                if !restarting, scope == nil, !detachedFragment, !detachedRemainder,
                   automaticAfterPause, age < SpeechCadence.associationLimit {
                    if adjacent?.turn == turn { topic = adjacent }
                    followsSearchLead = searchLead
                }
                topicEligible = scope == nil && automaticAfterPause
                turn += 1
                turnStartMS = e.start_ms
                // ScreenCall publishes .speech only after this first delta.
                // Snapshot the owner now. Eligibility for action is checked
                // again on a later revision, after the turn actually opens.
                motionOwner = scope == nil && !restarting ? speech.progress : nil
                if !restarting { turnOnset = claimOnset(e.start_ms) }
                revision = 0
                words = scope ?? ""
                if retain {
                    if !SpokenContinuation.transitionOnly(previous), SpokenContinuation.needsObject(previous) { carry = previous }
                    let earlier = carry.isEmpty ? [context,previous] : [context]
                    leadingContext = String(earlier.filter { !$0.isEmpty && !SpokenContinuation.transitionOnly($0) }
                        .joined(separator:" ").suffix(Self.speechLimit))
                }
            } else if let resumeSpelling {
                if let cue = resumeSpelling.repair, let owner = resumeSpelling.task, let mediaGap, mediaGap <= 300,
                   age < .seconds(1), automaticAfterPause, !delta.trimmed.isEmpty {
                    repairLink = (owner,cue)
                }
                let joinGap = resumeSpelling.prefixEnd.flatMap { finish in e.start_ms.map { $0 - finish } }
                let adjacent = resumeSpelling.requestPrefix != nil && !quiet &&
                    (resumeSpelling.prefixAt?.duration(to:now) ?? age) < .seconds(1) &&
                    mediaGap != nil && joinGap.map { (0...250).contains($0) } == true
                if adjacent, delta.allSatisfy(SpeechEnvelope.isSpacing) {
                    // A separator owns a media interval, never an action or
                    // the right to consume an unfinished address.
                    revision += 1
                    envelope.append(turn:turn,revision:revision,delta:delta,end:e.end_ms,at:now,
                                    source:e.event_id,start:e.start_ms)
                    end = e.end_ms
                    if let end { lastTimedEnd = end }
                    track(e.event_id ?? UUID().uuidString,now:now,suppressed:true)
                    return .none
                }
                if adjacent, let prefix = resumeSpelling.requestPrefix,
                   let tail = envelope.joinAddress(prefix,delta:delta,gap:joinGap) {
                    contribution = tail
                    words = prefix
                } else if let subject = resumeSpelling.possibleSubject, let mediaGap, mediaGap <= 400,
                   SpokenContinuation.beginsAdjustment(delta) {
                    words = subject
                } else {
                    words = resumeSpelling.text
                }
                self.resumeSpelling = nil
            }
            pendingScope = nil
            admittedScope = nil
            openAdmission = nil
            if !punctuation { openVeto = false; planningSignal = nil; openRoute = nil }
            revision += 1
            envelope.append(turn:turn,revision:revision,delta:delta,end:e.end_ms,at:now,
                            source:e.event_id,start:e.start_ms)
            end = e.end_ms
            if let end { lastTimedEnd = end }
            let continuingRevision = !boundary && speech.revising
            let token = e.event_id ?? UUID().uuidString
            prefixDecision = nil
            if !punctuation {
                scores = nil
                speech.receive(.spelling(SpeechKey(turn: turn, revision: revision), token,
                                          extending:admittedPrefix != nil))
            } else {
                // Punctuation can reinforce a directed spelling, never
                // reopen a resolved one or replace its verdict.
                if let latest { equivalentIDs.insert(latest) }
                speech.receive(.punctuation(token,sentenceEnd:delta.trimmed.last == "。"))
            }
            guard words.count + delta.count <= Self.speechLimit else {
                invalidate()
                words = ""
                quiet = true
                return .declined(turn)
            }
            let previous = words
            if !carry.isEmpty {
                burst += delta
                words = SpokenContinuation.joined(carry,burst) ?? burst
            } else { words += contribution }
            if !punctuation, automaticAfterPause, motionOwner == speech.progress || envelope.awaitingCoverage,
               vocabulary == .current, committed.isEmpty, carry.isEmpty, leadingContext.isEmpty,
               repairLink == nil, !speech.isAnswer(words), ExecutionFeatures.reconnectSpeech,
               let joined = envelope.repeatedMotion(endingWith:words,progress:speech.progress) {
                // Retire the original head and all speculation about it.
                // Only the current spelling can receive a fresh verdict.
                cancelHandoff()
                directed = ""
                addressedDraft = false
                prefixDecision = nil
                splitLink = nil
                versions.removeAll()
                words = joined
            }
            if followsSearchLead, !punctuation {
                if automaticAfterPause, committed.isEmpty, carry.isEmpty,
                   !speech.isAnswer(words), !ConversationCue.cutsLiveInput(words) {
                    speech.trackSearchValue(words)
                }
                followsSearchLead = speech.holdingArgument
            }
            if automaticAfterPause, !punctuation, !boundary, !previous.isEmpty,
               !speech.isAnswer(words) {
                // Start the first independent action immediately. Later
                // fragments share one keyed revision until a speech gap.
                // Corrections and independent turns take the normal route.
                if vocabulary == .current, envelope.awaitingCoverage ||
                    (continuingRevision && SpeechRevision.grows(words,after:previous)) ||
                    (!committed.isEmpty && SpeechRevision.grows(words,after:committed)) {
                    // A separately requested, complete second action gets
                    // its own verdict immediately. The planner still batches
                    // further revisions of its argument.
                    let independent = !committed.isEmpty &&
                        LiveRevision.separatedStep(in:words) == committed &&
                        LiveRevision.linkedClause(String(words.dropFirst(committed.count))) != nil
                    if !independent { speech.trackRevision() }
                }
                if vocabulary == .current, committed.isEmpty, carry.isEmpty, leadingContext.isEmpty {
                    speech.trackLookup(words)
                }
                if !LiveRevision.hasFollowup(words) {
                    speech.trackArgument(words,after:previous)
                } else if !committed.isEmpty, !LiveRevision.literal(words),
                          let tail = LiveOpening.remainder(in:words,after:committed),
                          let oldTail = LiveOpening.remainder(in:previous,after:committed),
                          !oldTail.isEmpty, let term = SpokenSubject(tail), term.isLookup {
                    // A committed first step is immutable. Inspect the following
                    // clause for growth, but keep the original utterance and
                    // its full revision key for both verdict and handoff.
                    speech.trackArgument(tail,after:oldTail)
                }
            }
            let rewritten = !previous.isEmpty && !words.hasPrefix(previous)
            if rewritten { speech.receive(.interruption) }
            if rewritten || (!carry.isEmpty && !words.utf8.starts(with:previous.utf8)) {
                versions.removeAll()
                equivalentIDs.removeAll()
                splitLink = nil
            }
            if !speech.isAnswer(words), ConversationCue.cutsLiveInput(words, since:previous) {
                speech.receive(.interruption)
                topic = nil
                subjectContext = nil
                topicEligible = false
                envelope.retire()
                committed = ""
                admittedPrefix = nil
                argumentHead = nil
                addressedDraft = false
                directed = ""
                leadingContext = ""
                carry = ""
                versions.removeAll()
                splitLink = nil
            }
            if let anchor = pending?.anchor, !punctuation, rewritten || anchor.continuation(in:words) == nil {
                cancelHandoff()
            }
            // Keep the full stream for later revisions and diagnostics.
            // The active lookup owns this clause until a real change arrives.
            if automaticAfterPause, !boundary, committed == envelope.accepted,
               !committed.isEmpty, repairLink == nil, !speech.isAnswer(words),
               SpokenSubject.lookupEcho(words,after:committed),
               (topic?.turn == turn || SpokenSubject.inRequest(committed)?.isLookup == true) {
                speech.receive(.clear)
                cancelHandoff()
                track(token,now:now,suppressed:true)
                routingReason = "sameLookup"
                return .words(turn,committed)
            }
            track(token,now:now)
            resolveSplitLink(at:now)
            return .words(turn, words)
        case "decision.event":
            guard let verdict = packet.decision, verdict.isFinal else { return .none }
            if verdict.delegation_id != nil { return resolve(verdict, now: now) }
            return route(verdict, now: now, automaticAfterPause: automaticAfterPause)
        case "session.delegation.created":
            guard handback == nil, !envelope.missingSource || speech.id == nil,
                  let d = e.delegation, d.target == (decisions ? "decisions" : "client"),
                (1...300).contains(d.id.count),
                seen.insert("delegation/" + d.id).inserted
            else { return .none }
            if decisions, modelStream, !quiet, speech.executing, !speech.answering,
               timeline.expectNotice(d.id,owner:speech.progress,span:envelope,at:now) { return .none }
            guard !envelope.awaitingCoverage else { return .none }
            guard decisions else { return .delegation(d.id) }
            let scope = pendingScope?.key
            let key = scope ?? speech.id
            let relation: SpeechDecision.Relation?
            let expiry: ContinuousClock.Instant?
            if key != nil {
                // An expired spelling never becomes a screen observation.
                let paired:SpeechDecision.Relation? = scope != nil || canPairHandoff ? .continuation : nil
                guard let kind = paired ?? speech.handoffRelation(words,extending:admittedPrefix != nil),
                      let end = cadence.speechExpiry(for:kind), now < end else { return .none }
                relation = kind
                expiry = end
            } else {
                // Avoid recycling a rejected or handled turn. Only a new
                // receipt from the same task can show that its screen wait
                // has advanced independently of the spoken command.
                if let lastInput, lastInput.duration(to:now) < SpeechCadence.associationLimit {
                    guard quiet, !words.isEmpty, committed == words, speech.waitingForScreen,
                          let heardAt, heardAt.task == speech.progress.task, speech.progress.step > heardAt.step
                    else { return .none }
                }
                relation = nil
                expiry = nil
            }
            let anchor: VoiceAnchor?
            let matched:SpeechDecision.SpokenStart? = scope != nil || canPairHandoff ? .whole : nil
            if let key, let lastInput, key.turn == turn, vocabulary != .legacy,
               let span = matched ?? speech.spokenStart(words) {
                if vocabulary == .current, let previous = pending, previous.transcript == key,
                   previous.anchor?.owner == speech.progress, previous.anchor?.span == span, now < previous.deadline {
                    pending?.unanswered[d.id] = now
                    return .none
                }
                anchor = VoiceAnchor(owner:speech.progress,heard:lastInput,revision:revision,span:span,words:words)
            } else { anchor = nil }
            displaced = pending
            let target = now.advanced(by:handoffAllowance(for:key,at:now))
            // This is a validity limit, not a delay. The other path never
            // waits for this timer and its receipt cancels the delegation.
            let deadline = anchor != nil && vocabulary == .current ? (expiry ?? target) : min(target,expiry ?? target)
            pending = Pending(id:d.id,unanswered:[d.id:now],deadline:deadline,transcript:key,relation:relation,
                              speechExpiry:expiry,anchor:anchor)
            return .awaitHandoff(d.id)
        default: return .none
        }
    }
}
