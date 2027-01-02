import Foundation

/// An observation request never owns the input driver.
public enum SpeechPreparation: Sendable {
    case automatic, words, screen

    /// Only the keyed model decision can opt a live preview into a tool lane.
    func resolved(for policy: NavigationPolicy) -> Self? {
        guard policy.continuousLive else { return self }
        switch policy.planningRoute {
        case .tools: return .words
        case .parallel, .visual: return .screen
        case .automatic: return self == .words ? nil : .screen
        }
    }
}

/// Work scheduled while the user is speaking never has access to a surface.
/// A draft is usable only once, for the same turn, words, task, display and mode.
/// A visual prediction also needs a second, newly acquired frame.
@MainActor final class SpeechForecast {
    final class Generation {
        enum State { case running, recoverable, finished }
        @MainActor lazy var timing = PlanningRace()
        var state = State.running
        var allowsReplacement = true
        var offered = false
        var completed: Proposal?
        var visualStarted: ContinuousClock.Instant?
        var feedback = ""
        var view:ViewRequirement?
        var fullPlan = false
    }
    struct Candidate {
        let generation = Generation()
        let key: String
        let revision: UInt64
        let policy: ForecastPolicy
        let relative: Bool
        let native: Bool
        let planning: Bool
        let route: SpeechPreparation
        let scene: Snapshot?
        let started: ContinuousClock.Instant
        func compatible(revision: UInt64, policy: NavigationPolicy) -> Bool {
            self.revision == revision && self.policy == ForecastPolicy(policy)
        }
        func fits(key: String, revision: UInt64, policy: NavigationPolicy) -> Bool {
            current(for: key) && compatible(revision:revision,policy:policy) &&
            (route != .automatic || planning == policy.visualIntent)
        }
        var quick: Task<LocalIntent.Draft?, Never>?
        var visual: Task<Proposal?, Never>?
        var progress: PreparedSteps?
        var whileSpeaking = false
        var paired = false
        @MainActor func cancel() { progress?.cancel(); quick?.cancel(); visual?.cancel() }
        func current(for key: String) -> Bool {
            self.key.utf8.elementsEqual(key.utf8) && started.duration(to:.now) < .seconds(5)
        }
    }

    private var candidates: [Candidate] = []
    private var selected: Candidate?
    private var ownerTask: UUID?
    private var admittedRevision: UInt64?
    private var openingID: UUID?
    struct Reuse {
        var finished = 0
        var joined = 0
        var quick = 0
        var declined = 0
    }
    private(set) var reuse = Reuse()
    // A worker moves out of selected while its consumer is awaiting it.
    // Cancellation still belongs to that selection, never a later preview.
    private var selection: UInt64 = 0
    private var readingText: Task<LocalIntent.Draft?, Never>?
    private var readingScreen: Task<Proposal?, Never>?
    var visualOnly: Bool { selected?.visual != nil && selected?.quick == nil }

    // Only unissued previews share this slot. No packet, reservation, trip or
    // stream exists until the spelling settles. A formal selection clears the
    // slot synchronously and can only adopt an already started candidate.
    private struct Pending {
        let key: String
        let revision: UInt64
        let policy: NavigationPolicy
        let first: ContinuousClock.Instant
        var words: String
        var route: SpeechPreparation
        var scene: Snapshot?
        var onFirst: (@MainActor (VisualOpening) -> Void)?
        var text: Bool

        func compatible(_ revision: UInt64, _ other: NavigationPolicy) -> Bool {
            self.revision == revision && ForecastPolicy(policy) == ForecastPolicy(other) &&
                policy.visualIntent == other.visualIntent && policy.liveApplicationNames == other.liveApplicationNames
        }
    }
    private let revisions = RevisionBuffer<Pending>()
    private var pending: Pending? { revisions.value }
    // Permit a newly grounded spelling to replace a scheduled but unsent
    // screen read. A worker already using a channel cannot grant a second one.
    func canRefineScreen(_ words:String, turn:Int) -> Bool {
        guard let draft = pending, draft.route == .screen, draft.policy.speechTurn == turn,
              draft.policy.continuousLive, !draft.key.isEmpty,
              !LiveRevision.literal(draft.words), !LiveRevision.literal(words),
              !ConversationCue.hasReplacement(words) else { return false }
        let key = ForecastGoal.key(words)
        return key.utf8.count > draft.key.utf8.count && key.utf8.starts(with:draft.key.utf8)
    }
    private func clearPending() {
        revisions.cancel()
    }
    private var previewTurn: Int? {
        pending?.policy.speechTurn ?? candidates.last?.policy.speechTurn ?? selected?.policy.speechTurn
    }
    private func clearQueue() {
        clearPending()
        for row in candidates { row.cancel() }
        candidates.removeAll()
    }
    func clearPreviews() {
        clearQueue()
        // A new speech turn withdraws provisional work only. A foreground
        // consumer already bound to a trip still owns its original request.
        if ownerTask == nil { closeSelection() }
    }
    private func closeSelection() {
        selection &+= 1
        ownerTask = nil
        admittedRevision = nil
        openingID = nil
        readingText?.cancel()
        readingText = nil
        readingScreen?.cancel()
        readingScreen = nil
        selected?.cancel()
        selected = nil
    }

    func reset() {
        clearQueue()
        closeSelection()
    }

    func prepare(_ words: String, planner: ModelPlanner, scene: Snapshot?, policy: NavigationPolicy,
                 route: SpeechPreparation, onFirst: (@MainActor (VisualOpening) -> Void)? = nil) {
        guard ExecutionFeatures.preparePlans else { return }
        if policy.continuousLive, let turn = policy.speechTurn, planner.ownsForeground(turn) { return }
        if let turn = policy.speechTurn, let prior = previewTurn, turn != prior {
            guard turn > prior else { return }
            clearPreviews()
        }
        guard let route = route.resolved(for:policy) else { return }
        // A reminder or a reference has no self-contained visual task.
        // Leave the owner's in-flight request and preview untouched.
        if policy.continuousLive, PlanningFocus.urgency(words) || RequestContinuity.selectionModifier(words) {
            return
        }
        guard planner.isPrivateSession, (2...360).contains(words.count),
              !ScreenReference.isIncomplete(words), !LocalIntent.isAsideOrRefusal(words),
              !Boundary.sensitive(words), ConversationCue.recognize(words) == nil,
              TaskReference.parse(words) == nil else { clearPending(); return }
        if policy.continuousLive && !policy.modelReady {
            let destination = LiveOpening.namedDestination(words)
            guard LiveOperator.canPreview(words),
                  !SpokenContinuation.previewMissingQualifier(words),
                  !SpokenContinuation.objectInProgress(words),
                  !LiveOpening.partialSpelling(destination,names:policy.liveApplicationNames) else {
                if let earlier = pending, ForecastGoal.key(words).hasPrefix(earlier.key) { clearPending() }
                return
            }
        }
        let revision = planner.memory.revision
        let key = ForecastGoal.key(words)
        let now = ContinuousClock.now
        let previous = pending.flatMap { $0.compatible(revision,policy) ? $0 : nil }
        // A second pass over an older prefix can arrive after its longer
        // spelling. Do not discard a newer preview or its visual opening.
        if let previous, previous.key != key, previous.key.hasPrefix(key) { return }
        if let latest = candidates.last, latest.compatible(revision:revision,policy:policy),
           latest.current(for:latest.key), latest.key != key {
            if latest.key.hasPrefix(key) { return }
            // More syllables in the same burst must not continually revoke
            // a paid preview. Its result stays scoped to the old spelling.
            // Admission of the longer request never waits for this slot.
            if policy.continuousLive, policy.speechTurn != nil,
               latest.visual?.isCancelled == false, latest.generation.state == .running,
               SpeechRevision.grows(key,after:latest.key) {
                clearPending()
                return
            }
        }
        if route == .automatic, let previous, previous.route != .automatic, previous.key == key { return }
        if let previous, previous.key == key, previous.route != .automatic, route != .automatic {
            // Keep the original deadline. Text and visual events may be
            // received in either order and repeated on every captured frame.
            revisions.update { draft in
                if route == .words { draft.text = true }
                else {
                    draft.route = .screen
                    // Opening tickets use the exact visual spelling, including
                    // punctuation omitted from the association key.
                    if previous.onFirst == nil || onFirst != nil { draft.words = words }
                    if let scene, previous.scene.map({ scene.taken >= $0.taken }) != false {
                        draft.scene = scene
                    } else if scene == nil { draft.scene = nil }
                    if let onFirst { draft.onFirst = onFirst }
                }
            }
            return
        }
        clearPending()
        // A paid worker can gain a missing peer, or undergo the existing
        // single recoverable refresh, without another settling interval.
        if route != .automatic, candidates.last?.fits(key:key,revision:revision,policy:policy) == true {
            schedule(words,planner:planner,scene:scene,policy:policy,route:route,onFirst:onFirst,
                     revision:revision)
            return
        }
        // A short trailing interval catches adjacent ASR packets. Cap the
        // whole burst at the existing automatic look interval so continuing
        // speech can still reach a useful first step before the verdict.
        let first = previous?.first ?? now
        // Start a grounded visual lookup on this frame. For ungrounded
        // drafts keep a fixed burst deadline even while more words arrive.
        let grounded = route == .screen && previous == nil && candidates.isEmpty &&
            policy.continuousLive && policy.runsDirectly &&
            scene.map { (-0.55...0).contains($0.taken.timeIntervalSinceNow) } == true &&
            (ClickAlignment.exactControl(words) != nil || SpokenContinuation.suppliesSelection(words) ||
             ScreenReference.position(in:words) != nil)
        let next = Pending(key:key,revision:revision,policy:policy,first:first,words:words,
                           route:route,scene:route == .words ? nil : scene,
                           onFirst:onFirst,text:route == .words)
        revisions.collect(next,from:first,now:now,quiet:grounded ? .zero :
            .milliseconds(route == .automatic ? 150 : 65),maximum:.milliseconds(150)) {
            [weak self, weak planner] draft in
            guard let self, let planner, planner.memory.revision == draft.revision else { return }
            schedule(draft.words,planner:planner,scene:draft.scene,policy:draft.policy,route:draft.route,
                     onFirst:draft.onFirst,revision:draft.revision,includeText:draft.text)
        }
    }

    // A retained, compatible Live prefix can finish. An actual replacement
    // was removed before this check. Admission never queues behind this limit.
    private func makeVisualRoom(live: Bool) -> Bool {
        let running = candidates.indices.filter {
            candidates[$0].visual != nil && candidates[$0].generation.state == .running
        }
        if live { return running.isEmpty }
        guard running.count >= 2 else { return true }
        guard let index = running.first(where: { !candidates[$0].generation.offered }) else { return false }
        candidates[index].progress?.cancel()
        candidates[index].progress = nil
        candidates[index].visual?.cancel()
        candidates[index].visual = nil
        return true
    }

    private func schedule(_ words:String,planner:ModelPlanner,scene:Snapshot?,policy:NavigationPolicy,
                          route:SpeechPreparation,onFirst:(@MainActor (VisualOpening) -> Void)?,
                          revision:UInt64,includeText:Bool = false) {
        let key = ForecastGoal.key(words)
        // The foreground may have been admitted during the debounce.
        if policy.continuousLive, let turn = policy.speechTurn, planner.ownsForeground(turn) { return }
        // Do not occupy a visual request slot for a likely native
        // browser tool. A preview itself never selects a destination.
        if policy.continuousLive {
            if policy.allowsLiveShortcut, LiveOpening.leadingApp(words,names:policy.liveApplicationNames) != nil { return }
        } else if policy.localIntents, !policy.preferPlanner,
                  BrowserClause(words) != nil || BrowserClause.opening(words) != nil ||
                  LiveOpening.match(words,names:policy.liveApplicationNames) != nil { return }
        let relative = ScreenReference.needsScreen(words)
        let screen = (route == .words ? nil : scene).flatMap { frame -> Snapshot? in
            guard frame.monitor.id == policy.displayID, frame.taken.timeIntervalSinceNow > -1.1,
                  frame.image != nil, !frame.focus.secure, !Boundary.restricted(frame.focus.bundle),
                  planner.forecastStillCurrent(frame) else { return nil }
            return frame
        }
        let wantsVisual = screen != nil && (route != .words || policy.visualIntent || relative)
        let textLane = policy.continuousLive ? policy.planningRoute.text : (route != .screen || includeText)
        let wantsText = textLane && !relative && policy.localIntents && !policy.visualIntent && !policy.preferPlanner
        guard wantsText || wantsVisual else { return }

        // Fill only the missing worker of the same prediction. Neither order
        // of delivery can cancel its peer, even before the first Task runs.
        let match = candidates.lastIndex { $0.fits(key: key, revision: revision, policy: policy) }
        let prior = match.map { candidates[$0] }
        if let match, match != candidates.indices.last { return }
        let addText = wantsText && prior?.quick == nil
        let addVisual = wantsVisual && prior?.visual == nil
        let replaceVisual: Bool
        if wantsVisual, let prior, prior.visual != nil, let before = prior.scene, let screen {
            // A recoverable transport failure allows a single replacement.
            // Keep its original deadline and the already paid text worker.
            replaceVisual = prior.generation.state == .recoverable && prior.generation.allowsReplacement
                && prior.progress?.bound != true && prior.planning == policy.visualIntent
                && (route == prior.route || (route == .screen && prior.route == .automatic))
                && screen.taken > before.taken && screen.canKeepCue(from: before)
                && screen.significantlyDiffers(from: before)
        } else { replaceVisual = false }
        guard addText || addVisual || replaceVisual else { return }

        if let match { candidates.remove(at: match) }
        candidates.removeAll { item in
            let stale = !item.compatible(revision:revision,policy:policy)
                || item.started.duration(to: .now) >= .seconds(5)
                || (route != .automatic && (item.route == .automatic || !key.hasPrefix(item.key)))
            // Completing a name or number invalidates the earlier argument.
            // A distinct follow-up clause can still use the first opening.
            if !stale {
                guard item.key != key, !item.generation.offered,
                      case .replaced = LiveRevision.compare(key,after:item.key) else { return false }
            }
            item.cancel()
            return true
        }
        let startVisual = (addVisual || replaceVisual) && makeVisualRoom(live:policy.continuousLive)
        var row: Candidate
        if let prior, !startVisual {
            row = prior
        } else {
            row = Candidate(key:key, revision:revision, policy:ForecastPolicy(policy),
                            relative:relative, native:planner.canOfferMarkTools,
                            planning:policy.visualIntent, route:route, scene:screen, started:prior?.started ?? .now)
            row.quick = prior?.quick
            if replaceVisual {
                prior?.progress?.cancel()
                row.generation.allowsReplacement = false
            }
        }
        let preparationScope = policy.continuousLive ? planner.plans.preview(turn:policy.speechTurn,words:words) : nil
        if policy.continuousLive, policy.speechTurn != nil, preparationScope == nil {
            if let prior { candidates.append(prior) }
            return
        }
        if addText {
            row.quick = Task { [weak planner] in
                guard !Task.isCancelled else { return nil }
                return try? await PlanCoordinator.$current.withValue(preparationScope) {
                    try await planner?.requestIntent(words,liveStep:policy.continuousLive && policy.planningRoute.text)
                }
            }
        }
        if let screen, startVisual {
            var draft = Trip(goal:words, mode:policy.mode, rehearsal:false)
            row.generation.view = draft.viewRule
            // A preview started after a planning handoff must carry that
            // contract into admission, including non-inspection tasks.
            draft.planFirst = policy.visualIntent || (draft.inspectionOnly && draft.viewRule?.comparison == true)
            row.generation.fullPlan = draft.planFirst
            let hint = relative ? (policy.previewPositionHint ?? ForecastGoal.positionHint) : ""
            row.generation.feedback = hint
            var context = PlanningContext(trip:draft, scene:screen, feedback:hint)
            context.automaticOperation = policy.runsDirectly
            if !draft.inspectionOnly, policy.runsDirectly, policy.cadence.pipeline, planner.supportsStepStream, !relative,
               DeviceDialogue().interpret(words) != .look, GeneralEntry(context) == nil {
                row.progress = PreparedSteps(words)
                context.preparedSteps = row.progress
                if route == .screen, !draft.planFirst, let onFirst {
                    context.duringSpeech = true
                    row.whileSpeaking = true
                    row.progress?.onFirst = { [weak self, weak planner] opening in
                        guard let self, let planner, planner.memory.revision == revision,
                              pending == nil || pending?.key == key,
                              let latest = candidates.last, latest.progress?.id == opening.request,
                              latest.fits(key:key,revision:revision,policy:policy) else { return }
                        latest.generation.allowsReplacement = false
                        latest.generation.offered = true
                        onFirst(opening)
                    }
                }
            }
            let preparation = context
            let generation = row.generation
            row.visual = Task { [weak planner] in
                guard !Task.isCancelled else { return nil }
                generation.visualStarted = .now
                let proposal: Proposal?
                do {
                    proposal = try await PlannerTiming.$contest.withValue(generation.timing) {
                        try await PlanCoordinator.$current.withValue(preparationScope) {
                            try await planner?.predict(preparation)
                        }
                    }
                    generation.state = .finished
                    if !Task.isCancelled { generation.completed = proposal }
                } catch {
                    // A different picture cannot fix cancellation, missing
                    // credentials, request limits or server-side throttling.
                    generation.state = !Task.isCancelled && PlanRecovery.canRetry(error) ? .recoverable : .finished
                    proposal = nil
                }
                preparation.preparedSteps?.finishedGenerating(proposal)
                return proposal
            }
        }
        if row.quick != nil || row.visual != nil { candidates.append(row) }
        if candidates.filter({ $0.quick != nil }).count > 3,
           let i = candidates.firstIndex(where: { $0.quick != nil }) {
            candidates[i].quick?.cancel()
            candidates[i].quick = nil
        }
        if candidates.filter({ $0.visual != nil }).count > 3,
           let i = candidates.firstIndex(where: { $0.visual != nil }) {
            candidates[i].progress?.cancel()
            candidates[i].progress = nil
            candidates[i].visual?.cancel()
            candidates[i].visual = nil
        }
        candidates.removeAll { $0.quick == nil && $0.visual == nil }
    }

    // A paid forecast already includes the prior result in the conversation.
    // Leave it on the normal admission path with all frame checks intact.
    func hasVisual(_ words: String, revision: UInt64, policy: NavigationPolicy) -> Bool {
        let key = ForecastGoal.key(words)
        return candidates.contains {
            $0.visual?.isCancelled == false && $0.generation.state != .recoverable &&
            $0.fits(key:key, revision:revision, policy:policy) &&
            $0.relative == ScreenReference.needsScreen(words)
        }
    }

    @discardableResult func select(_ words: String, revision: UInt64, policy: NavigationPolicy) -> Bool {
        // A delayed route for turn N may arrive after N+1 has paid for a
        // prediction of identical words. It cannot take or revoke that work.
        if let previewTurn, policy.speechTurn != previewTurn { return false }
        let key = ForecastGoal.key(words)
        guard !Task.isCancelled, !Boundary.sensitive(words), !LocalIntent.isAsideOrRefusal(words),
              !ScreenReference.isIncomplete(words), ConversationCue.recognize(words) == nil,
              TaskReference.parse(words) == nil else { reset(); return false }
        let relative = ScreenReference.needsScreen(words)
        func accepts(_ item: Candidate) -> Bool {
            item.relative == relative && item.fits(key:key,revision:revision,policy:policy) &&
                (policy.visualOpening == nil || (item.route == .screen && item.progress?.id == policy.visualOpening?.request))
        }
        // A duplicate admission before a trip exists does not erase a paid
        // worker. Never transfer an attached or partially consumed pair.
        if candidates.isEmpty, pending == nil, ownerTask == nil, readingScreen == nil, readingText == nil,
           let selected, !selected.paired, accepts(selected), openingID == policy.visualOpening?.request {
            return true
        }
        let index = candidates.lastIndex(where: accepts)
        var match = index.map { candidates.remove(at:$0) }
        if policy.visualIntent { match?.quick?.cancel(); match?.quick = nil }
        reset()
        selected = match
        guard match != nil else { return false }
        admittedRevision = revision
        openingID = policy.visualOpening?.request
        return true
    }

    func bind(to id: UUID, policy: NavigationPolicy, revision: UInt64) {
        guard let selected, selected.policy.speechTurn == policy.speechTurn else { return }
        guard ownerTask == nil || ownerTask == id, selected.policy == ForecastPolicy(policy),
              openingID == policy.visualOpening?.request, admittedRevision == revision
        else { closeSelection(); return }
        if ownerTask == nil, let start = selected.generation.visualStarted {
            LatencyTrace.record(.forecastLead, LatencyTrace.ms(since:start), task:id, kind:.visual)
        }
        ownerTask = id
    }

    // Recording the newly admitted utterance and its initial status updates
    // history. Only those writes may advance the selected draft's revision.
    func recorded(_ words: String, task: UUID?, from previous: UInt64, to current: UInt64) {
        guard let selected, let ownerTask, admittedRevision == previous,
              task == ownerTask || (task == nil && openingID != nil && selected.revision == previous),
              selected.key.utf8.elementsEqual(ForecastGoal.key(words).utf8) else { return }
        admittedRevision = current
    }

    func intent(_ words: String, provider: BrowserSearch.Provider) async -> LocalIntent? {
        try? await takeIntent(words,provider:provider,current:nil,launchOnly:nil,planner:nil)
    }

    func takeIntent(_ words: String, provider: BrowserSearch.Provider, current: Trip?,
                    launchOnly: Bool?, planner: ModelPlanner?) async throws -> LocalIntent? {
        guard selected?.current(for:ForecastGoal.key(words)) == true, selected?.policy.provider == provider,
              ownerTask == nil || ownerTask == current?.id, planner == nil || admittedRevision == planner?.memory.revision,
              current.map({ $0.steps.isEmpty && $0.notes.isEmpty && !$0.inspectionOnly && !$0.rehearsal &&
                  $0.execution == nil && $0.mode == selected?.policy.mode && ForecastGoal.same($0.goal,words) }) != false
        else { return nil }
        if let launchOnly, selected?.policy.live != launchOnly, selected?.policy.route.text != true {
            return selected?.visual != nil || selected?.paired == true ? .screen : nil
        }
        let paired = selected?.visual != nil || selected?.paired == true
        guard let job = selected?.quick else { return paired ? .screen : nil }
        let waitingSince = ContinuousClock.now
        let owner = selection
        readingText = job
        selected?.quick = nil
        if selected?.visual == nil { selected = nil }
        let draft = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
        guard owner == selection else { throw CancellationError() }
        readingText = nil
        try Task.checkCancellation()
        guard planner == nil || admittedRevision == planner?.memory.revision else { return nil }
        guard let draft else { return paired ? .screen : nil }
        let directed = planner?.isPrivateSession == true && current?.voiceView != nil
        let value = LocalIntent.decode(draft.content,source:words,preferred:provider,modelDirected:directed,
                                       applicationSpelling:current?.applicationSpelling)
        if value == .clarify {
            if paired { return .screen }
            // A model's explicit question for the exact admitted prefix
            // is already a result. Do not send the same words a second time.
            return directed && draft.words.utf8.elementsEqual(words.utf8) ? .clarify : nil
        }
        // A caller can still reject the shortcut (e.g. a partial app name).
        // Its visual peer belongs to the same race until actually claimed.
        reuse.quick &+= 1
        LatencyTrace.record(.forecastReady, LatencyTrace.ms(since:waitingSince), task:current?.id, kind:.text)
        return value
    }

    private func eligible(_ candidate: Candidate, for current: PlanningContext, planner: ModelPlanner?) -> Bool {
        let trip = current.trip, scene = current.scene
        let local = trip.mode == .automatic && !trip.planFirst && !candidate.relative
            ? candidate.generation.completed : nil
        guard !Task.isCancelled, ownerTask == nil || ownerTask == trip.id,
              openingID == current.visualOpening?.request, current.stepStream?.superseded != true,
              candidate.current(for:ForecastGoal.key(trip.goal)), candidate.policy.mode == trip.mode,
              candidate.route == .screen || candidate.planning == trip.planFirst,
              !trip.rehearsal, !trip.forcedInspection, !trip.checkingPosition, !trip.recheckIntent,
              candidate.generation.view == trip.viewRule, !trip.selectedSort, trip.markedTarget == nil,
              !trip.inspectionOnly || trip.viewRule?.singleScreen == true,
              trip.steps.isEmpty, trip.notes.isEmpty, trip.execution == nil, trip.missingApplication == nil,
              trip.speechCoverage.change(for:trip.goal) == nil, !current.retryingPlan,
              !current.duringSpeech, !current.resumingElsewhere, !current.verifyReceiptOnly,
              current.markReview == nil, current.preparedSteps == nil, current.markup.isEmpty,
              current.historyFrames.isEmpty, current.returnView == nil, current.taskSlots.isEmpty,
              current.comparison.isEmpty, current.recalled == nil, current.crop == nil, current.missedAt == nil,
              current.feedback.utf8.elementsEqual(candidate.generation.feedback.utf8),
              candidate.relative == ScreenReference.needsScreen(trip.goal),
              let before = candidate.scene, scene.taken >= before.taken, scene.image != nil,
              scene.matchesForecast(from:before,completed:local)
        else { return false }
        // Recording this very capture does not supply a prior observation.
        // Older pages and parked tasks do add context absent from a draft.
        guard current.pages.allSatisfy({ $0.task == trip.id && $0.time == scene.taken && $0.step == 0 }) else { return false }
        if let planner {
            guard admittedRevision == planner.memory.revision, planner.forecastStillCurrent(scene,completed:local),
                  candidate.native == planner.canOfferMarkTools else { return false }
        }
        if let opening = current.visualOpening {
            guard opening.request == candidate.progress?.id, candidate.route == .screen,
                  opening.words.utf8.elementsEqual(trip.goal.utf8), current.stepStream != nil else { return false }
        }
        return true
    }

    /// A ready step may suppress redundant intent inference. It still has to
    /// win ordinary admission, stream validation, and execution review.
    func hasOpening(_ context: PlanningContext, planner: ModelPlanner) -> Bool {
        guard let candidate = selected, let job = candidate.visual, !job.isCancelled,
              ownerTask == context.trip.id, !context.trip.planFirst, !context.trip.inspectionOnly, let scene = candidate.scene,
              eligible(candidate,for:context,planner:planner) else { return false }
        let first: Instruction
        if let reply = candidate.generation.completed {
            guard reply.after == .observe, !reply.sequence, reply.instructions.count == 1,
                  let instruction = reply.instructions.first else { return false }
            first = instruction
        } else {
            guard candidate.generation.state == .running, context.stepStream != nil,
                  let step = candidate.progress?.opening else { return false }
            first = step
        }
        guard PreparedSteps.stillMatches(first,before:scene,now:context.scene) else { return false }
        let words = context.trip.goal
        if case .direct(let item) = first, case .launch(let name) = item.action {
            guard !item.needsPermission, Boundary.permitsAppName(name),
                  let requested = LiveOpening.namedDestination(words), !requested.more else { return false }
            return requested.name.normalized == name.normalized
        }
        guard let opening = VisualOpening(words,first:first,request:candidate.progress?.id ?? context.trip.id)
        else { return false }
        return (try? opening.verify(Proposal([first],after:.observe),scene:context.scene)) != nil
    }

    func prediction(_ current: PlanningContext) async -> Proposal? {
        try? await takePrediction(current,planner:nil)
    }

    func takePrediction(_ current: PlanningContext, planner: ModelPlanner?, race: PlanningRace? = nil) async throws -> Proposal? {
        guard ownerTask == nil || ownerTask == current.trip.id, var candidate = selected,
              let job = candidate.visual, let before = candidate.scene else { return nil }
        guard eligible(candidate,for:current,planner:planner), !job.isCancelled else {
            reuse.declined &+= 1
            LatencyTrace.record(.forecastDeclined, outcome:.skipped, task:current.trip.id, kind:.visual)
            closeSelection()
            return nil
        }
        let joined = candidate.generation.state == .running
        let waitingSince = ContinuousClock.now
        var accepted = false
        // The parallel shortcut may not have taken its text-only prediction
        // yet. A visual request must not consume or cancel that worker.
        if candidate.quick != nil, current.visualOpening == nil, !current.trip.planFirst {
            selected?.visual = nil
            selected?.progress = nil
            selected?.paired = true
            candidate.quick = nil
        } else { selected = nil }
        defer {
            candidate.cancel()
            if !accepted && !Task.isCancelled {
                reuse.declined &+= 1
                LatencyTrace.record(.forecastDeclined, LatencyTrace.ms(since:waitingSince),
                                    outcome:.skipped, task:current.trip.id, kind:.visual)
            }
        }
        let needsFullPlan = candidate.route == .screen && current.trip.planFirst &&
            !candidate.generation.fullPlan && PositionRequest(current) == nil
        // A finished quick look can be reused, but the real request must
        // never queue behind an unfinished draft with a different contract.
        if needsFullPlan && candidate.generation.state == .running {
            candidate.cancel()
            return nil
        }
        if !needsFullPlan, !Task.isCancelled { candidate.progress?.bind(to:current, before:before) }
        if joined { race?.adopted = candidate.generation.timing }
        defer { race?.adopted = nil }
        let owner = selection
        readingScreen = job
        let result = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
        // A discarded or superseded waiter must never start a fresh request.
        // An intact selection whose transport failed can still fall back.
        guard owner == selection else { throw CancellationError() }
        readingScreen = nil
        // The five-second window limits *admission* of an old prediction.
        // Once bound to an exact turn, a slow explanation must not invalidate
        // actions already issued or cause a second planning request.
        guard !Task.isCancelled, !job.isCancelled, var result else { return nil }
        if let planner, current.stepStream?.items.isEmpty != false {
            let local = current.trip.mode == .automatic && !current.trip.planFirst && !candidate.relative
                ? result : nil
            guard planner.forecastStillCurrent(current.scene,completed:local) else {
                throw UpdatedWindow(planFirst:false)
            }
            guard admittedRevision == planner.memory.revision else { return nil }
        }
        // The provisional question offered the model a way to wait.
        // That answer must not end an independently admitted command.
        if candidate.whileSpeaking, result.after == .complete,
           result.instructions.contains(where: { step in
               if case .direct(let item) = step, case .answer = item.action {
                   return item.replyPin?.style != .ring || !current.trip.missingGraphic
               }
               return false
           }) { return nil }
        if current.trip.inspectionOnly {
            guard !result.sequence, result.instructions.count == 1,
                  case .direct(let item) = result.instructions.first else { return nil }
            switch item.action {
            case .answer, .paint, .zoom, .awaitChange: break
            default: return nil
            }
        }
        if needsFullPlan {
            // A first look can shorten an unambiguous start. Elaborate
            // edits, an early "done" and long batches still need planning.
            guard result.instructions.count == 1, !result.sequence,
                  case .direct(let first) = result.instructions.first else { return nil }
            switch first.action {
            case .launch, .scroll, .hover, .zoom, .paint: result.preservePlanning = true
            default: return nil
            }
        }
        guard result.instructions.allSatisfy({ PreparedSteps.stillMatches($0, before:before, now:current.scene) }) else {
            return nil
        }
        // A backup may already own a streamed step. Elect the adopted
        // final on the same channel before publishing it to the navigator.
        if race != nil, let id = result.privateReply {
            try current.stepStream?.claimFinal(id,checked:result)
        }
        candidate.progress?.close()
        accepted = true
        if joined { reuse.joined &+= 1 } else { reuse.finished &+= 1 }
        LatencyTrace.record(joined ? .forecastJoined : .forecastReady, LatencyTrace.ms(since:waitingSince),
                            task:current.trip.id, kind:.visual)
        current.reportTools?(joined ? "复用生成中的画面规划" : "复用已完成的画面规划")
        return result
    }
}

extension ModelPlanner {
    public func prepareDraft(_ words: String, scene: Snapshot?, policy: NavigationPolicy,
                             route: SpeechPreparation = .automatic, onFirst: (@MainActor (VisualOpening) -> Void)? = nil) {
        forecast.prepare(words, planner:self, scene:scene, policy:policy,route:route,onFirst:onFirst)
    }
    func bindSelectedDraft(to id: UUID, policy: NavigationPolicy) {
        forecast.bind(to:id,policy:policy,revision:memory.revision)
    }
    func hasSelectedOpening(for context: PlanningContext) -> Bool {
        forecast.hasOpening(context,planner:self)
    }
    package func canRefineScreen(_ words:String,turn:Int) -> Bool {
        forecast.canRefineScreen(words,turn:turn)
    }
    func hasVisualDraft(_ words:String, policy:NavigationPolicy) -> Bool {
        forecast.hasVisual(words,revision:memory.revision,policy:policy)
    }
    public func discardPreviews() { forecast.clearPreviews() }
    public func abandonDrafts() { forecast.reset() }
    @discardableResult func selectDraft(_ words: String, policy: NavigationPolicy) -> Bool {
        forecast.select(words, revision:memory.revision, policy:policy)
    }
}
