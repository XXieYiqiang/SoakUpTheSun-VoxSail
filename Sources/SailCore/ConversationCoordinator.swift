import Foundation

/// The conversation outlives any individual navigator worker. A remembered
/// task supplies facts, never saved coordinates, an approval or a retry.
@MainActor final class ConversationCoordinator {
    enum Status: Equatable {
        case assigning, planning(UUID), issued(UUID), checking(UUID), completed, cancelled
        case superseded(UUID), needsUser(String)
    }
    struct Intent {
        let request: SpeechRequest
        var revision: LiveRevision?
        var state: Status
        let sequence: UInt64
        var retainedInput:Range<Int>?
        var unfilled:Unfilled?
    }
    struct Unfilled {
        let task:UUID
        let focus:UUID
        let intent:UUID
        let editor:EmptyEditor
        let range:Range<Int>
    }
    struct Fact: Sendable {
        let id: UUID
        let display: UInt32?
        let entry: ConversationHistory.Entry
        let touched: TimeInterval
        var uncertain: Bool
        var editor:ActionLedger.EntryFact?
        // Zero recorded steps alone cannot distinguish a failed plan from
        // an event posted just before the driver lost its callback.
        var unissued = false
        var activatedOnly = false
        var payload: [String:Any] {
            var result:[String:Any] = ["goal":entry.request, "state":entry.phase, "steps":entry.count, "result":entry.result,
             "issuedUnknown":uncertain, "recent":entry.steps.suffix(4).map {
                ["action":$0.action, "result":$0.outcome]
             }]
            if unissued { result["notSent"] = true }
            if activatedOnly { result["activationOnly"] = true }
            switch editor {
            case .unsubmitted: result["entryState"] = "written"
            case .submitted: result["entryState"] = "submitted"
            case .unconfirmed: result["entryState"] = "unconfirmed"
            case nil: break
            }
            return result
        }
    }
    struct Assessment: Sendable {
        let request: SpeechRequest
        let words: String
        let candidates: [Fact]
        let deadline: TimeInterval
        var requiresReview: Bool { candidates.contains(where:\.uncertain) }
        // Only a fully scoped tool request with no previous payload can
        // select a tool while resolving its relationship to the old task.
        var offersTool: Bool {
            request.route == .tools && request.currentOpening && request.effect != .fresh &&
                (request.purpose == .plan || request.purpose == .extend) &&
                !candidates.isEmpty && candidates.allSatisfy { $0.unissued || $0.activatedOnly }
        }
        var unsubmittedEntry:(slot:Int,version:UUID)? {
            guard !requiresReview, let id = request.task, request.effect != .fresh,
                  request.correctionStart == nil, !request.checksPause, !request.checksCompletion,
                  request.purpose == .plan || request.purpose == .extend || request.purpose == .resolve,
                  let index = candidates.firstIndex(where:{ $0.id == id }),
                  candidates[index].entry.count == request.step,
                  case .unsubmitted(let version,_) = candidates[index].editor else { return nil }
            return (index + 1,version)
        }
        func pendingEntry(in frame:Snapshot) -> Int? {
            guard let entry = unsubmittedEntry, frame.editorWrite == entry.version else { return nil }
            return entry.slot
        }
    }
    enum Assignment {
        case start, append(LiveRevision), evaluate(Assessment), ignored, blocked(String)
    }
    private(set) var sequence: UInt64 = 0
    private(set) var intents = [UUID: Intent]()
    private var recent = [Fact]()
    private(set) var previousTask = [UUID:UUID]()
    private var revoked = Set<UUID>()
    private var latestTurn = 0
    private var lostTargetTurn:Int?
    private var owner: UUID?
    // Only the active revision owns this read-only microphone check.
    // A model-directed route may deliberately disable native shortcuts.
    typealias BoundaryCheck = @MainActor @Sendable (String) -> LiveCommand.State
    private var boundaryCheck:BoundaryCheck?
    private var closedQuestion:(task:UUID,at:ContinuousClock.Instant)?
    private(set) var active: UUID?
    private(set) var epoch = UUID()
    nonisolated static let lifetime: TimeInterval = 30
    nonisolated static let limit = 3

    func reset() {
        epoch = UUID()
        boundaryCheck = nil
        closedQuestion = nil
        owner = nil
        active = nil
        recent.removeAll()
        previousTask.removeAll()
        intents.removeAll()
        revoked.removeAll()
        latestTurn = 0
        lostTargetTurn = nil
    }

    func keep(_ trip: Trip, display: UInt32?, now: TimeInterval, detail: String, unresolved: Bool = false,
              ledger:ActionLedger? = nil, fields:DraftFields = DraftFields()) {
        guard !revoked.contains(trip.id) else { return }
        recent.removeAll { $0.id == trip.id || (!($0.uncertain) && now - $0.touched > Self.lifetime) }
        if trip.phase == .stopped {
            revoke(trip.id)
            return
        }
        let uncertain = unresolved || trip.steps.contains { $0.delivery == .unverified || $0.delivery == .partialInput }
        let entry = ConversationHistory.entry(trip,status:detail)
        if !Boundary.sensitive(trip.goal), !ConversationHistory.privateContent(trip.goal) {
            let editor = ledger?.entryFact(for:trip.id,fields:fields,request:entry.request)
            let unissued = trip.steps.isEmpty && !uncertain && editor == nil && previousTask[trip.id] == nil &&
                ledger?.hasDeliveryOrClaim(trip.id) == false
            let activated = !uncertain && editor == nil && previousTask[trip.id] == nil &&
                trip.steps.count == 1 && trip.steps.first?.delivery == .desktop &&
                trip.speechCoverage.launched != nil && ledger?.hasDeliveryOrClaim(trip.id) == true &&
                ledger?.pending(trip.id) == false
            recent.insert(Fact(id:trip.id,display:display,entry:entry,touched:now,
                               uncertain:uncertain,editor:editor,unissued:unissued,activatedOnly:activated),at:0)
            var count = 0
            recent.removeAll { fact in
                if fact.uncertain { return false }
                count += 1
                return count > Self.limit
            }
            // Long-lived delivery fences live in ActionLedger, not in
            // transcript history. Drop excess *context*, never receipts.
            if recent.count > 2 * Self.limit { recent.removeLast(recent.count - 2 * Self.limit) }
        }
        guard trip.id == owner, let active else { return }
        if uncertain { intents[active]?.state = .checking(trip.id) }
        else if trip.phase == .finished { intents[active]?.state = .completed }
        else if trip.phase == .failed { intents[active]?.state = .needsUser(detail) }
    }

    func revoke(_ id: UUID) {
        if closedQuestion?.task == id { closedQuestion = nil }
        revoked.insert(id)
        recent.removeAll { $0.id == id }
        previousTask = previousTask.filter { $0.key != id && $0.value != id }
        guard owner == id else { return }
        if let active { intents[active]?.state = .cancelled }
        boundaryCheck = nil
        owner = nil
        active = nil
    }

    // Keep the execution history of a cancelled question. A late answer
    // must not become an unbound assignment after the UI stops waiting.
    func closeQuestion(for task:UUID) {
        guard owner == task, let active else { return }
        closedQuestion = (task,.now)
        intents[active]?.state = .needsUser("原问题已关闭，请重新说明完整操作。")
    }

    // A new worker for the same audio is not a new instruction. If the
    // verified recipient disappeared immediately before a key, keep the
    // context but require a new turn before restoring input authority.
    func lostTarget(_ request:SpeechRequest, task:UUID) {
        guard owns(request,task:task), intents[request.id]?.request == request else { return }
        lostTargetTurn = request.turn
        block(request,"输入目标已变化，未提交。请确认当前目标。")
    }

    func candidates(display:UInt32?, now:TimeInterval) -> [Fact] {
        Array(recent.lazy.filter {
            $0.display == display && !$0.uncertain && now >= $0.touched && now - $0.touched <= Self.lifetime
        }.prefix(Self.limit))
    }

    func stillValid(_ fact: Fact, display:UInt32?, now:TimeInterval) -> Bool {
        guard fact.display == display, !revoked.contains(fact.id), now >= fact.touched,
              fact.uncertain || now - fact.touched <= Self.lifetime else { return false }
        return recent.contains {
            $0.id == fact.id && $0.display == display && $0.touched == fact.touched &&
                $0.entry.count == fact.entry.count && $0.uncertain == fact.uncertain &&
                $0.unissued == fact.unissued && $0.activatedOnly == fact.activatedOnly
        }
    }

    func link(_ child:UUID, to fact:Fact, confirmed:Bool, extending:Bool = false) {
        if confirmed, let index = recent.firstIndex(where:{ $0.id == fact.id }) {
            recent[index].uncertain = false
            if case .unconfirmed = recent[index].editor { recent[index].editor = .submitted }
        }
        if previousTask.count >= 128 { previousTask = previousTask.filter { key,_ in recent.contains { $0.id == key } } }
        if child != fact.id { previousTask[child] = fact.id }
        // An association alone can also represent a correction or a
        // duplicate. Only a model-confirmed extension can consult the
        // unspent argument, and only on this precise revision.
        guard extending, !fact.uncertain, fact.editor == nil, child != fact.id, owner == child,
              let active, let request = intents[active]?.request, request.task == fact.id,
              request.step == fact.entry.count, request.effect != .fresh, !request.editorOnly,
              request.correctionStart == nil, !request.checksPause, !request.checksCompletion,
              request.purpose == .plan || request.purpose == .resolve || request.purpose == .extend
        else { return }
        let parents = intents.values.filter { $0.unfilled?.task == fact.id && $0.revision?.trip == fact.id }
        guard parents.count == 1, let parent = parents.first, case .needsUser = parent.state,
              request.turn > parent.request.turn,
              parent.revision?.spoken.trimmed.utf8.elementsEqual(fact.entry.request.trimmed.utf8) == true
        else { return }
        intents[parent.request.id]?.unfilled = nil
        intents[active]?.unfilled = parent.unfilled
    }

    /// A microphone interruption overtook the plan after the field was
    /// focused but before any text was issued. Preserve a source range
    /// and the empty target only. No old plan or key is carried over.
    func deferEntry(_ value:String, after sent:SpeechDispatch, editor:EmptyEditor,
                    evidence:SpeechRequest, ledger:ActionLedger) {
        guard let spoken = inputSource(evidence,task:sent.task)?.trimmed, sent.issued != nil,
              evidence.turn == sent.turn, evidence.correctionStart == nil, !evidence.editorOnly,
              !Boundary.sensitive(spoken), !ConversationHistory.privateContent(spoken),
              PriorUtterance.contains(value,in:spoken),
              let range = Data(spoken.utf8).range(of:Data(value.utf8)),
              ledger.holdsFocus(sent.id,task:sent.task,step:sent.step,intent:evidence.id,in:editor) else { return }
        intents[evidence.id]?.unfilled = Unfilled(task:sent.task,focus:sent.id,intent:evidence.id,
                                                 editor:editor,range:range)
    }

    func deferredSource(_ request:SpeechRequest, task:UUID, value:String, in scene:Snapshot,
                        surface:any WorkSurface, ledger:ActionLedger, now:TimeInterval) -> String? {
        guard let waiting = intents[request.id]?.unfilled, waiting.task != task,
              let words = inputSource(request,task:task), !Boundary.sensitive(words),
              !ConversationHistory.privateContent(words), request.task == waiting.task,
              let prior = linkedFact(for:task,display:scene.monitor.id,now:now), prior.id == waiting.task,
              prior.entry.count == request.step, prior.entry.phase == TravelPhase.failed.rawValue,
              ledger.holdsFocus(waiting.focus,task:prior.id,step:request.step,intent:waiting.intent,in:waiting.editor),
              waiting.editor.matches(scene), waiting.editor.isCurrent(on:surface) else { return nil }
        let source = prior.entry.request.trimmed
        let bytes = Data(source.utf8)
        guard waiting.range.upperBound <= bytes.count,
              bytes[waiting.range].elementsEqual(value.utf8) else { return nil }
        return source
    }

    func linkedFact(for child: UUID, display:UInt32?, now:TimeInterval) -> Fact? {
        guard let parent = previousTask[child], let fact = recent.first(where:{ $0.id == parent }),
              !fact.uncertain, stillValid(fact,display:display,now:now) else { return nil }
        return fact
    }

    // Only a directly superseded task with no delivery is a source for
    // the blind correction review. Its old plan and target are ineligible.
    func priorUtterance(_ request:SpeechRequest, task:UUID, fact:Fact, display:UInt32?, now:TimeInterval) -> PriorUtterance? {
        guard request.turn > 0, request.purpose == .repair, request.decisionSource != nil, !request.amendment,
              request.correctionStart == 0, request.step == 0, !request.scansList,
              let words = inputSource(request,task:task), let correction = request.correction(in:words),
              let original = request.task, original != task, !revoked.contains(original),
              !fact.uncertain, fact.id == original, stillValid(fact,display:display,now:now),
              !Boundary.sensitive(words), !ConversationHistory.privateContent(words),
              fact.entry.count == 0, fact.entry.steps.isEmpty else { return nil }
        let parents = intents.values.filter {
            $0.state == .superseded(request.id) && $0.revision?.trip == original
        }
        guard parents.count == 1, let parent = parents.first, let earlier = parent.revision,
              parent.request.step == 0, parent.request.turn == request.turn - 1,
              parent.request.purpose == .plan || parent.request.purpose == .extend,
              parent.request.decisionSource != nil, parent.request.correctionStart == nil,
              parent.request.issuedAt <= request.issuedAt,
              parent.request.issuedAt.duration(to:.now) < .seconds(Self.lifetime),
              earlier.spoken.trimmed.utf8.elementsEqual(fact.entry.request.trimmed.utf8),
              !Boundary.sensitive(earlier.spoken), !ConversationHistory.privateContent(earlier.spoken)
        else { return nil }
        return .init(request:parent.request,words:earlier.spoken,correction:correction)
    }

    func retainInput(_ text:String, from source:PriorUtterance, for request:SpeechRequest, task:UUID) {
        guard owns(request,task:task), source.contains(text),
              let range = Data(source.words.utf8).range(of:Data(text.utf8),options:.backwards) else { return }
        intents[request.id]?.retainedInput = range
    }

    func requiresRetainedInput(_ request:SpeechRequest, task:UUID) -> Bool {
        owns(request,task:task) && intents[request.id]?.retainedInput != nil
    }

    func retainedInput(_ request:SpeechRequest, task:UUID, display:UInt32?, now:TimeInterval) -> String? {
        guard owns(request,task:task), let range = intents[request.id]?.retainedInput,
              let fact = linkedFact(for:task,display:display,now:now),
              let prior = priorUtterance(request,task:task,fact:fact,display:display,now:now),
              range.upperBound <= prior.words.utf8.count else { return nil }
        return String(bytes:Data(prior.words.utf8)[range],encoding:.utf8)
    }

    func candidateFacts(display:UInt32?, now:TimeInterval) -> [Fact] {
        let relevant = recent.filter { $0.display == display && now >= $0.touched &&
            ($0.uncertain || now - $0.touched <= Self.lifetime) }
        let selected = relevant.filter { $0.id == owner } + relevant.filter { $0.id != owner }
        return Array(selected.prefix(Self.limit))
    }

    // A later version of the same microphone request can supersede a
    // failed, unissued prefix. It must cover the prefix, not splice in
    // another goal or carry authority across a correction.
    private func covers(_ next:SpeechRequest, words:String, previous:Intent?, task:UUID) -> Bool {
        guard let previous, previous.revision?.trip == task, previous.request.step == 0,
              previous.request.purpose == .plan || previous.request.purpose == .extend,
              previous.request.correctionStart == nil, !previous.request.checksPause,
              !previous.request.editorOnly, !previous.request.scansList,
              next.extendsCoverage(of:previous.request), let prior = previous.revision?.spoken.trimmed,
              !prior.isEmpty, words.trimmed.utf8.starts(with:prior.utf8),
              words.trimmed.utf8.count > prior.utf8.count else { return false }
        return true
    }

    /// Only an exact source revision can update an intent. A subsequent
    /// turn may provide new instructions, but cannot revive a retired run.
    func assign(_ request: SpeechRequest, words: String, trip: Trip?, display: UInt32?,
                phase: TravelPhase, now: TimeInterval, ledger:ActionLedger? = nil) -> Assignment {
        let previous = intents[request.id]
        guard request.turn >= latestTurn, request.revision > (previous?.request.revision ?? 0),
              request.turn > latestTurn || active == request.id || previous != nil else { return .ignored }
        if request.turn == lostTargetTurn {
            return .blocked("输入目标已变化，未提交。请确认当前目标。")
        }
        sequence &+= 1
        latestTurn = request.turn
        intents[request.id] = Intent(request:request,revision:previous?.revision,state:.assigning,sequence:sequence)
        if intents.count > 128 {
            let inactive = intents.filter { key, value in
                guard key != request.id, key != active else { return false }
                switch value.state {
                case .completed,.cancelled,.superseded,.needsUser: return true
                default: return false
                }
            }
            if let oldest = inactive.min(by:{ $0.value.sequence < $1.value.sequence }) { intents[oldest.key] = nil }
        }
        guard ![.approval,.guiding,.paused].contains(phase),
              request.task.map({ !revoked.contains($0) }) ?? true,
              !words.trimmed.isEmpty, words.count <= LiveOperator.speechLimit else {
            return block(request,"操作已暂停或目标已变化，请先确认当前任务。")
        }
        if let closed = closedQuestion, closed.task == owner,
           request.task == nil || request.task == closed.task {
            guard request.issuedAt >= closed.at, !request.amendment,
                  request.purpose == .plan || request.purpose == .observe else {
                return block(request,"原问题已关闭，未沿用回答。请重新说明完整操作。")
            }
        }
        let same = trip.map { $0.id == owner && !revoked.contains($0.id) } ?? false
        if request.correctionStart == 0 && !request.amendment {
            let standalone = request.purpose == .resolve && request.task == nil && !phase.active
            let linked = request.purpose == .repair && same && phase.active && request.task == trip?.id &&
                request.step == trip?.steps.count
            guard previous == nil, standalone || linked else {
                return block(request,"本次改口没有可核对的目标，请重新说明。")
            }
        } else if request.correctionStart != nil {
            guard request.purpose == .repair, same, phase.active, let trip, request.task == trip.id,
                  previous?.revision?.trip == trip.id, request.step == trip.steps.count,
                  request.correction(in:words)?.trimmed.isEmpty == false else {
                return block(request,"原步骤已变化，请重新说明要更正的操作。")
            }
        }
        if let current = trip, same, phase.active || phase == .finished,
           request.task == current.id || previous?.revision?.trip == current.id,
           current.steps.count >= request.step, request.purpose != .observe, request.purpose != .repair,
           request.purpose == .extend || request.amendment {
            if let stored = previous?.revision, stored.trip == current.id {
                return .append(stored.revised(words))
            }
            return .append(LiveRevision(trip:current.id,spoken:words,extending:current.goal))
        }
        // A new, independently admitted plan needs no ownership inference
        // if the retired worker never reached the driver. Keep its context
        // for explicit continuations. Never revive its proposal or approval.
        let facts = candidateFacts(display:display,now:now)
        if same, phase == .failed, let trip, trip.phase == .failed, trip.steps.isEmpty,
           request.task == trip.id, request.step == 0, request.authorizesPlan,
           let active, let retired = active == request.id ? previous : intents[active],
           case .needsUser = retired.state, retired.revision?.trip == trip.id,
           let ledger, facts.first?.id == trip.id,
           facts.allSatisfy({ $0.unissued && !ledger.hasDeliveryOrClaim($0.id) }) {
            let newTurn = previous == nil && request.purpose == .plan &&
                !request.amendment && retired.request.turn < request.turn
            if newTurn || (active == request.id && covers(request,words:words,previous:previous,task:trip.id)) {
                return .start
            }
        }
        let continuation = request.purpose == .plan && same && request.task == owner &&
            (phase == .failed || phase == .finished) && request.effect != .fresh &&
            facts.contains {
                $0.id == owner && $0.entry.count == request.step &&
                    (phase == .failed || $0.uncertain || $0.editor != nil)
            }
        let review = request.purpose == .resolve || request.purpose == .extend || request.purpose == .repair ||
                     (phase.active && request.purpose == .plan) || request.amendment || continuation
        if review {
            var selected = facts
            if request.checksCompletion {
                guard request.amendment, request.correctionStart == 0, request.step == 0,
                      active == request.id, previous?.request.turn == request.turn,
                      previous?.request.purpose == .plan, previous?.request.step == 0,
                      let source = previous?.revision?.spoken.trimmed, !source.isEmpty,
                      words.trimmed.utf8.starts(with:source.utf8),
                      words.trimmed.utf8.count > source.utf8.count,
                      previous?.request.coverage.lowerBound == request.coverage.lowerBound,
                      previous?.request.coverage.upperBound == request.prefixBytes,
                      request.coverage.upperBound > request.prefixBytes,
                      let target = request.task, case .planning(target)? = previous?.state,
                      let fact = selected.first(where:{ $0.id == target }),
                      !fact.uncertain, fact.entry.count == 0, fact.entry.steps.isEmpty,
                      fact.entry.request.trimmed.utf8.elementsEqual(source.utf8) else {
                    return block(request,"原操作已有进展或状态变化，未重复执行。")
                }
                selected = [fact]
            }
            return .evaluate(Assessment(request:request,words:words,candidates:selected,
                                        deadline:now + Self.lifetime))
        }
        return .start
    }

    // Completion checks are read-only work on one incomplete prefix.
    // A newer, fully admitted spelling makes that question obsolete. This
    // never releases an explicit correction, pause or prior submission.
    func replacesCompletion(_ assessment:Assessment, with request:SpeechRequest, words:String,
                            task:Trip, display:UInt32?, now:TimeInterval, ledger:ActionLedger) -> Bool {
        let prefix = assessment.request
        guard prefix.checksCompletion, !prefix.checksPause, prefix.purpose == .repair,
              request.authorizesPlan, request.extendsCoverage(of:prefix),
              request.task == task.id, request.step == 0, task.steps.isEmpty,
              active == request.id, owner == task.id, now < assessment.deadline,
              words.utf8.starts(with:assessment.words.utf8), words.utf8.count > assessment.words.utf8.count,
              assessment.candidates.count == 1, let fact = assessment.candidates.first,
              fact.unissued, fact.id == prefix.task, stillValid(fact,display:display,now:now),
              !ledger.hasDeliveryOrClaim(task.id), !ledger.hasDeliveryOrClaim(fact.id) else { return false }
        return true
    }

    @discardableResult func block(_ request: SpeechRequest, _ reason: String) -> Assignment {
        intents[request.id]?.state = .needsUser(reason)
        return .blocked(reason)
    }

    func bind(_ request: SpeechRequest, to revision: LiveRevision, boundary:BoundaryCheck? = nil) {
        guard intents[request.id]?.request == request else { return }
        closedQuestion = nil
        boundaryCheck = request.requiresBoundaryCheck ? boundary : nil
        if let active, active != request.id, let prior = intents[active] {
            switch prior.state {
            case .planning,.assigning: intents[active]?.state = .superseded(request.id)
            case .issued:
                if let previous = prior.revision { intents[active]?.state = .checking(previous.trip) }
            default: break
            }
        }
        owner = revision.trip
        active = request.id
        intents[request.id]?.revision = revision
        intents[request.id]?.state = .planning(revision.trip)
    }

    /// A late driver notification for an older run is still a delivery
    /// fact in the ledger. It must not advance a different intent.
    func issued(_ action:UUID, task:UUID, evidence:SpeechRequest?) {
        guard let evidence, owns(evidence,task:task),
              case .planning(let planned)? = intents[evidence.id]?.state, planned == task else { return }
        intents[evidence.id]?.state = .issued(action)
    }

    func reconcile(_ action:UUID, task:UUID, evidence:SpeechRequest?, uncertain:Bool) {
        guard let evidence, owns(evidence,task:task),
              case .issued(let issued)? = intents[evidence.id]?.state, issued == action else { return }
        intents[evidence.id]?.state = uncertain ? .checking(task) : .planning(task)
    }

    /// A repeated request is a status inquiry. It may release a hold on
    /// the original proposal, but it never supplies new input authority.
    enum Repetition:Equatable { case running, completed, pending, notSent, unbound }
    func repetition(for task:UUID, display:UInt32?, now:TimeInterval, pending:Bool) -> Repetition {
        guard task == owner, !revoked.contains(task), let active, let item = intents[active],
              item.revision?.trip == task else { return .unbound }
        if pending { return .pending }
        switch item.state {
        case .checking,.issued: return .pending
        case .planning,.assigning: return .running
        case .completed,.needsUser:
            guard let fact = candidateFacts(display:display,now:now).first(where:{ $0.id == task }) else { return .unbound }
            if fact.uncertain { return .pending }
            if case .completed = item.state { return .completed }
            return .notSent
        case .cancelled,.superseded: return .unbound
        }
    }

    func owns(_ request:SpeechRequest, task:UUID) -> Bool {
        active == request.id && owner == task && !revoked.contains(task) &&
            intents[request.id]?.request.revision == request.revision
    }

    func boundaryState(_ request:SpeechRequest,task:UUID) -> LiveCommand.State {
        guard request.requiresBoundaryCheck, let source = inputSource(request,task:task),
              let boundaryCheck else { return .unavailable }
        return boundaryCheck(source.trimmed)
    }

    // Ownership also survives a pause or failed assignment so context can
    // be recovered. Only a bound worker may request a new desktop effect.
    func inputSource(_ request:SpeechRequest, task:UUID) -> String? {
        guard owns(request,task:task), let intent = intents[request.id], intent.request == request,
              let bound = intent.revision, bound.trip == task else { return nil }
        switch intent.state {
        case .planning(let id), .checking(let id):
            // ActionLedger independently fences any unsettled delivery.
            return id == task ? bound.spoken : nil
        default: return nil
        }
    }

    /// Supply the immediately preceding accepted microphone turn only
    /// to the independent reader. It may supply context, never a command.
    func pendingArgument(before request:SpeechRequest, in trip:Trip, ledger:ActionLedger) -> String? {
        guard request.turn > 1, request.task == trip.id, request.purpose == .extend,
              request.correctionStart == nil, !request.checksPause, !request.editorOnly,
              request.decisionSource != nil, !request.checksCompletion, !trip.inspectionOnly,
              !ledger.pending(trip.id), let words = inputSource(request,task:trip.id),
              !Boundary.sensitive(words), !ConversationHistory.privateContent(words),
              let bound = intents[request.id]?.revision,
              bound.goal(for:words).utf8.elementsEqual(trip.goal.utf8) else { return nil }
        let parents = intents.values.filter {
            $0.state == .superseded(request.id) && $0.revision?.trip == trip.id &&
                $0.request.turn == request.turn-1
        }
        guard parents.count == 1, let parent = parents.first, let old = parent.revision,
              parent.request.purpose == .plan || parent.request.purpose == .extend,
              parent.request.correctionStart == nil, parent.request.decisionSource != nil,
              parent.request.receivedAt <= request.receivedAt,
              parent.request.receivedAt.duration(to:.now) < .seconds(Self.lifetime),
              !Boundary.sensitive(old.spoken), !ConversationHistory.privateContent(old.spoken),
              !old.spoken.trimmed.isEmpty, !old.spoken.contains(LiveRevision.additionSeparator),
              trip.goal.utf8.elementsEqual((old.goal(for:old.spoken) + LiveRevision.additionSeparator + words).utf8),
              ledger.hasUnfilledTarget(task:trip.id,intent:parent.request.id) else { return nil }
        return old.spoken
    }
}
