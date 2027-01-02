import Foundation

/// A spelling has one owner. Its positive assessment may permit a preview,
/// an addressed opening or a normal handoff. None of these approve a step.
struct SpeechDecision {
    struct Key: Equatable {
        let turn: Int
        let revision: Int
    }
    struct Progress: Equatable {
        let task: UUID?
        let step: Int
    }
    enum Relation: Equatable { case request, continuation, answer }

    /// A delegation supplies a routing choice, never the payload. Derive
    /// the permitted span from the microphone revision held by this Mac.
    enum SpokenStart: Equatable {
        case whole
        case focus
        case opening(String)
    }

    struct Context {
        var task: UUID?
        var step = 0
        var phase = TravelPhase.ready
        var automatic = true
        var reviewing = false
        var selecting = false
        // Normalized, locally resolvable aliases. No paths or bundle IDs.
        var applicationNames:Set<String> = []

        var permitsEarlyWork: Bool {
            automatic && !reviewing && ![.approval, .guiding, .question, .paused, .performing].contains(phase)
        }

        func stillOwns(_ earlier: Context) -> Bool {
            task == earlier.task && step >= earlier.step && permitsEarlyWork && earlier.permitsEarlyWork
        }
    }

    struct Source {
        let id: Key
        var token: String
        let context: Context
        let extending: Bool
        var punctuated = false
        var sentenceEnd = false
        var fragmentDirected = false
        var withheld = false
        var settling = false
        var varyingObject = false
        var detachedValue = false
        var streamingLookup = false
        var revising = false
        // Only the verdict on this exact spelling may be delayed. Nil means
        // there is no affirmative result to release at the next quiet gap.
        var deferredPlan:Bool?
        var awaitsGap:Bool { !sentenceEnd && (settling || varyingObject || detachedValue || revising) }
    }

    /// Inspected once for a scored spelling. In particular, the wait timer
    /// cannot make a partial command complete or a hidden edit reversible.
    struct Reading {
        enum Scope { case reversible, ordinary, explicit }
        let meaning: SpeechAct
        let needsObject: Bool
        let scope: Scope
        let sensitive: Bool
        let preamble: Bool
        let answer: Bool
        let continuation: Bool
        let closedClause: Bool
        let viewport: Bool
        let refining: Bool
        private let short: Bool

        init(_ text: String, context: Context) {
            meaning = SpeechAct(text)
            closedClause = text.trimmed.last.map { "。！!".contains($0) } == true
            let key = text.normalized.trimmingCharacters(in: SpeechLexicon.edge)
            short = Self.isShortAnswer(key)
            answer = context.phase == .question && short
            let request = meaning == .correction ? ConversationCue.revisedRequest(text) ?? text : text
            let destination = LiveOpening.namedDestination(request)
            let fragment = context.permitsEarlyWork &&
                LiveOpening.partialSpelling(destination,names:context.applicationNames)
            // A short name might be exactly what the user meant. A true
            // pause can admit the original words. Never complete the name
            // from the index or make the next spelling inherit its verdict.
            let changedNumber = meaning == .correction &&
                SpeechSyntax(SpeechLexicon.controlSpelling(text)).changedQuantity
            refining = !answer && !closedClause && (fragment || changedNumber || SpokenContinuation.growingRefinement(request)
                || SpokenContinuation.objectInProgress(request))
            continuation = SpeechLexicon.link.begins(key) || key.hasPrefix("继续") ||
                key.hasPrefix("刚才") || meaning == .correction
            let selection = context.selecting && context.task != nil && RequestContinuity.selectionModifier(text)
            needsObject = !answer && !selection && (meaning == .unfinished || SpokenContinuation.needsObject(request))
            preamble = !answer && SpokenContinuation.preamble(request)
            sensitive = Boundary.sensitive(text)
            // A named document or a location can be useful context for the
            // next burst. A clock tick cannot supply its missing predicate.
            viewport = !sensitive && SpeechSyntax.viewportTail(request)
            if viewport && !LiveRevision.hasFollowup(request) && !LiveRevision.literal(text) {
                scope = .reversible
            } else if meaning == .control(.dismiss) || meaning == .control(.recall) {
                scope = .reversible
            } else if meaning == .correction, !sensitive, request != text,
                      !LiveRevision.literal(request), !request.hasAny(["删除","关闭","发送","保存","提交","下载","购买","输入"]),
                      let subject = SpokenSubject(request), subject.isLookup, !subject.value.isEmpty,
                      !LiveRevision.hasFollowup(request) {
                // A corrected lookup may use its own current verdict on
                // pause, including when the discarded name was quoted.
                scope = .reversible
            } else if sensitive || !meaning.previewable || LiveRevision.literal(text) ||
                        key.hasAny(["撤销", "重做", "回车", "按下", "剪切", "关闭窗口", "保存", "拖动", "下载"]) {
                scope = .explicit
            } else if (destination != nil && LiveOpening.match(request,names:context.applicationNames) != nil) ||
                        SpokenContinuation.opensSearchField(text) ||
                        LiveCommand.navigation(text) != nil || ViewRequirement(text) != nil ||
                        SpokenSubject(text)?.isLookup == true {
                scope = .reversible
            } else {
                scope = .ordinary
            }
        }

        static func isShortAnswer(_ key: String) -> Bool {
            ["是", "是的", "对", "对的", "不是", "不对"].contains(key)
        }

        // A delayed classifier or a direct tool handoff must answer the
        // question that was visible when speech began, and only that one.
        func belongs(to context:Context, since spoken:Context) -> Bool {
            if continuation, spoken.task != nil, spoken.task != context.task || context.step < spoken.step {
                return false
            }
            guard short, answer || spoken.phase == .question else { return true }
            return answer && spoken.phase == .question && context.phase == .question &&
                spoken.task == context.task && spoken.step == context.step
        }

        var forbidden: Bool {
            if answer { return false }
            switch meaning {
            case .control(.approve), .control(.next), .control(.stop), .control(.pause), .control(.decline),
                 .refusal, .mention, .interruption: return true
            default: return false
            }
        }

        // An exact local shortcut needs independent evidence. A model's
        // assessment of a whole utterance cannot authorize a shorter prefix.
        var canRevisit: Bool {
            !forbidden && !preamble && !needsObject && (answer || scope == .reversible)
        }

        // A normal request has no required verb or language. Model intent
        // must still be correlated with this exact spelling before admission.
        var plannerCandidate: Bool {
            meaning == .request && scope == .ordinary && !short && !preamble &&
                !needsObject && !refining && !sensitive
        }

        func canReview(_ signal: LiveDecision.Speech) -> Bool {
            if canRevisit { return true }
            return plannerCandidate && signal.vocabulary == .current &&
                (signal.stage == .ready || signal.stage == .needsPlan)
        }
    }

    /// Preserve the established audience floor. The lower action threshold
    /// is for a clear first move. Sensitive edits and unsteady hypotheses
    /// require equally strong evidence for both answers.
    static let audienceFloor = 0.60
    var planningFloor = 0.70
    private static let openingFloor = 0.30
    static func directed(_ signal: LiveDecision.Speech) -> Bool {
        signal.stage != .background && signal.scores.addressed >= audienceFloor
    }

    // Keep grammar alone when audience evidence on a fragment is weak.
    // This cannot retain a target, decision key or permission to act.
    static func grammaticalPrefix(_ signal:LiveDecision.Speech?, text:String) -> Bool {
        guard let signal, signal.vocabulary == .current, text.count <= 64,
              !Boundary.sensitive(text), !LiveRevision.literal(text), !LocalIntent.isAsideOrRefusal(text),
              !text.hasAny(["?", "？","如果","假设","例如","比如","可能"]) else { return false }
        let key = text.normalized.trimmingCharacters(in:SpeechLexicon.edge)
        // Speech is scored in small packets. An isolated connector or an
        // unfinished verb has no independent action. Keep just its spelling
        // for the next packet. A background noun must never supply a target.
        if signal.stage == .background {
            return SpeechEnvelope.linking(key)
        }
        guard signal.scores.addressed < audienceFloor else { return false }
        if signal.stage == .unfinished,
           SpokenContinuation.preamble(key) || SpokenContinuation.slot(key) != nil ||
           SpokenContinuation.afterLead(key).captures(#"(?:(?:看|看一|看一下|看看|找|找出|选出)?哪(?:一?[个项条款家种部]的?)?|往|向|往[上下]|向[上下])"#) != nil ||
           ["然","接下","帮","请你帮","打","启","切","搜","查","找","点","圈","标","选","看","再"].contains(key) ||
           SpokenContinuation.afterLead(key).captures(#"(?:打开|启动|切到|切换到|查看|搜索|查找|选择|圈出|点击|点开)(?:一下)?(?:我的|一个|默认的|这个|那个|第)?"#) != nil {
            return true
        }
        guard signal.scores.addressed >= 0.4, SpeechAct(text) == .request else { return false }
        return SpokenContinuation.preamble(text) || SpokenContinuation.incompleteHead(text)
    }

    func mayAttachModifier(_ text:String) -> Bool {
        guard case .directed(let source,_,let reading) = state, context.task != nil,
              context.task == source.context.task, context.step >= source.context.step,
              context.automatic, !context.reviewing, !source.context.reviewing,
              context.phase.active || context.phase == .finished,
              ![.approval,.question,.paused,.guiding].contains(context.phase),
              !reading.forbidden, reading.scope != .explicit, !reading.preamble, !reading.needsObject,
              !reading.sensitive, !LiveRevision.literal(text) else { return false }
        return true
    }

    func canUseSelection(_ text:String) -> Bool {
        guard case .directed(let source, let decision, let reading) = state,
              source.context.task != nil, source.context.selecting, context.selecting,
              context.stillOwns(source.context), !source.extending, reading.meaning == .request,
              !reading.sensitive, decision.stage == .ready || decision.stage == .needsPlan else { return false }
        if SpokenContinuation.usesSelection(text) {
            return decision.scores.actionable >= Self.audienceFloor
        }
        return decision.scores.actionable >= Self.openingFloor && SpokenContinuation.qualifiesSelection(text)
    }

    // A reference can supply a missing noun, never a missing decision.
    func corroboratedRequest(referencingTopic:Bool, liveHandoff:Bool) -> Bool {
        guard case .directed(let source,let signal,let reading) = state,
              context.stillOwns(source.context), source.context.step == context.step,
              !source.extending, !source.awaitsGap, !reading.sensitive, !reading.forbidden,
              !reading.answer, reading.meaning == .request, !reading.refining,
              signal.vocabulary == .current, signal.stage == .ready || signal.stage == .needsPlan,
              Self.directed(signal), signal.scores.actionable > 0 else { return false }
        if referencingTopic {
            // A complete independently addressed lookup question can have
            // low stand-alone actionability because its noun came earlier.
            return liveHandoff || signal.scores.actionable >= Self.openingFloor
        }
        return liveHandoff && reading.canReview(signal) && !unstable &&
            signal.scores.actionable >= Self.openingFloor
    }

    func canFinishArgument(_ text:String, after head:String) -> Bool {
        guard case .collecting(let source) = state, context.stillOwns(source.context),
              source.fragmentDirected, !head.isEmpty, text.hasPrefix(head), text != head,
              let slot = SpokenContinuation.slot(head),
              LiveRevision.continues(text,after:head), LiveRevision.compare(text,after:head) == .replaced,
              !Boundary.sensitive(text), !LiveRevision.literal(text), SpeechAct(text) == .request,
              !SpokenContinuation.needsObject(text) else { return false }
        let tail = String(text.dropFirst(head.count)).normalized.trimmingCharacters(in:SpeechLexicon.edge)
        guard !tail.isEmpty, tail.contains(where:{ $0.isLetter || $0.isNumber }), !LiveRevision.hasFollowup(tail),
              !tail.hasAny(["，",",","。","；",";","比如","假设","如果","可能要","要不要","还是","然后","顺便","并且"]),
              !SpeechLexicon.command.begins(tail), ConversationCue.recognize(tail) == nil,
              !["一下","的","一","一个","这个","那个","我","我的","一个新的"].contains(tail),
              !["的","到","在","或者","还是","然后","第"].contains(where:tail.hasSuffix) else { return false }
        switch slot {
        case .search, .mark: return true
        case .launch: return LiveOpening.namedDestination(text) != nil
        }
    }
    // A speech stage is a commitment about this spelling. Its two scores
    // are independent evidence, not values that can compensate each other.
    // The old effort-only hint made no claim about utterance completeness.
    private func corroborated(_ signal: LiveDecision.Speech, _ reading: Reading, _ source: Source,
                              paused: Bool = false) -> Bool {
        guard signal.vocabulary == .current else { return true }
        let score = signal.scores.actionable
        guard score >= Self.openingFloor else { return false }
        if score >= Self.audienceFloor || reading.answer { return true }
        guard reading.canReview(signal), source.context.task == context.task, source.context.step == context.step else {
            return false
        }
        // A self-contained reversible opening may proceed immediately.
        // An uncertain continuation or a request to plan needs closure of
        // its own clause, not simply another model handoff or a timer tick.
        if !source.extending, !reading.continuation, !unstable, !signal.planFirst, reading.scope == .reversible {
            return true
        }
        return paused || source.sentenceEnd || reading.closedClause
    }

    private func assessment(_ signal: LiveDecision.Speech, _ reading: Reading, source: Source, text:String) -> Outcome {
        if signal.revision == .observation && !ViewRequirement.readOnlyComparison(text) { return .collect }
        guard reading.belongs(to: context, since: source.context), !reading.forbidden,
              !(signal.legacyWait && reading.sensitive) else { return .decline }
        if signal.stage == .unfinished || reading.preamble || SpokenSubject.pendingLocation(text) { return .collect }
        if RequestContinuity.selectionModifier(text) &&
            (reading.meaning == .correction || SpokenContinuation.scopeOnly(text) || source.context.selecting) {
            guard context.selecting, source.context.selecting, context.task != nil,
                  context.stillOwns(source.context), context.step == source.context.step,
                  signal.vocabulary == .current, signal.stage == .ready || signal.stage == .needsPlan,
                  signal.scores.actionable >= Self.audienceFloor else { return .collect }
            return .admit(plan:true)
        }
        if source.extending, let owner = source.context.task,
           context.task != owner || context.step < source.context.step { return .decline }
        if reading.needsObject || reading.preamble || (reading.refining && !source.sentenceEnd) { return .prepare }
        if source.varyingObject, !source.sentenceEnd, reading.canReview(signal) { return .prepare }
        // A later receipt can change what a pronoun refers to. A weak
        // continuation may not move a target from one step to another.
        if reading.continuation || source.extending, source.context.task != nil,
           source.context.step != context.step,
           signal.scores.actionable < Self.audienceFloor { return .prepare }
        let sufficient: Bool
        switch reading.scope {
        case _ where reading.answer:
            // The exact pending question supplies the missing subject.
            sufficient = signal.scores.actionable >= Self.openingFloor
        case .reversible:
            sufficient = signal.scores.actionable >= Self.openingFloor
        case .explicit:
            guard source.context.task == context.task else { return .decline }
            sufficient = signal.scores.actionable >= Self.audienceFloor
        case .ordinary:
            let settled = source.punctuated || !unstable
            let sameGoal = source.context.task == context.task && source.context.step <= context.step
            let clear = settled && sameGoal && reading.canReview(signal)
            sufficient = signal.scores.actionable >= (clear ? Self.openingFloor : Self.audienceFloor)
        }
        guard sufficient, corroborated(signal,reading,source) else { return .prepare }
        return .admit(plan:signal.planFirst)
    }

    enum Event {
        case context(Context)
        case spelling(Key, String, extending: Bool = false)
        case punctuation(String, sentenceEnd: Bool = false)
        case interruption
        case verdict(LiveDecision.Speech?, String)
        case delegation(String, plan: Bool)
        case look(paused: Bool)
        case clear
    }

    enum Outcome {
        case none, decline, collect, prepare, admit(plan: Bool)
    }

    private enum State {
        case empty
        case pending(Source)
        // Inert unless a separate, already addressed verb owns this argument.
        // A timer, delegation or duplicate verdict can't authorize a new goal.
        case collecting(Source)
        case directed(Source, LiveDecision.Speech, Reading)
    }
    private var state = State.empty
    private var context = Context()
    var automaticSession: Bool { context.automatic && !context.reviewing }
    var permitsModelRequest: Bool {
        context.automatic && !context.reviewing &&
            ![.approval,.guiding,.paused,.stopped].contains(context.phase)
    }
    var answering: Bool { context.phase == .question }
    private var lastTurn = 0
    // One bit per recent turn. Do not record speech, screen contents, model
    // output or a speaker identity. New clean turns age old mistakes out.
    private var revisions: UInt8 = 0
    private var unstable: Bool { revisions.nonzeroBitCount >= 2 }

    private var source: Source? {
        switch state {
        case .empty, .collecting: return nil
        case .pending(let source), .directed(let source, _, _): return source
        }
    }
    func isAnswer(_ raw: String) -> Bool {
        context.phase == .question &&
            Reading.isShortAnswer(raw.normalized.trimmingCharacters(in: SpeechLexicon.edge))
    }

    // Scope this to the pending source. Superseding speech replaces
    // the source and automatically retires the old object's timer.
    mutating func trackArgument(_ spelling:String, after previous:String) {
        guard case .pending(var item) = state, context.permitsEarlyWork,
              !context.reviewing, context.phase != .question,
              SpokenSubject.isPacketExtension(spelling,after:previous,names:context.applicationNames) else { return }
        item.varyingObject = true
        state = .pending(item)
    }
    mutating func trackRevision() {
        guard case .pending(var item) = state, context.permitsEarlyWork else { return }
        item.revising = true
        state = .pending(item)
    }
    // A complete-looking first syllable can still belong to an open
    // search argument. Bind the pause to the source, including its first
    // value packet, without delaying independent launch/navigation steps.
    mutating func trackLookup(_ text:String) {
        guard case .pending(var item) = state, context.permitsEarlyWork,
              !item.extending, !context.selecting,
              let query = SpokenSubject.inRequest(text), query.isLookup, !query.value.isEmpty else { return }
        let body = String(SpokenContinuation.commandBody(text[...]))
        guard !LiveRevision.hasFollowup(body), LiveRevision.separatedStep(in:body) == nil else { return }
        item.detachedValue = true
        item.streamingLookup = true
        state = .pending(item)
    }
    var streamingLookup: Bool { source?.streamingLookup == true && holdingArgument }
    mutating func trackSearchValue(_ text:String) {
        guard case .pending(var item) = state, context.permitsEarlyWork, !item.extending,
              !context.selecting, BrowserClause.possibleSearchValue(text) != nil else { return }
        item.detachedValue = true
        state = .pending(item)
    }
    var holdingArgument: Bool { source?.awaitsGap == true }
    var revising:Bool { source?.revising == true }
    var settlingClause:Bool { source?.settling == true }
    var hasDeferredPlan:Bool { source?.deferredPlan != nil }
    var id: Key? { source?.id }
    var collectingID: Key? {
        guard case .collecting(let fragment) = state else { return nil }
        return fragment.id
    }
    var progress: Progress { Progress(task:context.task,step:context.step) }
    var applicationNames: Set<String> { context.applicationNames }
    var executing: Bool { context.task != nil && context.phase.active && context.phase != .paused }
    var completed: Bool { context.task != nil && context.phase == .finished }

    // Collecting retains the microphone key even when Live has no ready
    // verdict. A different owner, review or explicit veto cannot borrow it.
    func openKey(_ text:String, revision:Int, readOnly:Bool = false, continuityOnly:Bool = false) -> Key? {
        let item:Source
        switch state {
        case .empty: return nil
        case .pending(let current), .collecting(let current), .directed(let current,_,_): item = current
        }
        guard item.id.revision == revision || (item.punctuated && item.id.revision < revision),
              context.task != nil, context.task == item.context.task, context.step >= item.context.step,
              context.automatic, item.context.automatic, !context.reviewing, !item.context.reviewing,
              !context.selecting, !item.context.selecting,
              [.preparing,.reading,.planning,.performing,.verifying,.waiting,.finished,.failed].contains(context.phase),
              [.preparing,.reading,.planning,.performing,.verifying,.waiting,.finished,.failed].contains(item.context.phase),
              !text.trimmed.isEmpty, (readOnly && continuityOnly) || !Boundary.sensitive(text),
              !ConversationHistory.privateContent(text),
              ConversationCue.recognize(text) == nil, !LocalIntent.isAsideOrRefusal(text) else { return nil }
        let syntax = SpeechSyntax(text)
        if readOnly {
            guard !syntax.negative, !syntax.reported, syntax.brake == nil else { return nil }
            return item.id
        }
        guard !LiveRevision.literal(text), !syntax.negative, !syntax.reported, !syntax.literal, !syntax.incompleteQuote,
              syntax.brake == nil || ConversationCue.revisedRequest(text) != nil else { return nil }
        return item.id
    }

    // Before a pause, only a complete independent action in an already
    // directed turn can use a visual result while Live is still scoring.
    func permitsOpenHead(_ text:String) -> Bool {
        guard case .pending(let item) = state, item.extending, !item.withheld, !item.awaitsGap,
              !unstable, context.stillOwns(item.context) else { return false }
        return !Reading(text,context:context).refining
    }

    func acceptsOpen(_ text:String, revision:Int, change:Bool) -> Bool {
        guard context.permitsEarlyWork, let key = openKey(text,revision:revision), key.turn == lastTurn else { return false }
        let reading = Reading(text,context:context)
        guard !reading.forbidden, !reading.answer, !reading.sensitive, !reading.preamble,
              !reading.needsObject, !SpokenSubject.pendingLocation(text),
              !Reading.isShortAnswer(text.normalized.trimmingCharacters(in:SpeechLexicon.edge)) else { return false }
        if change {
            guard reading.meaning == .correction, let replacement = ConversationCue.revisedRequest(text),
                  SpeechAct(replacement) == .request else { return false }
            return Reading(replacement,context:context).scope != .explicit
        }
        // The scoped model response establishes relation. A continuation
        // can be a noun or an answer without a new imperative verb.
        return reading.scope != .explicit && !ConversationCue.hasReplacement(text)
    }
    mutating func withholdSpelling() {
        guard case .pending(var item) = state else { return }
        item.withheld = true
        state = .collecting(item)
    }
    func canCorrectScope(_ signal:LiveDecision.Speech) -> Bool {
        guard signal.vocabulary == .current, signal.scores.addressed >= 0.9, signal.scores.actionable >= 0.9,
              signal.revision == .refining || (signal.revision == nil && (signal.stage == .ready || signal.stage == .needsPlan)),
              case .pending(let item) = state, !item.extending, !context.selecting,
              context.task != nil, context.step == item.context.step, context.stillOwns(item.context),
              context.phase.active || context.phase == .finished else { return false }
        return true
    }

    /// A delegation has no transcript identifier. Require a usable subject
    /// and the task that heard it. An ordinary keyed score can still arrive
    /// later for an edit, an unclear fragment, or a just-revised argument.
    func handoffRelation(_ words: String, extending: Bool) -> Relation? {
        guard let source, !source.withheld, !source.settling, source.context.task == context.task else { return nil }
        let reading: Reading
        if case .directed(_, let signal, let known) = state {
            guard known.canReview(signal), corroborated(signal,known,source) else { return nil }
            reading = known
        } else { reading = Reading(words,context:context) }
        guard reading.belongs(to:context,since:source.context), !reading.forbidden,
              !reading.preamble else { return nil }
        if reading.answer { return .answer }
        if !assessed, !reading.canRevisit, spokenStart(words) == nil { return nil }
        if extending || source.extending || reading.continuation {
            guard source.context.step == context.step else { return nil }
            return .continuation
        }
        return .request
    }

    /// Only the unscored revision can race its keyed verdict. A prior
    /// refusal, uncertain score or unfinished result retains its meaning.
    func spokenStart(_ text: String) -> SpokenStart? {
        guard case .pending(let source) = state, context.stillOwns(source.context),
              source.context.step == context.step, !text.trimmed.isEmpty,
              !text.hasAny(["假设", "如果", "例如", "比如", "？", "?"]),
              !LiveRevision.literal(text), !Boundary.sensitive(text) else { return nil }
        let reading = Reading(text,context:context)
        guard reading.meaning == .request, !reading.answer, !reading.preamble,
              stable(source,reading,paused:false) else { return nil }
        if SpokenContinuation.opensSearchField(text) { return .focus }
        if let first = LiveRevision.firstBeforeFragment(text) {
            guard canClaimPrefix(first,reversibleOnly:true) else { return nil }
            return .opening(first)
        }
        // This only records the candidate span. A matching Live speech
        // handoff (never a page event or timeout) must still claim it.
        guard reading.canRevisit || reading.plannerCandidate else { return nil }
        return .whole
    }
    var waiting: String? {
        if case .pending(let source) = state { return source.token }
        return nil
    }
    var assessed: Bool {
        assessedPlan != nil
    }
    var assessedPlan: Bool? {
        if case .directed(_,let signal,_) = state { return signal.planFirst }
        return nil
    }
    var needsObject: Bool {
        if case .directed(_, _, let reading) = state { return reading.needsObject }
        return false
    }
    func canInspectRefinement(for task:UUID) -> Bool {
        guard case .directed(let source, _, let reading) = state,
              context.task == task, context.stillOwns(source.context),
              !reading.forbidden, !reading.sensitive, !reading.preamble else { return false }
        return reading.scope == .reversible && reading.canRevisit
    }

    private func stable(_ source: Source, _ reading: Reading, paused: Bool) -> Bool {
        if !paused && (source.awaitsGap || (reading.refining && !source.sentenceEnd)) { return false }
        return context.stillOwns(source.context) &&
            (!(reading.continuation || source.extending) || context.step == source.context.step) &&
            (paused || source.punctuated || !unstable || reading.scope == .reversible)
    }

    var canOfferOpening: Bool {
        guard case .directed(let source, let signal, let reading) = state,
              signal.vocabulary == .legacy || !signal.planFirst, corroborated(signal,reading,source),
              stable(source, reading, paused: false), !reading.forbidden, !reading.preamble,
              reading.scope != .explicit else { return false }
        return reading.scope == .reversible
    }

    /// The query can still be missing when both directed speech and the
    /// operation are already clear. This capability is only for moving
    /// focus in a browser. It never authorizes planning or a query.
    func searchLead(_ words: String, signal: LiveDecision.Speech) -> Key? {
        guard case .collecting(let source) = state, source.fragmentDirected,
              signal.stage == .unfinished, signal.vocabulary == .current,
              signal.scores.addressed >= 0.8, signal.scores.actionable >= 0.8,
              context.stillOwns(source.context), context.step == source.context.step,
              !context.phase.active, !source.context.phase.active, !source.extending,
              !unstable, !words.hasAny(["？","?","“","”","「","」"]),
              SpokenContinuation.opensSearchField(words), !LocalIntent.isAsideOrRefusal(words),
              !LiveRevision.literal(words) else { return nil }
        return source.id
    }

    var canReviewEarly: Bool {
        guard case .directed(let source, let signal, let reading) = state,
              signal.vocabulary == .legacy || !signal.planFirst, corroborated(signal,reading,source) else { return false }
        return reading.scope == .reversible && reading.canRevisit && !unstable &&
            stable(source,reading,paused:false)
    }

    // Shorten a planning-hint wait only after an actual direct assessment.
    // A pending score, correction or explicit request to think keeps its window.
    var hasDirectAssessment: Bool {
        guard case .directed(_, let signal, _) = state else { return false }
        return signal.stage == .ready && (revisions & 1) == 0
    }

    var waitingForScreen: Bool {
        context.task != nil && context.automatic && !context.reviewing && id == nil &&
            (context.phase == .waiting || context.phase == .planning)
    }

    var collecting: Bool {
        if case .collecting = state { return true }
        return false
    }
    /// An unfinished spelling has no executable key. It can still own
    /// adjacent *audio* from the same speaker turn when packets arrive late.
    var canJoinAudio: Bool {
        guard case .collecting(let origin) = state else { return false }
        // An action can finish while the speaker continues. Ownership
        // follows that task, without making either action eligible early.
        return context.task == origin.context.task && context.step >= origin.context.step &&
            !context.reviewing && !origin.context.reviewing && context.automatic == origin.context.automatic &&
            ![.approval, .guiding].contains(context.phase) &&
            (context.phase != .paused || origin.context.phase == .paused)
    }

    // A sequence marker closes a known, stand-alone launch even if the
    // next clause is still missing its noun. Never truncate a complete
    // second clause or treat an unfinished verdict as approval.
    func independentLaunch(_ words:String, signal:LiveDecision.Speech) -> String? {
        guard case .pending(let source) = state, !source.extending,
              signal.vocabulary == .current, signal.stage == .ready || signal.stage == .needsPlan,
              Self.directed(signal), signal.scores.actionable > 0,
              context.stillOwns(source.context), context.step == source.context.step,
              !context.applicationNames.isEmpty, !LiveRevision.literal(words),
              let head = LiveRevision.firstBeforeFragment(words), SpeechAct(words) == .request,
              let app = LiveOpening.match(head,names:context.applicationNames),
              app.prefix == head.trimmed, source.context.applicationNames.contains(app.name.normalized),
              let rest = LiveOpening.remainder(in:words,after:head),
              !rest.hasAny(["或者","还是","如果","取消","不要","先别","例如","比如"]),
              canClaimPrefix(head,signal:signal,reversibleOnly:true) else { return nil }
        return head
    }

    mutating func closeSpelling() {
        if let source { state = .collecting(source) }
    }

    func canClaimPrefix(_ text: String, signal: LiveDecision.Speech? = nil, reversibleOnly: Bool = false) -> Bool {
        let source: Source
        switch state {
        case .pending(let value), .collecting(let value): source = value
        default: return false
        }
        guard !source.withheld else { return false }
        let reading = Reading(text, context: context)
        guard !reversibleOnly || reading.scope == .reversible else { return false }
        if let signal {
            guard case .admit = assessment(signal, reading, source: source, text:text) else { return false }
        }
        return reading.canRevisit && stable(source, reading, paused: false)
    }

    func canFinishSpelling(_ text: String) -> Bool {
        guard case .pending(let source) = state, context.stillOwns(source.context) else { return false }
        return Reading(text, context: context).canRevisit
    }

    @discardableResult
    mutating func receive(_ event: Event) -> Outcome {
        switch event {
        case .context(let current):
            context = current
        case .spelling(let key, let token, let extending):
            if key.turn != lastTurn {
                revisions = (revisions << 1) & 0x0f
                lastTurn = key.turn
            }
            state = .pending(Source(id:key,token:token,context:context,extending:extending))
        case .punctuation(let token, let sentenceEnd):
            guard var source else { return .none }
            source.token = token
            source.punctuated = true
            source.sentenceEnd = source.sentenceEnd || sentenceEnd
            if case .directed(_, let decision, let reading) = state {
                state = .directed(source, decision, reading)
            } else { state = .pending(source) }
        case .interruption:
            revisions |= 1
        case .verdict(let signal, let text):
            guard case .pending(let source) = state else { return .none }
            if signal?.withholdsAction == true {
                withholdSpelling()
                return .collect
            }
            guard let signal, Self.directed(signal), !text.trimmed.isEmpty else { return .decline }
            let reading = Reading(text, context: context)
            if signal.vocabulary == .current, signal.stage != .unfinished,
               !signal.ready(at:planningFloor), !reading.answer, !reading.forbidden {
                // An unconfirmed route cannot silently turn into the default
                // screen path. Legacy generic scores can settle at quiet.
                if signal.route != .automatic || signal.revision == .supplement {
                    state = .collecting(source)
                    return .collect
                }
                if case .admit = assessment(signal,reading,source:source,text:text) {
                    state = .directed(source,signal,reading)
                    return .prepare
                }
            }
            // A model-selected route already establishes the first step. Keep
            // scope, revocation and input dependencies separate from routing.
            if signal.ready(at:planningFloor), signal.stage == .ready,
               !reading.forbidden, !reading.preamble, !reading.sensitive, !reading.answer,
               context.stillOwns(source.context), source.context.step == context.step,
               !source.awaitsGap, !source.revising, !source.detachedValue,
               !LiveRevision.literal(text), !SpokenSubject.pendingLocation(text) {
                let opening = LiveOpening.match(text,names:context.applicationNames)
                let independent = opening?.prefix == text.trimmed
                if independent { return .admit(plan:false) }
                if signal.revision == .supplement, context.task != nil, !context.selecting,
                   reading.scope != .explicit, !ConversationCue.hasReplacement(text) {
                    return .admit(plan:false)
                }
                if signal.route != .automatic, !reading.needsObject, !reading.refining,
                   !source.varyingObject, reading.scope != .explicit { return .admit(plan:false) }
            }
            let result = assessment(signal, reading, source: source, text:text)
            // Bare scores often anticipate the predicate of a noun-first
            // clause. Hold the exact spelling through one quiet interval.
            // A grounded opening, question, explicit plan or independently
            // identified command is not gated by its position in the turn.
            if case .admit(let plan) = result, signal.vocabulary == .current, signal.stage == .ready,
               signal.route == .automatic, signal.revision == nil, !source.sentenceEnd, !reading.closedClause, !reading.answer,
               reading.scope == .ordinary, !reading.continuation, !source.extending,
               reading.meaning == .request,
               text.trimmed.count <= 3 || (source.id.revision > 1 &&
                   !SpeechLexicon.command.begins(SpokenContinuation.afterLead(text)) &&
                   SpokenContinuation.objectPredicate(text) == nil && !LiveRevision.hasFollowup(text)) {
                var held = source
                held.settling = true
                held.deferredPlan = plan
                state = .directed(held,signal,reading)
                return .prepare
            }
            // Two complete matching predicates can corroborate a ready
            // direction even when the last packet is just a particle.
            // Keep it provisional until the same revision reaches quiet.
            if case .prepare = result, signal.vocabulary == .current, signal.stage == .ready,
               signal.scores.actionable > 0, !source.extending, !reading.answer, !reading.sensitive,
               reading.meaning == .request, !source.detachedValue, !source.varyingObject,
               let move = SpeechSyntax.ViewportStep(text), move.repeated, move.canFinish {
                var held = source
                held.deferredPlan = true
                state = .directed(held,signal,reading)
                return .prepare
            }
            if case .admit(let plan) = result, source.detachedValue || source.revising,
               !source.sentenceEnd, !reading.closedClause, !reading.sensitive, !reading.answer,
               reading.meaning == .request,
               !(source.revising && !source.detachedValue &&
                 (ViewRequirement.standaloneComparison(text) || RequestContinuity.refersToSelection(text))) {
                var held = source
                held.deferredPlan = plan
                state = .directed(held,signal,reading)
                return .prepare
            }
            if case .collect = result {
                // A high-confidence unfinished verdict can contain a complete
                // reversible tail. Revisit this exact revision at quiet only.
                if signal.stage == .unfinished, signal.vocabulary == .current,
                   signal.scores.actionable >= 0.9, signal.scores.addressed >= 0.9,
                   !reading.answer, !reading.sensitive, !reading.forbidden, !reading.preamble,
                   reading.viewport, (source.extending || SpeechSyntax.viewportClause(text)),
                   !LocalIntent.isAsideOrRefusal(text) {
                    var held = source
                    held.deferredPlan = true
                    state = .directed(held,signal,reading)
                    return .prepare
                }
                var fragment = source
                fragment.fragmentDirected = signal.vocabulary == .current
                state = .collecting(fragment)
            }
            if case .prepare = result { state = .directed(source, signal, reading) }
            return result
        case .delegation(let text, let plan):
            guard let source, !source.withheld, !source.settling, source.context.task == context.task, !SpokenSubject.pendingLocation(text) else { return .none }
            // A route choice has no replacement probability for a known
            // weak, explicit action. Keep that spelling inert.
            if case .directed(_, let signal, let known) = state {
                guard known.canReview(signal), corroborated(signal,known,source),
                      signal.vocabulary == .legacy || !signal.planFirst || plan else { return .none }
            }
            let reading = Reading(text, context: context)
            guard reading.belongs(to:context,since:source.context),
                  !source.awaitsGap, !reading.refining || source.sentenceEnd,
                  !reading.forbidden, !reading.needsObject, !reading.preamble else { return .none }
            return .admit(plan: plan)
        case .look(let paused):
            if case .directed(let held,_,let reading) = state, let plan = held.deferredPlan {
                guard paused, context.stillOwns(held.context), context.step == held.context.step,
                      reading.belongs(to:context,since:held.context) else { return .none }
                return .admit(plan:plan)
            }
            guard case .directed(let source, let signal, let reading) = state, reading.canReview(signal),
                  stable(source, reading, paused: paused),
                  corroborated(signal,reading,source,paused:paused) else { return .none }
            return .admit(plan: signal.planFirst && (paused || signal.vocabulary == .current))
        case .clear:
            state = .empty
        }
        return .none
    }
}
