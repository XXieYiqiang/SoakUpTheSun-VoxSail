import Foundation

/// Two independent local signals travel in opposite directions. Assistant text
/// belongs to captions only. A proposed task always carries its own turn ID.
public struct DuplexConversation: Sendable {
    /// A question can only be answered for its original local spelling.
    /// The generation also changes when a correction returns to old words.
    public struct ScreenQuestion: Sendable {
        fileprivate let identity: UUID
        fileprivate let generation: Int
        public let words: String
    }
    /// A positive answer to the restricted text-only request. No external
    /// caller can construct a ticket for a different phrase or turn.
    public struct OpeningDecision: Sendable, Equatable {
        public let name: String
        fileprivate let turn: Int
        fileprivate let generation: Int
        fileprivate let spelling: String
        fileprivate let words: String
        fileprivate let identity: UUID
        package fileprivate(set) var judgedRevision: Int? = nil
    }
    public enum Signal: Sendable, Equatable {
        case speech(Int)
        case quiet(Int)
        case expireRevision(Int)
        case heard(Int, String, final: Bool)
        case delegate(Int, String, correcting: Bool = false)
        /// An admitted revision has passed both decisions in the live model.
        case admitted(Int, Int, String, transcript: Bool, correcting: Bool, provisional: Bool = false)
        case quick(OpeningDecision)
        case cut(Int)
        case pause(Int)
    }
    public enum Effect: Sendable, Equatable {
        case none
        case invalidate
        case superseded(String)
        case revisionExpired
        case finishOpening
        case preview(String)
        case prepare(String)
        case preflight(String, visual: Bool)
        case ignored
        case reconsider(String, correcting: Bool = false)
        /// An explicit model continuation addressed to the existing
        /// microphone request. It never starts a second external handoff.
        case amend(String, correcting:Bool)
        case stop
        /// Invalidate unissued work, without concluding the task or authorizing any new work.
        case hold
        case pause
    }
    public private(set) var turn = 0
    public private(set) var talking = false
    public private(set) var heard = ""
    public private(set) var instruction = ""
    public private(set) var delegated = ""
    private var authorizedTranscript = ""
    private var correcting = false
    private var sealed = false
    private var previous = ""
    private var lastRevision = 0
    private var localCut: String?
    private var pendingPause = false
    private var latestSpelling = ""
    private var spellingGeneration = 0
    private var finalSpelling = false
    private var admittedSpelling = ""
    private var markReceipt: LiveRevision?
    private let identity = UUID()
    private var replaced = false
    // After a microphone-only opening the client has no later spelling
    // yet. Quiet starts the full transcription, it cannot close the trip.
    private var awaitingAudioTail = false
    // A user taking the controls can cause a short pause that the detector
    // splits into a new utterance. Never release the tail as a fresh command.
    private var handback: (at: TimeInterval, until: TimeInterval)?
    public private(set) var hasAdmission = false
    public var acceptsUpdates: Bool { !sealed && turn > 0 }
    // Local audio can precede the very first transcript, or the next
    // turn after a completed task. Preparation never opens a sealed turn.
    package var permitsPreparation: Bool { handback == nil && !pendingPause && localCut == nil }
    // A new turn has no admission yet, but it can already invalidate an
    // older pending input. Silence is not a verdict about this new turn.
    private var reviewingPriorTask = false
    package mutating func dismissReview(turn number:Int) {
        guard turn == number, !hasAdmission else { return }
        reviewingPriorTask = false
    }
    public var awaitingDecision: Bool {
        guard acceptsUpdates else { return false }
        if !hasAdmission { return reviewingPriorTask }
        return awaitingAudioTail || (!latestSpelling.isEmpty && (latestSpelling != admittedSpelling || replaced))
    }
    package func commandState(for words: String) -> LiveCommand.State {
        guard judged, acceptsUpdates, hasAdmission, !words.isEmpty,
              instruction.trimmed.utf8.elementsEqual(words.utf8) else { return .unavailable }
        if awaitingDecision {
            guard !awaitingAudioTail, localCut == nil,
                  LiveRevision.ownsStep(admittedSpelling, in: latestSpelling) else { return .revising }
            return .separated
        }
        return talking ? .listening : .ready
    }
    private static func key(_ text:String) -> String {
        LiveRevision.literal(text) ? text.trimmed : text.trimmed.trimmingCharacters(in:CharacterSet(charactersIn:"。！？!?，,、. ")).trimmed
    }
    private let policy: ListeningPolicy
    private let rapid: Bool
    private let judged: Bool
    public init(_ policy: ListeningPolicy, rapid: Bool = false, judged: Bool = false) {
        self.judged = judged
        self.policy = policy
        self.rapid = rapid
    }

    /// An audio prefix is useful only for a complete reversible opening.
    /// A final admission can still revise it. Native handoffs cannot.
    public func earlyApplication(_ words: String, mode: DriveMode, names: Set<String>) -> String? {
        guard mode == .automatic, judged, acceptsUpdates, talking, !hasAdmission,
              latestSpelling.isEmpty, let opening = LiveOpening.match(words,names:names),
              opening.prefix == words.trimmed || LiveRevision.trailingOnly(words.trimmed,after:opening.prefix) else { return nil }
        return opening.name
    }

    /// A directed phrase may open an exact app name from the Mac catalog.
    /// Never infer the rest of an unfinished name or repeat a receipt.
    public func quickOpening(_ words: String, mode: DriveMode, names: Set<String>) -> OpeningDecision? {
        guard judged, mode == .automatic, acceptsUpdates, talking, !hasAdmission, !finalSpelling,
              lastRevision == 0, localCut == nil, !latestSpelling.isEmpty,
              let first = LiveOpening.match(words, names:names),
              first.prefix == words.trimmed || LiveRevision.trailingOnly(words.trimmed,after:first.prefix),
              let current = LiveOpening.leadingApp(latestSpelling,names:names)?.0,
              first.prefix.utf8.elementsEqual(current.prefix.utf8) else { return nil }
        return OpeningDecision(name:first.name,turn:turn,generation:spellingGeneration,
                               spelling:latestSpelling,words:first.prefix,identity:identity)
    }

    /// A positive decision arrived for an intact clause after the speaker
    /// had already started describing the next one. Bind it to this exact
    /// spelling, so later edits cannot reuse it.
    public func earlierClause(_ speech:LiveOperator, mode:DriveMode) -> OpeningDecision? {
        guard judged, mode == .automatic, acceptsUpdates, !hasAdmission, !finalSpelling,
              lastRevision == 0, localCut == nil, let raw = speech.scoredOpening,
              speech.scoredRevision > 0, !raw.hasAny(["?", "？"]) else { return nil }
        // The stream retains the original offset. This side compares
        // exactly the same display key that ingest(.heard) stored. A
        // literal tail can preserve an initial separator on the full turn.
        let key = Self.key(raw)
        let words = latestSpelling.utf8.starts(with:key.utf8) ? key : raw.trimmed
        guard !words.isEmpty, latestSpelling.utf8.starts(with:words.utf8),
              LiveRevision.ownsStep(words, in:latestSpelling) else { return nil }
        return OpeningDecision(name:"",turn:turn,generation:spellingGeneration,spelling:latestSpelling,
                               words:words,identity:identity,judgedRevision:speech.scoredRevision)
    }

    /// A quick mark verdict describes a whole expression. An extension,
    /// even an unfinished connector, needs a separate, fresh decision.
    public func acceptsQuickMark(_ words: String, mode: DriveMode) -> Bool {
        judged && mode == .automatic && acceptsUpdates && talking && !hasAdmission && !finalSpelling &&
            lastRevision == 0 && localCut == nil && !latestSpelling.isEmpty &&
            latestSpelling.utf8.elementsEqual(Self.key(words).utf8) && VoiceMarkRequest(words) != nil
    }

    public func screenQuestion(_ words: String, mode: DriveMode) -> ScreenQuestion? {
        guard mode == .automatic, judged, talking, acceptsUpdates, !hasAdmission, !finalSpelling,
              lastRevision == 0, localCut == nil, !latestSpelling.isEmpty,
              latestSpelling.utf8.elementsEqual(Self.key(words).utf8) else { return nil }
        return ScreenQuestion(identity:identity,generation:spellingGeneration,
                              words:Utterance(words).addressed(to:policy.wake) ?? words.trimmed)
    }

    public mutating func admitVisual(_ opening: VisualOpening, for question: ScreenQuestion) -> Bool {
        guard judged, talking, acceptsUpdates, !hasAdmission, !finalSpelling,
              lastRevision == 0, localCut == nil, question.identity == identity,
              question.generation == spellingGeneration, question.words.utf8.elementsEqual(opening.words.utf8)
        else { return false }
        // Do not advance the server's revision counter. The first ordinary
        // delegation may already contain a correction or another clause.
        hasAdmission = true
        admittedSpelling = latestSpelling
        previous = opening.words
        instruction = opening.words
        delegated = opening.words
        return true
    }

    /// Only a successful local change to the assistant's overlay earns a
    /// receipt. A later full transcript can then add another clause without
    /// handing the completed erase/restore operation to the desktop planner.
    public mutating func appliedMark(_ words: String) {
        guard judged, !sealed, hasAdmission, instruction == words,
              VoiceMarkRequest(words) != nil else { return }
        let full = Utterance(admittedSpelling).addressed(to:policy.wake) ?? admittedSpelling
        markReceipt = LiveRevision(trip:identity,spoken:full)
    }

    public mutating func closeTurn() {
        sealed = true
        instruction = ""
        authorizedTranscript = ""
        delegated = ""
        heard = ""
    }
    public mutating func handBack(now: TimeInterval = ProcessInfo.processInfo.systemUptime, stopping: Bool = false) {
        // The untimed path has no local recording witness. Allow a full
        // utterance boundary, plus the first review after an explicit stop.
        let hold = LiveOperator.handbackPause(stopping: stopping)
        let length = Double(hold.components.seconds) + Double(hold.components.attoseconds) / 1e18
        handback = (now, max(handback?.until ?? now, now + length))
        closeTurn()
    }

    /// Only a new Live turn whose local onset survived the source-clock
    /// checks may leave the fallback hold early. The old turn stays sealed.
    package mutating func verifiedRestart(onset: TimeInterval?) {
        guard let handback, let onset, onset.isFinite, onset > handback.at else { return }
        self.handback = nil
    }
    public mutating func ingest(_ signal: Signal, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Effect {
        ingest(signal, answeringQuestion: false, now: now)
    }

    package mutating func ingest(_ signal: Signal, answeringQuestion: Bool,
                                 scope:LiveOperator.ScopeCorrection? = nil,
                                 modelStream:Bool = false, evidence:SpeechRequest? = nil,
                                 activeOperation:Bool = false,
                                 now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Effect {
        switch signal {
        case .speech(let number):
            guard number == turn + 1 else { return .none }
            let boundary = handback
            self = DuplexConversation(policy, rapid: rapid, judged:judged)
            turn = number
            talking = true
            if let boundary, now < boundary.until {
                handback = boundary
                sealed = true
            }
            return .invalidate
        case .expireRevision(let number):
            guard number == turn, !talking, awaitingDecision else { return .none }
            closeTurn()
            return .revisionExpired
        case .quiet(let number):
            guard number == turn, number > 0, talking else { return .none }
            talking = false
            if pendingPause, !sealed {
                closeTurn()
                return .pause
            }
        case .heard(let number, let value, let final):
            guard turn > 0, number == turn, value.count <= (judged ? LiveOperator.speechLimit : 1600) else { return .none }
            let visible = policy.visibleDraft(value, style: .continuous)
            if final || judged, ConversationCue.recognize(visible) == .stop {
                // Keep the wake-stripped target for ScreenCall's task-only stop.
                heard = visible
                return .stop
            }
            guard !sealed else { return .none }
            heard = visible
            if judged {
                let earlier = latestSpelling
                // Check before advancing the generation or reopening the
                // microphone turn. A separator can arrive after the quiet
                // event, just as a proposal reaches its final input check.
                if modelStream, hasAdmission, !replaced, !awaitingAudioTail, localCut == nil,
                   SpeechEnvelope.displayTail(value,after:admittedSpelling) {
                    finalSpelling = finalSpelling || final
                    latestSpelling = admittedSpelling
                    return .none
                }
                latestSpelling = modelStream ? value : Self.key(value)
                if !earlier.utf8.elementsEqual(latestSpelling.utf8) {
                    if modelStream, activeOperation, !hasAdmission, !answeringQuestion,
                       !SpeechEnvelope.separator(latestSpelling) {
                        reviewingPriorTask = true
                    }
                    spellingGeneration += 1
                    // Contiguous audio can resume after the UI quiet tick.
                    // A duplicate must never re-arm an old visual question.
                    if !final && !finalSpelling && !latestSpelling.isEmpty { talking = true }
                }
                finalSpelling = finalSpelling || final
                let words = visible.isEmpty ? value.trimmed : visible
                if !modelStream, hasAdmission, !replaced, !awaitingAudioTail, localCut == nil,
                   LiveRevision.trailingOnly(latestSpelling,after:admittedSpelling) {
                    latestSpelling = admittedSpelling
                    return .none
                }
                // A yes/no answer belongs only to a current clarification.
                // Stops above still win, even after a manual hand-back.
                let answer = answeringQuestion && SpeechDecision.Reading.isShortAnswer(
                    words.normalized.trimmingCharacters(in: SpeechLexicon.edge))
                let prior = visible.isEmpty ? earlier : (Utterance(earlier).addressed(to: policy.wake) ?? earlier)
                // Interrupt output at the first credible brake. A fragment can
                // still grow into a question, a quoted label or a new goal.
                // Only a complete, standalone control can set a durable pause.
                pendingPause = !answer && ConversationCue.requestsPause(words)
                if pendingPause, final {
                    closeTurn()
                    return .pause
                }
                if !answer, (pendingPause || ConversationCue.cutsLiveInput(words,since:prior)),
                   localCut != latestSpelling {
                    let alreadyHeld = localCut != nil
                    localCut = latestSpelling
                    replaced = hasAdmission
                    return alreadyHeld ? .none : .hold
                }
                if localCut != nil { return .none }
                if hasAdmission, !latestSpelling.isEmpty, latestSpelling != earlier, latestSpelling != admittedSpelling {
                    replaced = true
                    if let markReceipt, case .added(let tail) = markReceipt.compare(words) {
                        return .superseded(tail)
                    }
                    return .superseded(words)
                }
                // Partial spelling can start work but never approves a step,
                // supersedes an unrelated task, or bypasses the live decision.
                if !modelStream, !visible.isEmpty, policy.interrupts(value,style:.continuous) { return .preview(visible) }
                return .none
            }
            if rapid, visible.isEmpty {
                switch SpokenLead.decide(value) {
                case .ignore where final:
                    closeTurn()
                    return .ignored
                case .direct(let text) where final:
                    authorizedTranscript = text
                    heard = text
                case .direct(let text) where talking:
                    return .prepare(text)
                case .wait where talking && !final && SpokenLead.mayRevise(value):
                    return .prepare(value)
                default: break
                }
            }
            if final, let accepted = policy.route(Utterance(value), style: .continuous) {
                authorizedTranscript = accepted.words
            } else if policy.interrupts(value, style: .continuous) {
                return .preview(visible)
            }
        case .quick(let choice):
            guard judged, !sealed, talking || choice.judgedRevision != nil, !finalSpelling,
                  choice.turn == turn, choice.identity == identity,
                  !hasAdmission, lastRevision == 0, localCut == nil, choice.generation == spellingGeneration,
                  latestSpelling.utf8.elementsEqual(choice.spelling.utf8) else { return .none }
            lastRevision = choice.judgedRevision ?? 1
            hasAdmission = true
            admittedSpelling = Self.key(choice.words)
            previous = choice.words
            instruction = choice.words
            delegated = choice.words
            return .reconsider(choice.words)
        case .admitted(let number, let revision, let text, let transcript, let correction, let provisional):
            if provisional {
                guard talking, !hasAdmission, latestSpelling.isEmpty, revision == 1,
                      transcript, !correction else { return .none }
            }
            guard judged, number == turn, turn > 0, !sealed, revision > lastRevision,
                  text.count <= (judged ? LiveOperator.speechLimit : 1600), !text.trimmed.isEmpty else { return .none }
            let key: String
            if let evidence {
                guard evidence.turn == turn, evidence.revision == revision, transcript, !provisional,
                      !evidence.coverage.isEmpty, evidence.decisionSource != nil else { return .none }
                key = text
                guard latestSpelling.utf8.elementsEqual(key.utf8) ||
                    SpeechEnvelope.displayTail(key,after:latestSpelling) else { return .none }
            } else { key = Self.key(text) }
            lastRevision = revision
            // A partial brake and a complete correction can arrive in
            // the same spelling callback. Keep the brake, require a new
            // model verdict and an actual replacement before continuing.
            if localCut != nil {
                guard !pendingPause else { return .none }
                if key == localCut || ConversationCue.cutsLiveInput(text) {
                    let scoped = scope.map { $0.confirmed && $0.key == .init(turn:number,revision:revision)
                        && $0.location == SpokenSubject.correctedLocation(text) } ?? false
                    let review = (evidence?.purpose == .repair && evidence?.task != nil) ||
                        (evidence?.purpose == .resolve && evidence?.correctionStart == 0)
                    guard review || (correction && (scoped || ConversationCue.hasReplacement(text))) else { return .none }
                }
            }
            // The server may have scored older spelling while the new
            // transcript was crossing the network in the opposite direction.
            guard !key.isEmpty, evidence != nil || latestSpelling.isEmpty || key == latestSpelling,
                  transcript || !hasAdmission else { return .none }
            var words = evidence == nil ? (Utterance(text).addressed(to:policy.wake) ?? text.trimmed) : text
            guard !words.isEmpty else { return .none }
            localCut = nil
            let hadOpening = awaitingAudioTail
            awaitingAudioTail = provisional
            if hasAdmission && key == admittedSpelling && !replaced {
                // The entire command was just the app name. Release the
                // existing receipt without creating another action.
                return hadOpening && !talking ? .finishOpening : .none
            }
            hasAdmission = true
            replaced = false
            admittedSpelling = key
            if let markReceipt {
                switch markReceipt.compare(words) {
                case .added(let suffix): words = suffix
                case .unchanged: return .none
                case .replaced:
                    // Never let a partial or retracted continuation replay
                    // its completed prefix as a general computer operation.
                    if words.hasPrefix(markReceipt.spoken) { return .none }
                    self.markReceipt = nil
                }
            }
            previous = words
            instruction = words
            delegated = words
            correcting = correction
            return .reconsider(words,correcting:correction)
        case .delegate(let number, let text, let revision):
            guard turn > 0, turn == number, !sealed, !text.trimmed.isEmpty, text.count <= (judged ? LiveOperator.speechLimit : 1600) else { return .none }
            correcting = revision
            delegated = Utterance(text).addressed(to: policy.wake) ?? text.trimmed
        case .pause(let number):
            guard number > 0, number == turn, !sealed else { return .none }
            pendingPause = false
            if judged {
                if !latestSpelling.isEmpty { localCut = latestSpelling }
                instruction = ""
                delegated = ""
            } else { closeTurn() }
            return .pause
        case .cut(let number):
            guard turn == number, number > 0, !sealed else { return .none }
            guard talking else { return .none }
            delegated = ""
            correcting = false
            return .invalidate
        }
        guard !sealed, !talking else { return .none }
        // Only an explicitly addressed device transcript can take precedence
        // over a paraphrase. Action policy is enforced by the navigator.
        let candidate = authorizedTranscript.isEmpty ? delegated : authorizedTranscript
        guard !candidate.isEmpty, candidate != previous else { return .none }
        previous = candidate
        // A late paraphrase of a final on-device command cannot run twice.
        if judged || rapid && !authorizedTranscript.isEmpty { sealed = true }
        instruction = candidate
        return .reconsider(candidate, correcting:correcting && candidate == delegated)
    }
}
