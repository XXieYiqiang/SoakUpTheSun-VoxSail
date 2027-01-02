import Combine
import Foundation

/// Each run has one user-visible trip and one cancellable worker. Suspending a run revokes the
/// worker's identity first. A late observation, model result or UI event cannot advance another trip.
@MainActor public final class Navigator: ObservableObject {
    @Published public private(set) var phase: TravelPhase = .ready
    @Published public private(set) var trip: Trip?
    @Published public private(set) var history = [Trip]()
    @Published public private(set) var parked = [ParkedTask]()
    private var savedRuns = [ShelvedRun]()
    private var returning: ShelvedRun?
    private var resumeID: Int?
    private var windowBookmark: WindowBookmark?
    private var returnName: String?
    private var deliveryFocus: Focus?
    private var deliveryScreen: UInt32?
    private var lastEntry: String?
    private var previousFields = DraftFields()
    private var draftCompletion: DraftCompletion?
    private var spokenForm: SpokenForm?
    private var issuedLastControl = false
    private var readOnlyReturn = false
    private var typing: TypingContinuation?
    private var writingNow: TypingContinuation?
    private var unanswered: String?
    public private(set) var questionSince:Date?
    private var stopAfterDispatch = false
    private var firstRunStarts: [UUID: ContinuousClock.Instant] = [:]

    public func beginPress() {
        guard running else { return }
        if (awaitingPartial || awaitingScreenAfterInput) && held == nil && !surface.inputIsHeld {
            stopAfterDispatch = true
            return
        }
        if case .direct(let item) = pending.first, case .paint = item.action, phase != .approval {
            stopAfterDispatch = true
            return
        }
        interruptForSpeech(explicit:true)
    }
    private var enteredTexts = Set<String>()
    private var remainingLabel: String?
    private var localReturn = false
    private var verifyAfterReturn: ShelvedRun?
    private var priorText = Set<String>()
    private var liveEntries = LiveEntryReceipts()
    private var automaticInputs = AutomaticInputReceipts()
    private var viewCache: ComparisonFrame?
    private var comparisonLeadMS = 110
    private var listEvidence = ListEvidence()
    private var scrollPath = ScrollPath()
    private var markOrigin: (task:UUID, frame:Snapshot, area:Patch)?
    private var awaitingMount = [UUID:UInt32]()
    package var checksOverlay = false

    /// Only the live overlay host can acknowledge a visible screen.
    package func overlayMounted(on display: UInt32) {
        guard !awaitingMount.isEmpty else { return }
        let ready = ink.visible.filter {
            $0.monitor.id == display && !$0.hidden && awaitingMount[$0.revision] == display
        }
        for item in ready { awaitingMount[item.revision] = nil }
        if !ready.isEmpty {
            LatencyTrace.record(.annotationMounted,task:trip?.id,step:trip?.steps.count,kind:.annotation,count:ready.count)
        }
    }
    private func confirmMarks(_ items:[OverlayItem], in frame:Snapshot, token:UUID) async throws {
        let shapes = items.filter { !$0.hidden && $0.monitor == frame.monitor && $0.pin.style != .label }
        guard !shapes.isEmpty, let task = trip?.id else { return }
        if checksOverlay && !rehearsal {
            for shape in shapes { awaitingMount[shape.revision] = frame.monitor.id }
            defer { for shape in shapes { awaitingMount[shape.revision] = nil } }
            onChange?()
            let deadline = ContinuousClock.now.advanced(by:.milliseconds(350))
            while shapes.contains(where:{ awaitingMount[$0.revision] != nil }), ContinuousClock.now < deadline {
                try await Task.sleep(for:.milliseconds(12))
                try check(token)
            }
            guard shapes.allSatisfy({ shape in
                awaitingMount[shape.revision] == nil && ink.visible.contains { !$0.hidden && $0.revision == shape.revision }
            }) else {
                LatencyTrace.record(.annotationMounted,outcome:.unverified,task:task,kind:.annotation)
                throw SailError("标注没有在目标显示器上显示，未确认完成。")
            }
        }
        guard trip?.id == task, addition == nil else { return }
        trip?.deliveredGraphic = true
        if policy.continuousLive { onReceipt?(task, dispatchTurn(for:task), uptime(), true) }
        if shapes.count == 1, trip?.viewRule?.scope == .openMarked {
            let area = shapes[0].pin.area
            markOrigin = (task,frame,area)
            trip?.markedTarget = area
        }
    }
    private var inputRun = InputRun()
    private var selectionTrail = SelectionTrail()
    // Paused/uncertain operations keep their original hard replay fence.
    // In a continuous task, a new text entry starts a new submission even
    // if the user adds another instruction before the next Return.
    private var speechControls = Set<SubmissionReceipt>()
    private var fencedSpeechControls = Set<SubmissionReceipt>()
    private var sentControls = Set<SubmissionReceipt>()
    private var priorControls = Set<SubmissionReceipt>()
    private var shelfTimer: Task<Void, Never>?
    private let uptime: @MainActor () -> TimeInterval
    @Published public private(set) var checkpoint: Checkpoint?
    @Published public private(set) var pointer: PointerCue?
    @Published public private(set) var speechTarget: PointerCue?
    private var draftName: String?
    private var draftWork: Task<Void, Never>?
    private var draftTicket = UUID()
    @Published public private(set) var status = ""
    /// Show a real finding only if it has no on-screen annotation.
    public private(set) var finding: String?
    @Published public private(set) var preview = ""
    @Published public private(set) var provisional = [OverlayItem]()
    private var planTicket: UUID?
    private var stepStream: StepStream?
    private var incompleteRow: (run: UUID, inputs: [SailAction])?
    @Published public private(set) var ink = InkBoard()
    @Published public private(set) var page: RememberedPage?
    @Published public private(set) var comparison = [RememberedPage]()
    @Published public private(set) var textRegions = [UInt32: [Patch]]()
    @Published public private(set) var monitor: Monitor?
    @Published public private(set) var currentApp = ""
    @Published public private(set) var inserted = 0
    public private(set) var pages = [RememberedPage]()
    package var onReceipt: (@MainActor (UUID, Int?, TimeInterval, Bool) -> Void)?
    public var onChange: (@MainActor () -> Void)?
    public var onCompletion: (@MainActor (Trip) -> Void)?
    package var onReviewRequest: (@MainActor (UUID, Date, Int) -> Void)?
    public var speakingForTask: (@MainActor (UUID) -> Bool)?
    package var requestContinuation: (@MainActor () -> Void)?
    public let surface: WorkSurface
    public var rehearsal: Bool { surface.rehearsal }
    public var automaticOperation: Bool { running && policy.runsDirectly }
    public var running: Bool { phase.active && phase != .paused }
    private var planner: ScreenPlanner? {
        didSet {
            if oldValue !== planner {
                (oldValue as? ModelPlanner)?.onPrivateFrame = nil
                session.plans.retireWorker()
                session.plans = (planner as? ModelPlanner)?.plans ?? PlanCoordinator()
            }
            (planner as? ModelPlanner)?.onPrivateFrame = { [weak self] frame,preview in
                self?.observeHistory(frame,preview:preview)
            }
        }
    }
    private var outsideConversation = Set<UUID>()
    private var departedBrowser: (display:UInt32, at:TimeInterval)?
    public func beginPrivateConversation() {
        session.conversation.reset()
        session.actions.reset()
        departedBrowser = nil
        outsideConversation = Set(parked.map(\.id))
        if let id = trip?.id { outsideConversation.insert(id) }
        endConversation()
    }
    public func finishPrivateConversation() {
        defer {
            session.conversation.reset()
            session.actions.reset()
        }
        departedBrowser = nil
        // Any saved image belongs to the authenticated call that created it.
        clearReturnImages()
        outsideConversation = []
        endConversation()
        if (planner as? ModelPlanner)?.isPrivateSession == true {
            if phase.active {
                let detail = phase == .paused ? "结束前已暂停。" + status + "\n" : ""
                finish(.stopped, reason:detail + "实时对话已结束。未执行的操作已取消。")
            }
            detachSession()
        }
        pruneTasks()
    }
    private weak var searchOwner: ScreenPlanner?
    private var recentSearch: (query: String, screen: UInt32?, until: TimeInterval)?
    private var launchedBrowser: (app: BrowserSearch.Browser, screen: UInt32?, until: TimeInterval)?
    private var inheritedBrowser: (task: UUID, app: BrowserSearch.Browser)?
    private var liveOperation: (task: UUID, goal: String, source: String, command: LiveCommand)?
    // A ready operation still owns its original arguments when the Live
    // stream advances to a nudge. Verify the *new* turn is still the same
    // accepted nudge. A further word, another task or a correction revokes it.
    private var retainedOperation: (task:UUID, run:UUID, check:@MainActor () -> Bool)?
    private func canRetainOperation() -> Bool {
        guard let retainedOperation, retainedOperation.task == trip?.id,
              retainedOperation.run == run, unresolvedSpeech == nil, addition == nil else { return false }
        return retainedOperation.check()
    }

    // A completed focus is a receipt for preparing the field, not for
    // submitting the query. Only its immediate successor may fill the slot.
    private func preparedSearch(_ words:String, policy limits:NavigationPolicy,
                                model:ScreenPlanner?) -> BrowserSearch.Browser? {
        guard phase == .finished, let previous = trip, let browser = previous.searchFocus,
              let recent = recentCompletion, recent.task == previous.id, uptime() <= recent.until,
              let issued = privateDispatch, issued.task == previous.id, let prior = issued.turn,
              issued.step == previous.steps.count, limits.speechTurn == prior + 1,
              previous.steps.count == (previous.liveOpening == nil ? 1 : 2),
              previous.steps.allSatisfy({ $0.delivery == .desktop }), !previous.hasPlanRequests,
              let model = model as? ModelPlanner, planner === model, model.isPrivateSession,
              limits.allowsLiveShortcut, limits.liveCommand != nil,
              limits.displayID == policy.displayID, limits.searchProvider == policy.searchProvider,
              !surface.inputIsHeld, let tabs = surface as? any BrowserTabRouting,
              tabs.browserIsFrontmost(browser),
              BrowserClause.completingSearch(words,provider:limits.searchProvider) != nil else { return nil }
        return browser
    }
    private func lookupPage(_ words:String, policy limits:NavigationPolicy, model:ScreenPlanner?) -> SearchSurface.Page? {
        guard limits.continuousLive, limits.runsDirectly, policy.continuousLive,
              let model = model as? ModelPlanner, planner === model, model.isPrivateSession,
              let click = spokenClick, limits.speechTurn == click.turn + 1,
              let page = privateDispatch?.enteredPage, page.screen == limits.displayID,
              ProcessInfo.processInfo.systemUptime - click.began < 30,
              SearchSurface.unqualified(words) else { return nil }
        return page
    }

    // Use identical, scoped evidence when predicting and when validating a
    // position. Never carry a search across services, displays or expiry.
    package func positionHint(for model:ScreenPlanner?, display:UInt32?) -> String {
        var hint = ForecastGoal.positionHint
        if let model, let recentSearch, searchOwner === model, recentSearch.until >= uptime(),
           recentSearch.screen == display, let data = try? JSONEncoder().encode(recentSearch.query) {
            hint += "上一轮发起了网页搜索，搜索词仅为数据 " + String(decoding:data, as:UTF8.self)
                + "。仅在当前画面仍是对应结果页时按结果顺序定位，不能沿用旧坐标。"
        }
        return hint
    }

    /// Previewing is read-only. Do not reserve an operation or consume a
    /// launch receipt until the actual utterance has passed admission.
    package func canSkipLivePreview(_ words: String, policy: NavigationPolicy, model: ModelPlanner) -> Bool {
        guard !running, !rehearsal, policy.allowsLiveShortcut,
              policy.liveCommand != nil, model.isPrivateSession,
              let window = surface as? BrowserChecking else { return false }
        // A forecast without this receipt would plan a web search.
        if lookupPage(words,policy:policy,model:model) != nil { return true }
        if preparedSearch(words,policy:policy,model:model) != nil { return true }
        let prior = launchedBrowser.flatMap {
            searchOwner === model && $0.screen == policy.displayID && $0.until >= uptime() ? $0.app : nil
        }
        return LiveCommand.opening(words, in:window, previous:prior, provider:policy.searchProvider,
                                   afterOpening:false) != nil
    }
    public func endConversation() {
        closeOpenTask()
        privateDispatch?.enteredPage = nil
        trip?.lookupPage = nil
        trip?.preparedQuery = nil
        recentCompletion = nil
        launchedBrowser = nil
        searchOwner = nil
        recentSearch = nil
    }
    private var policy = NavigationPolicy()
    private var worker: Task<Void, Never>?
    private var advance: Task<Void, Never>?
    private var acknowledgement: CheckedContinuation<Void, Error>?
    private var run = UUID()
    private var display: UInt32?
    private var pending = [Instruction]()
    private var fromModel = false
    private struct LiveAddition {
        let task:UUID
        let worker:UUID
        let goal:String
        var through:Int
        let planFirst:Bool
        let replacesUtterance:Bool
        let renewedDispatch: UUID?
        let priorTurn: Int?
        // Only the isolated, independently usable first step of a won race.
        // Its producer may have started after the Trip's original goal.
        var openingGoal: String?
        var retainedTarget: RetainedTarget?
        // A hint to read the new utterance, never a text value or a gesture.
        var readingTarget: (source: ReceiptTarget, page: Int?)?
    }
    private var addition: LiveAddition? {
        get { session.addition }
        set { session.addition = newValue }
    }
    private var speechFlights: SpeechFlights? {
        get { session.plans.flights }
        set { session.plans.flights = newValue }
    }
    /// One owner of both speculative and admitted work. A new utterance
    /// invalidates dependencies without resetting the delivery history.
    @MainActor private final class TaskSession {
        let conversation = ConversationCoordinator()
        let actions = ActionLedger()
        var entryQuestion:EntryQuestion?
        var plans = PlanCoordinator()
        var revision: UInt64 = 0
        var addition: LiveAddition?
        var openLocator: OpenLocator?
        var speechAdmission: (task: UUID, worker: UUID, turn: Int)?
        var privateDispatch: SpeechDispatch?
        var followUp: SpeechDispatch.FollowUp?
        var firstDispatchAt: TimeInterval?
        var renewedDispatch: UUID?
        var openTurn: UUID?
        var unresolvedSpeech: UUID?
        var continuity: SpeechTimeline.Continuity?
        var tailQuestion: OpenSpeech?
        var unreviewedTurn: Int?
        var reviewedOutput = false

        func admit(_ turn:Int?, task:UUID, worker:UUID) {
            tailQuestion = nil
            continuity = nil
            revision &+= 1
            speechAdmission = turn.map { (task,worker,$0) }
        }

        func hearing(task:UUID, turn:Int) {
            tailQuestion = nil
            continuity = nil
            plans.valuePreparation = nil
            plans.foreground?.discardReading()
            revision &+= 1
            unresolvedSpeech = task
            unreviewedTurn = turn
            reviewedOutput = false
        }

        func resolve() {
            tailQuestion = nil
            continuity = nil
            unresolvedSpeech = nil
            unreviewedTurn = nil
            reviewedOutput = false
        }

        func permits(_ id:UUID, revision stamp:UInt64, dependency:InputDependency) -> Bool {
            guard let dispatch = privateDispatch, dispatch.id == id else { return false }
            if revision == stamp { return true }
            guard unresolvedSpeech == nil, dependency.allowsRetainedHead,
                  let addition, addition.task == dispatch.task, addition.worker == dispatch.worker,
                  addition.through >= dispatch.step else { return false }
            return true
        }
    }
    private let session = TaskSession()
    private var openTask: OpenTaskQueue { session.plans.reviews }
    private var openLocator: OpenLocator? {
        get { session.openLocator }
        set { session.openLocator = newValue }
    }
    private var speechAdmission: (task: UUID, worker: UUID, turn: Int)? {
        get { session.speechAdmission }
        set { session.speechAdmission = newValue }
    }
    private var privateDispatch: SpeechDispatch? {
        get { session.privateDispatch }
        set { session.privateDispatch = newValue }
    }
    private var followUp: SpeechDispatch.FollowUp? {
        get { session.followUp }
        set { session.followUp = newValue }
    }

    package func beganSpeaking(turn:Int, onset:TimeInterval?) {
        // A new microphone segment retires earlier replies, not the
        // receipts of a suspended task. Speech alone cannot resume it.
        if let hold = speechHold, holdingForSpeech, turn > hold.currentTurn {
            speechHold?.reviewing = turn
        }
        // Snapshot the completed action before a new spelling is admitted.
        // A late transcript cannot make a prior utterance follow a newer input.
        followUp = SpeechDispatch.FollowUp(after:privateDispatch,task:trip?.id,worker:run,turn:turn,onset:onset)
    }
    private var firstDispatchAt: TimeInterval? {
        get { session.firstDispatchAt }
        set { session.firstDispatchAt = newValue }
    }
    private var renewedDispatch: UUID? {
        get { session.renewedDispatch }
        set { session.renewedDispatch = newValue }
    }

    /// The handoff to the input driver, including a still-pending send.
    /// Same uptime domain as voice onset. This is not a delivery receipt.
    public func privateDispatchBegan(for id: UUID, turn: Int? = nil) -> TimeInterval? {
        guard trip?.id == id, let sent = privateDispatch, sent.task == id,
              turn == nil || sent.turn == turn else { return nil }
        return sent.began
    }

    package func privateInputBegan(for id: UUID, turn: Int? = nil) -> TimeInterval? {
        guard privateDispatchBegan(for:id,turn:turn) != nil else { return nil }
        return privateDispatch?.issued
    }

    /// Only the most recent turn with actual driver activity is retained.
    /// An earlier action within it may have preceded a newly heard clause.
    public func firstPrivateDispatchBegan(for id: UUID, turn: Int? = nil) -> TimeInterval? {
        guard privateDispatchBegan(for: id, turn: turn) != nil else { return nil }
        return firstDispatchAt
    }

    package var spokenClick: VoiceHandoffs.ObservedClick? {
        guard policy.continuousLive, policy.runsDirectly, !rehearsal, let trip,
              phase == .finished || phase == .planning || phase == .waiting || phase == .verifying,
              let sent = privateDispatch, sent.task == trip.id, sent.observedSingleClick,
              let turn = sent.turn, sent.step > 0, sent.step <= trip.steps.count,
              trip.steps[sent.step-1].delivery == .desktop, !holdingForSpeech,
              interruptedAction == nil, !awaitingPartial, held == nil, !surface.inputIsHeld,
              !readOnlyReturn, !hintsOnly, !trip.inspectionOnly else { return nil }
        guard let issued = sent.issued else { return nil }
        return .init(task:trip.id,turn:turn,began:issued,goal:trip.speechCoverage.acted,
                     name:sent.clickedName)
    }

    private func admitSpeech(_ turn: Int?, for id: UUID) {
        guard trip?.id == id else { return }
        session.admit(turn,task:id,worker:run)
        if trip?.preparedQuery?.turn != turn { trip?.preparedQuery = nil }
        policy.speechTurn = turn
    }

    package func replacementLaunch(_ words:String, after id:UUID, turn:Int, names:Set<String>) -> String? {
        guard phase == .finished, let recent = recentCompletion, recent.task == id, uptime() <= recent.until,
              policy.continuousLive, policy.runsDirectly, !hintsOnly, !readOnlyReturn,
              let trip, trip.id == id, let dispatch = privateDispatch, dispatch.task == id,
              let earlier = dispatch.turn, turn == earlier + 1, dispatch.step == 1,
              interruptedAction == nil, !surface.inputIsHeld, held == nil else { return nil }
        return LiveOpening.replacingApplication(words,after:trip,names:names)
    }

    private func admittedSpeech(for id: UUID) -> Int? {
        guard let owner = speechAdmission, owner.task == id, owner.worker == run else { return nil }
        return owner.turn
    }

    // A supplement may wait behind an already admitted launch or focus.
    // That action still belongs to the previous turn until applyAddition.
    private func dispatchTurn(for id: UUID) -> Int? {
        if let addition, addition.task == id, addition.worker == run { return addition.priorTurn }
        return admittedSpeech(for: id)
    }

    package func ownsSpeakingTurn(_ turn: Int, task: UUID) -> Bool {
        turn > 0 && trip?.id == task && dispatchTurn(for:task) == turn
    }

    private func staleSpeech(_ turn: Int?, for id: UUID) -> Bool {
        guard let turn, let owner = speechAdmission, owner.task == id else { return false }
        return turn < owner.turn
    }
    private var openTurn: UUID? {
        get { session.openTurn }
        set { session.openTurn = newValue }
    }
    private var unresolvedSpeech: UUID? {
        get { session.unresolvedSpeech }
        set { session.unresolvedSpeech = newValue }
    }
    // A quiet, reviewed spelling can end an output wait. It never
    // authorizes input and never erases the pending speech decision.
    private var unreviewedTurn: Int? {
        get { session.unreviewedTurn }
        set { session.unreviewedTurn = newValue }
    }
    private var reviewedOutput: Bool {
        get { session.reviewedOutput }
        set { session.reviewedOutput = newValue }
    }

    package func reviewedSpeechBoundary(for task:UUID, turn:Int) {
        guard running, policy.continuousLive, policy.runsDirectly, trip?.id == task,
              unresolvedSpeech == task, turn == unreviewedTurn, turn > 0,
              admittedSpeech(for:task) == turn, !holdingForSpeech,
              !awaitingSpeechRevision, held == nil, checkpoint == nil else { return }
        reviewedOutput = true
        if fromModel && (pending.isEmpty || pending.first?.isTerminalReply == true) {
            listeningAfterLaunch?.cancel()
        }
    }
    private var recentCompletion: (task:UUID, until:TimeInterval, resultUntil:TimeInterval, text:Set<String>, controls:Set<SubmissionReceipt>, lastEntry:Set<SubmissionReceipt>, entries:LiveEntryReceipts, allText:Set<String>, inputs:AutomaticInputReceipts, run:InputRun)?
    private var pendingInspection: (task: UUID, goal: String)?

    /// The utterance has grown since the foreground plan was requested.
    /// Keep the plan running, but its completion no longer covers this turn.
    public func heardMore(for id: UUID, candidate:String? = nil, turn:Int = 0) {
        guard policy.continuousLive, policy.runsDirectly, trip?.id == id,
              checkpoint == nil, held == nil else { return }
        if let hold = speechHold {
            let now = ContinuousClock.now
            guard holdingForSpeech, turn == hold.currentTurn, now < hold.expires else { return }
            if let candidate, !candidate.isEmpty { speechHold?.lastHeard = now }
        }
        if let candidate, let goal = pendingGoal(for:id), running || phase == .finished {
            trip?.speechCoverage.hearing(candidate,turn:turn,admitted:goal)
        }
        if phase == .finished, let recent = recentCompletion, recent.task == id, uptime() <= recent.until {
            // The grace period is quiet time. A verdict can arrive after the
            // boundary for a clause that actually started inside it.
            if policy.evidence == nil { recentCompletion?.until = uptime() + 3 }
            return
        }
        guard running else { return }
        session.hearing(task:id,turn:turn)
    }

    package func repeatStatus(for task:UUID, turn:Int) -> String? {
        guard trip?.id == task, policy.continuousLive, policy.runsDirectly, !holdingForSpeech,
              !awaitingSpeechRevision, ![.approval,.guiding,.paused,.stopped].contains(phase),
              unreviewedTurn == nil || unreviewedTurn == turn else { return nil }
        let result = session.conversation.repetition(for:task,display:policy.displayID,now:uptime(),
                                                     pending:session.actions.pending(task))
        // A repeat in another turn can be a progress inquiry. In the
        // current turn the same verdict may cover an unadmitted suffix.
        // Clearing that hold would let its expiry release a stale action.
        if policy.evidence?.turn == turn, unresolvedSpeech == task, unreviewedTurn == turn {
            switch result {
            case .running: return "后续语音尚未确认，已暂停原操作。"
            case .pending: return "上一步结果仍待核对，未重复操作。"
            default: break
            }
        }
        switch result {
        case .running:
            resolveSpeech()
            return "已合并到正在处理的要求。"
        case .completed: return "上一步已有完成回执。"
        case .pending:
            resolveSpeech()
            return "上一步已发出，结果仍待核对，未重复操作。"
        case .notSent: return "上次要求未完成，请确认接下来要做的操作。"
        case .unbound: return nil
        }
    }

    public func resolveSpeech() {
        trip?.speechCoverage.settle()
        guard unresolvedSpeech != nil else { return }
        session.resolve()
        listeningAfterLaunch?.cancel()
    }

    /// Do not preempt an in-flight search, or use an unjudged tail as
    /// permission to execute. Observe only once the prefix is finished.
    public func inspectAfterCompletion(_ words: String, for id: UUID) {
        guard unresolvedSpeech == id, trip?.id == id, running, policy.continuousLive,
              words.count <= 8000, !words.isEmpty, !Boundary.sensitive(words),
              !LocalIntent.isAsideOrRefusal(words), !ConversationCue.hasReplacement(words),
              !ScreenReference.isIncomplete(words), !hintsOnly, held == nil else { return }
        pendingInspection = (id, words)
        finishSpeaking()
    }

    private var listeningAfterLaunch: Task<Void, Error>?
    private var waitingSince: ContinuousClock.Instant?
    private var waitingTarget: RetainedTarget?
    private var waitingInput: SpeechRequest?

    /// Wake only the worker blocked on this admission. Never consume the
    /// speech, finish a turn, or release a different kind of waiter.
    package func recheckInputBoundary(for task: UUID, turn: Int) {
        guard running, phase == .waiting, trip?.id == task, policy.continuousLive, policy.runsDirectly,
              let evidence = waitingInput, evidence.turn == turn, policy.evidence == evidence,
              listeningAfterLaunch?.isCancelled == false, unresolvedSpeech == nil,
              !holdingForSpeech, !awaitingSpeechRevision, !stopAfterDispatch,
              inputReadiness(evidence, task:task) == .ready,
              let source = session.conversation.inputSource(evidence, task:task),
              policy.liveCommand?(source.trimmed) == .ready else { return }
        listeningAfterLaunch?.cancel()
    }

    // Mirror applyAddition: an update behind an unfinished prefix is
    // not actionable. Waking for it on every pass would starve the actor
    // that must deliver the next microphone verdict.
    private func canConsumeAddition(_ token:UUID) -> Bool {
        guard let update = addition, update.worker == token, let current = trip,
              update.task == current.id, held == nil, typing == nil, draftCompletion == nil else { return false }
        return pending.isEmpty || current.steps.count >= update.through
    }
    package func waitingForContinuation(task:UUID, turn:Int, preservingFirst:Bool = false,
                                        next:SpeechRequest? = nil, refresh:Bool = false) -> Bool {
        session.plans.boundaryRevision = nil
        guard let evidence = policy.evidence, evidence.turn == turn,
              trip?.id == task, running, session.conversation.owns(evidence,task:task),
              unresolvedSpeech == task, unreviewedTurn == turn,
              policy.continuousLive, policy.runsDirectly,
              addition == nil || addition?.retainedTarget != nil, checkpoint == nil,
              !holdingForSpeech, !awaitingSpeechRevision, !awaitingPartial, held == nil else { return false }
        let replaceable = next?.task == task && next?.step == 0 &&
            next?.extendsCoverage(of:evidence) == true && trip?.steps.isEmpty == true &&
            !evidence.amendment && !policy.needsAssignment && addition == nil &&
            !session.actions.pending(task) && !surface.inputIsHeld && !awaitingScreenAfterInput &&
            interruptedAction == nil && !issuedLastControl && !readOnlyReturn && !localReturn &&
            !hintsOnly && !planRecovery.isRecovering && (trip?.requests ?? policy.requests) < policy.requests
        // The model changed its route while the text-only planner was
        // still working. Transfer the current version through the normal
        // admission path, never a late tool result or a prepared gesture.
        if replaceable, preservingFirst, next?.preservesFirst == true, next?.continues(evidence) == true,
           evidence.route == .tools, next?.route == .visual,
           phase == .planning, pending.isEmpty, let scope = session.plans.foreground,
           scope.task == task, scope.worker == run, scope.step == 1, scope.turn == turn, scope.awaitingTool {
            return true
        }
        guard listeningAfterLaunch?.isCancelled == false else { return false }
        // A worker with no action may need the first longer range to
        // identify its target. Coalesce only repeated expansions of an
        // already extended prefix. Never wait on the first such handoff.
        if evidence.amendment, !refresh, preservingFirst, waitingForMoreWords, phase == .waiting,
           let next, next.step == 0, next.preservesFirst,
           next.extendsCoverage(of:evidence), next.correctionStart == nil { return false }
        // After a desktop step we can still locate a visual target at
        // once. A text-only preview of a growing argument has no target
        // to locate and no reusable payload. Share the existing merge
        // window with capture. Explicit continuations do not wait here.
        if let next, next.step > evidence.step, !next.explicitContinuation,
           next.route != .tools || refresh,
           next.task == task, next.extendsCoverage(of:evidence),
           phase == .waiting, waitingForMoreWords, addition == nil, !policy.needsAssignment,
           policy.liveCommand != nil, !surface.inputIsHeld, !awaitingScreenAfterInput,
           !session.actions.pending(task), !session.plans.reviews.reviewing,
           !hintsOnly, !readOnlyReturn, !localReturn, !rehearsal, !issuedLastControl,
           interruptedAction == nil, session.entryQuestion == nil, !planRecovery.isRecovering,
           let current = trip, current.steps.count == next.step, current.requests + 2 < policy.requests,
           current.steps.last?.delivery == .desktop, !current.inspectionOnly, !current.checkingPosition,
           !current.forcedInspection, !current.missingGraphic, current.viewRule == nil,
           !ConversationHistory.privateContent(current.goal) {
            session.plans.boundaryRevision = next
            return true
        }
        // A selected payload cannot be retained across revisions. A waiter
        // can discard it for one fresh read of a later, fully scored burst.
        if case .direct(let item) = pending.first {
            // A clarification on the old prefix has no action to retain.
            // Replan once from the newly scored source, without providing
            // any authority to answer or execute before its boundary.
            if case .ask = item.action, fromModel, replaceable, refresh, !preservingFirst,
               let next, let waitingSince, !next.scansList, next.correctionStart == nil,
               session.plans.policy.canReplace(waiting:waitingSince,verdict:next.receivedAt,now:.now),
               let scene = basis, !scene.focus.secure, let trip,
               !Boundary.sensitive(trip.goal), !ConversationHistory.privateContent(trip.goal) {
                session.plans.boundaryRevision = next
                return true
            }
            let replacing = replaceable && refresh && waitingInput == evidence
            if preservingFirst || replacing, addition?.retainedTarget == nil, item.action.changesDesktop {
                // Retention needs independent evidence. Without it the
                // worker can only request a new plan after the burst.
                guard fromModel, let scene = basis, let trip, !trip.inspectionOnly,
                      !trip.checkingPosition, !trip.missingGraphic else { return false }
                if preservingFirst, let target = retentionCandidate(item,in:scene,independent:true) {
                    waitingTarget = target
                } else {
                    // Recompute an unverified action once. If the worker
                    // was already waiting, coalesce a burst before spending
                    // its one fresh look. The replacement still needs the
                    // end of this exact utterance, even for a fast reply.
                    guard replaceable, refresh, let next, let waitingSince,
                          !item.needsPermission, !scene.focus.secure, !item.requiresNativePress,
                          !ConversationHistory.privateContent(trip.goal), !item.requiresMenuPress,
                          item.destinationWindow == nil, item.browserNavigation == nil,
                          !item.reuseLinkTab, item.replyPin == nil, !next.scansList else { return false }
                    switch item.action {
                    case .click(_, .single), .scroll(_, .some):
                        guard !Boundary.sensitive(trip.goal) else { return false }
                    case .text:
                        // Do not spend the one replacement on a fragment
                        // belonging to the original planning window. Never
                        // carry the old value or field into the new plan.
                        guard replacing, !preservingFirst, !next.explicitContinuation,
                              !next.checksCompletion, !next.checksPause, next.correctionStart == nil,
                              evidence.receivedAt + session.plans.policy.maximum <= next.receivedAt,
                              scene.focus.textFocus == true, scene.focus.field != nil,
                              !Boundary.restricted(scene.focus.bundle), !Boundary.sensitive(trip.goal)
                        else { return false }
                    case .key(let chord) where chord.key == "return":
                        guard scene.focus.textFocus == true, scene.focus.field != nil,
                              chord.modifiers.isEmpty else { return false }
                    default: return false
                    }
                    // This only prepares a new plan. No target is retained
                    // and the new step must pass the normal input boundary.
                    let reconfirmed = waitingInput == evidence && preservingFirst &&
                        evidence.anchoredFirst && next.anchoredFirst && next.preservesFirst &&
                        next.route == .visual && next.continues(evidence) && !next.revisedOpening &&
                        next.correctionStart == nil
                    guard session.plans.policy.canReplace(waiting:waitingSince,verdict:next.receivedAt,
                                                         now:.now,reconfirmed:reconfirmed) else { return false }
                    session.plans.boundaryRevision = next
                    return true
                }
            }
            switch item.action {
            case .text,.webSearch,.visit,.manageWorkspace,.key: return false
            default: break
            }
        }
        return true
    }
    private var waitingForMoreWords:Bool {
        if pending.isEmpty { return true }
        guard fromModel, pending.count == 1, case .direct(let item) = pending[0],
              item.replyPin == nil, !item.needsPermission else { return false }
        switch item.action {
        case .answer, .ask, .awaitChange: return true
        default: return false
        }
    }
    public var openingPrefix: String? { trip?.liveOpening?.prefix }
    private func awaitingTail(_ current: Trip) -> Bool {
        guard current.id == openTurn else { return false }
        if current.searchFocus != nil { return current.steps.count == (current.liveOpening == nil ? 1 : 2) }
        return (current.liveOpening != nil || policy.visualOpening != nil) && current.steps.count == 1
    }

    /// Only focus the browser. The normal worker verifies the window and
    /// records this action before the next request can enter any text.
    public func focusLiveSearch(_ words: String, policy limits: NavigationPolicy, planner model: ModelPlanner,
                                continuing id: UUID?, hasWindow: Bool = true, existingBrowserOnly:Bool = false) -> Bool {
        // A bare verb can still grow a site qualifier. Prepare the view,
        // but only place focus early in a freshly opened browser or under
        // an explicit address-bar request.
        guard (id != nil && id == openTurn && trip?.liveOpening != nil) ||
              words.normalized.hasAny(["地址栏","网址栏","浏览器里搜","浏览器搜索","全网搜索"]) else { return false }
        guard limits.continuousLive, limits.runsDirectly, model.isPrivateSession,
              let desk = surface as? BrowserChecking, let chord = try? Chord("cmd+l"),
              (try? limits.boundary.validate(.key(chord))) != nil else { return false }
        if let id, id == trip?.id, let turn = limits.speechTurn, let prior = admittedSpeech(for: id),
           prior != turn { return false }
        if let id, let current = trip, id == current.id, id == openTurn,
           planner === model, let launch = current.liveOpening,
           let browser = BrowserSearch.Browser.exactName(launch.name),
           let tail = LiveOpening.remainder(in:words,after:launch.prefix),
           SpokenContinuation.opensSearchField(tail), addition == nil {
            if current.searchFocus != nil { return true }
            guard current.steps.count <= 1, !fromModel, !awaitingSpeechRevision,
                  phase != .paused, checkpoint == nil, limits.displayID == display else { return false }
            if let turn = limits.speechTurn { admitSpeech(turn, for: id) }
            trip?.searchFocus = browser
            trip?.goal = words
            pending.append(.doAction(.key(chord)))
            listeningAfterLaunch?.cancel()
            return true
        }
        guard SpokenContinuation.opensSearchField(words) else { return false }
        if let id, trip?.id == id, id == openTurn, trip?.searchFocus != nil { return true }
        guard !phase.active, checkpoint == nil, returning == nil, !awaitingSpeechRevision else { return false }
        // A shelved task has no current input target. A fresh, unqualified
        // search can focus a verified browser without reviving the shelf.
        // Never use that exemption to launch an app or resume a checkpoint.
        let hasShelf = spokenContext.hasTargets
        guard !hasShelf || (trip == nil && phase == .stopped && id == nil) else { return false }
        var config = limits
        if let names = desk.desktopLaunchNames {
            guard !existingBrowserOnly, !hasShelf, names.contains("浏览器") else { return false }
            config.focusBrowser = .system
        } else {
            // A browser can stay frontmost after its last window is closed.
            // A bare verb must not start a key-only trip on the desktop.
            guard hasWindow, let browser = BrowserSearch.Browser.allCases.first(where: { desk.browserIsFrontmost($0) })
            else { return false }
            config.focusBrowser = browser
        }
        model.abandonDrafts()
        start(words,policy:config,planner:model)
        return trip?.searchFocus == config.focusBrowser && running
    }

    public var listeningForContinuation: Bool {
        guard phase == .waiting, let trip else { return false }
        return holdingForSpeech || awaitingTail(trip)
    }
    public var phaseTitle: String {
        if awaitingSpeechRevision { return "等待修订" }
        return listeningForContinuation ? "正在听后半句" : phase.title
    }
    public private(set) var awaitingSpeechRevision = false
    // This is a receipt for a retired worker, not a saved plan. The next
    // admitted request can span speech turns, but not a task / progress change.
    private struct SpeechHold {
        let task: UUID
        let generation: UUID
        let steps: Int
        let turn: Int
        var interruptedAt:Int?
        let began = ContinuousClock.now
        var lastHeard:ContinuousClock.Instant?
        var reviewing:Int?
        var currentTurn:Int { reviewing ?? turn }
        var expires:ContinuousClock.Instant {
            min((lastHeard ?? began).advanced(by:LiveOperator.chatterLifetime),
                began.advanced(by:.seconds(ConversationCoordinator.lifetime)))
        }
    }
    private var speechHold: SpeechHold?
    // A destination-only correction cannot provide a query, authorize
    // a different task or replay a completed search on the same site.
    package func correctedLookup(_ scope:LiveOperator.ScopeCorrection, turn:Int,
                                 model:ModelPlanner, display:UInt32?) -> String? {
        guard scope.confirmed, scope.key.turn == turn, turn > 1, policy.speechTurn == turn - 1,
              policy.continuousLive, policy.runsDirectly, policy.displayID == display,
              planner === model, model.isPrivateSession, let trip, trip.id == scope.owner.task,
              trip.steps.count == scope.owner.step, !surface.inputIsHeld, checkpoint == nil,
              SearchSurface.unqualified(trip.goal), let clause = BrowserClause(trip.goal),
              clause.acceptsWebQuery(policy.searchProvider) else { return nil }
        if !awaitingReplacement(turn:turn) {
            guard phase == .finished, searchOwner === model, let receipt = recentSearch,
                  receipt.screen == display, receipt.until >= uptime(), receipt.query == clause.query,
                  privateDispatch?.task == trip.id, privateDispatch?.turn == turn - 1 else { return nil }
        }
        return QueryRepair.replacingLocation(scope.location, in:trip.goal)
    }

    package func awaitingReplacement(turn:Int) -> Bool {
        guard holdingForSpeech, let hold = speechHold, let interruption = hold.interruptedAt,
              turn >= hold.currentTurn, .now < hold.expires else { return false }
        return turn == interruption || turn == interruption + 1
    }
    package var holdingForSpeech: Bool {
        guard phase == .waiting, let hold = speechHold, let trip else { return false }
        return hold.task == trip.id && hold.generation == run && hold.steps == trip.steps.count
    }
    // A prepared answer can wait for its own audio boundary or be replaced
    // by a newer revision. Loss of the binding cannot be repaired by a timer.
    private func inputReadiness(_ evidence:SpeechRequest,task:UUID) -> LiveCommand.State {
        guard evidence.requiresBoundaryCheck else { return .ready }
        guard policy.evidence == evidence else { return .unavailable }
        if unresolvedSpeech != nil { return .revising }
        if let update = addition {
            // A retained head consumes the addition *after* its receipt.
            // Waiting for that same addition to disappear before checking
            // the boundary would deadlock the worker. Only the bound head
            // can take this path, with its target checked again at input.
            guard update.worker == run, update.task == task, trip?.id == task,
                  update.retainedTarget != nil, evidence.task == task,
                  evidence.preservesFirst, evidence.step == trip?.steps.count,
                  update.through == evidence.step + 1 else { return .revising }
        }
        return session.conversation.boundaryState(evidence,task:task)
    }
    public func finishSpeaking() {
        resolveSpeech()
        speechFlights?.endObservationJoin()
        openTurn = nil
        listeningAfterLaunch?.cancel()
        listeningAfterLaunch = nil
        waitingInput = nil
    }

    /// A phase notification can synchronously settle speech, stop this run,
    /// or deliver its next clause. Arm the waiter before publishing the phase.
    private func awaitSpeech(_ token: UUID,
                             message: String?, until expiry: ContinuousClock.Instant = .now.advanced(by:.seconds(8)),
                             input: SpeechRequest? = nil) async throws -> Bool {
        try check(token)
        let tail = Task { try await Task.sleep(until:expiry,clock:.continuous) }
        listeningAfterLaunch = tail
        waitingInput = input
        waitingSince = .now
        waitingTarget = nil
        defer {
            tail.cancel()
            if listeningAfterLaunch == tail {
                listeningAfterLaunch = nil
                waitingInput = nil
                waitingSince = nil
                waitingTarget = nil
            }
        }
        if let message { transition(.waiting,message) }
        try check(token)
        if unresolvedSpeech != nil, !tail.isCancelled { requestContinuation?() }
        try check(token)
        if canConsumeAddition(token) || session.tailQuestion != nil { tail.cancel() }
        _ = await tail.result
        try check(token)
        return tail.isCancelled
    }

    private var next: Proposal.Outcome = .complete
    private var basis: Snapshot?
    private var waitTick: Task<Void,Error>?
    private var settlingHistory = SettlingHistory()
    private var watchFrame: Snapshot?
    private var guidedChange = false

    /// A silent visual handoff can shorten a screen wait or advance an
    /// observational lesson. It can never approve a click, supply a reply,
    /// revive a paused task, or start a task.
    public func receivedObservation(task:UUID, count:Int, phase:TravelPhase, scene:Snapshot, planFirst:Bool = false) {
        guard self.phase == phase, let trip, trip.id == task, trip.steps.count == count,
              (planner as? ModelPlanner)?.isPrivateSession == true, !scene.focus.secure,
              !Boundary.restricted(scene.focus.bundle), scene.monitor.id == policy.displayID,
              scene.taken.timeIntervalSinceNow > -1.0 else { return }
        if phase == .planning, planTicket != nil, held == nil {
            lastVisualWake = (task,count,scene.taken,planFirst)
            (planner as? ModelPlanner)?.reconsiderView(planFirst:planFirst)
            return
        }
        guard let before = watchFrame, scene.taken > before.taken, scene.significantlyDiffers(from:before) else { return }
        if phase == .waiting {
            screenNotified = true
            if planFirst { self.trip?.planFirst = true }
            waitingForNewFrame = false
            waitTick?.cancel()
        } else if phase == .guiding, let prompt = checkpoint, advance == nil {
            switch prompt.item.action {
            case .paint where hintsOnly || policy.mode == .coach: break
            case .handoff where prompt.item.passiveWait: break
            default: return
            }
            let token = run
            advance = Task { [weak self] in
                guard let self else { return }
                defer { if run == token && checkpoint?.id == prompt.id { advance = nil } }
                do {
                    try await Task.sleep(for:.milliseconds(155))
                    let next = try await observe(.image,token)
                    guard run == token, !Task.isCancelled, self.phase == .guiding,
                          checkpoint?.id == prompt.id, next.persistentChange(comparedWith:before,also:scene)
                    else { return }
                    if planFirst { self.trip?.planFirst = true }
                    guidedChange = true
                    accept(id:prompt.id)
                } catch {}
            }
        }
    }
    private var sequence: ActionSequence?
    private var nextCue: (monitor: Monitor, point: Spot, started: TimeInterval)?
    private var landedCue: (monitor: Monitor, from: Spot?, point: Spot, step: Int, at: TimeInterval)?

    private var directCursor: Bool {
        policy.continuousLive && policy.runsDirectly && !hintsOnly &&
            (surface as? any PointerPresenting)?.usesSystemCursor == true
    }

    private func startCue(_ p: Spot, on monitor: Monitor, following: Bool = false) {
        if directCursor {
            pointer = nil
            nextCue = nil
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let prior = pointer.flatMap { $0.monitor == monitor ? $0 : nil }
        var flight: PointerFlight?
        if policy.continuousLive && policy.runsDirectly && policy.cadence.pipeline {
            let display = surface as? any PointerPresenting
            let reduced = display?.suppressPointerMotion == true
            if nextCue?.monitor == monitor, nextCue?.point == p, prior?.position == p,
               let current = prior?.flight, !reduced || current.duration == 0 { return }
            // The real cursor may already be restored to the user's desk.
            // Only a recent, successful step on this display can anchor
            // the next cue. The first step of a batch is not a follow-up.
            let landing = landedCue.flatMap { last in
                following && last.monitor == monitor && last.step == trip?.steps.count &&
                    now - last.at <= policy.cadence.detector.deadline ? last : nil
            }
            let origin = reduced ? p : prior?.position ?? landing?.point ?? display?.pointerAnchor(on: monitor)
            flight = PointerFlight(from:origin,to:p,on:monitor,pace:policy.pace,following:landing != nil,start:now,
                                   diameter:policy.cadence.pointerDiameter,resuming:prior?.flight,reduceMotion:reduced,
                                   arrivingFrom:landing?.from)
        }
        pointer = PointerCue(monitor:monitor,position:p,flight:flight)
        nextCue = (monitor,p,now)
    }

    private var lastScreen: Snapshot?
    private var pageSampler = StablePages()
    private var pageExpiry: Task<Void, Never>?
    private var offeredPages: (ticket: UUID, ids: Set<Int>)?
    private var pictureVersion = UUID()
    private var pageWork:Task<Void,Never>?
    private var screenNotified = false
    private var waitingForNewFrame = false
    private var lastVisualWake: (id:UUID, count:Int, at:Date, think:Bool)?
    private var lastTaskActivity:TimeInterval = 0
    private var retiredTurnRun: UUID?

    /// Keep manual pauses, unanswered questions, screen waits and named
    /// return points. Release only the completed turn and idle speech drafts.
    @discardableResult public func retireIdleTurn(ifReady: @MainActor () -> Bool = { true }) -> Bool {
        let now = uptime()
        if let recentCompletion, max(recentCompletion.until, recentCompletion.resultUntil) < now {
            self.recentCompletion = nil
        }
        guard policy.continuousLive, !phase.active, let trip, trip.ended != nil, retiredTurnRun != run,
              recentCompletion == nil, acknowledgement == nil, planTicket == nil, checkpoint == nil,
              unresolvedSpeech == nil, openTurn == nil, pendingInspection == nil, addition == nil,
              !surface.inputIsHeld, held == nil, !outsideConversation.contains(trip.id),
              !parked.contains(where:{ $0.id == trip.id }), (planner as? ModelPlanner)?.isPrivateSession == true
        else { return false }
        // Use the caption reading allowance for the visible answer, plus
        // time to review completed steps. Never extend the old idle ceiling.
        let characters = max(trip.result.prefix(225).count, lastExplanation?.prefix(225).count ?? 0)
        let review = 6 + 1.5 * Double(trip.steps.count) + 0.2 * Double(characters)
        guard now - lastTaskActivity >= min(45, review) else { return false }
        // The caller may publish state synchronously. Reserve this completion
        // first, then recheck the run before touching any new speech drafts.
        let completed = run
        retiredTurnRun = completed
        guard ifReady() else {
            if retiredTurnRun == completed { retiredTurnRun = nil }
            return false
        }
        guard completed == run, self.trip?.id == trip.id, !phase.active else { return false }
        lastVisualWake = nil
        (planner as? ModelPlanner)?.abandonDrafts()
        clearSpeechTarget()
        return true
    }
    private var comparisonsLeft = 0
    private var recalled: RememberedPage?
    private var recalledSet = [RememberedPage]()
    private var lastExplanation: String?
    private var crop: Patch?
    private var feedback = ""
    private var planRecovery = PlanRecovery()
    // Per worker and delivered step. Neither adopting a prefix nor restarting
    // its producer counts as progress.
    private var viewRecovery = (step:-1, attempts:0)
    private var freshPlanRequired = false
    private var repairDelay: Task<Void, Error>?
    private var retries = 0
    // A recovery proposal can only relocate the wheel that was never sent.
    // Store no AX references or pixels across the planner call.
    private struct ScrollRecovery {
        let run:UUID
        let goal:String
        let place:AttemptMemory.Place
        let window:CGRect?
        let point:Spot
        let lines:Int

        func permits(_ action:SailAction, in scene:Snapshot, goal:String) -> Bool {
            guard case .scroll(let count,let proposed?) = action,
                  goal == self.goal, count.signum() == lines.signum(), count.magnitude <= lines.magnitude,
                  place == AttemptMemory.Place(scene), scene.windowBounds == window else { return false }
            let before = scene.monitor.position(point), after = scene.monitor.position(proposed)
            return hypot(after.x - before.x,after.y - before.y) >= 8
        }
    }
    private var scrollRecovery: ScrollRecovery?
    private var recovery = UnsentRecovery()
    private var stalled = 0
    private var lastInput: SailAction?
    private var repeats = 0
    private var pageNumber = 0
    @Published public private(set) var held: HeldInput?
    private var pressedWatch: Task<Void, Never>?
    private var awaitingPartial = false
    // An action may already be delivered while the UI is still settling. Revoking the
    // worker in that interval must consume that step before any later resume.
    private var awaitingScreenAfterInput = false
    private var interruptedAction: SailAction?
    private var anchorWork: Task<Void, Never>?
    private var reviewWork: Task<Void,Never>?
    private var reviewState = MarkReview()
    private var newMarks = Set<UUID>()
    private var reviewEpoch = UUID()
    public func deferMarkReview() {
        reviewEpoch = UUID()
        guard phase == .finished, reviewState.active else { return }
        reviewState.touched(uptime(), shown: reviewableMarks)
        if reviewWork == nil { scheduleMarkReview() }
    }
    private func endReview() {
        reviewWork?.cancel()
        reviewWork = nil
        reviewState.end()
        reviewEpoch = UUID()
    }
    private var tracking = [String: TrackedMark]()
    private var fading: Task<Void, Never>?
    private var hintsOnly = false
    private var lastClosedAt = Date.distantPast
    private var shareableTrips = Set<UUID>()
    private var shareablePages = Set<Int>()
    private var shareableMarks = Set<UUID>()
    private var retainedResults = Set<UUID>()
    private var offeredMarks = [OverlayItem]()

    struct TrackedMark: Sendable {
        let batch:UUID
        var landmark: Landmark
        var original: Spot
        var version: UUID
        var filter = TrackFilter()
    }

    public init(surface: WorkSurface) {
        self.surface = surface
        self.uptime = { ProcessInfo.processInfo.systemUptime }
    }

    init(surface: WorkSurface, uptime: @escaping @MainActor () -> TimeInterval) {
        self.surface = surface
        self.uptime = uptime
    }

    public func start(_ request: String, policy: NavigationPolicy, planner: ScreenPlanner? = nil, spoken: Bool = false)
    {
        var words = request.trimmed
        guard !words.isEmpty else { return }
        pruneTasks()
        let liveEvidence = policy.modelDirected
        let voiceEntry = spoken && !liveEvidence ? SpokenForm(words) : nil
        let change = liveEvidence ? nil :
            voiceEntry.flatMap { $0.replacement ? TaskChange.begin($0.request) : nil }
            ?? TaskChange.parse(words, spoken: spoken)
        switch change {
        case .begin(let replacement): words = replacement
        case .stop:
            stop()
            return
        case .incomplete:
            if phase.active { pause(TaskChange.hint) } else { transition(.failed, TaskChange.hint) }
            return
        case nil: break
        }
        if !liveEvidence, TaskReference.unfinishedRevision(words) {
            if phase == .question { return }
            if phase.active { pause(TaskReference.clarification) } else { transition(.failed, TaskReference.clarification) }
            return
        }
        if !liveEvidence && spoken && voiceEntry == nil && SpokenForm.needsReview(words) {
            if phase.active { pause(SpokenForm.guidance) } else { transition(.failed, SpokenForm.guidance) }
            return
        }
        if !liveEvidence, phase == .paused, ConversationCue.recognize(words) == .resume {
            resume()
            return
        }
        if !liveEvidence, let reference = TaskReference.parse(words) {
            restoreTask(reference, request: words, policy: policy, service: planner)
            return
        }
        // Live control events (including a stop) are handled at ingress.
        // Never turn a keyed model request into a local approval or macro.
        let cue = liveEvidence ? nil : ConversationCue.recognize(words)
        if cue == .stop || cue == .decline {
            stop()
            return
        }
        if cue == .pause {
            pause()
            return
        }
        if cue == .next && phase == .guiding {
            accept(id: checkpoint?.id)
            return
        }
        if cue == .approve {
            if phase == .approval { accept(id: checkpoint?.id) }
            return
        }
        let relationship = RequestContinuity(previous: trip?.goal, request: words)
        if phase == .question && cue == nil && change == nil && !(self.policy.runsDirectly && relationship.independent) {
            supplement(words)
            return
        }
        let pageScope = liveEvidence ? nil : lookupPage(words,policy:policy,model:planner)
        let continuationBrowser = liveEvidence ? nil : preparedSearch(words,policy:policy,model:planner)
        let write = policy.assessment?.unsubmittedEntry?.version
        if phase.active && !parkForReplacement(preserving:nil,keepingWrite:write) { return }
        cancelWorker(keepingWrite:write)
        updateResultVisibility(relationship, newTask: true)
        clearReturnState()
        anchorWork?.cancel()
        anchorWork = nil
        page = nil
        comparison = []
        recalledSet = []
        comparisonsLeft = 0
        basis = nil
        recalled = nil
        crop = nil
        feedback = ""
        preview = ""
        inserted = 0
        retries = 0
        stalled = 0
        awaitingPartial = false
        awaitingScreenAfterInput = false
        interruptedAction = nil
        lastInput = nil
        repeats = 0
        hintsOnly = false
        self.policy = policy
        // Parking an active worker records a newer snapshot of its facts.
        // Freeze the candidates now, before issuing the model request.
        if let assessment = policy.assessment {
            let facts = session.conversation.candidateFacts(display:policy.displayID,now:uptime())
            let candidates = assessment.request.checksCompletion ?
                facts.filter { $0.id == assessment.request.task } : facts
            self.policy.assessment = .init(request:assessment.request,words:assessment.words,
                candidates:candidates,deadline:assessment.deadline)
        }
        self.policy.typedSite = nil
        spokenForm = voiceEntry
        if voiceEntry != nil && policy.mode == .automatic && !policy.runsDirectly { self.policy.mode = .review }
        self.policy.cadence = policy.cadence.normalized
        if planner?.continuity != true || self.planner !== planner { detachSession() }
        self.planner = planner
        self.display = policy.displayID
        // A parked task can leave the next one looking at exactly the
        // same window. Deduplication must start with this task's own frame.
        if policy.keepPictures { resetPageObservation() }
        else { forgetPictures() }
        // The native browser shortcut is for discrete commands. A live
        // request can still be growing while the browser is opening.
        let browserTools = !policy.continuousLive && policy.localIntents && !policy.preferPlanner && !rehearsal && voiceEntry == nil &&
            policy.mode != .coach && (planner as? ModelPlanner)?.isPrivateSession == true
        let protectedSearch = !policy.continuousLive && policy.runsDirectly && policy.localIntents &&
            !policy.preferPlanner && !rehearsal && voiceEntry == nil && surface is any BrowserTabRouting
        let clause = browserTools || protectedSearch || (!liveEvidence && policy.liveCommand != nil) ? BrowserClause(words) : nil
        let recentOpening = launchedBrowser.flatMap {
            searchOwner === planner && $0.screen == policy.displayID && $0.until >= uptime() ? $0.app : nil
        }
        let previous: BrowserSearch.Browser?
        if let recentOpening, clause != nil, clause?.browser == nil,
           (surface as? BrowserChecking)?.browserIsFrontmost(recentOpening) == true {
            previous = recentOpening
        } else { previous = nil }
        inheritedBrowser = nil
        if liveEvidence || !ScreenReference.needsScreen(words) { endConversation() }
        else { launchedBrowser = nil }
        pending = []
        fromModel = false
        next = .complete
        finding = nil
        trip = Trip(goal:words,mode:self.policy.mode,rehearsal:rehearsal,evidence:liveEvidence ? policy.evidence : nil)
        if policy.evidence?.purpose == .observe { trip?.inspectionOnly = true }
        trip?.lookupPage = pageScope
        if pageScope != nil { (planner as? ModelPlanner)?.discardPreviews() }
        if let id = trip?.id {
            if let continuationBrowser, let turn = policy.speechTurn {
                inheritedBrowser = (id,continuationBrowser)
                trip?.preparedQuery = .init(turn:turn,browser:continuationBrowser,provider:policy.searchProvider)
            } else if policy.continuousLive, policy.liveCommand != nil, let previous {
                inheritedBrowser = (id,previous)
            }
            // Keep clocks only for the bounded shelf and this new task.
            firstRunStarts = firstRunStarts.filter { entry in savedRuns.contains { $0.trip.id == entry.key } }
            firstRunStarts[id] = .now
            LatencyTrace.record(.run, outcome: .started, task: id, step: 0)
        }
        trip?.planFirst = policy.visualIntent && (planner as? ModelPlanner)?.isPrivateSession == true
        do {
            let early: LiveOpening?
            if policy.allowsNativeOpening || policy.allowsWholeCommand,
               (planner as? ModelPlanner)?.isPrivateSession == true, voiceEntry == nil {
                early = LiveOpening.match(words, names: policy.liveApplicationNames)
            } else { early = nil }
            let localOverride = cue == .recall || cue == .dismiss
            // The command parser can also expand a web search to four local
            // keystrokes. Keep that batch out of the continuous speech path.
            let useCommands = !policy.continuousLive || localOverride || planner == nil
            let site = policy.typedSite.flatMap { candidate -> WebsiteVisit? in
                guard !spoken, !policy.continuousLive, policy.localIntents, !policy.preferPlanner,
                      !rehearsal, policy.mode != .coach, WebsiteVisit(words) == candidate else { return nil }
                return candidate
            }
            let parsed = try voiceEntry?.steps ?? (useCommands && site == nil ? Commands.parse(words) : nil)
            if let site {
                pending = [.doAction(.visit(site))]
            } else if protectedSearch, let clause, clause.acceptsWebQuery(policy.searchProvider),
                      let request = clause.request(using:previous ?? (surface as? any BrowserTabRouting)?.frontSearchBrowser,
                                                   provider:policy.searchProvider),
                      let item = LocalIntent.search(request).instruction {
                // Never expand a browser search into a launch followed by
                // selecting and overwriting the user's current address.
                try policy.boundary.validate(.webSearch(request))
                if clause.genericBrowser, let id = trip?.id, (surface as? BrowserChecking)?.browserIsFrontmost(request.browser) == true {
                    inheritedBrowser = (id,request.browser)
                }
                pending = [item]
            } else if !liveEvidence, let browser = policy.focusBrowser, policy.continuousLive, policy.runsDirectly,
               SpokenContinuation.opensSearchField(words) {
                self.policy.focusBrowser = nil
                openTurn = trip?.id
                trip?.searchFocus = browser
                if (surface as? BrowserChecking)?.desktopLaunchNames?.contains(browser.name.normalized) == true {
                    try policy.boundary.validate(.launch(browser.name))
                    trip?.liveOpening = LiveOpening(prefix:words,name:browser.name)
                    pending.append(.doAction(.launch(browser.name)))
                }
                pending.append(.doAction(.key(try Chord("cmd+l"))))
            } else if let visual = policy.visualOpening {
                guard policy.runsDirectly, voiceEntry == nil, visual.words.utf8.elementsEqual(words.utf8),
                      (planner as? ModelPlanner)?.isPrivateSession == true else {
                    throw SailError("提前看屏的请求已变化，未执行操作。")
                }
                // Must take the same forecast through the normal verification
                // path. No local parser or fresh planner can substitute for it.
                openTurn = trip?.id
                fromModel = true
                next = .observe
            } else if browserTools, let request = clause?.request(using:previous,provider:policy.searchProvider),
               (policy.liveApplicationNames.isEmpty || previous != nil && policy.runsDirectly),
               let item = LocalIntent.search(request).instruction {
                (planner as? ModelPlanner)?.abandonDrafts()
                try policy.boundary.validate(.webSearch(request))
                if let previous, let id = trip?.id { inheritedBrowser = (id,previous) }
                pending = [item]
            } else if let early {
                (planner as? ModelPlanner)?.abandonDrafts()
                let launch = SailAction.launch(early.name)
                try policy.boundary.validate(launch)
                trip?.liveOpening = early
                openTurn = trip?.id
                pending = [.doAction(launch)]
                if policy.continuousLive, let browser = BrowserSearch.Browser.exactName(early.name),
                   let tail = LiveOpening.remainder(in:words,after:early.prefix),
                   SpokenContinuation.opensSearchField(tail) {
                    // A finished launch may precede the next delta of the
                    // very same utterance. Do not replay it to focus search.
                    if recentOpening == browser, let id = trip?.id,
                       let routing = surface as? any BrowserTabRouting,
                       routing.frontSearchBrowser != nil, routing.browserIsFrontmost(browser) {
                        pending.removeAll()
                        trip?.liveOpening = nil
                        inheritedBrowser = (id,browser)
                    }
                    trip?.searchFocus = browser
                    pending.append(.doAction(.key(try Chord("cmd+l"))))
                }
            } else if browserTools, policy.liveApplicationNames.isEmpty, let app = BrowserClause.opening(words) {
                (planner as? ModelPlanner)?.abandonDrafts()
                try policy.boundary.validate(.launch(app))
                pending = [.doAction(.launch(app))]
            } else if let instructions = parsed, voiceEntry != nil || localOverride || planner == nil || (!policy.preferPlanner && !policy.visualIntent)
            {
                pending = instructions
                for instruction in instructions {
                    if case .direct(let step) = instruction { try policy.boundary.validate(step.action) }
                }
            } else if planner != nil {
                fromModel = true
                next = .observe
            } else {
                throw SailError("这条指令需要模型理解。可以在设置中接入模型，或试试「打开日历」「点击『搜索』」「向下滚动 5 行」。")
            }
            launchWorker(speechTurn: policy.speechTurn)
        } catch {
            finish(.failed, reason: error.localizedDescription)
        }
    }

    public func control(_ speech: Utterance) -> Bool {
        guard let cue = ConversationCue.recognize(speech.words) else { return false }
        if !speech.final { return cue == .stop || cue == .pause }
        switch cue {
        case .approve:
            if let prompt = checkpoint, phase == .approval, speech.accepts(questionStart: prompt.since) {
                accept(id: prompt.id)
            }
        case .decline, .stop: stop()
        case .pause: pause()
        case .resume:
            if phase != .paused { return false }
            resume()
        case .next:
            if phase == .guiding, let prompt = checkpoint, speech.began > prompt.since { accept(id: prompt.id) }
        default: return false
        }
        return true
    }

    public func accept(id: UUID?) {
        guard let prompt = checkpoint, prompt.id == id, [.approval, .guiding].contains(phase),
            let continuation = acknowledgement
        else { return }
        advance?.cancel()
        advance = nil
        anchorWork?.cancel()
        anchorWork = nil
        acknowledgement = nil
        checkpoint = nil
        transition(.verifying, "正在重新检查画面")
        continuation.resume()
    }

    public func supplement(_ text: String, turn: Int? = nil) {
        guard phase == .question, let continuation = acknowledgement, !text.trimmed.isEmpty else { return }
        if let question = session.entryQuestion {
            guard let reply = question.reply, turn == reply.turn, question.worker == run,
                  question.task == trip?.id, question.step == trip?.steps.count,
                  policy.evidence == reply, uptime() < question.until,
                  session.conversation.inputSource(reply,task:question.task) == text else { return }
        }
        unanswered = nil
        if let id = trip?.id {
            admitSpeech(turn, for: id)
            (planner as? ModelPlanner)?.remember(text, for:id, turn:turn)
        }
        if policy.runsDirectly {
            updateResultVisibility(RequestContinuity(previous: trip?.goal, request: text))
        }
        trip?.goal += "\n补充意见 " + String(text.trimmed.prefix(3000))
        trip?.exploredAlternative = false
        trip?.deliveredGraphic = false
        trip?.progressInterval.newRequest()
        acknowledgement = nil
        transition(.planning, "已收到补充")
        continuation.resume()
    }
    package func beginsNewRequest(_ text: String) -> Bool {
        policy.runsDirectly && RequestContinuity(previous: trip?.goal, request: text).independent
    }

    /// A partial transcript may interrupt an active worker. It cannot
    /// dismiss a checkpoint, choose an answer or launch its replacement.
    @discardableResult public func interruptForSpeech(explicit: Bool = false) -> Bool {
        guard running, ![.approval, .question, .guiding].contains(phase) else { return false }
        pause(explicit ? "正在听你的新指令。说「继续」可以恢复。" : "听到你在叫我，已暂停。说完新指令或说「继续」。")
        return phase == .paused
    }

    // Entering the driver is not a receipt. A first pointer gesture can
    // still be revoked while the cursor approaches its target. Require the
    // active lease and a driver that checks admission before posting.
    private var unpostedGesture: Bool {
        guard phase == .performing, awaitingPartial, !awaitingScreenAfterInput, inserted == 0,
              policy.modelDirected, fromModel, let trip, trip.steps.isEmpty,
              let sent = privateDispatch, sent.worker == run, sent.task == trip.id, sent.step == 1,
              let moment = sent.moment, moment.first == nil, moment.permitsFirstInput != nil,
              session.actions.owns(sent.id), !surface.inputIsHeld,
              case .direct(let item) = pending.first else { return false }
        switch item.action {
        case .click(_, .single), .scroll(_, .some): return true
        default: return false
        }
    }

    /// Only a superseded, unissued voice draft can be reactivated by an
    /// equivalent admission. Keyboard input and an explicit pause never
    /// grant that permission.
    public func holdForRevision(of id: UUID) {
        guard trip?.id == id, (planner as? ModelPlanner)?.isPrivateSession == true,
              running, ![.approval, .question, .guiding].contains(phase) else { return }
        awaitingSpeechRevision = (!awaitingPartial || unpostedGesture) && !awaitingScreenAfterInput
        pause(awaitingSpeechRevision ? "正在听补充…" : "上一步可能已发出，请核对结果。")
    }

    /// An expired, unissued draft must not be resumable via “继续”.
    @discardableResult public func expireSpeechRevision(turn:Int? = nil) -> Bool {
        // Reviewing a passive answer never clears a pending desktop action.
        let protectedInput = policy.evidence != nil && policy.runsDirectly && policy.continuousLive &&
            (waitingInput != nil || pending.first?.isTerminalReply != true)
        let waiting = speechHold == nil && turn != nil && unreviewedTurn == turn &&
            (!reviewedOutput || protectedInput) &&
            trip != nil && unresolvedSpeech == trip?.id && running && checkpoint == nil &&
            ![.approval,.guiding,.question,.paused].contains(phase)
        // Invalidation of a preview carries no turn. Only an explicit
        // expiry for the current decision can retire a suspended task.
        let heldRevision = holdingForSpeech && turn != nil && speechHold?.currentTurn == turn
        guard waiting || heldRevision || (awaitingSpeechRevision && phase == .paused) else { return false }
        finish(.stopped, reason:"补充内容未确认，未继续执行。")
        return true
    }

    public func endSpeechRevision(_ reason: String) {
        guard awaitingSpeechRevision, phase == .paused else { return }
        awaitingSpeechRevision = false
        transition(.paused, reason)
    }

    /// A hypothesis may revoke pending output, but cannot grant permission
    /// to repeat input, approve a checkpoint or wake up a user-paused task.
    @discardableResult
    package func holdForLiveChange(of id: UUID, turn: Int, interruption:Bool = false) -> Bool {
        guard let trip, trip.id == id, turn > 0, !staleSpeech(turn, for: id),
              policy.continuousLive, policy.runsDirectly, (planner as? ModelPlanner)?.isPrivateSession == true,
              running, checkpoint == nil, [.preparing, .reading, .planning, .verifying, .waiting, .performing].contains(phase),
              !awaitingPartial || unpostedGesture, !issuedLastControl, interruptedAction == nil, held == nil,
              !surface.inputIsHeld, !readOnlyReturn, typing == nil, draftCompletion == nil,
              spokenForm == nil, returning == nil, verifyAfterReturn == nil else { return false }
        if let hold = speechHold {
            guard holdingForSpeech, turn >= hold.currentTurn, .now < hold.expires else { return false }
            speechHold?.reviewing = turn
            if interruption { speechHold?.interruptedAt = turn }
            return true
        }
        interruptWorker("正在听后续要求。", changeAt: turn)
        if interruption, holdingForSpeech, speechHold?.turn == turn { speechHold?.interruptedAt = turn }
        return holdingForSpeech
    }

    public func pause(_ reason: String = "任务已暂停。准备好后可以继续。") {
        interruptWorker(reason, changeAt: nil)
    }

    private func interruptWorker(_ reason: String, changeAt turn: Int?, keepingWrite:UUID? = nil) {
        guard phase.active && phase != .paused else { return }
        if let trip, turn == nil { LatencyTrace.record(.run, outcome: .paused, task: trip.id, step: trip.steps.count) }
        if phase == .question {
            if case .direct(let item) = pending.first, item.passiveWait { unanswered = nil }
            else { unanswered = status }
        }
        // cancelWorker clears the dispatch queue. Save an already admitted
        // extension on the task before pausing, never an unjudged transcript.
        if policy.continuousLive, let update = addition, update.task == trip?.id, update.worker == run {
            trip?.adoptGoal(update.goal)
            trip?.notes.append("暂停前收到补充，按当前目标和回执继续。")
        }
        // A pending shortcut cannot become an unguarded local instruction
        // when an explicit pause discards its admission and window binding.
        if liveOperation != nil {
            pending = []
            fromModel = true
            next = .observe
        }
        let wasSending = phase == .performing && awaitingPartial && liveOperation == nil && !unpostedGesture
        let didType = inserted
        let unfinished = wasSending ? writingNow?.interrupted(after: didType) : nil
        let delivered = awaitingScreenAfterInput
        cancelWorker(keepingWrite:keepingWrite)
        if delivered && !pending.isEmpty {
            pending.removeFirst()
            feedback = "这一步已经发出，尚未检查结果。不要重复上一条操作。"
        }
        if let unfinished {
            // Its continuation now owns the literal suffix and the single
            // independently verified button. Discard the original open step.
            spokenForm = nil
            typing = unfinished
            // Input has already been stopped. Only an actual interrupted
            // one- or two-character Han draft needs the glyph index up front.
            if !unfinished.checksRange, (1...2).contains(unfinished.prefix.count), TypingContinuation.allHan(unfinished.prefix) {
                (surface as? any ShortDraftReading)?.prepareForShortDraft()
            }
            pending = [unfinished.plan]
            remainingLabel = nil
            interruptedAction = nil
            lastEntry = unfinished.prefix
            previousFields.record(unfinished.prefix, at: unfinished.source)
            deliveryFocus = unfinished.source
            deliveryScreen = unfinished.screen
            readOnlyReturn = false
            fromModel = false
            next = .complete
            feedback = "已发出 \(unfinished.prefix.count) 个字符。继续时会先核对原稿和光标，再请你确认剩余文字。"
            record("输入中断", symbol: "pause", detail: feedback, delivery:.partialInput)
        } else if wasSending, !pending.isEmpty {
            typing = nil
            remainingLabel = nil
            let instruction = pending.removeFirst()
            if case .direct(let step) = instruction { interruptedAction = step.action }
            let detail = didType > 0 ? "中断时已发出 \(didType) 个字符。跳过余下输入，请核对内容。" : "可能已生效。继续时不自动重放这一步。"
            record(instruction.summary, symbol: "pause", detail: detail, delivery:didType > 0 ? .partialInput : .unverified)
            feedback = detail
            if !fromModel { pending.removeAll() }
        }
        if fromModel {
            priorText.formUnion(enteredTexts)
            priorControls.formUnion(sentControls)
            if issuedLastControl || interruptedAction != nil { readOnlyReturn = true }
            // Re-present an unanswered question before any new plan. Never
            // retain an old action, coordinate, permission, or model response.
            pending = unanswered.map { [.doAction(.ask($0))] } ?? []
            next = .observe
        }
        basis = nil
        if let turn, let trip {
            pending.removeAll()
            remainingLabel = nil
            fromModel = true
            next = .observe
            let hold = SpeechHold(task:trip.id,generation:run,steps:trip.steps.count,turn:turn)
            speechHold = hold
            // The previous worker and all its input have been withdrawn.
            // Keep a single bounded wait. New transcript events can move
            // the silence deadline without spawning a timer per fragment.
            worker = Task { [weak self] in
                var deadline = hold.expires
                while !Task.isCancelled {
                    do { try await Task.sleep(until:deadline,tolerance:.milliseconds(10),clock:.continuous) }
                    catch { return }
                    guard let self, !Task.isCancelled, self.run == hold.generation,
                          self.holdingForSpeech, let latest = self.speechHold else { return }
                    deadline = latest.expires
                    if ContinuousClock.now < deadline { continue }
                    self.expireSpeechRevision(turn:latest.currentTurn)
                    return
                }
            }
            LatencyTrace.record(.speechHold, outcome: .started, task: trip.id, step: trip.steps.count)
            transition(.waiting, reason)
            return
        }
        transition(.paused, wasSending ? reason + " " + feedback : reason)
    }

    public func resume() {
        guard phase == .paused else { return }
        if canParkAsContext {
            let question = unanswered
            pending = []
            unanswered = nil
            fromModel = true
            next = .observe
            basis = nil
            feedback = "从当前画面继续，核对已完成步骤，不重放旧动作。"
            if let question { feedback += " 上次待澄清的问题「\(question)」。结合最新对话重新判断。" }
            clearPreviousPlan()
        }
        if pending.isEmpty && !fromModel {
            finish(.stopped, reason: "请核对上一步的结果，然后发出新的指令。")
            return
        }
        launchWorker()
    }

    public func stop(clearMarks: Bool = true) {
        endConversation()
        if clearMarks {
            planner?.disconnect()
            forgetTasks()
        }
        if phase.active {
            if awaitingPartial && inserted > 0 {
                record("输入被中断", symbol: "stop", detail: "已发送 \(inserted) 个字符", delivery:.partialInput)
            }
            finish(.stopped, reason: "已停止。先前的确认和未执行的步骤已作废。")
        } else {
            cancelWorker()
        }
        anchorWork?.cancel()
        anchorWork = nil
        if clearMarks {
            ink.clear()
            tracking.removeAll()
            page = nil
            comparison = []
            textRegions.removeAll()
        }
        onChange?()
    }

    public func reset() {
        stop()
        trip = nil
        status = ""
        phase = .ready
        currentApp = ""
        monitor = nil
        onChange?()
    }
    public func forgetSession() {
        endConversation()
        forgetTasks()
        planner?.disconnect()
        detachSession()
    }
    private func detachSession() {
        endReview()
        speechAdmission = nil
        privateDispatch = nil
        followUp = nil
        firstDispatchAt = nil
        recentCompletion = nil
        planner?.endTurn()
        shareableTrips.removeAll()
        shareablePages.removeAll()
        shareableMarks.removeAll()
        offeredMarks.removeAll()
        planner = nil
    }
    public func stopFollowing() {
        endReview()
        anchorWork?.cancel()
        anchorWork = nil
        tracking.removeAll()
    }
    private func clearReturnImages() {
        for i in savedRuns.indices { savedRuns[i].returnView = nil }
        returning?.returnView = nil
        verifyAfterReturn?.returnView = nil
        (planner as? ModelPlanner)?.discardTransmission()
    }
    public func retainPictures(_ enabled:Bool) {
        policy.keepPictures = enabled
        if !enabled { forgetPictures() }
    }
    public func forgetPictures() {
        clearReturnImages()
        clearActivePictures()
    }
    private func resetPageObservation() {
        pageWork?.cancel()
        pageWork = nil
        offeredPages = nil
        pageSampler = StablePages()
        lastScreen = nil
    }
    private func clearActivePictures() {
        pageExpiry?.cancel()
        pageExpiry = nil
        pictureVersion = UUID()
        resetPageObservation()
        comparisonsLeft = 0
        shareablePages.removeAll()
        pages.removeAll()
        page = nil
        recalled = nil
        pageNumber = 0
        comparison = []
        recalledSet = []
    }
    public func showPage(_ n: Int) {
        guard !phase.active, let item = pages.first(where: { $0.id == n && $0.availableLocally }) else { return }
        page = item
        onChange?()
    }
    public func clearHistory() {
        reset()
        forgetPictures()
        ink = InkBoard()
        lastExplanation = nil
        history.removeAll()
        tracking.removeAll()
        forgetSession()
        onChange?()
    }
    public func editInk(_ change: AnnotationChange) throws {
        try ink.revise(change)
        ink.takeOwnership(change)
        scheduleFade()
        // User edits are local, even if the old caption came from the model.
        if let id = change.textTarget, let mark = ink.visible.first(where: { $0.id == id }) {
            shareableMarks.remove(mark.revision)
        }
        trimTracking()
        onChange?()
    }
    public func voiceMarks(on display: Monitor, planner service: ModelPlanner) -> VoiceMarks? {
        guard !phase.active, checkpoint == nil, service.isPrivateSession, planner === service,
              !shareableMarks.isEmpty, policy.displayID == display.id else { return nil }
        return VoiceMarks(ink,on:display,eligible:shareableMarks)
    }
    public func voiceMarkHint(_ words: String, matching marks: VoiceMarks?, on display: Monitor,
                              planner service: ModelPlanner) -> VoiceMarkHint? {
        guard let marks, marks == voiceMarks(on:display,planner:service),
              let request = VoiceMarkRequest(words) else { return nil }
        return marks.hint(request)
    }
    public func applyVoiceMark(_ request: VoiceMarkRequest, matching marks: VoiceMarks?, on display: Monitor,
                               planner service: ModelPlanner) throws -> String {
        guard let marks, marks == voiceMarks(on:display,planner:service) else {
            throw SailError("本次共享没有匹配的标注，或标注已经变化。")
        }
        return try changeMarks(request, matching:marks)
    }

    private func changeMarks(_ request:VoiceMarkRequest, matching marks:VoiceMarks) throws -> String {
        var copy = ink
        try marks.apply(request,to:&copy,eligible:&shareableMarks)
        if request.operation == .erase {
            lastClosedAt = Date()
            provisional = []
        }
        ink = copy
        trimTracking()
        scheduleFade()
        onChange?()
        return request.operation == .erase ? "已清除标注。" : "已恢复标注。"
    }
    public func clearInk(_ id: String? = nil) {
        lastClosedAt = Date()
        provisional = []
        ink.clear(id)
        scheduleFade()
        trimTracking()
        onChange?()
    }

    /// Only an admitted request can move drawings to history. No change of
    /// planning ticket, receipt or task ownership is made by this method.
    private func updateResultVisibility(_ relation: RequestContinuity, newTask: Bool = false) {
        defer { retainedResults = Set(ink.visible.map(\.revision)) }
        guard relation.link == .changesTarget || (newTask && relation.link == .undecided) else { return }
        finding = nil
        guard ink.retireResults() else { return }
        endReview()
        provisional = []
        newMarks.formIntersection(ink.visible.map(\.revision))
        offeredMarks.removeAll { !ink.visible.contains($0) }
        trimTracking()
        scheduleFade()
        onChange?()
    }

    private func present(_ batch: [Pin], using style: InkPresentation, on monitor: Monitor) -> [Pin] {
        let rendered = style.visible(batch)
        return policy.runsDirectly ? ink.disambiguate(rendered, keeping: retainedResults, on: monitor) : rendered
    }

    /// The preview never enters the board. Once a drawing or answer is
    /// accepted, use the actual rendered revisions for both history and tracking.
    @discardableResult
    private func placeMarks(_ pins: [Pin], using style: InkPresentation, in scene: Snapshot,
                            replace: Bool = false, follow: Bool = false) -> [OverlayItem] {
        textRegions[scene.monitor.id] = scene.words.prefix(220).map(\.area)
        if style.automatic && replace { ink.retireResults(keeping:retainedResults) }
        ink.place(pins, on:scene.monitor, replace:replace && !style.automatic, follow:follow)
        ink.recordOrigin(pins, automatic:style.automatic, quiet:style.quiet)
        let ids = Set(pins.map(\.id))
        let placed = ink.visible.filter { ids.contains($0.id) }
        if fromModel {
            let edits = placed.map(\.revision)
            if placed.contains(where: { !$0.hidden && $0.monitor == scene.monitor && $0.pin.style != .label }) {
                LatencyTrace.record(.annotationPlaced, outcome:.ok, task:trip?.id, step:trip?.steps.count, kind:.annotation)
            }
            shareableMarks.formUnion(edits)
            newMarks.formUnion(edits)
        }
        trimTracking()
        return placed
    }

    public func userInput(_ touch: InputTouch) {
        guard phase.active else { return }
        endSpeechRevision("检测到你的键鼠操作，已交还控制。")
        if phase == .guiding, let prompt = checkpoint {
            let delay: Int
            switch (touch, prompt.item.action) {
            case (.tap(let point), let action) where action.point != nil:
                let target = prompt.monitor.position(action.point!)
                guard hypot(target.x - point.x, target.y - point.y) < 44 else { return }
                delay = policy.continuousLive ? 600 : 530
            case (.tap, .handoff), (.scroll, .handoff): delay = policy.continuousLive || prompt.item.passiveWait ? 600 : 590
            case (.key, .handoff): delay = policy.continuousLive || prompt.item.passiveWait ? 900 : 1050
            case (.tap, .paint), (.tap, .launch), (.tap, .hover), (.tap, .ask): delay = 600
            case (.key, .key), (.key, .text), (.key, .paint), (.key, .launch): delay = policy.continuousLive ? 900 : 1050
            case (.scroll, .scroll), (.scroll, .paint): delay = policy.continuousLive ? 600 : 620
            default: return
            }
            advance?.cancel()
            advance = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                self?.accept(id: prompt.id)
            }
        } else if ![.paused, .question].contains(phase) {
            pause("检测到你的键鼠操作，已交还控制。")
        }
    }

    private func transition(_ phase: TravelPhase, _ detail: String) {
        if [.approval,.guiding,.question,.paused,.stopped,.failed].contains(phase) { closeOpenTask() }
        lastTaskActivity = uptime()
        if phase != .waiting { speechHold = nil }
        if phase != .paused { awaitingSpeechRevision = false }
        if phase == .question { questionSince = questionSince ?? Date() }
        else { questionSince = nil }
        self.phase = phase
        self.status = detail
        trip?.phase = phase
        onChange?()
    }
    private func record(_ label: String, symbol: String, detail: String, streamed: Bool = false,
                        beforeQuiet: Bool = false, delivery: TravelStep.Delivery = .observation) {
        trip?.steps.append(TravelStep(label, symbol: symbol, detail: detail, streamed:streamed,
                                     beforeQuiet:beforeQuiet,delivery:delivery))
        onChange?()
    }
    private func dropHeldInput(keepingWrite:UUID? = nil) {
        pressedWatch?.cancel()
        pressedWatch = nil
        if let keepingWrite, held == nil, !surface.inputIsHeld, let owner = surface as? any EditorWitnessSurface {
            owner.releaseInputs(keepingWrite:keepingWrite)
        } else { surface.releaseInputs() }
        held = nil
    }
    private func guardHeldInput(_ input: HeldInput, token: UUID) throws {
        guard surface.inputIsHeld else { throw SailError("按住操作已中断。") }
        held = input
        let end = ProcessInfo.processInfo.systemUptime + 8
        pressedWatch = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                guard let self, run == token, !Task.isCancelled, held != nil else { return }
                if !surface.inputIsHeld || ProcessInfo.processInfo.systemUptime >= end {
                    finish(.stopped, reason: "已松开按键或鼠标。按住时限到达或输入环境已经变化。")
                    return
                }
            }
        }
    }
    private func cancelWorker(keepingWrite:UUID? = nil) {
        if let question = session.entryQuestion {
            session.conversation.closeQuestion(for:question.task)
            session.entryQuestion = nil
        }
        if unpostedGesture {
            awaitingPartial = false
            privateDispatch = nil
            firstDispatchAt = nil
        }
        session.actions.interrupt()
        closeOpenTask()
        speechHold = nil
        retainedOperation = nil
        liveOperation = nil
        landedCue = nil
        privateDispatch?.receipt = nil
        privateDispatch?.tabChange = nil
        privateDispatch?.writtenField = nil
        followUp = nil
        renewedDispatch = nil
        endReview()
        newMarks.removeAll()
        repairDelay?.cancel()
        repairDelay = nil
        pendingInspection = nil
        finishSpeaking()
        releaseStream()
        incompleteRow = nil
        trip?.execution?.close(inFlight: awaitingPartial)
        session.plans.retireWorker()
        addition = nil
        waitTick?.cancel()
        waitTick = nil
        stopAfterDispatch = false
        lastVisualWake = nil
        waitingForNewFrame = false
        watchFrame = nil
        guidedChange = false
        planner?.endTurn()
        planTicket = nil
        provisional = []
        sequence = nil
        nextCue = nil
        clearSpeechTarget()
        anchorWork?.cancel()
        anchorWork = nil
        run = UUID()
        scrollRecovery = nil
        worker?.cancel()
        worker = nil
        advance?.cancel()
        advance = nil
        let receipt = acknowledgement
        acknowledgement = nil
        receipt?.resume(throwing: CancellationError())
        dropHeldInput(keepingWrite:keepingWrite)
        pointer = nil
        checkpoint = nil
        preview = ""
        writingNow = nil
        awaitingPartial = false
        inserted = 0
        awaitingScreenAfterInput = false
    }
    private func finish(_ phase: TravelPhase, reason: String) {
        // Archive an admitted revision before cancelling the planner. Never
        // use an interim hearing, or claim that this revision took effect.
        if policy.continuousLive, let current = trip {
            if phase != .finished, let update = addition, update.worker == run,
               update.task == current.id, current.goal != update.goal {
                trip?.adoptGoal(update.goal)
                trip?.notePlanning("已收到后续指令，任务结束前未完成该补充")
            }
        }
        if let trip {
            let elapsed = firstRunStarts.removeValue(forKey: trip.id).map { LatencyTrace.ms(since: $0) }
            let outcome: LatencyOutcome = phase == .finished ? .ok : (phase == .stopped ? .cancelled : .failed)
            LatencyTrace.record(.run, elapsed, outcome: outcome, task: trip.id, step: trip.steps.count)
            if trip.viewRule != nil || trip.rangeVerified || SliderRangeRequest(trip.goal) != nil {
                LatencyTrace.record(.resultChecked,elapsed,outcome:phase == .finished && trip.unmetDelivery == nil ? .ok :
                    (phase == .stopped ? .cancelled : .unverified),task:trip.id,step:trip.steps.count)
            }
            viewCache = nil
            listEvidence = ListEvidence()
            scrollPath = ScrollPath()
            markOrigin = nil
            awaitingMount.removeAll()
        }
        recentCompletion = nil
        if phase == .finished, let trip, policy.continuousLive, policy.runsDirectly,
           !hintsOnly, !readOnlyReturn, !trip.rehearsal, interruptedAction == nil,
           typing == nil, draftCompletion == nil, !Boundary.sensitive(trip.goal) {
            // The short window covers a late spelling or an unfinished tool.
            // A delivered result remains referable while the user reads it.
            let now = uptime()
            let reading = PreviousResult(trip) == nil ? 0 : min(35, 12 + Double(trip.steps.count) + Double(reason.prefix(120).count) / 6)
            recentCompletion = (trip.id, now + ConversationCoordinator.lifetime, now + reading, priorText, priorControls, speechControls,
                                liveEntries, enteredTexts, automaticInputs.withoutImages(), inputRun)
        }
        let marks = newMarks
        let written = previousFields
        let keep:UUID?
        if let trip, phase == .failed || phase == .finished,
           policy.continuousLive, policy.runsDirectly, !trip.rehearsal,
           !outsideConversation.contains(trip.id), !stopAfterDispatch,
           interruptedAction == nil, typing == nil, draftCompletion == nil,
           !Boundary.sensitive(trip.goal), !ConversationHistory.privateContent(trip.goal),
           case .unsubmitted(let version,_) = session.actions.entryFact(for:trip.id,fields:written,request:trip.goal) {
            keep = version
        } else { keep = nil }
        cancelWorker(keepingWrite:keep)
        pending.removeAll()
        basis = nil
        lastScreen = nil
        crop = nil
        recalled = nil
        recalledSet = []
        comparisonsLeft = 0
        clearReturnState()
        trip?.clicks = DeliveredClicks()
        trip?.ended = Date()
        trip?.phase = phase
        trip?.result = reason
        if let trip, policy.continuousLive, !outsideConversation.contains(trip.id) {
            session.conversation.keep(trip,display:policy.displayID,now:uptime(),detail:reason,
                                      unresolved:session.actions.pending(trip.id) || interruptedAction != nil || typing != nil || draftCompletion != nil,
                                      ledger:session.actions,fields:written)
        }
        if let trip {
            history.insert(trip, at: 0)
            onCompletion?(trip)
            if history.count > 30 { history.removeLast(history.count - 30) }
        }
        transition(phase, reason)
        if phase == .finished {
            startTracking()
            startReview(marks)
        }
    }
    private func check(_ token: UUID) throws {
        guard run == token else { throw CancellationError() }
        try Task.checkCancellation()
        if let source = returning ?? verifyAfterReturn, source.expired(at: uptime()) {
            pruneTasks()
            throw CancellationError()
        }
    }

    /// Preflight failed AFTER we claimed the shelf slot. A new user request can
    /// try the original draft again. Never restore a permission, extend lifetime,
    /// refund a model request or retry anything the input driver could have sent.
    private func keepUnsentReturn(_ error: Error) -> Bool {
        guard phase == .verifying || phase == .reading, !Task.isCancelled, !awaitingPartial,
            !awaitingScreenAfterInput, var saved = verifyAfterReturn, let trip,
            trip.id == saved.trip.id, trip.steps.count == saved.trip.steps.count,
            !saved.row.readOnly, saved.entered != nil, saved.question == nil,
            !hintsOnly, policy.mode != .coach, !saved.expired(at: uptime()),
            !saved.model || saved.service != nil,
            !savedRuns.contains(where: { $0.row.number == saved.row.number || $0.row.id == saved.row.id })
        else { return false }
        saved.trip.requests = max(trip.requests, saved.trip.requests)
        saved.row.revision = UUID()
        let index = savedRuns.firstIndex { $0.parkedAt > saved.parkedAt } ?? savedRuns.endIndex
        savedRuns.insert(saved, at: index)
        cancelWorker()
        pending = []
        self.trip = nil
        basis = nil
        lastScreen = nil
        crop = nil
        recalled = nil
        clearReturnState()
        detachSession()
        publishTasks()
        transition(.failed, error.localizedDescription + " 原任务仍在暂存区，请核对后重新选择。")
        return true
    }
    private func launchWorker(speechTurn: Int? = nil) {
        planRecovery = PlanRecovery()
        viewRecovery = (-1,0)
        freshPlanRequired = false
        let token = UUID()
        run = token
        if let speechTurn, let id = trip?.id { admitSpeech(speechTurn, for: id) }
        transition(.preparing, "准备任务")
        worker = Task { [weak self] in
            guard let self else { return }
            do {
                try await surface.prepare()
                try check(token)
                if let returning, !returning.contextual { try await verifyWindowForReturn(returning, token: token) }
                try check(token)
                try await navigate(token)
            } catch {
                guard token == run else { return }
                if returning != nil {
                    cancelWorker()
                    clearReturnState()
                    trip = nil
                    pending = []
                    transition(.failed, error.localizedDescription)
                    return
                }
                if keepUnsentReturn(error) { return }
                // A window can disappear between two frames even if the OS never sent
                // an input event. Preserve the receipt, abandon the rest of the old plan.
                if phase == .waiting, awaitingScreenAfterInput, !Task.isCancelled, fromModel,
                    trip?.steps.isEmpty == false, held == nil
                {
                    parkForReplacement()
                    return
                }
                if inserted > 0 && awaitingPartial {
                    record("输入被中断", symbol: "exclamationmark.triangle", detail: "已发出 \(inserted) 个字符，未重试。",delivery:.partialInput)
                }
                finish(.failed, reason: error is CancellationError ? "操作已取消。" : error.localizedDescription)
            }
        }
    }
}

extension Navigator {
    // Freeze the owner and ordinal before suspension. A late completion can only
    // close its own interval, even after a pause, replan or task replacement.
    @MainActor private struct StepTiming {
        let task: UUID
        let step: Int
        let kind: LatencyKind?
        var interval: (stage: LatencyStage, start: ContinuousClock.Instant)?

        mutating func begin(_ stage: LatencyStage) { interval = (stage, .now) }

        mutating func end(_ outcome: LatencyOutcome = .ok) {
            guard let interval else { return }
            self.interval = nil
            LatencyTrace.record(interval.stage, LatencyTrace.ms(since: interval.start),
                                outcome: outcome, task: task, step: step, kind: kind)
        }

        mutating func blockedReplay() {
            end(.blocked)
            recordReplayBlock()
        }

        func recordReplayBlock() {
            LatencyTrace.record(.replayBlocked, outcome: .blocked, task: task, step: step, kind: kind)
        }
    }

    private func stepTiming(_ token: UUID, kind: LatencyKind? = nil) -> StepTiming? {
        guard run == token, let trip else { return nil }
        return StepTiming(task: trip.id, step: trip.steps.count + 1, kind: kind)
    }

    private func interruptedTiming(_ token: UUID) -> LatencyOutcome {
        if run != token || Task.isCancelled { return .cancelled }
        return addition?.worker == token ? .superseded : .failed
    }

    private func identifyWindow(_ focus: Focus, on screen: UInt32) {
        if deliveryFocus?.sameWindow(as: focus) != true {
            windowBookmark = nil
            if policy.mode != .coach, !focus.secure, !Boundary.restricted(focus.bundle),
                focus.process > 0, focus.window != 0, let owner = surface as? any WindowReturning
            {
                windowBookmark = owner.bookmark(for: focus)
            }
        }
        deliveryFocus = focus
        deliveryScreen = screen
    }
    private func observe(_ need: CaptureNeed, _ token: UUID, confirmingWith source: (any SettlingSurface)? = nil,
                         planning:Bool = false) async throws -> Snapshot {
        try check(token)
        // The waiting and guiding loops poll repeatedly. Their frames are
        // intentionally excluded from individual capture measurements.
        var timing = need != .metadata && phase != .waiting && phase != .guiding
            ? stepTiming(token, kind: .observe) : nil
        timing?.begin(.observation)
        defer { timing?.end(interruptedTiming(token)) }
        var snapshot: Snapshot
        if let source, need == .image {
            snapshot = try await source.observeFreshImage(displayID: display)
        } else if planning, need == .image, policy.continuousLive, policy.runsDirectly,
                  !rehearsal, let display, let plannerFeed = surface as? any PlanningSurface {
            snapshot = try await plannerFeed.observePlanningImage(displayID:display)
        } else {
            snapshot = try await surface.observe(need, displayID: display)
        }
        try check(token)
        if need == .words, let typing {
            snapshot = try await typing.recheckOmission(snapshot, on: surface)
            try check(token)
        } else if need == .words, let target = draftCompletion {
            snapshot = try await DraftReading.check(
                snapshot, on: surface, source: target.source,
                screen: target.screen, expected: target.value, fullEntry: true)
            try check(token)
        } else if need == .words, let task = returning ?? verifyAfterReturn, let text = task.entered,
            task.previousFields.completeValue(in: task.window) == text
        {
            snapshot = try await DraftReading.check(
                snapshot, on: surface, source: task.window, screen: task.screen,
                expected: text, fullEntry: true)
            try check(token)
        }
        guard display == nil || snapshot.monitor.id == display else { throw SailError("选定的显示器已不可用，请重新选择。") }
        currentApp = snapshot.focus.application
        monitor = snapshot.monitor
        if deliveryFocus == nil, snapshot.focus.window != 0 || (policy.continuousLive && snapshot.focus.isDesktop) {
            identifyWindow(snapshot.focus, on: snapshot.monitor.id)
        }
        timing?.end()
        return snapshot
    }
    private func observeHistory(_ frame:Snapshot?, preview:Data?) {
        guard let frame, running, policy.keepPictures, policy.continuousLive, fromModel,
              !frame.focus.secure, !Boundary.restricted(frame.focus.bundle),
              frame.monitor.id == display, let current = trip, frame.taken >= current.started else {
            pageSampler = StablePages()
            pageWork?.cancel()
            pageWork = nil
            return
        }
        guard pageSampler.ready(frame, cadence: policy.cadence), let image = frame.image,
              PageHistory.distinct(frame, from: lastScreen) else { return }
        let limit = PageHistory.allowance(pages, live: true, explicit: false)
        if let preview, !preview.isEmpty, preview.count <= limit {
            storePage(frame, thumbnail: preview, step: nil)
            return
        }
        let version = pictureVersion, token = run
        pageWork?.cancel()
        pageWork = Task { [weak self] in
            let thumb = await Task.detached(priority:.utility) { PageHistory.thumbnail(image, limit: limit) }.value
            guard let self, let thumb, !Task.isCancelled, token == run, running, current.id == trip?.id,
                  version == pictureVersion, policy.keepPictures, fromModel else { return }
            storePage(frame, thumbnail: thumb, step: nil)
        }
    }
    private func remember(_ scene: Snapshot, _ token: UUID) async throws {
        guard policy.keepPictures, !scene.focus.secure, !Boundary.restricted(scene.focus.bundle),
              scene.sample != nil || !scene.words.isEmpty, PageHistory.distinct(scene, from: lastScreen) else { return }
        let version = pictureVersion
        let limit = PageHistory.allowance(pages, live: policy.continuousLive, explicit: true)
        let step = trip?.steps.count
        let thumb = await Task.detached(priority: .utility) {
            scene.image.flatMap { PageHistory.thumbnail($0, limit: limit) }
        }.value
        try check(token)
        guard version == pictureVersion else { return }
        storePage(scene, thumbnail: thumb, step: step)
    }

    private func storePage(_ scene: Snapshot, thumbnail: Data?, step: Int?) {
        guard policy.keepPictures, !scene.focus.secure, !Boundary.restricted(scene.focus.bundle),
              PageHistory.distinct(scene, from: lastScreen) else { return }
        let saved = RememberedPage(id: pageNumber + 1, snapshot: scene, thumbnail: thumbnail,
                                   task: trip?.id, live: policy.continuousLive, step: step)
        trimPages(pages + [saved])
        guard pages.last?.id == saved.id else { return }
        lastScreen = scene.motionReference(keepingWords: true)
        lastScreen?.browserTitleID = scene.browserTitleID
        pageNumber = saved.id
        if fromModel { shareablePages.insert(pageNumber) }
    }

    private func trimPages(_ candidates: [RememberedPage]) {
        let now = Date()
        var inUse = Set((recalledSet + comparison).map(\.id) + [recalled?.id, page?.id].compactMap { $0 })
        if let offeredPages, offeredPages.ticket == planTicket { inUse.formUnion(offeredPages.ids) }
        pages = PageHistory.retain(candidates, live: policy.continuousLive, task: trip?.id,
                                   protecting: inUse, now: now, cadence: policy.cadence)
        let retained = Set(pages.map(\.id))
        shareablePages.formIntersection(retained)
        if let page, !retained.contains(page.id) { self.page = nil }
        if !comparison.allSatisfy({ retained.contains($0.id) }) { comparison = [] }
        if let recalled, !retained.contains(recalled.id) { self.recalled = nil }
        if !recalledSet.allSatisfy({ retained.contains($0.id) }) { recalledSet = [] }
        if !retained.contains(pageNumber) { lastScreen = nil }
        pageExpiry?.cancel()
        pageExpiry = nil
        guard let expiry = PageHistory.nextExpiry(pages, cadence: policy.cadence, now: now) else { return }
        let version = pictureVersion
        pageExpiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(0.05, expiry.timeIntervalSinceNow))) } catch { return }
            guard let self, !Task.isCancelled, version == pictureVersion else { return }
            trimPages(pages)
        }
    }

    private func canRecall(_ page:RememberedPage,on scene:Snapshot) -> Bool {
        guard shareablePages.contains(page.id) else { return false }
        guard policy.continuousLive || page.live else { return true }
        guard let trip else { return false }
        return page.task == trip.id && page.isCurrent(on: scene.monitor.id, since: trip.started)
    }

    private var canRepairPlan:Bool {
        policy.continuousLive && policy.runsDirectly && policy.visualOpening == nil &&
        (planner as? ModelPlanner)?.isPrivateSession == true && fromModel &&
        trip?.inspectionOnly != true && trip?.checkingPosition != true &&
        pending.isEmpty && stepStream == nil && held == nil && !surface.inputIsHeld &&
        incompleteRow == nil && typing == nil && draftCompletion == nil && addition == nil
    }

    /// This only releases a parallel OCR job. The model has already seen
    /// the image. Dispatch still has to verify the field, value and page.
    private func canSkipPageReading(_ proposal:Proposal, in scene:Snapshot, trip:Trip, token:UUID) -> Bool {
        guard policy.modelDirected, policy.runsDirectly, !readOnlyReturn, !localReturn,
              typing == nil, verifyAfterReturn == nil, draftCompletion == nil, spokenForm == nil,
              !trip.checkingPosition, !trip.inspectionOnly, trip.viewRule == nil,
              addition == nil, unresolvedSpeech == nil, let request = policy.evidence,
              let posted = privateDispatch, posted.task == trip.id, posted.worker == token,
              posted.step == trip.steps.count, posted.turn == request.turn,
              session.actions.acknowledgedOrObserved(posted.id),
              let speech = session.conversation.inputSource(request,task:trip.id),
              proposal.literalEntry(in:speech), !Boundary.sensitive(speech),
              scene.focus.launched != nil, scene.editorWrite == nil,
              scene.browserTitleID != nil, BrowserNavigation.supports(scene.focus.bundle) else { return false }
        return EmptyEditor(scene:scene,surface:surface) != nil
    }

    private func plan(_ token: UUID, noteOnlyAt: inout (goal: String, steps: Int)?, retrying: Bool) async throws {
        trip?.execution?.close()
        guard let planner, let trip else { throw SailError("请在设置中接入模型，或改用本机指令。") }
        if !policy.continuousLive, policy.runsDirectly, policy.visualOpening == nil, !rehearsal,
           !hintsOnly, !readOnlyReturn, trip.steps.isEmpty, !trip.inspectionOnly, trip.requests == 0,
           returning == nil, verifyAfterReturn == nil, let command = WorkspaceCommand(trip.goal),
           (surface as? any WorkspaceManaging)?.supportsWorkspace(command) == true {
            pending = [.doAction(.manageWorkspace)]
            fromModel = false
            next = .complete
            return
        }
        // A first-turn language decision can complete browser and application
        // requests without any screen capture or simulated keyboard input.
        if policy.continuousLive, let departedBrowser, uptime() - departedBrowser.at < 15,
           policy.displayID == departedBrowser.display, trip.steps.isEmpty,
           ScreenReference.position(in:trip.goal) != nil || RequestContinuity.refersToSelection(trip.goal),
           let window = surface as? BrowserChecking,
           !BrowserSearch.Browser.allCases.contains(where:{ window.browserIsFrontmost($0) }) {
            throw SailError("刚才的浏览器窗口已关闭，原结果不在前台。请先恢复结果页或指定要重新搜索的内容。")
        }
        let routed = policy.modelDirected
        let relativeTarget = !routed && !trip.inspectionOnly && ScreenReference.needsScreen(trip.goal)
        let asksAboutScreen = !routed && DeviceDialogue().interpret(trip.goal) == .look
        let browserClause = !policy.continuousLive && !policy.preferPlanner && (planner as? ModelPlanner)?.isPrivateSession == true
            ? BrowserClause(trip.goal) : nil
        let browserTool = browserClause?.browser != nil && trip.recheckIntent
        let guidedByScreen = policy.visualIntent && !browserTool && (planner as? ModelPlanner)?.isPrivateSession == true
        var concurrentIntent: ModelPlanner?
        let needsIntent = trip.missingApplication == nil && (trip.requests == 0 || trip.recheckIntent) &&
            PlanCoordinator.current?.visualOpening != true
        // Revised speech can complete an application name after the initial
        // turn. A safe local launch is independent of foreground-window state.
        if policy.allowsLiveShortcut, trip.steps.isEmpty, trip.missingApplication == nil,
           !trip.inspectionOnly, !rehearsal, !hintsOnly, returning == nil, verifyAfterReturn == nil,
           interruptedAction == nil, !awaitingPartial, !awaitingScreenAfterInput,
           let local = planner as? ModelPlanner, local.isPrivateSession,
           let (app, more) = LiveOpening.leadingApp(trip.goal,names:policy.liveApplicationNames) {
            try policy.boundary.validate(.launch(app.name))
            local.abandonDrafts()
            self.trip?.liveOpening = app
            pending = [.doAction(.launch(app.name))]
            fromModel = more
            next = more ? .observe : .complete
            return
        }
        guard trip.requests < policy.requests else { throw SailError("已达到本次任务的模型请求上限。") }
        let afterLaunch = routed ? policy.toolAfterActivation(trip) && !session.actions.pending(trip.id) :
            trip.steps.count == 1 && trip.liveOpening?.followsWithSearch(trip.goal) == true
        self.trip?.recheckIntent = false
        // The route belongs to this admission. A quick worker proposes an
        // instruction only. Both lanes have the same single input consumer.
        let liveTool = !policy.needsAssignment && policy.continuousLive && policy.runsDirectly && policy.planningRoute.text &&
            !awaitingPartial && !awaitingScreenAfterInput && interruptedAction == nil &&
            !Boundary.sensitive(trip.goal) && (routed || !LocalIntent.isAsideOrRefusal(trip.goal))
        if !policy.continuousLive || liveTool, !trip.inspectionOnly, policy.visualOpening == nil,
           !relativeTarget, !asksAboutScreen, !guidedByScreen, policy.localIntents, needsIntent,
           trip.steps.isEmpty || afterLaunch, !rehearsal, !hintsOnly,
            returning == nil, verifyAfterReturn == nil, let local = planner as? ModelPlanner, local.settings.controlledTransport {
            // An early launch was already delivered. Never ask a visual plan
            // to re-open that browser when the remaining clause is a literal
            // search and the OS confirms it is still the active application.
            if afterLaunch, let browser = browserClause?.browser,
               let name = trip.liveOpening?.name, BrowserSearch.Browser.exactName(name) == browser,
               (surface as? BrowserChecking)?.browserIsFrontmost(browser) == true,
               let search = browserClause?.request(using:nil,provider:policy.searchProvider),
               let instruction = LocalIntent.search(search).instruction {
                try policy.boundary.validate(.webSearch(search))
                inheritedBrowser = (trip.id,browser)
                pending = [instruction]
                fromModel = false
                next = .complete
                return
            }
            // An ambiguous first action used to pay for a full text round trip
            // before even requesting the first frame. An explicit app or web
            // destination retains the text-only path.
            if !liveTool || policy.planningRoute == .parallel,
               policy.runsDirectly, policy.cadence.pipeline, local.canOverlapIntent,
               trip.steps.isEmpty, trip.requests + 2 <= policy.requests,
               local.privateAnchor(on:display)?.image != nil, browserClause?.browser == nil,
               routed || BrowserClause.opening(trip.goal) == nil, !Boundary.sensitive(trip.goal),
               routed || !LocalIntent.isAsideOrRefusal(trip.goal), !policy.preferPlanner {
                concurrentIntent = local
            } else {
                transition(.planning, local.isPrivateSession ? "正在判断任务" : "本机千问正在理解任务，不读取屏幕")
                let intent: LocalIntent
                let opening = policy.evidence
                do {
                    let activation = routed && afterLaunch ?
                        LocalIntent.Activation(prefix:trip.speechCoverage.acted,request:trip.goal) : nil
                    if liveTool, routed, local.isPrivateSession, !afterLaunch, let opening,
                       let name = opening.selectedApplication, opening.purpose == .plan,
                       opening.currentOpening, opening.route == .tools, opening.task == nil,
                       let source = session.conversation.inputSource(opening,task:trip.id),
                       source.trimmed.utf8.elementsEqual(trip.goal.trimmed.utf8),
                       !LiveRevision.literal(source), policy.recognizesApplication(name,in:source) {
                        intent = .launch(name)
                    } else if liveTool, routed, local.isPrivateSession, let opening,
                       let selection = opening.selection {
                        // The text review already did the tool lookup. Resolve
                        // the pointer once against this bound microphone turn.
                        guard opening.task == trip.id, opening.step == trip.steps.count,
                              opening.route == .tools, opening.purpose == .extend,
                              !afterLaunch || activation != nil,
                              let source = session.conversation.inputSource(opening,task:trip.id),
                              source.trimmed.utf8.elementsEqual(trip.goal.trimmed.utf8)
                        else { throw CancellationError() }
                        intent = selection.resolve(in:source,preferred:policy.searchProvider,activation:activation)
                    } else {
                        self.trip?.requests += 1
                        intent = try await local.interpret(trip.goal,preferred:policy.searchProvider,current:trip,
                                                           activation:activation)
                    }
                    if liveTool, routed, intent == .screen, let opening {
                        PlanCoordinator.current?.requestedScreen(opening)
                    }
                } catch {
                    try check(token)
                    guard liveTool, PlanRecovery.canRetry(error), trip.requests + 1 < policy.requests else { throw error }
                    // A proposal has no side effects. A failed tool lookup
                    // can hand off once to the normal grounded planner.
                    intent = .screen
                }
                try check(token)
                if addition?.worker == token { throw CancellationError() }
                if let action = intent.instruction, (!afterLaunch && !browserTool) || intent.isSearch {
                    pending = [policy.openingTool(action,spoken:trip.goal)]
                    fromModel = false
                    next = .complete
                    return
                }
                if intent == .clarify, routed || !local.isPrivateSession {
                    let question = "请补充目标或要执行的动作。"
                    guard liveTool, routed, let evidence = policy.evidence,
                          let source = session.conversation.inputSource(evidence,task:trip.id),
                          !session.actions.pending(trip.id), !holdingForSpeech, !awaitingSpeechRevision
                    else { throw SailError(question) }
                    // The tool saw an immutable prefix. Its clarification
                    // cannot retire a later microphone revision, nor is it
                    // permission to infer or dispatch the missing argument.
                    let state = policy.liveCommand?(source.trimmed)
                    if unresolvedSpeech == trip.id && unreviewedTurn == evidence.turn ||
                        state == .listening || state == .revising || state == .awaitingTranscript {
                        _ = try await awaitSpeech(token,message:"正在接收后续要求。",
                                                  until:.now + SpeechCadence.associationLimit)
                        try check(token)
                        if addition?.worker == token { throw CancellationError() }
                        guard self.trip?.id == trip.id, policy.evidence == evidence,
                              session.conversation.owns(evidence,task:trip.id)
                        else { throw CancellationError() }
                    }
                    var item = PlanItem(.ask(question))
                    item.clarificationFor = evidence.id
                    pending = [.direct(item)]
                    fromModel = true
                    next = .observe
                    return
                }
                guard trip.requests + 1 < policy.requests else { throw SailError("本次任务还需要一步看屏规划，已达到请求上限。") }
            }
        }
        // Fast paths can avoid a frame, but the shared desktop itself is
        // a valid visual target when the goal doesn't name a destination.
        if !trip.inspectionOnly, policy.allowsLiveShortcut, !rehearsal, !hintsOnly,
           returning == nil, verifyAfterReturn == nil,
           trip.steps.isEmpty, interruptedAction == nil, !awaitingPartial, !awaitingScreenAfterInput,
           let local = planner as? ModelPlanner, local.isPrivateSession,
           trip.missingApplication == nil, let names = (surface as? BrowserChecking)?.desktopLaunchNames {
            // A request can belong to an unfinished spelling. Only delivery,
            // not the request counter, consumes the right to open the first app.
            if let (opening, needsScreen) = LiveOpening.desktop(trip.goal, names: names) {
                try policy.boundary.validate(.launch(opening.name))
                local.abandonDrafts()
                self.trip?.liveOpening = opening
                pending = [.doAction(.launch(opening.name))]
                fromModel = needsScreen
                next = needsScreen ? .observe : .complete
                return
            }
        }
        transition(.reading, "查看当前屏幕")
        let reader = surface as? any ScreenTextReading
        let together =
            trip.viewRule?.needsSortLabel != true && policy.cadence.pipeline && planner.requestsImageFirst && reader != nil && returning == nil
            && verifyAfterReturn == nil && crop == nil && !hintsOnly && policy.mode != .coach
        // Reading a previously captured planning frame and starting OCR on
        // a fresh inspection are separate capabilities. The latter needs
        // no permission to operate the underlying desktop.
        let parallelLabels = together && !retrying && !trip.forcedInspection && !trip.checkingPosition &&
            !readOnlyReturn && typing == nil && draftCompletion == nil &&
            held == nil && !surface.inputIsHeld && !awaitingScreenAfterInput && !awaitingPartial
        let planningRead = parallelLabels && !trip.inspectionOnly
        var scene = try await observe(together ? .image : .words, token, planning:planningRead)
        if together, scene.image == nil { scene = try await observe(.words, token) }
        try verifyAfterReturn?.check(scene, text: true)
        guard !scene.focus.secure, !Boundary.restricted(scene.focus.bundle) else {
            throw SailError("受保护窗口的画面不会交给模型，请切换到其他应用。")
        }
        let resumingElsewhere = returning.map { $0.contextual && !$0.window.sameWindow(as:scene.focus) } ?? false
        if let returning {
            if returning.contextual {
                guard returning.screen == scene.monitor.id, scene.image != nil || !scene.words.isEmpty else {
                    throw SailError("未取得当前显示器的画面，原任务已保留。")
                }
                identifyWindow(scene.focus,on:scene.monitor.id)
            } else {
                try returning.check(scene, text: true)
            }
            takeBack(returning)
        }
        if planner.usesNamedControls, !hintsOnly, policy.mode != .coach,
            let candidate = CaptionCheck.requested(trip.goal, in: scene.words), scene.image != nil
        {
            // Use the very same frame. A similar spelling selects a crop, never a tap.
            let additional = try await surface.refine(candidate, in: scene)
            try check(token)
            scene = CaptionCheck.combining(additional, term: candidate, scene: scene)
        }
        var metricFrame: ComparisonFrame?
        var parallelRead: ComparisonRead?
        defer { parallelRead?.job.cancel() }
        let scope = trip.viewRule
        let compare = ExecutionFeatures.compareLocally && scope.map { $0.comparison && MetricComparison.supports(goal:$0.words) } == true &&
            !hintsOnly && !readOnlyReturn && verifyAfterReturn == nil && !trip.checkingPosition && !awaitingPartial
        if compare, let scope {
            let begin = ContinuousClock.now
            transition(.reading,"正在比较可见结果")
            if let cached = viewCache, cached.intent == scope, await cached.unchanged(scene,task:trip.id) {
                try check(token)
                scene = scene.withLabels(cached.scene.words)
                LatencyTrace.record(.evidenceKept,task:trip.id,kind:.observe)
            } else if scene.words.isEmpty, let reader, scene.image != nil {
                if ExecutionFeatures.overlapReading, parallelLabels, policy.continuousLive,
                   scope.singleScreen || scope.scope == .list, MetricComparison.benefitsFromVision(scope.words),
                   (planner as? PixelComparisonPlanner)?.canDeferComparisonLabels == true {
                    let read = ComparisonRead(reader:reader,scene:scene)
                    parallelRead = read
                    let result = await read.within(.milliseconds(comparisonLeadMS))
                    try check(token)
                    guard addition == nil else { throw CancellationError() }
                    // On first paint neighbouring captures can show exactly
                    // the same unfinished artwork. Spend a bounded portion
                    // of the ongoing OCR job checking an image-rich list.
                    // Never repeat this lead on a recovery request.
                    let loading = scene.sample?.hasPlaceholders == true
                    let recovering = viewRecovery.attempts > 0 && viewRecovery.step == trip.steps.count
                    let dense = !recovering && scene.sample?.hasDenseImageRows == true
                    let checks = dense ? 2 : (result == nil || loading ? 1 : 0)
                    for pass in 0..<checks {
                        if pass > 0 {
                            let remaining = 320 - LatencyTrace.ms(since:begin)
                            if remaining > 0, read.result == nil {
                                _ = await read.within(.milliseconds(remaining))
                                try check(token)
                                guard addition == nil else { throw CancellationError() }
                            }
                            if let labels = read.result,
                               let metric = MetricComparison.evaluate(goal:scope.words,words:labels),
                               metric.unresolved == nil, !metric.winners.isEmpty { break }
                        }
                        let latest = try await observe(.image,token,confirmingWith:surface as? any SettlingSurface)
                        guard addition == nil else { throw CancellationError() }
                        guard latest.canKeepCue(from:scene), latest.browserTitleID == scene.browserTitleID,
                              latest.image != nil else { throw UpdatedWindow(change:.content) }
                        if await ComparisonFrame.changedBand(latest,scene) != nil {
                            try check(token)
                            guard addition == nil else { throw CancellationError() }
                            read.job.cancel()
                            scene = latest
                            parallelRead = ComparisonRead(reader:reader,scene:latest)
                            LatencyTrace.record(.metricRefresh,task:trip.id,kind:.observe)
                            break
                        }
                    }
                    if let result = read.result, parallelRead === read {
                        scene = scene.withLabels(result)
                        parallelRead = nil
                    } else {
                        LatencyTrace.record(.metricParallel,LatencyTrace.ms(since:begin),task:trip.id,kind:.visual)
                    }
                } else if let labels = try? await reader.readLabels(in:scene) {
                    scene = scene.withLabels(labels)
                }
                try check(token)
            }
            try check(token)
            guard addition == nil else { throw CancellationError() }
            if parallelRead == nil, let metric = MetricComparison.evaluate(goal:scope.words,words:scene.words) {
                let frame = ComparisonFrame(task:trip.id,scene:scene,intent:scope,comparison:metric)
                if let reason = metric.unresolved {
                    LatencyTrace.record(reason,outcome:.unverified,task:trip.id,kind:.observe,count:metric.reviewAreas.count)
                }
                metricFrame = frame
                viewCache = frame
                LatencyTrace.record(.evidenceRead,LatencyTrace.ms(since:begin),
                                    outcome:metric.winners.isEmpty ? .unverified : .ok,task:trip.id,
                                    step:trip.steps.count+1,kind:.observe,count:metric.candidates.count)
                if let answer = frame.localAnswer, policy.runsDirectly, !trip.forcedInspection,
                   !trip.deliveredGraphic, !trip.exploredAlternative, held == nil, !surface.inputIsHeld,
                   !awaitingSpeechRevision, unresolvedSpeech == nil, returning == nil, crop == nil {
                    let action:SailAction = scope.mark
                        ? .paint(metric.winners.map { Pin(area:$0.area) },replace:true,follow:true)
                        : .answer(answer)
                    try policy.boundary.validate(action)
                    releaseStream()
                    fromModel = true
                    basis = scene
                    pending = [.direct(PlanItem(action,reason:answer))]
                    next = .complete
                    sequence = nil
                    offeredMarks = []
                    self.trip?.notePlanning("本机已按同一画面中的指标比较")
                    return
                }
            }
        } else if scope == nil { viewCache = nil }
        let source = scene
        let reading: Task<[WordBox], Error>?
        var labelsReady = false
        if let parallelRead { reading = parallelRead.job }
        else if together, !compare, let reader, source.image != nil {
            reading = Task(priority: .userInitiated) {
                defer { labelsReady = true }
                return try await reader.readLabels(in: source)
            }
        } else {
            reading = nil
            try await remember(scene, token)
        }
        defer { reading?.cancel() }
        transition(.planning, compare ? "正在核对指标和位置" : "正在决定第 \(trip.steps.count+1) 步")
        let recent: [Trip] = history.filter {
            shareableTrips.contains($0.id) && $0.started.timeIntervalSinceNow > -3600
        }.prefix(4).map { $0 }
        shareableTrips.formIntersection(history.map(\.id))
        shareableTrips.insert(trip.id)
        let observedAt = Date()
        func eligible(_ page: RememberedPage) -> Bool {
            shareablePages.contains(page.id) && (!(policy.continuousLive || page.live) ||
                (page.task == trip.id && page.isCurrent(on: scene.monitor.id, since: trip.started, now: observedAt)))
        }
        if let page = recalled, !eligible(page) { recalled = nil }
        if !recalledSet.allSatisfy({ eligible($0) }) { recalledSet = [] }
        if recalled == nil && recalledSet.isEmpty { comparisonsLeft = 0 }
        var context = PlanningContext(
            trip: trip, scene: scene, recent: recent,
            markup: ink.visible.filter { shareableMarks.contains($0.revision) },
            pages: pages.filter(eligible),
            recalled: recalled, crop: crop, feedback: feedback)
        if scope?.scope != .list { listEvidence = ListEvidence() }
        context.metricHint = metricFrame?.comparison.hint
        if let scope, scope.scope == .list {
            listEvidence.begin(scope,task:trip.id,in:scene)
            context.metricHint = listEvidence.previous(for:scope,task:trip.id,in:scene)
        }
        if let frame = metricFrame, let summary = listEvidence.observe(frame) {
            context.metricHint = frame.comparison.hint + "\n" + summary
        }
        context.metricRegions = metricFrame?.regions ?? []
        if (planner as? ModelPlanner)?.isPrivateSession == true {
            context.labelReading = reading
            context.avoidMarks = textRegions[scene.monitor.id] ?? []
            if let recovery = scrollRecovery, recovery.run == token {
                context.missedAt = recovery.point
            } else if repeats > 0, case .click(let target,_) = lastInput, crop?.contains(target) == true {
                context.missedAt = target
            }
        }
        if policy.continuousLive {
            context.taskSlots = Array(spokenContext.slots.filter {
                $0.slot != 0 && !Boundary.sensitive([$0.title, $0.progress, $0.latest].joined(separator:" "))
            }.suffix(8))
        }
        context.resumingElsewhere = resumingElsewhere
        context.automaticOperation = policy.runsDirectly && !hintsOnly && !readOnlyReturn
        context.verifyReceiptOnly = readOnlyReturn
        context.visualOpening = policy.visualOpening
        if relativeTarget && trip.steps.isEmpty && !context.resumingElsewhere {
            context.feedback += positionHint(for:planner,display:policy.displayID)
        }
        context.comparison = recalledSet
        if policy.keepPictures, let model = planner as? ModelPlanner, model.isPrivateSession {
            if let original = verifyAfterReturn, original.row.id == trip.id,
               original.matches(model), original.screen == scene.monitor.id, original.window.sameWindow(as:scene.focus) {
                context.returnView = original.returnView
            }
            context.historyFrames = PageHistory.automatic(context, cloud: model.cloudSession,
                                                          now: observedAt, cadence: policy.cadence)
        }
        if policy.evidence != nil, policy.continuousLive {
            context.feedback += " 语音仍可补充。孤立词、称呼、附和及对象或参数不明时，等补充，勿猜测。"
        }
        if policy.continuousLive {
            if stalled >= 8 {
                context.feedback += " 连续 \(stalled) 轮只观察。核对未完成的要求，有依据就执行，缺少条件就提问，勿重复等待或放大。"
            }
            if trip.screenWait.redirect(on:scene) {
                context.feedback += " 同一目标已等过，先检查是否完成、有无对话框或其他可用入口。不要重复等待或盲目重发。"
            } else if let since = trip.screenWait.since, trip.screenWait.quiet >= policy.cadence.detector.deadline {
                context.feedback += " 等待 \(since.duration(to:.now).components.seconds) 秒仍未见变化，检查页面状态或尝试其他方法。"
            }
        }
        let frequency = policy.cadence.reminderSteps
        if let reminder = self.trip?.progressInterval.reminder(every:frequency) {
            context.feedback += reminder
        }
        // A new instruction can arrive while we are capturing or reading.
        // No proposal has been submitted for this snapshot yet.
        if addition?.worker == token, held == nil { throw CancellationError() }
        let located: Proposal?
        if let assignment = policy.assessment {
            // A newer microphone delta may already be queued when capture
            // returns. Only coalesce a known superseding spelling, never
            // delay a standalone, currently covered first step.
            if unresolvedSpeech == trip.id, unreviewedTurn == assignment.request.turn {
                _ = try await awaitSpeech(token,message:nil,until:.now + session.plans.policy.maximum)
                if addition?.worker == token { throw CancellationError() }
            }
            located = try await understand(assignment,in:context,token:token)
            // An assignment may resolve an exact microphone span and a
            // lightweight tool together. Send it through the same input
            // consumer as a direct tool selection, never the visual loop.
            if let located, let first = located.instructions.first,
               case .direct(let item) = first, located.instructions.count == 1 {
                switch item.action {
                case .launch,.webSearch:
                    pending = [policy.openingTool(first,spoken:trip.goal)]
                    fromModel = false
                    next = .complete
                    return
                default: break
                }
            }
        } else {
            located = await takeOpenLocator(for:context,token:token,retrying:retrying)
        }
        try check(token)
        if policy.evidence != nil, policy.continuousLive {
            context.relatedTask = session.conversation.linkedFact(for:trip.id,display:policy.displayID,now:uptime())
        }
        let verifiedOpening = located != nil && addition?.worker == token && addition?.retainedTarget != nil
        if addition?.worker == token, held == nil, !verifiedOpening { throw CancellationError() }
        if located == nil {
            guard let latest = self.trip, latest.requests < policy.requests else {
                throw SailError("已达到本次任务的模型请求上限。")
            }
            self.trip?.requests += 1
        }
        if let held {
            context.feedback += " 已按住 " + held.label + "。按住鼠标时用 hover_at 移动到拖动终点，按住修饰键时可单击，其他情况或完成后用 release 松开。每轮限一步。"
        }
        let requestedAt = Date()
        let ticket = UUID()
        planTicket = ticket
        let waiting = policy.continuousLive ? Task { @MainActor [weak self] in
            do { try await Task.sleep(for:.seconds(2)) } catch { return }
            guard let self, self.run == token, self.phase == .planning, self.planTicket == ticket,
                  self.preview.isEmpty, self.provisional.isEmpty else { return }
            self.status = "仍在等待规划结果，可以继续补充或叫停。"
            self.onChange?()
        } : nil
        defer { waiting?.cancel() }
        // Pages the planner can name must survive a burst of background frames
        // until its reply is processed. Expiry and memory limits still apply.
        offeredPages = (ticket, Set(PageHistory.index(context).map(\.id)))
        defer { if offeredPages?.ticket == ticket { offeredPages = nil } }
        context.allowHedge = !planRecovery.isRecovering && !trip.exploredAlternative
        context.retryingPlan = retrying
        if policy.continuousLive {
            context.incomingSpeechTurn = admittedSpeech(for:trip.id)
            if let request = policy.evidence, request.turn == context.incomingSpeechTurn {
                context.currentUtterance = session.conversation.inputSource(request,task:trip.id)
            }
        }
        if policy.continuousLive {
            let owner = trip.id
            context.reportTools = { [weak self] summary in
                guard PlanningLease.current?.active != false, let self, run == token,
                      self.trip?.id == owner, planTicket == ticket else { return }
                self.trip?.notePlanning(summary)
            }
            context.mayHedge = { [weak self] goal in
                // Never pay twice for an older prefix while the user is
                // extending it. Keep the last slot for the actual next step.
                guard let self, run == token, planTicket == ticket, phase == .planning,
                      let current = self.trip, current.id == owner, unresolvedSpeech == nil,
                      current.requests + 1 < policy.requests else { return false }
                return pendingGoal(for:owner)?.utf8.elementsEqual(goal.utf8) == true
            }
        }
        context.requestAnother = { [weak self] in
            guard let self, run == token, phase == .planning, planTicket == ticket else { throw CancellationError() }
            try Task.checkCancellation()
            guard let count = self.trip?.requests, count < policy.requests else { throw SailError("后续请求将超过本次任务限额。") }
            self.trip?.requests += 1
        }
        defer {
            if planTicket == ticket {
                planTicket = nil
                if !provisional.isEmpty || !preview.isEmpty {
                    provisional = []
                    preview = ""
                    onChange?()
                }
            }
        }
        // Only a live foreground visual plan can open the execution path.
        // Forecasts, questions, position verification, guided/review modes
        // and resumed writing retain their existing whole-response checks.
        var stream: StepStream?
        if located == nil, let model = planner as? ModelPlanner, model.supportsStepStream,
           policy.runsDirectly, policy.cadence.pipeline, !hintsOnly, held == nil,
           !trip.inspectionOnly, (!relativeTarget || model.isPrivateSession), !trip.checkingPosition, !asksAboutScreen,
           !readOnlyReturn, !localReturn, verifyAfterReturn == nil, typing == nil,
           spokenForm == nil, draftCompletion == nil, source.image != nil, GeneralEntry(context) == nil {
            stream = StepStream(boundary: policy.boundary, remaining: policy.steps - trip.steps.count,
                                isPrivate: model.isPrivateSession, display: scene.monitor.id, positionOnly:relativeTarget && !resumingElsewhere)
            context.stepStream = stream
        } else { stream = nil }
        var adopted = false
        defer { if !adopted { stream?.cancel() } }
        var announced: Spot?
        let showProgress: @MainActor (PlanProgress) -> Void = { [weak self] progress in
            guard let self, run == token, phase == .planning, planTicket == ticket else { return }
            preview = progress.headline
            if policy.cadence.pipeline, policy.mode != .coach, !hintsOnly, held == nil,
                lastClosedAt <= requestedAt, let p = progress.marker, announced != p
            {
                announced = p
                startCue(p, on: source.monitor)
            }
            if lastClosedAt <= requestedAt {
                let rendering = InkPresentation(goal: addition?.goal ?? trip.goal, automatic: policy.runsDirectly)
                let pins = present(progress.pins, using: rendering, on: source.monitor)
                if provisional.map(\.pin) != pins {
                    provisional = pins.map { OverlayItem($0, monitor: source.monitor) }
                }
            }
            onChange?()
        }
        let response: Proposal
        if let stream {
            stream.show = { [weak self] stream, index, point in
                guard let self, run == token, lastClosedAt <= requestedAt else { return }
                if index == 0 {
                    showProgress(PlanProgress("正在定位操作目标", marker: point))
                } else if stepStream === stream, phase == .waiting, pending.count <= 1,
                          stream.enqueued == index, !awaitingPartial, addition == nil {
                    startCue(point, on: source.monitor, following: true)
                    onChange?()
                }
            }
        }
        let request = context
        let offered:VoiceMarks? = {
            guard !shareableMarks.isEmpty, policy.allowsLiveShortcut, policy.cadence.pipeline, !rehearsal,
                  needsIntent, trip.steps.isEmpty, trip.requests + 2 <= policy.requests,
                  !trip.inspectionOnly, !trip.checkingPosition, !hintsOnly, !relativeTarget,
                  held == nil,
                  returning == nil, verifyAfterReturn == nil, !readOnlyReturn,
                  !Boundary.sensitive(trip.goal), !LocalIntent.isAsideOrRefusal(trip.goal),
                  let model = planner as? ModelPlanner, model.canOfferMarkTools,
                  VoiceMarkRequest.mayChangeVisibility(trip.goal) else { return nil }
            return VoiceMarks(ink,on:scene.monitor,eligible:shareableMarks)
        }()
        let menu = offered?.menu()
        if menu?.entries.isEmpty == false {
            concurrentIntent = planner as? ModelPlanner
        }
        // An admitted opening is already being checked against this exact
        // observation. Do not spend another quick slot on the same question.
        // A scoped mark menu supplies information absent from the preview.
        let covered = menu?.entries.isEmpty != false && concurrentIntent?.hasSelectedOpening(for: request) == true
        let overlap = planRecovery.isRecovering || covered ? nil : concurrentIntent
        let provider = policy.searchProvider
        let live = policy.continuousLive
        if overlap != nil { try check(token); self.trip?.requests += 1 }
        // OCR is already running for the planner on this very snapshot.
        // A named button may win the race only after an independent,
        // read-only accessibility check. Neither producer owns the mouse.
        let controlFrame: ClickAlignment.PressFrame? = {
            guard policy.allowsLiveShortcut, policy.cadence.pipeline,
                  !rehearsal, !hintsOnly, !retrying, !planRecovery.isRecovering,
                  (planner as? ModelPlanner)?.isPrivateSession == true,
                  overlap == nil, let reading, needsIntent,
                  !relativeTarget, !trip.inspectionOnly, !trip.checkingPosition,
                  !source.focus.isDesktop, source.windowBounds != nil, source.alternateReading == nil,
                  !readOnlyReturn, !localReturn, policy.visualOpening == nil,
                  !awaitingPartial, !awaitingScreenAfterInput, interruptedAction == nil, held == nil,
                  typing == nil, draftCompletion == nil, spokenForm == nil, returning == nil,
                  !surface.inputIsHeld, let turn = admittedSpeech(for:trip.id),
                  let check = reader as? any NamedControlChecking
            else { return nil }
            return .init(scene:source, labels:reading, checker:check, turn:turn)
        }()
        let visible: @MainActor (StepStream?) -> @MainActor (PlanProgress) -> Void = { lane in
            let lease = PlanningLease.current
            return { [weak lane] progress in
                guard lease?.active != false, lane?.superseded != true, lane?.prefixCandidate != true else { return }
                showProgress(progress)
            }
        }
        let original: SpeechFlights.Work = { _, lane in
            let visual: @MainActor @Sendable () async throws -> Proposal = {
                if let lane {
                    return try await lane.start { try await planner.propose(request,preview:visible(lane)) }
                }
                return try await planner.propose(request,preview:visible(lane))
            }
            if let controlFrame {
                return try await controlFrame.choose(for:trip,turn:controlFrame.turn,stream:lane,visual:visual)
            }
            guard let model = overlap else { return .visual(try await visual()) }
            if let menu, !menu.entries.isEmpty {
                return try await FirstAction.choose(stream:lane,shortcut:{
                    try await model.shortcut(trip,menu:menu,preferred:provider)
                },visual:visual)
            }
            return try await FirstAction.choose(stream:lane,quick: {
                try await model.interpret(trip.goal, preferred:provider, current:trip)
            },visual:visual)
        }
        let choice: FirstAction.Choice
        var chosenGoal = trip.goal
        var continuingPrefix = verifiedOpening
        if let located {
            choice = .visual(located)
        } else if live, policy.runsDirectly, policy.cadence.pipeline, let model = planner as? ModelPlanner,
           model.isPrivateSession, source.image != nil, !trip.inspectionOnly, !trip.checkingPosition,
           !hintsOnly, held == nil, !readOnlyReturn, !localReturn,
           typing == nil, draftCompletion == nil, spokenForm == nil, verifyAfterReturn == nil,
           policy.visualOpening == nil, let reserve = request.requestAnother {
            if !retrying {
                prepareRevisedValue(model,in:source,for:trip,token:token)
                if let request = policy.evidence, request.amendment, request.step > 0,
                   request.preview != .worker, session.plans.foreground?.preparingValue != true {
                    prepareEditorReading(request,in:source,token:token,model:model)
                }
            }
            var initial = SpeechFlights.Request(goal:trip.goal,think:trip.planFirst,turn:admittedSpeech(for:trip.id),evidence:policy.evidence)
            if trip.steps.isEmpty, let evidence = policy.evidence,
               let words = session.conversation.inputSource(evidence,task:trip.id) {
                initial.bindSource(words)
            }
            let originalEvidence = initial.evidence
            let flights = SpeechFlights(initial,stream:stream,task:trip.id,cadence:session.plans.policy,reserve:{
                // An intervening page change makes a second request against
                // the original capture obsolete before it even leaves the Mac.
                guard model.forecastStillCurrent(source) else {
                    LatencyTrace.record(.revisionRecaptured, outcome:.superseded, task:trip.id,
                                        step:trip.steps.count + 1, kind:.visual)
                    throw CancellationError()
                }
                try reserve()
            }) { update,lane in
                var fresh = request
                // Only the immutable capture and raw OCR survive a scope
                // change. A crop or ranked values belong to the old goal.
                if !fresh.trip.goal.utf8.elementsEqual(update.goal.utf8) {
                    fresh.metricHint = nil
                    fresh.metricRegions = []
                    fresh.crop = nil
                }
                fresh.retryingPlan = false
                fresh.trip.goal = update.goal
                fresh.incomingSpeechTurn = update.turn
                fresh.currentUtterance = update.evidence.flatMap {
                    self.session.conversation.inputSource($0,task:fresh.trip.id)
                }
                fresh.trip.planFirst = update.think
                fresh.feedback += " 用户正在补充要求，依据现有回执只做未完成的部分。"
                // A supplement may require a different tool scope. Never
                // force a multi-part continuation into a locate-only lane.
                if relativeTarget && LiveRevision.hasFollowup(update.goal) {
                    fresh.stepStream = nil
                    return .visual(try await model.predict(fresh,preview:visible(nil)))
                }
                fresh.stepStream = lane
                // Keep the foreground budget callback. It distinguishes active streams from forecasts.
                let updated = fresh
                let visual: @MainActor @Sendable () async throws -> Proposal = {
                    if let evidence = update.evidence, let prior = originalEvidence, evidence.extendsCoverage(of:prior) {
                        self.prepareEditorReading(evidence,in:source,token:token,model:model)
                    }
                    if let lane {
                        return try await lane.start { try await model.predict(updated,preview:visible(lane)) }
                    }
                    return try await model.predict(updated,preview:visible(nil))
                }
                if let controlFrame {
                    return try await controlFrame.choose(for:updated.trip,turn:update.turn,stream:lane,visual:visual)
                }
                return .visual(try await visual())
            }
            flights.prepareReplacementReading = { [weak self, weak model] next in
                guard let self, let model, !retrying, trip.steps.isEmpty, next.task == trip.id,
                      next.waitsForBoundary, next.correctionStart == nil, !next.scansList,
                      addition?.worker == token, addition?.retainedTarget == nil,
                      source.focus.field != nil, model.forecastStillCurrent(source),
                      let scope = session.plans.foreground, scope.turn == next.turn else { return }
                if !scope.available, scope.canValidate, policy.evidence == next {
                    // This scope already spent both attempts (e.g. a tool
                    // handed off to vision). Restart on the new admission.
                    // The old scope cannot issue a third request.
                    addition?.readingTarget = (ReceiptTarget(source),source.browserTitleID)
                } else {
                    prepareReading(next,model,in:source,for:trip,token:token,scope:scope,replacing:true)
                }
            }
            flights.checkTarget = { [weak self] head, old, new in
                guard let self, self.run == token, self.addition?.worker == token,
                      self.policy.evidence == new else { return nil }
                return self.verifiedOpening(head,in:source,after:old,for:new,task:trip)
            }
            speechFlights = flights
            defer { if speechFlights === flights { speechFlights = nil } }
            let winner: SpeechFlights.Winner
            do { winner = try await flights.first(original) }
            catch {
                try check(token)
                if addition?.worker == token { throw CancellationError() }
                throw error
            }
            stream = winner.stream
            try check(token)
            if let update = addition, update.worker == token {
                let last = SpeechFlights.Request(goal: update.goal, think: update.planFirst, turn: admittedSpeech(for: trip.id))
                guard flights.latest.matches(last) else { throw CancellationError() }
                if !model.forecastStillCurrent(source) {
                    // A prefix winner has already been clipped to one
                    // independent action. It still needs fresh local proof.
                    guard winner.prefixOnly || winner.request.matches(last),
                          model.unchangedRevisionTarget(winner.choice,from:source) else {
                        LatencyTrace.record(.revisionViewChanged, outcome:.superseded, task:trip.id,
                                            step:trip.steps.count + 1, kind:.visual)
                        throw CancellationError()
                    }
                    LatencyTrace.record(.revisionTargetKept, task:trip.id, step:trip.steps.count + 1, kind:.visual)
                }
                if winner.prefixOnly {
                    continuingPrefix = true
                    addition?.through = trip.steps.count + 1
                    addition?.openingGoal = winner.request.goal
                    addition?.retainedTarget = flights.verifiedTarget
                } else {
                    guard winner.request.matches(last), applyAddition(token) else { throw CancellationError() }
                    context.trip.goal = update.goal
                    context.trip.planFirst = update.planFirst
                }
            }
            chosenGoal = winner.request.goal
            choice = winner.choice
        } else {
            choice = try await original(.init(goal:trip.goal,think:trip.planFirst),stream)
        }
        try check(token)
        if addition?.worker == token && !continuingPrefix { throw CancellationError() }
        var controlPrefix: String?
        switch choice {
            case .overlay(let action, let only):
                releaseStream()
                guard let offered, self.trip?.id == trip.id, addition == nil,
                      self.trip?.steps.count == trip.steps.count, trip.steps.count < policy.steps else {
                    throw CancellationError()
                }
                do {
                    feedback = try changeMarks(action,matching:offered)
                    record(feedback,symbol:"pencil.tip",detail:"仅操作本次会话标注",delivery:.annotation)
                } catch {
                    // The visual decision is now stale too. Ask again without
                    // applying an old index to a newer mark or another window.
                    feedback = "标注已经变化，请核对当前画面后继续。"
                    fromModel = true
                    next = .observe
                    return
                }
                fromModel = true
                next = only ? .complete : .observe
                return
            case .tool(.direct(let button)) where button.requiresNativePress:
                stream?.cancel()
                stream = nil
                var owner = trip
                owner.goal = chosenGoal
                guard let press = ClickAlignment.openingPress(owner),
                      press.button.normalized == button.target?.normalized else { throw CancellationError() }
                controlPrefix = press.spokenThrough
                // Follow the regular proposal, preflight and single-delivery
                // path. The control is verified again immediately before AXPress.
                response = Proposal([.direct(button)],after:.observe)
            case .tool(let item):
                releaseStream()
                pointer = nil
                nextCue = nil
                pending = [policy.openingTool(item,spoken:chosenGoal)]
                fromModel = false
                next = .complete
                return
            case .visual(let proposal): response = proposal
        }
        let early = stream?.usedPrefix == true
        if announced != nil {
            if case .direct(let first) = response.instructions.first, first.action.point == announced {
                // Preserve elapsed preview time only for the exact same validated coordinate.
            } else {
                nextCue = nil
                pointer = nil
            }
        }
        if let reading {
            let words: [WordBox]
            if let parallelRead, parallelRead.result == nil, scope?.singleScreen == true,
               scope?.mark == true, policy.runsDirectly, response.onlyMarks {
                // Never make a finished visual decision wait on a stalled
                // recognizer. Without proof, verifyRank requires an exact
                // fresh frame or discards the result before mounting it.
                parallelRead.job.cancel()
                viewCache = nil
                words = source.words
                LatencyTrace.record(.metricVisualReady,task:trip.id,kind:.annotation)
            } else if let parallelRead {
                words = try await parallelRead.job.value
                try check(token)
                guard addition == nil else { throw CancellationError() }
                if let scope, let metric = MetricComparison.evaluate(goal:scope.words,words:words) {
                    let frame = ComparisonFrame(task:trip.id,scene:source.withLabels(words),intent:scope,comparison:metric)
                    viewCache = frame
                    if scope.scope == .list { _ = listEvidence.observe(frame) }
                    comparisonLeadMS = metric.unresolved == nil ? min(240,comparisonLeadMS + 45) : max(35,comparisonLeadMS - 30)
                    if let reason = metric.unresolved {
                        LatencyTrace.record(reason,outcome:.unverified,task:trip.id,kind:.observe,count:metric.reviewAreas.count)
                    }
                    LatencyTrace.record(.evidenceRead,parallelRead.elapsedMS, outcome:metric.winners.isEmpty ? .unverified : .ok,
                                        task:trip.id, step:trip.steps.count+1,kind:.observe,count:metric.candidates.count)
                }
            } else if !labelsReady, policy.continuousLive, policy.runsDirectly, response.independentOfTextReading,
               context.visualOpening == nil, !readOnlyReturn, typing == nil, verifyAfterReturn == nil,
               draftCompletion == nil, spokenForm == nil, !localReturn {
                reading.cancel()
                words = source.words
            } else if !labelsReady, context.visualOpening == nil,
                      canSkipPageReading(response,in:source,trip:trip,token:token) {
                reading.cancel()
                words = source.words
            } else if !labelsReady, policy.continuousLive || relativeTarget, policy.runsDirectly, response.isPlainCoordinateClick,
               context.visualOpening == nil, typing == nil, spokenForm == nil, verifyAfterReturn == nil,
               draftCompletion == nil, !localReturn, !readOnlyReturn,
               case .direct(let item) = response.instructions.first, let spot = item.action.point,
               let targetReader = reader as? any TargetTextReading {
                reading.cancel()
                words = try await targetReader.readTarget(near:spot,in:source)
            } else {
                words = try await reading.value
            }
            try check(token)
            scene = source.withLabels(words)
            try await remember(scene, token)
        }
        if early { _ = try stream?.finalResult() }
        try context.visualOpening?.verify(response,scene:scene)
        if trip.inspectionOnly {
            guard !response.sequence, response.instructions.count == 1,
                  case .direct(let item) = response.instructions.first else {
                throw ProposalError("这一轮仅允许观察或标注。")
            }
            switch item.action {
            case .answer, .paint, .zoom, .awaitChange: break
            default:
                LatencyTrace.record(.scopePrevented,outcome:.blocked,task:trip.id,kind:item.action.latencyKind)
                throw ProposalError(trip.viewRule == nil ? "补充内容尚未确认，未发送键鼠操作。" :
                    "这次要求保留原结果。规划尝试改变页面，未执行该操作。")
            }
        }
        if trip.checkingPosition {
            guard !response.sequence, response.after == .complete, response.instructions.count == 1,
                  case .direct(let item) = response.instructions.first, case .answer = item.action else {
                throw SailError("已点按一次，还没有核实结果。为避免在新页面点错，已停止重复操作。")
            }
        } else if relativeTarget, (planner as? ModelPlanner)?.isPrivateSession == true, response.sequence {
            throw ProposalError("用户只指定了一个位置。请先定位该项，只给这一个操作，随后观察。")
        }
        if let missing = trip.missingApplication, response.instructions.contains(where: {
            if case .direct(let step) = $0, case .launch(let name) = step.action {
                return name.normalized == missing.normalized
            }
            return false
        }) { throw ApplicationNotFound(missing) }
        if trip.steps.count == 1, let launch = trip.liveOpening,
           response.instructions.contains(where: { instruction in
               guard case .direct(let step) = instruction, case .launch(let name) = step.action else { return false }
               return name.normalized == launch.name.normalized
           }) {
            stepTiming(token, kind: .launch)?.recordReplayBlock()
            throw ProposalError("应用已经打开，不要重复启动，请只处理后续要求。")
        }
        if !readOnlyReturn, planner.checksExplicitEntries, let entry = GeneralEntry(context) {
            try entry.requireVisible(response, in: scene)
        }
        preview = ""
        feedback = ""
        crop = nil
        if lastClosedAt > requestedAt,
            response.instructions.contains(where: {
                if case .direct(let p) = $0 {
                    if p.replyPin != nil { return true }
                    switch p.action {
                    case .paint, .recall, .recallMark, .revise, .answer: return true
                    default: return false
                    }
                }
                return false
            })
        {
            throw SailError("标注已被你关闭，旧的回复已丢弃。")
        }
        let notesOnly = policy.continuousLive && response.after == .observe && !response.sequence &&
            (response.clearsTitle || response.title?.trimmed.isEmpty == false || response.memo?.trimmed.isEmpty == false)
        guard !response.instructions.isEmpty || notesOnly, response.instructions.count <= 12 else { throw SailError("模型未给出可核对的步骤。") }
        for step in response.instructions {
            if case .direct(let item) = step {
                try policy.boundary.validate(item.action)
                if policy.continuousLive { try ink.checkEdit(item.action,offered:context.markup,on:scene.monitor) }
            }
        }
        if let held {
            guard response.instructions.count == 1, case .direct(let item) = response.instructions[0],
                held.permitsFollowing(item.action), response.after == .observe, !response.sequence
            else {
                dropHeldInput()
                throw SailError("已松开按键或鼠标，未执行按住期间的其他操作。")
            }
        }
        if response.sequence {
            try response.checkSequence(prefix: early)
            guard response.instructions.count + trip.steps.count <= policy.steps else {
                throw SailError("这组连续动作超出剩余步数，没有开始执行。")
            }
            guard !hintsOnly && trip.mode != .coach else { throw ProposalError("指引模式只接受一个目标，不接受连续代操作。") }
        }
        // A word update during OCR or decoding supersedes even a reply
        // that arrived before the planner received the cancellation.
        if addition?.worker == token, held == nil, !continuingPrefix || addition?.through != trip.steps.count + 1 { throw CancellationError() }
        // A task name or memory can precede a real step. Repeating it on
        // the same goal is not progress. A look-back has its own bounded
        // window for collecting information from the requested pages.
        if response.instructions.isEmpty, comparisonsLeft == 0 {
            let goal = context.trip.goal
            if let previous = noteOnlyAt, previous.steps == trip.steps.count, previous.goal == goal {
                throw SailError("模型连续只返回了任务名或笔记，没有给出下一步，已停止重试。")
            }
            noteOnlyAt = (goal, trip.steps.count)
        }
        // Commit only after verifying the planner reply. Speculative and
        // superseded branches cannot become the next turn's parent.
        if early {
            stepStream = stream
            adopted = true
        } else {
            (planner as? ModelPlanner)?.acceptReply(response.privateReply,display:scene.monitor.id)
        }
        // Carry the requested pictures through note-taking only. Once the
        // planner leaves the comparison, later actions need a fresh request.
        if comparisonsLeft > 0 {
            comparisonsLeft = notesOnly && response.instructions.isEmpty ? comparisonsLeft - 1 : 0
        }
        if comparisonsLeft == 0 { recalled = nil; recalledSet = [] }
        if policy.continuousLive, response.instructions.allSatisfy({
            if case .direct(let item) = $0 { return !item.action.changesDesktop }
            return false
        }) { stalled += 1 }
        if policy.continuousLive {
            self.trip?.speechCoverage.accepted(controlPrefix ?? context.trip.goal, steps:context.trip.steps.count)
        }
        self.trip?.planFirst = response.preservePlanning && context.trip.planFirst
        if context.returnView != nil { verifyAfterReturn?.returnView = nil }
        self.trip?.execution = response.privateReply.map { ExecutionReport(reply:$0, count:response.instructions.count) }
        // A fresh proposal supersedes every shortcut inferred from the old one.
        remainingLabel = nil
        sequence = response.sequence ? ActionSequence(scene) : nil
        self.trip?.remember(response)
        basis = scene
        offeredMarks = policy.continuousLive ? context.markup : []
        // This foreground response already saw the preceding drawing.
        newMarks.subtract(context.markup.map(\.revision))
        if response.after == .guide && !policy.runsDirectly { hintsOnly = true }
        next = response.after == .guide && policy.runsDirectly ? .complete : response.after
        let firstView = response.untilNextView
        if policy.continuousLive, firstView.count < response.instructions.count {
            releaseStream()
            pending = Array(firstView)
            sequence = nil
            nextCue = nil
            next = .observe
            feedback = "标注之后的输入尚未执行。根据最新画面和剩余目标重新定位。"
        } else { pending = response.instructions }
        // A model saying "complete" in the same turn as an input is not evidence of completion.
        if response.instructions.contains(where: { step in
            switch step {
            case .direct(let p): return p.action.changesDesktop || p.action.isObservationRequest
            case .locate(_, .mark): return false
            default: return true
            }
        }) && next == .complete {
            next = .observe
        }
    }

    /// The driver stays single-consumer. A network callback can publish a
    /// step, but cannot alter pending during validation or send input itself.
    private func collectSteps() {
        guard let stream = stepStream, addition == nil else { return }
        pending.append(contentsOf: stream.drain())
        trip?.execution?.extend(to: stream.enqueued)
    }

    private func reconsiderView(_ reason: String) {
        releaseStream()
        trip?.execution?.close()
        sequence = nil
        nextCue = nil
        retries += 1
        pending = []
        pointer = nil
        crop = nil
        next = .observe
        basis = nil
        feedback = reason
    }

    // This path is only reachable before dispatch. A refusal is not evidence
    // that the previous input failed. In particular, never type it again.
    private func recoverSubmission(_ reason:String, scene:Snapshot, updated:Snapshot, action:SailAction,
                                   allowed:Bool, token:UUID) -> Bool {
        guard allowed, run == token, policy.continuousLive, fromModel, addition == nil,
              case .key(let chord) = action, chord.description == "return",
              let current = trip, current.requests < policy.requests, !current.checkingPosition,
              updated.canKeepCue(from:scene), updated.browserTitleID == scene.browserTitleID,
              updated.focus == scene.focus, let value = previousFields.onlyCompleteEntry(in:updated.focus),
              writtenInput(in:updated) == .text(value), (planner as? ModelPlanner)?.isPrivateSession == true,
              !Boundary.sensitive(current.goal), retries < 2,
              recovery.permit(task:current.id, step:current.steps.lazy.filter { $0.delivery == .desktop }.count, in:updated,
                              action:action, reason:"submit", goal:current.goal)
        else { return false }
        trip?.addressEntryStep = nil
        priorText.insert(value)
        status = "已保留输入，正在核对可用的提交入口。"
        reconsiderView("文字已经发出，提交键没有发出。核对当前输入和目标，不能重输或重按相同键。仅当存在与用户目标明确相符的建议或其他可验证入口时再选择，不得猜测。")
        return true
    }

    private func releaseStream() {
        guard let stream = stepStream else { return }
        trip?.execution?.extend(to: stream.knownCount)
        stepStream = nil
        stream.cancel()
        nextCue = nil
        pointer = nil
    }

    /// Reconcile exactly once at a step boundary. A final reply only adds
    /// the suffix we have not queued. It never resets the scene or receipts.
    private func renewUnsentPlan(_ change:UpdatedWindow, token:UUID, reviewingMark:Bool = false) throws {
        try check(token)
        guard change.recoverable else { throw SailError("目标应用、显示器或受保护窗口已切换，本步已停止。") }
        guard addition == nil else { return }
        if reviewingMark, let current = trip, current.viewRule?.comparison == true,
           current.requests >= policy.requests {
            throw SailError("比较画面已变化，本轮规划次数已用完，未按旧位置标注。")
        }
        guard policy.continuousLive, policy.runsDirectly,
              policy.visualOpening == nil, !localReturn, !readOnlyReturn, verifyAfterReturn == nil,
              held == nil, !surface.inputIsHeld, !awaitingPartial, !awaitingScreenAfterInput,
              interruptedAction == nil, typing == nil, draftCompletion == nil, spokenForm == nil,
              let current = trip, current.requests < policy.requests, !current.checkingPosition,
              !current.inspectionOnly || (reviewingMark && change.change == .content &&
                  current.viewRule?.comparison == true && !current.forcedInspection && !current.deliveredGraphic),
              !Boundary.sensitive(current.goal) else {
            throw SailError("当前窗口或输入状态已改变，未继续旧方案。")
        }
        if viewRecovery.step != current.steps.count { viewRecovery = (current.steps.count,0) }
        guard viewRecovery.attempts < 2 else {
            throw SailError("已重新定位两次，画面仍在变化，未发出本步。")
        }
        viewRecovery.attempts += 1
        if change.planFirst { trip?.planFirst = true }
        freshPlanRequired = true
        pointer = nil
        nextCue = nil
        basis = nil
        sequence = nil
        crop = nil
        next = .observe
        pending.removeAll()
        priorText.formUnion(enteredTexts)
        priorControls.formUnion(sentControls)
        feedback = "画面已更新，本批没有发出操作。按最新画面和原始目标重新定位，只做尚未完成的部分，不沿用旧坐标或重复已发出的操作。"
        trip?.notePlanning("画面更新，重新定位未执行步骤")
        if viewRecovery.attempts > 1 { (planner as? ModelPlanner)?.discardPreviews() }
    }

    private func advanceStream(_ token: UUID) async throws {
        guard let stream = stepStream else { return }
        collectSteps()
        if pending.isEmpty && !stream.finished && addition == nil {
            transition(.waiting, "已执行，正在等后续步骤")
            try check(token)
            if addition == nil {
                var tail = stepTiming(token, kind: .wait)
                tail?.begin(.planning)
                defer { tail?.end(interruptedTiming(token)) }
                try await stream.waitForTail()
                if run != token || stepStream !== stream || addition != nil { tail?.end(.superseded) }
                else if stream.stoppedWaiting { tail?.end(.timeout) }
                else { tail?.end(stream.hasIssue ? .failed : .ok) }
            }
            try check(token)
        }
        guard stepStream === stream else { throw CancellationError() }
        if addition != nil && pending.isEmpty { return }
        if stream.finished, let final = try? stream.finalResult() {
            if let display = stream.display {
                (planner as? ModelPlanner)?.acceptReply(final.privateReply, display: display)
            }
            if !stream.stoppedWaiting {
                pending.append(contentsOf: final.instructions.dropFirst(stream.enqueued))
                trip?.remember(final)
                trip?.execution?.extend(to: final.instructions.count)
                stepStream = nil
                stream.cancel()
                return
            }
        }
        if stream.hasIssue || stream.stoppedWaiting {
            // A partial row is never retried as a planning failure. Feed the
            // latest observation and actual receipts into a *new* turn.
            let change = stream.invalidation
            releaseStream()
            trip?.execution?.close()
            pending.removeAll()
            basis = nil
            sequence = nil
            next = .observe
            if let change {
                try renewUnsentPlan(change,token:token)
                return
            }
            guard !stream.delivered.isEmpty else {
                throw SailError("方案在操作前已失效，没有发送键鼠操作。")
            }
            incompleteRow = (token, stream.delivered)
            priorText.formUnion(enteredTexts)
            priorControls.formUnion(sentControls)
            feedback = "该轮已实际发出 \(stream.delivered.count) 步，后续回复不完整。已丢弃余下操作。请核对新画面，只处理未完成部分，不能重放。"
            trip?.notes.append(feedback)
            return
        }
        collectSteps()
    }

    /// Only a matching Live verdict can activate a shortcut. A preview, a
    /// saved task or an earlier conversation never authorizes a new send.
    private func prepareLiveOperation(_ current: Trip, token: UUID) async throws -> Bool {
        guard policy.allowsLiveShortcut || policy.allowsWholeCommand else { return false }
        let following = BrowserClause.followingActivation(current,provider:policy.searchProvider)
        guard current.lookupPage == nil, let status = policy.liveCommand,
              !current.hasPlanRequests || following != nil, retries == 0,
              current.missingApplication == nil, !current.inspectionOnly, !current.checkingPosition,
              !rehearsal, !hintsOnly, !readOnlyReturn, returning == nil, verifyAfterReturn == nil,
              interruptedAction == nil, !awaitingPartial, !awaitingScreenAfterInput,
              held == nil, !surface.inputIsHeld, stepStream == nil, addition == nil,
              let model = planner as? ModelPlanner, model.isPrivateSession,
              let window = surface as? BrowserChecking else { return false }
        var source = current.goal
        var previous = inheritedBrowser.flatMap { $0.task == current.id ? $0.app : nil }
        if let following {
            guard window.browserIsFrontmost(following.browser),
                  policy.speechTurn == admittedSpeech(for:current.id) else { return false }
            previous = following.browser
            source = following.words
        } else if !current.steps.isEmpty {
            if current.steps.count == 1, let opening = current.liveOpening,
               let browser = BrowserSearch.Browser.exactName(opening.name),
               launchedBrowser?.app == browser, searchOwner === model, launchedBrowser?.screen == policy.displayID {
                let parts = current.goal.components(separatedBy: LiveRevision.additionSeparator)
                if parts.count == 2, BrowserClause.opening(parts[0]) != nil {
                    source = parts[1]
                } else if !opening.followsWithSearch(current.goal) { return false }
                previous = browser
            } else if previous == nil || current.steps.count != (current.liveOpening == nil ? 1 : 2) { return false }
        }
        var state = status(source)
        let joined = current.preparedQuery.flatMap { context -> String? in
            guard current.steps.isEmpty, context.turn == admittedSpeech(for:current.id),
                  context.browser == previous, context.provider == policy.searchProvider,
                  window.browserIsFrontmost(context.browser) else { return nil }
            return context.completion(source)
        }
        if state == .unavailable, joined != nil, unresolvedSpeech == current.id {
            // A newer transcript arrived while the surface was preparing.
            // Wait for its admission instead of sending the first syllable for vision.
            _ = try await awaitSpeech(token,message:nil,until:.now.advanced(by:.milliseconds(850)))
            if addition != nil { return true }
            state = status(source)
        }
        guard state != .unavailable else { return false }
        var operationWords = joined ?? source
        if joined == nil, let repeatQuery = BrowserClause.restatement(source), repeatQuery.original != source,
           repeatQuery.clause.acceptsWebQuery(policy.searchProvider) {
            // Keep the old search available while a repeat is still arriving.
            // A truncated second query can also be a correction. Never send
            // either spelling in that case; reconsider it on the next update.
            if repeatQuery.partial {
                if state != .ready {
                    _ = try await awaitSpeech(token,message:nil,
                                              until:.now.advanced(by:.milliseconds(850)))
                    if addition != nil { return true }
                }
                return false
            }
            operationWords = repeatQuery.original
        }
        guard let command = LiveCommand.opening(operationWords, in:window, previous:previous,
                                                provider:policy.searchProvider, afterOpening:joined != nil || !current.steps.isEmpty),
              case .direct(let item) = command.instruction else { return false }
        if policy.modelDirected {
            switch item.action {
            case .scroll where current.steps.isEmpty: break
            case .webSearch where current.liveOpening != nil && command.requiredBrowser != nil &&
                current.steps.count == 1 && command.completedSearchClause == nil: break
            default: return false
            }
        }
        if !command.canDispatch(state, unresolved: unresolvedSpeech == current.id) {
            // A named application can open while speech is still growing.
            // Reserve the literal payload for the final accepted spelling.
            if current.steps.isEmpty, LiveOpening.leadingApp(current.goal,names:policy.liveApplicationNames) != nil {
                return false
            }
            model.abandonDrafts()
            let expiry = ContinuousClock.now.advanced(by:.seconds(8))
            var message: String? = "正在听后续要求。"
            var checkAudioTail = state == .listening
            repeat {
                guard addition == nil else { return true }
                let early = checkAudioTail
                checkAudioTail = false
                let deadline = early ? min(expiry,.now.advanced(by:.milliseconds(260))) : expiry
                let woke = try await awaitSpeech(token,message:message,until:deadline)
                message = nil
                if addition != nil { return true }
                guard woke || early, status(source) != .unavailable else {
                    throw SailError("这句指令还没有确认完整，未发送操作。")
                }
            } while !command.canDispatch(status(source), unresolved: unresolvedSpeech == current.id)
        }
        try policy.boundary.validate(item.action)
        model.abandonDrafts()
        retainedOperation = nil
        liveOperation = (current.id,current.goal,source,command)
        pending = [command.instruction]
        fromModel = command.completedSearchClause != nil
        next = fromModel ? .observe : .complete
        return true
    }

    // A new sound can arrive on either side of the turn-boundary check.
    // Preserve the same unspent source in both cases, never a pending
    // action. A later turn must independently establish the relationship,
    // recheck the empty field and verify the proposed text.
    private func preserveInterruptedEntry(_ item:PlanItem, in scene:Snapshot, current:Trip,
                                          evidence:SpeechRequest, worker:UUID, printing:Bool) {
        guard case .text(let value) = item.action, fromModel, !item.needsPermission,
              held == nil, typing == nil, draftCompletion == nil, !surface.inputIsHeld,
              policy.modelDirected, policy.continuousLive, policy.runsDirectly,
              policy.evidence == evidence, unresolvedSpeech == nil, addition == nil,
              !readOnlyReturn, !localReturn, !hintsOnly, !rehearsal, !printing,
              !current.inspectionOnly, !current.checkingPosition, session.entryQuestion == nil,
              let sent = privateDispatch, sent.task == current.id, sent.worker == worker,
              sent.step == current.steps.count,
              let spoken = session.conversation.inputSource(evidence,task:current.id),
              policy.liveCommand?(spoken.trimmed) == .awaitingTranscript else { return }
        if case .key(let key) = lastInput {
            guard key.focusesBrowserAddress else { return }
        } else if sent.clickEffect != .editor { return }
        guard let field = EmptyEditor(scene:scene,surface:surface) else { return }
        session.conversation.deferEntry(value,after:sent,editor:field,evidence:evidence,ledger:session.actions)
    }

    private func navigate(_ token: UUID) async throws {
        var finalMessage = ""
        var noteOnlyAt: (goal: String, steps: Int)?
        var retryPending = false
        while run == token {
            try check(token)
            if applyAddition(token) { finalMessage = ""; retryPending = false }
            var retrying = retryPending
            retryPending = false
            if stepStream != nil {
                try await advanceStream(token)
                try check(token)
                if applyAddition(token) { finalMessage = "" }
            }
            if freshPlanRequired {
                retrying = true
                freshPlanRequired = false
                noteOnlyAt = nil
                finalMessage = ""
            }
            guard let current = trip else { return }
            if let question = session.tailQuestion {
                session.tailQuestion = nil
                if question.quiet, question.checksTail, question.task == current.id,
                   question.step == current.steps.count, question.turn == unreviewedTurn,
                   unresolvedSpeech == current.id, openTask.latest == question,
                   addition == nil, !session.actions.pending(current.id),
                   let model = planner as? ModelPlanner, ownsOpenSpeech(question,model:model) {
                    // The old proposal belongs to a shorter utterance.
                    // Discard it before asking. Nothing in the stale plan
                    // may run when the user answers or stops the task.
                    releaseStream()
                    pending = []
                    pendingInspection = nil
                    finalMessage = ""
                    resolveSpeech()
                    try await waitForAnswer("没有确认补充的目标。请再说一次要操作的对象或内容。",token:token)
                    fromModel = true
                    next = .observe
                    continue
                }
            }
            if pending.isEmpty {
                if fromModel && next == .guide {
                    guard let scene = basis else { throw SailError("教学缺少参考画面。") }
                    let pins = ink.visible.filter { $0.monitor == scene.monitor }.map(\.pin)
                    guard !pins.isEmpty else { throw SailError("缺少下一步的教学目标。") }
                    let item = PlanItem(.paint(pins, replace: false, follow: true))
                    try await askForUser(item, at: scene, why: "跟随标注操作，完成后会继续", guide: true, token: token)
                    try check(token)
                    if guidedChange {
                        guidedChange = false
                        feedback = "教学画面有变化。仅重读当前进度，不代表用户完成了上一步。"
                        record("更新教学画面",symbol:"eye",detail:feedback)
                    } else {
                        record("你完成了一步", symbol: "hand.tap", detail: "跟随画面指引")
                    }
                    next = .observe
                }
                if !fromModel || next == .complete || (policy.visualOpening != nil && !current.steps.isEmpty) {
                    if let inspection = pendingInspection, inspection.task == current.id, unresolvedSpeech == nil {
                        pendingInspection = nil
                        if current.carriesDrawingReceipt(to:inspection.goal) {
                            self.trip?.adoptGoal(inspection.goal)
                            continue
                        }
                        self.trip?.adoptGoal(inspection.goal)
                        self.trip?.inspectionOnly = true
                        self.trip?.planFirst = false
                        self.trip?.searchFocus = nil
                        policy.visualOpening = nil
                        feedback = "前面的操作已结束。仅根据当前画面回应后续观察要求，不重复操作。"
                        fromModel = true
                        finalMessage = ""
                        next = .observe
                        continue
                    }
                    if (unresolvedSpeech == current.id || awaitingTail(current)) && !(fromModel && reviewedOutput) {
                        // The first step has already been delivered. Retain its receipt
                        // while the same speech turn may add the next clause.
                        let first = unresolvedSpeech != nil ? "已收到补充" : current.searchFocus != nil ? "已聚焦搜索栏" : current.liveOpening.map { "已打开" + $0.name } ?? "已执行第一步"
                        let woke = try await awaitSpeech(token,message:first + "，正在听后续要求。")
                        if pending.isEmpty && !woke { finishSpeaking() }
                        continue
                    }
                    if fromModel, policy.runsDirectly, current.missingGraphic {
                        try retryMissingGraphic(current)
                        finalMessage = ""
                        continue
                    }
                    if policy.runsDirectly && !hintsOnly, let missing = current.unmetDelivery {
                        throw SailError(missing)
                    }
                    if policy.continuousLive, policy.runsDirectly, !current.rehearsal,
                       current.steps.isEmpty || (fromModel && !hintsOnly && !current.inspectionOnly &&
                        policy.visualOpening == nil && !localReturn && !readOnlyReturn &&
                        (current.awaitingEffect && current.replyOutcome != .satisfied ||
                         current.onlyObservedLatestRequest && AutomaticInquiry.expectsAction(current.goal))) {
                        guard fromModel, current.awaitingEffect || AutomaticInquiry.expectsAction(current.goal) else {
                            throw SailError("尚未收到可执行步骤，本次没有操作。")
                        }
                        try retryWithoutReceipt(current)
                        finalMessage = ""
                        continue
                    }
                    finish(
                        .finished,
                        reason: finalMessage.nilIfEmpty
                            ?? (policy.mode == .coach ? "指引已结束。" : "已完成 \(current.steps.count) 个步骤。"))
                    return
                }
                if policy.evidence != nil, unresolvedSpeech == current.id, !current.steps.isEmpty,
                   !reviewedOutput, !retrying, !readOnlyReturn, held == nil,
                   !session.actions.pending(current.id), !awaitingScreenAfterInput {
                    // Consume the pending speech before spending a request on
                    // the already completed prefix. No timer grants authority.
                    guard try await awaitSpeech(token,message:"正在核对下一步要求。") else {
                        throw SailError("已保留完成的步骤，请补充下一步目标。")
                    }
                    continue
                }
                guard current.steps.count < policy.steps else { throw SailError("已达到本次任务步数上限。") }
                if !retrying, try await mergePendingEntry(current,token:token) {
                    finalMessage = ""
                    continue
                }
                if !retrying, try await prepareLiveOperation(current,token:token) { continue }
                var planning = stepTiming(token)
                planning?.begin(.planning)
                do {
                    let scope:PlanCoordinator.Scope?
                    if policy.continuousLive, policy.runsDirectly, policy.evidence != nil,
                       let model = planner as? ModelPlanner, model.isPrivateSession {
                        scope = session.plans.begin(task:current.id,worker:token,step:current.steps.count+1,
                            turn:admittedSpeech(for:current.id),goal:current.goal,retrying:retrying,
                            deep:current.planFirst || current.inspectionOnly,evidence:policy.evidence)
                    } else { scope = nil }
                    try await PlanCoordinator.$current.withValue(scope) {
                        try await plan(token,noteOnlyAt:&noteOnlyAt,retrying:retrying)
                    }
                    try check(token)
                    planning?.end()
                    planRecovery = PlanRecovery()
                } catch is CancellationError where addition?.worker == token && held == nil {
                    planning?.end(.superseded)
                    try check(token)
                    guard applyAddition(token) else { throw CancellationError() }
                    finalMessage = ""
                    continue
                } catch let change as UpdatedWindow {
                    planning?.end(run == token ? .superseded : .cancelled)
                    try check(token)
                    try renewUnsentPlan(change,token:token)
                    if freshPlanRequired && viewRecovery.attempts > 1 {
                        try await Task.sleep(for:.milliseconds(115))
                    }
                    continue
                } catch {
                    let outcome = interruptedTiming(token)
                    let code = (error as? TemporaryTransportFailure)?.code ?? (error as? URLError)?.code
                    let status = (error as? StatusFailure)?.code
                    if case .failed = outcome, code == .timedOut || status == 408 || status == 504 {
                        planning?.end(.timeout)
                    } else if case .failed = outcome, error is CancellationError || code == .cancelled {
                        planning?.end(.cancelled)
                    } else {
                        planning?.end(outcome)
                    }
                    try check(token)
                    // A new goal wins even if the superseded transport reports
                    // a status code instead of CancellationError.
                    if applyAddition(token) { finalMessage = ""; continue }
                    let delay: Duration
                    if canRepairPlan {
                        if policy.evidence != nil, session.plans.foreground?.available == false { throw error }
                        guard let trip, trip.requests < policy.requests,
                              let interval = planRecovery.schedule(error) else { throw error }
                        if policy.continuousLive {
                            self.trip?.notePlanning(error is ProposalError ? "方案无效，重新规划" : "请求失败，正在重试")
                        }
                        delay = interval
                    } else {
                        guard error is ProposalError, policy.visualOpening == nil, retries < 1 else { throw error }
                        retries += 1
                        delay = .zero
                    }
                    pointer = nil
                    nextCue = nil
                    if let invalid = error as? ProposalError {
                        self.trip?.planFirst = false
                        feedback = "上一份方案没有执行。保留已完成的步骤，只修正未执行的动作。\(invalid.localizedDescription)"
                    }
                    if delay > .zero {
                        transition(.planning,"暂时未取得有效方案，正在重试")
                        let tick = Task { try await Task.sleep(for:delay) }
                        repairDelay = tick
                        _ = await tick.result
                        try check(token)
                        repairDelay = nil
                    }
                    retryPending = true
                    continue
                }
            }
            if applyAddition(token) {
                finalMessage = ""
                continue
            }
            // A quick overlay tool can finish its work without queuing
            // an input. Re-enter the normal completion/continuation path.
            if pending.isEmpty, fromModel, next == .complete { continue }
            if pending.isEmpty, fromModel, next == .observe {
                guard stalled <= 12 else { throw SailError("连续记录任务信息后仍无进展，已暂停请求。") }
                continue
            }
            guard let instruction = pending.first, current.steps.count < policy.steps else {
                throw SailError("达到本次任务允许的步数。")
            }
            let need: CaptureNeed = typing == nil && spokenForm == nil ? captureNeed(instruction) : .words
            let scene: Snapshot
            if fromModel, let chain = sequence, chain.count > 0 {
                transition(.verifying, "正在核对连续操作中的下一步")
                // The last post-action image already established the new focus.
                // Reuse it as the proposal only. Dispatch still takes a fresh frame.
                if policy.runsDirectly, policy.cadence.pipeline, need == .image,
                   chain.latest.image != nil, (-0.08...0).contains(chain.latest.taken.timeIntervalSinceNow),
                   case .direct(let candidate) = instruction, candidate.action.point == nil,
                   candidate.action.changesDesktop {
                    scene = chain.latest
                } else if policy.cadence.pipeline, case .direct(let candidate) = instruction,
                    case .click(let point, _) = candidate.action,
                    chain.original.image != nil
                {
                    let current = try await observe(.image, token)
                    let labels = await Task.detached(priority: .userInitiated) {
                        chain.borrowingLabels(near: point, in: current)
                    }.value
                    try check(token)
                    if let labels { scene = labels } else { scene = try await observe(.words, token) }
                } else {
                    scene = try await observe(need == .metadata ? .image : need, token)
                }
            } else if fromModel || localReturn, let initial = basis {
                scene = initial
            } else {
                if need != .metadata && phase != .guiding { transition(.reading, "正在定位目标") }
                scene = try await observe(need, token)
                if !fromModel && need != .metadata { try await remember(scene, token) }
            }
            // A window can appear *after* settle returned, even between
            // two streamed actions. Never resolve the old row in that window.
            if fromModel, let chain = sequence, chain.count > 0,
               !scene.focus.sameWindow(as:chain.original.focus),
               policy.continuousLive, policy.runsDirectly, policy.visualOpening == nil,
               !localReturn, !readOnlyReturn, returning == nil, verifyAfterReturn == nil,
               typing == nil, draftCompletion == nil, spokenForm == nil, held == nil,
               !issuedLastControl, !surface.inputIsHeld, interruptedAction == nil,
               !current.checkingPosition, current.requests < policy.requests, retries < 2,
               scene.monitor == chain.original.monitor, scene.monitors == chain.original.monitors,
               scene.focus.window != 0, !scene.focus.secure, !Boundary.restricted(scene.focus.bundle),
               scene.focus.process == chain.original.focus.process,
               scene.focus.bundle == chain.original.focus.bundle,
               scene.focus.launched == chain.original.focus.launched {
                incompleteRow = (token, stepStream?.delivered ?? lastInput.map { [$0] } ?? [])
                priorText.formUnion(enteredTexts)
                priorControls.formUnion(sentControls)
                reconsiderView("之前的 \(chain.count) 步已发出，随后出现新窗口。旧方案剩余步骤均未执行。根据当前画面和回执继续，不要重复已执行的操作。")
                identifyWindow(scene.focus,on:scene.monitor.id)
                continue
            }
            var item: PlanItem
            var checkPrint = false
            do {
                do { item = try instruction.resolve(scene.words, mouse: scene.mouse) } catch let failure as SailError {
                    guard case .locate(let name, _) = instruction, scene.image != nil else { throw failure }
                    let additional = try await surface.refine(name, in: scene)
                    try check(token)
                    do { item = try instruction.resolve(additional, mouse: scene.mouse) }
                    catch let missing as SailError {
                        guard !fromModel, !localReturn, !readOnlyReturn, !hintsOnly, verifyAfterReturn == nil,
                            typing == nil, draftCompletion == nil, spokenForm == nil, pending.count == 1,
                            current.steps.isEmpty, case .locate(_, .click(.single, let flags)) = instruction, flags.isEmpty,
                            !scene.focus.secure, !Boundary.restricted(scene.focus.bundle),
                            WordLocator.targetName(name) == name, (3...10).contains(name.count),
                            TypingContinuation.allHan(name), additional.starts(with: scene.words),
                            !additional.contains(where: { $0.text.normalized == name.normalized }),
                            let printing = surface as? any CaptionReviewing else { throw missing }
                        let labels = try await printing.printedCaptions(name, in: scene)
                        try check(token)
                        guard !labels.isEmpty else { throw missing }
                        checkPrint = true
                        guard labels.count == 1, let label = labels.first, label.area.valid, label.requiresReview,
                            label.text == name, let proposed = try? instruction.resolve(additional + labels),
                            proposed.needsPermission, proposed.target == name,
                            proposed.action == .click(label.area.center, .single) else {
                            throw SailError("无法唯一确定文字位置，请亲自核对按钮。")
                        }
                        item = proposed
                        item.reason = "识字结果有差别。字形接近「" + name + "」，请核对指针和完整标签。"
                    }
                }
            } catch let error as SailError {
                guard policy.visualOpening == nil, !checkPrint, draftCompletion == nil, typing == nil, planner != nil, retries < 2 else { throw error }
                retries += 1
                feedback = "本步没有操作。\(error.message)"
                releaseStream()
                pending = []
                fromModel = true
                next = .observe
                sequence = nil
                continue
            }
            if let spokenForm {
                try spokenForm.validate(
                    item, remaining: pending.count, in: scene, on: surface, anchor: deliveryFocus,
                    entries: previousFields)
                item.needsPermission = true
                item.reason = "口述分步填写。请核对这一步的目标和文字。"
            }
            if let typing {
                guard item.action == .text(typing.suffix), !fromModel, pending.count == 1 else {
                    throw SailError("待补写的文字与原指令不符，已停止。")
                }
                try typing.verify(scene, on: surface)
                item.needsPermission = true
            }
            if let target = draftCompletion {
                guard !fromModel, pending == [target.plan], typing == nil else { throw SailError("补写后的动作已失效。") }
                try target.verify(item, on: scene, surface: surface)
                item.needsPermission = true
                item.reason = "正文已补写并核对。请单独确认「" + target.name + "」。"
            }
            if typing == nil, !fromModel, !localReturn, !hintsOnly, pending.count == 1,
                case .text(let literal) = item.action,
                scene.focus.textFocus == false, planner?.usesNamedControls == true, current.steps.isEmpty,
                !scene.focus.secure, !Boundary.restricted(scene.focus.bundle),
                try await offerEntry(literal, trip: current, at: scene, token: token)
            {
                continue
            }
            // A visual proposal can identify the receiver. Bind the
            // direction and distance to the complete live request before
            // checking scope, permissions, duplicates or dispatch receipts.
            if fromModel, policy.continuousLive, policy.runsDirectly,
               current.steps.isEmpty, current.viewRule == nil,
               current.goal == trip?.goal, addition == nil, held == nil,
               !current.inspectionOnly, !hintsOnly, case .scroll(let lines,let at) = item.action,
               let amount = SpeechSyntax.ViewportStep(current.goal)?.bounded(lines) ??
                   LiveCommand.parsedScrollLines(current.goal) {
                if amount != lines {
                    item.action = .scroll(amount,at)
                    LatencyTrace.record(.scrollAdjusted,task:current.id,kind:.scroll)
                }
            }
            // A scroll with no position must be bound before asking for confirmation.
            if case .scroll(let lines, nil) = item.action {
                let anchor:Spot?
                if policy.runsDirectly, let receiver = surface as? any ScrollTargeting {
                    anchor = receiver.scrollTarget(in:scene)
                } else { anchor = scene.scrollAnchor }
                guard let anchor else { throw SailError("无法确认窗口的可滚动区域。") }
                item.action = .scroll(lines, anchor)
                LatencyTrace.record(.scrollRetarget,task:current.id,kind:.scroll)
            }
            if localReturn {
                guard let label = remainingLabel, let verified = FinalLabel.exact(label, in: scene),
                    case .click(let p, .single) = item.action, p == verified.area.center
                else { throw SailError("原任务的最后一个目标不再唯一，已停止操作。") }
            }
            if fromModel, policy.continuousLive, policy.runsDirectly, !checkPrint, !hintsOnly,
               !localReturn, !readOnlyReturn, typing == nil, spokenForm == nil, draftCompletion == nil,
               verifyAfterReturn == nil, policy.visualOpening == nil, !current.checkingPosition,
               held == nil, !surface.inputIsHeld, (sequence?.count ?? 0) == 0,
               case .direct = instruction, let aligned = ClickAlignment.aligned(item,goal:current.goal,scene:scene) {
                item = aligned
            }
            if fromModel, let chain = sequence {
                do { item = try chain.revalidated(instruction, item, on: scene,
                                                  automaticEntry: policy.runsDirectly && held == nil && !surface.inputIsHeld) } catch let stale as SailError {
                    guard !item.closesBrowserTab(in: chain.original.focus.bundle) else { throw stale }
                    guard !scene.focus.secure && !Boundary.restricted(scene.focus.bundle) else { throw stale }
                    guard scene.monitor == chain.original.monitor, scene.focus.sameWindow(as: chain.original.focus)
                    else { throw stale }
                    feedback = "已有 \(chain.count) 步生效，取消剩余操作。\(stale.message) 请依据新画面重新判断，禁止重放。"
                    releaseStream()
                    pending.removeAll()
                    next = .observe
                    sequence = nil
                    basis = nil
                    continue
                }
            }
            // New words may have arrived while locating a label or
            // revalidating a row. The old reply no longer owns the next step.
            if applyAddition(token) { finalMessage = ""; continue }
            // A clarified description can arrive before the old plan's
            // terminal answer. Use it for the next look without first
            // retrying (or drawing) the superseded description.
            if fromModel, current.missingGraphic, pendingInspection?.task == current.id,
               unresolvedSpeech == nil, held == nil, next == .complete, pending.count == 1,
               case .answer = item.action {
                releaseStream()
                trip?.execution?.close()
                pending = []
                finalMessage = ""
                continue
            }
            var earlyTarget:RetainedTarget?
            var recheckBoundary = false
            if let evidence = policy.evidence, evidence.requiresBoundaryCheck {
                let readiness = inputReadiness(evidence,task:current.id)
                guard readiness != .unavailable else {
                    throw SailError("这轮语音已失效，未执行预备步骤。")
                }
                if readiness != .ready {
                    let allowance = readiness == .listening ? SpeechRechecks().followUp : LiveOperator.chatterLifetime
                    let deadline = evidence.receivedAt.advanced(by:allowance)
                    guard ContinuousClock.now < deadline else {
                        if readiness == .awaitingTranscript {
                            preserveInterruptedEntry(item,in:scene,current:current,evidence:evidence,
                                                     worker:token,printing:checkPrint)
                        }
                        throw SailError("未确认这轮语音已说完，没有执行预备步骤。")
                    }
                    _ = try await awaitSpeech(token,message:"已准备好方案，正在核对最新语音。",until:deadline,
                                              input:evidence)
                    continue
                }
            }
            if let question = session.entryQuestion {
                guard case .text = item.action, question.worker == token, question.task == current.id,
                      question.step == current.steps.count, question.reply == policy.evidence,
                      question.reply != nil, question.matches(scene), fromModel, !item.needsPermission,
                      question.isCurrent(on:surface,now:uptime()) else {
                    throw SailError("更正只适用于刚才的空输入框，未执行其他操作。")
                }
                // A reply supplies one value. A trailing submit, whether
                // batched or streamed, has no authority from this answer.
                releaseStream()
                pending = Array(pending.prefix(1))
                sequence = nil
                next = .complete
            }
            if let evidence = policy.evidence, item.action.changesDesktop, held == nil,
               typing == nil, draftCompletion == nil, !surface.inputIsHeld {
                guard let spoken = session.conversation.inputSource(evidence,task:current.id) else {
                    throw SailError("本次操作的语音依据已过期，未继续操作。")
                }
                // A timer and the next transcript can be queued on the
                // same actor turn. Re-enter through the normal ownership
                // and target checks after draining that short burst.
                if let end = evidence.inferredEnd, unresolvedSpeech == nil, addition == nil,
                   end + session.plans.policy.merge > .now {
                    _ = try await awaitSpeech(token,message:nil,until:end + session.plans.policy.merge)
                    continue
                }
                // Do not dispatch a proposal behind a newer, unclassified
                // spelling. A wakeup reruns target checks and applies any
                // replacement before a payload reaches the input driver.
                // Match the query contract used by boundaryState. The raw
                // source, byte offsets and payload must stay untouched.
                let active = speakingForTask?(current.id) == true
                let state = policy.liveCommand?(spoken.trimmed)
                if state == .awaitingTranscript {
                    let woke = try await awaitSpeech(token,message:"听到新的声音，正在等转写。",input:evidence)
                    guard woke else {
                        preserveInterruptedEntry(item,in:scene,current:current,evidence:evidence,
                                                 worker:token,printing:checkPrint)
                        throw SailError("新语音尚未确认，已停在输入之前。")
                    }
                    continue
                }
                let talking = active && state != .ready
                recheckBoundary = active && !talking && unresolvedSpeech == nil
                var needsEnd = talking && InputDependency.needsEnd(item.action,spoken:spoken)
                if talking, case .launch(let name) = item.action {
                    // Early activation needs a model-selected destination
                    // grounded in both the source and the application list.
                    needsEnd = !policy.recognizesApplication(name,in:spoken)
                }
                if talking, case .click = item.action {
                    // A very fast planner can return before a second
                    // syllable. A generic click has no verifiable role
                    // and may submit or close something. During speech
                    // allow only an independently identified destination.
                    if unresolvedSpeech == nil, session.conversation.owns(evidence,task:current.id),
                       !item.needsPermission, !item.requiresMenuPress, !item.requiresNativePress,
                       !scene.focus.secure, !Boundary.sensitive(spoken) {
                        earlyTarget = addition?.retainedTarget ?? retentionCandidate(item,in:scene,
                            independent:evidence.anchoredFirst || evidence.preservesFirst)
                    }
                    needsEnd = earlyTarget == nil
                }
                if talking, unresolvedSpeech == nil, case .key = item.action,
                   let proof = existingSearch(item,in:scene,task:current,evidence:evidence) {
                    earlyTarget = proof
                    needsEnd = false
                }
                if unresolvedSpeech == current.id {
                    earlyTarget = protectedHead(item,in:scene,task:current)
                    if earlyTarget != nil { needsEnd = false }
                }
                if (unresolvedSpeech == current.id && earlyTarget == nil) || needsEnd {
                    let woke = try await awaitSpeech(token,message:"正在核对最新语音。",input:evidence)
                    guard woke else { throw SailError("未确认完整要求，已停在输入之前。") }
                    continue
                }
            }
            // A fast, text-only final reply can beat the next transcript.
            // Keep the opening available for a scored update while the
            // source is still speaking. No gesture, mark or confirmed
            // response waits here, and waking never renews the deadline.
            if fromModel, policy.continuousLive, policy.runsDirectly, !reviewedOutput,
               unresolvedSpeech == nil, addition == nil, !rehearsal, !readOnlyReturn, !localReturn,
               !hintsOnly, !current.inspectionOnly, current.steps.isEmpty, !surface.inputIsHeld,
               pending.count == 1, next == .complete, case .answer = item.action, item.replyPin == nil,
               let evidence = policy.evidence, evidence.purpose == .plan, evidence.step == 0,
               speakingForTask?(current.id) == true,
               let source = session.conversation.inputSource(evidence,task:current.id),
               policy.liveCommand?(source.trimmed) == .listening,
               ContinuousClock.now < evidence.receivedAt + SpeechRechecks.first {
                _ = try await awaitSpeech(token,message:"正在听后续要求。",
                                          until:evidence.receivedAt + SpeechRechecks.first,input:evidence)
                continue
            }
            if fromModel, unresolvedSpeech == current.id, held == nil, earlyTarget?.protectsHead != true {
                // The scope of a comparison can arrive after its scroll.
                // Do not publish a stale mark or discard the pages as an
                // incomplete comparison while that speech is unresolved.
                if comparisonMark(item,in:current) {
                    guard try await awaitSpeech(token,message:"正在核对比较范围。") else {
                        throw SailError("比较范围尚未确认，未标注结果。")
                    }
                    continue
                }
                // Never send a stale payload or a dependent gesture while
                // the user is changing it. An independent head may proceed.
                if item.action.changesDesktop, let speech = openTask.latest, speech.task == current.id,
                   !StepContinuity.keepsHead(.direct(item),previous:RequestContinuity.latest(current.goal),
                                             revised:speech.words.trimmed,replacing:!speech.prefix.isEmpty) {
                    let woke = try await awaitSpeech(token,message:"正在核对补充要求。")
                    guard woke else { throw SailError("未确认补充内容，已停止旧操作。") }
                    continue
                }
                switch item.action {
                case .answer where item.replyPin?.style == .ring && policy.runsDirectly:
                    // The accepted answer already contains a non-interactive
                    // shape. Publish it like a draw, retaining the speech
                    // receipt for a later refinement or correction.
                    break
                case .answer where reviewedOutput && next == .complete && pending.count == 1:
                    break
                case .answer, .ask, .handoff, .verifyIntent, .awaitChange:
                    // Do not show a stale answer or enter an indefinite
                    // question before the verdict on speech already heard.
                    self.trip?.notePlanning("等待补充语音判定")
                    let woke = try await awaitSpeech(token,message:"正在听后续要求。")
                    if !woke { finishSpeaking() }
                    if pendingInspection?.task == current.id {
                        releaseStream()
                        trip?.execution?.close()
                        pending = []
                        next = .complete
                    }
                    continue
                default: break
                }
            }
            if fromModel, next == .complete, pending.count == 1, case .answer(let reason) = item.action,
               item.replyOutcome == .blocked {
                trip?.replyOutcome = .blocked
                trip?.execution?.close()
                finish(.failed,reason:reason)
                return
            }
            if fromModel, policy.continuousLive, policy.runsDirectly, next == .complete,
               pending.count == 1, case .answer = item.action, current.missingGraphic,
               item.replyPin == nil || item.replyPin?.style == .label {
                try retryMissingGraphic(current)
                finalMessage = ""
                continue
            }
            if fromModel, policy.continuousLive, policy.runsDirectly, !current.rehearsal,
               pending.count == 1, next == .complete, !current.inspectionOnly,
               !readOnlyReturn, !localReturn, !hintsOnly, policy.visualOpening == nil,
               case .answer = item.action, current.onlyObservedLatestRequest || current.awaitingEffect {
                // Only an older untyped answer needs the compatibility check.
                let legacy = current.effect == .unspecified && item.replyOutcome == nil
                if current.needsAction(insteadOf:item) || (legacy &&
                    (AutomaticInquiry.promisesOnly(item) && AutomaticInquiry.expectsAction(current.goal) ||
                     AutomaticInquiry.suggestionOnly(item,for:current.goal))) {
                    try retryWithoutReceipt(current)
                    finalMessage = ""
                    continue
                }
            }
            if fromModel, policy.runsDirectly, item.replyOutcome == nil, AutomaticInquiry.requested(by: item),
               !clarifiesAssignment(item,task:current.id),
               !AutomaticInquiry.explicitlyRequested(in: current.goal) {
                // A clarification cannot consume input. A boundary that
                // would let a real action proceed is not new information
                // for the planner. Wait for the next revision or end of
                // speech before spending the one recovery attempt.
                if case .ask = item.action, policy.continuousLive, current.steps.isEmpty,
                   !current.exploredAlternative, !policy.needsAssignment,
                   let request = policy.evidence, request.purpose == .plan,
                   let source = session.conversation.inputSource(request,task:current.id),
                   speakingForTask?(current.id) == true, let state = policy.liveCommand?(source.trimmed),
                   state == .listening || state == .ready {
                    let woke = try await awaitSpeech(token,message:"正在听完整的操作目标。")
                    guard woke else { throw SailError("操作目标尚未确认，请补充要求。") }
                    continue
                }
                // A late JSON reply or a passive wait at the end of a batch
                // can still arrive even when no interactive tools were offered.
                try redirectInquiry(current: current)
                finalMessage = ""
                continue
            }
            if policy.runsDirectly, !rehearsal, !hintsOnly, !readOnlyReturn, !localReturn,
               verifyAfterReturn == nil, typing == nil, spokenForm == nil, draftCompletion == nil,
               held == nil, !surface.inputIsHeld, liveOperation == nil,
               let browser = surface as? any BrowserTabRouting {
                // The reversible focus shortcut was sent before we knew
                // the query. A later visual plan may start directly with
                // typing, omitting the address shortcut altogether.
                if fromModel, case .text = item.action, lastInput == nil,
                   current.searchSurface(for:current.goal) == .web, let prior = inheritedBrowser, prior.task == current.id,
                   (1...2).contains(current.steps.count), browser.browserIsFrontmost(prior.app) {
                    var address = PlanItem(.key(try Chord(BrowserNavigation.address.shortcut)))
                    try address.routeBrowserInput(goal:current.goal, in:scene, on:browser, after:nil, preparing:false)
                    if address.verifySearchTab {
                        pending.insert(.direct(address),at:0)
                        continue
                    }
                }
                if let page = current.lookupPage, current.onlyObservedLatestRequest, item.action.changesDesktop,
                   !page.matches(scene) || browser.isEmptyBrowserTab(scene) {
                    throw SailError("刚才打开的网页已变化，请确认要在哪个网站搜索。")
                }
                if fromModel, current.searchSurface(for:current.goal).excludes(item.action) ||
                    current.lookupPage?.excludes(item.action) == true {
                    if trip?.attempts.tried("entry",around:.full,scene:scene) == true {
                        throw SailError("没有找到符合要求的页面搜索入口，未覆盖当前网页。")
                    }
                    reconsiderView("请保留当前页面，按指定范围重新定位页面入口。不可用地址栏替代站内或页内搜索。")
                    continue
                }
                try item.routeBrowserInput(goal:current.goal, in:scene, on:browser, after:lastInput,
                                           preparing:!fromModel && current.searchFocus != nil)
            }
            try policy.boundary.validate(item.action)
            let action = item.action
            if action.changesDesktop {
                try requireScope(item,in:scene)
                if current.attempts.stalls(action,in:scene) {
                    LatencyTrace.record(.methodExhausted,outcome:.unchanged,task:current.id,kind:.scroll)
                    throw SailError("同一列表没有新内容或已回到先前位置，已停止重复滚动。")
                }
            }
            if action.changesDesktop {
                if let row = incompleteRow, row.run == token, row.inputs.contains(action) {
                    stepTiming(token, kind: action.latencyKind)?.recordReplayBlock()
                    throw SailError("上一轮已发出相同操作，后续回复不完整。为避免重复执行，请核对当前结果。")
                }
                if case .text(let value) = action, priorText.contains(value) || liveEntries.repeats(value,at:scene),
                   !(policy.evidence != nil && !localReturn && !readOnlyReturn && verifyAfterReturn == nil &&
                     session.actions.independentEntry(value,task:current.id,in:scene)) {
                    stepTiming(token, kind: action.latencyKind)?.recordReplayBlock()
                    throw SailError("已阻止重复输入之前的文字，请核对原任务的进度后重新下达指令。")
                }
                var submission: ActionLedger.Disposition = .ordinary
                if let receipt = SubmissionReceipt(item,in:scene) {
                    let disposition: ActionLedger.Disposition = policy.continuousLive && policy.runsDirectly &&
                        fromModel && !localReturn && !readOnlyReturn && verifyAfterReturn == nil &&
                        typing == nil && draftCompletion == nil && spokenForm == nil && held == nil
                        ? session.actions.disposition(item,task:current.id,in:scene) : .ordinary
                    switch disposition {
                    case .fresh: submission = disposition
                    case .replay,.verify,.stale:
                        stepTiming(token,kind:action.latencyKind)?.recordReplayBlock()
                        let reason: LatencyOutcome = disposition == .verify ? .uncertain :
                            disposition == .stale ? .pageChanged : .repeated
                        LatencyTrace.record(.submissionCheck,outcome:reason,task:current.id,step:current.steps.count+1)
                        throw SailError(disposition == .stale ? "输入框或页面已变化，未提交。" :
                            "这个版本已发出提交，未重复操作，请核对结果。")
                    case .ordinary, .existing:
                        // Assignment may refer to an earlier write even
                        // when AX could no longer identify the editor. A
                        // visual fallback cannot turn it into a bare key.
                        if disposition == .existing, current.desktopCount == 0,
                           case .unsubmitted? = session.conversation.linkedFact(
                            for:current.id,display:policy.displayID,now:uptime())?.editor {
                            throw SailError("未核实上次写入的控件和内容，未提交。")
                        }
                        // Historical releases and parked tasks have no
                        // field witness. Keep their conservative fence.
                        let distinct = disposition == .existing && session.actions.distinctEditor(task:current.id,in:scene)
                        if !distinct && (priorControls.contains(receipt) || fencedSpeechControls.contains(receipt)) {
                            stepTiming(token,kind:action.latencyKind)?.recordReplayBlock()
                            LatencyTrace.record(.submissionCheck,outcome:.blocked,task:current.id,step:current.steps.count+1)
                            throw SailError("之前已发出相同操作，缺少新输入框的证据，请核对原窗口。")
                        }
                        submission = disposition
                    }
                }
                if readOnlyReturn {
                    stepTiming(token, kind: action.latencyKind)?.recordReplayBlock()
                    throw SailError("这次恢复只核对之前的结果，已阻止重放旧操作或发出新输入。请查看原窗口。")
                }
                if let original = verifyAfterReturn {
                    try original.check(scene, text: false)
                    item.needsPermission = true
                    item.reason = "切回原任务，首次操作需要你重新确认"
                }
                var copiedValue = false
                var checkedInput:CheckedInput?
                if let evidence = policy.evidence, evidence.editorOnly {
                    guard policy.continuousLive, policy.runsDirectly, fromModel, policy.modelDirected,
                          !item.needsPermission, !item.requiresMenuPress, !item.requiresNativePress,
                          item.destinationWindow == nil, !item.reuseLinkTab, item.browserNavigation == nil,
                          !checkPrint, !localReturn, !hintsOnly, !rehearsal, typing == nil, held == nil,
                          session.entryQuestion == nil, !session.actions.pending(current.id),
                          !scene.focus.secure, !Boundary.sensitive(current.goal) else {
                        throw SailError("引述内容还不完整，请说明需要填写的内容。")
                    }
                    switch action {
                    case .click(_, .single) where current.steps.isEmpty:
                        guard let proof = retentionCandidate(item,in:scene,independent:false) else {
                            throw SailError("未确认可编辑的位置，请补充目标。")
                        }
                        earlyTarget = proof
                    case .text(let value):
                        guard let target = confirmedEmptyEditor(evidence,task:current,scene:scene) else {
                            throw SailError("输入位置或原话尚未确认，请说明要填写的内容。")
                        }
                        checkedInput = CheckedInput(request:evidence,value:value,origin:.editor(target))
                    default:
                        throw SailError("引述范围还不明确，未发出其他操作。")
                    }
                }
                if let evidence = policy.evidence, action.changesDesktop,
                   session.conversation.requiresRetainedInput(evidence,task:current.id) {
                    guard policy.continuousLive, policy.runsDirectly, typing == nil, !localReturn,
                          verifyAfterReturn == nil, !hintsOnly, session.entryQuestion == nil,
                          session.conversation.retainedInput(evidence,task:current.id,
                                                             display:policy.displayID,now:uptime()) != nil else {
                        throw SailError("本次更正已失效，请说出完整要求。")
                    }
                    switch action {
                    case .click(_, .single) where current.steps.isEmpty: break
                    case .text where current.steps.count == 1: break
                    default: throw SailError("没有核实更正后的输入框，未继续操作。")
                    }
                }
                if let evidence = policy.evidence, policy.continuousLive, policy.runsDirectly,
                   typing == nil, !localReturn, verifyAfterReturn == nil, !hintsOnly,
                   case .currentArgument = InputDependency(action) {
                    guard let spoken = session.conversation.inputSource(evidence,task:current.id) else {
                        throw SailError("本次输入的语音依据已过期，未继续操作。")
                    }
                    if let retained = session.conversation.retainedInput(evidence,task:current.id,
                                                                             display:policy.displayID,now:uptime()) {
                        guard case .text(let value) = action, value.utf8.elementsEqual(retained.utf8),
                              session.entryQuestion == nil, !item.needsPermission, !checkPrint,
                              fromModel, policy.modelDirected, !current.inspectionOnly, !current.checkingPosition,
                              !readOnlyReturn, !awaitingPartial, !session.actions.pending(current.id),
                              current.steps.count == 1, let sent = privateDispatch, sent.task == current.id,
                              sent.worker == token, sent.turn == evidence.turn, sent.step == 1, sent.issued != nil,
                              sent.clickEffect == .editor, let target = sent.focusedEditor,
                              target.matches(scene,on:surface), let old = evidence.task,
                              !session.actions.hasDeliveryOrClaim(old), stepStream?.hasIssue != true else {
                            throw SailError("没有核实更正后的位置和原文，未写入或提交。")
                        }
                        checkedInput = CheckedInput(request:evidence,value:retained,origin:.correction(target))
                        releaseStream()
                        pending = Array(pending.prefix(1))
                        sequence = nil
                        next = .complete
                    } else if var input = SpokenValue(action,spoken:spoken,answering:session.entryQuestion != nil),
                              input.answering || !input.literal || evidence.editorOnly {
                        if !input.answering, case .text = action, fromModel, !item.needsPermission,
                           scene.focus.textFocus == true, scene.focus.field != nil, !scene.focus.secure,
                           Data(spoken.utf8).range(of:Data(input.value.utf8)) == nil {
                            input.preceding = session.conversation.pendingArgument(before:evidence,in:current,
                                                                                   ledger:session.actions)
                            if input.preceding == nil, checkedInput == nil, !checkPrint,
                               policy.modelDirected, current.steps.isEmpty, !current.inspectionOnly,
                               !current.checkingPosition, !awaitingPartial, !rehearsal, !evidence.editorOnly,
                               let source = session.conversation.deferredSource(evidence,task:current.id,
                                    value:input.value,in:scene,surface:surface,ledger:session.actions,now:uptime()) {
                                input.preceding = source
                                checkedInput = CheckedInput(request:evidence,value:input.value,origin:.deferred)
                            }
                        }
                        let stamp = session.revision
                        let reading = try await checkSpokenValue(input,trip:current,scene:scene,token:token)
                        try check(token)
                        guard policy.evidence == evidence, unresolvedSpeech == nil, addition == nil,
                              session.revision == stamp else { continue }
                        let settled = policy.liveCommand?(spoken.trimmed) == .ready &&
                            speakingForTask?(current.id) != true
                        if (reading == .disagreement || (reading == nil && settled && !evidence.editorOnly)),
                           !input.answering, case .text = action,
                           !item.needsPermission, !checkPrint,
                           policy.liveCommand?(spoken.trimmed) == .ready,
                           let question = makeEntryQuestion(evidence,scene:scene,token:token) {
                            // Both models have finished. Do not burn another
                            // quiet interval waiting for an absent verdict.
                            // Drop the whole sequence, including any submit.
                            try await askSpelling(question)
                            continue
                        }
                        guard let origin = reading?.source, !evidence.editorOnly || origin == .derive else {
                            if input.answering {
                                throw SailError("未从新回答中核实完整文字，未写入或提交。")
                            }
                            // The end marker may precede a delayed word.
                            // A timer can make the uncertainty visible, but
                            // never supplies an input value or accepts a guess.
                            if !settled {
                                _ = try await awaitSpeech(token,message:"正在等完整的输入内容。",
                                                          until:.now + SpeechRechecks.quiet)
                            }
                            if unresolvedSpeech != nil || addition != nil || policy.evidence != evidence ||
                                session.revision != stamp { continue }
                            throw SailError("没有核实要输入的内容，未写入或提交。请补充完整内容。")
                        }
                        copiedValue = origin == .screen
                    }
                }
                let answering = session.entryQuestion != nil
                if case .click(let point,.single) = action, !item.needsPermission, !checkPrint,
                   checkedInput == nil, earlyTarget == nil, fromModel, sequence != nil {
                    collectSteps()
                    prepareQueuedEntry(at:point,in:scene,token:token)
                }
                let result = try await doInput(item, scene:scene, token:token, checkPrint:checkPrint,
                                               submission:submission,copiedValue:copiedValue,
                                               checkedInput:checkedInput,earlyTarget:earlyTarget,recheckBoundary:recheckBoundary)
                try check(token)
                if !result {
                    session.plans.cancelQueuedReading()
                    if let checkedInput, checkedInput.request == policy.evidence, session.entryQuestion == nil {
                        throw SailError("已撤回输入，请重新说明目标。")
                    }
                    if pending.isEmpty { releaseStream() }
                    continue
                }
                finalMessage = (action == .manageWorkspace || trip?.rangeVerified == true) ? feedback : ""
                if answering || checkedInput?.endsAtEntry == true {
                    session.entryQuestion = nil
                    releaseStream()
                    pending = Array(pending.prefix(1))
                    sequence = nil
                    next = .complete
                    finalMessage = policy.evidence?.editorOnly == true ? "已填写核实的文字，未提交。" : "已发出更正输入，未提交。"
                }
                stalled = 0
            } else {
                let detail: String?
                do { detail = try await interpret(item, scene: scene, token: token) }
                catch is PendingComparisonSpeech {
                    try check(token)
                    continue
                }
                catch let change as UpdatedWindow {
                    releaseStream()
                    if change.change == .content, current.viewRule?.comparison == true, addition == nil,
                       trip?.attempts.tried("comparison-refresh",around:.full,scene:scene) == true {
                        throw SailError("比较区域没有新增依据，未沿用不确定的排名。")
                    }
                    try renewUnsentPlan(change,token:token,reviewingMark:true)
                    finalMessage = ""
                    continue
                }
                try check(token)
                if let message = detail { finalMessage = message }
                if fromModel && !policy.continuousLive { stalled += 1 }
                if stalled > 12 && next != .complete { throw SailError("连续观察后仍无进展，已暂停请求。") }
            }
            guard pending.first == instruction else { throw SailError("步骤已经变更，已中止旧任务。") }
            if item.action.changesDesktop { trip?.screenWait = ScreenWait() }
            if let view = current.viewRule, action.changesDesktop,
               view.scope == .list || view.needsSortLabel {
                // Even a permitted sort/scroll changes the comparison set.
                // Ask for a new read, dropping streamed old-frame coordinates.
                releaseStream()
                pending = Array(pending.prefix(1))
                sequence = nil
                basis = nil
                viewCache = nil
                next = .observe
                if view.needsSortLabel {
                    feedback = "已发出一次排序操作，需用新画面确认选中状态及列表，无法核实时说明原因，不可重复点击。"
                }
            }
            if current.viewRule?.scope == .openMarked && trip?.markedTarget != nil && !action.changesDesktop {
                next = .observe
                releaseStream()
                pending = Array(pending.prefix(1))
                sequence = nil
            }
            pending.removeFirst()
            awaitingScreenAfterInput = false
            retries = 0
            if stopAfterDispatch {
                if case .direct(let mark) = pending.first, case .paint = mark.action { continue }
                stopAfterDispatch = false
                if !pending.isEmpty || next != .complete {
                    pause("上一步已完成，正在听你的补充。")
                    return
                }
            }
        }
    }

    // A local typing command can be ambiguous outside an editor.
    // Only a unique, revalidated entry and destination can form this sequence.
    private func offerEntry(_ literal: String, trip: Trip, at scene: Snapshot, token: UUID) async throws -> Bool {
        let read = try await observe(.words, token)
        guard read.focus.sameWindow(as: scene.focus), read.monitor == scene.monitor else {
            throw SailError("检查输入框时前台窗口已变化。")
        }
        guard let offer = EntryChoice(literal: literal, trip: trip, scene: read) else { return false }
        let actions = offer.steps
        guard actions.count <= policy.steps else { throw SailError("这条指令需要更多步骤。") }
        for case .direct(let step) in actions { try policy.boundary.validate(step.action) }
        if !policy.runsDirectly {
            let intent = PlanItem(.verifyIntent(offer.question))
            try await askForUser(intent, at: read, why: "这句话也可以作为整段原文。这里只核对拆分方式，每个实际动作仍需确认。", guide: false, token: token)
        }
        try check(token)
        let fresh = try await observe(.words, token)
        guard read.monitor == fresh.monitor, read.focus.sameWindow(as: fresh.focus),
            EntryChoice(literal: literal, trip: trip, scene: fresh)?.steps == actions
        else {
            throw SailError("刚才的编辑入口或目标已变化，请重新下达指令。")
        }
        // Use the same guarded sequence and final inspection as a named
        // model plan, honoring the selected drive mode.
        pending = actions
        fromModel = true
        next = .observe
        sequence = ActionSequence(fresh)
        basis = fresh
        return true
    }

    private func captureNeed(_ instruction: Instruction) -> CaptureNeed {
        if instruction.requiresWords { return .words }
        if case .direct(let item) = instruction {
            switch item.action {
            case .text(let text)
            where (6...96).contains(text.count) && pending.count == 2 && surface is any TextCursorChecking:
                // Only a following named control or a value copied from
                // the screen needs labels. For a proven spoken value the
                // next key still has its own fresh submission preflight.
                if fromModel, let chain = sequence, chain.count > 0,
                   case .direct(let next) = pending[1], case .key = next.action,
                   !item.needsPermission, policy.continuousLive, policy.runsDirectly,
                   let task = trip, let request = policy.evidence,
                   let words = session.conversation.inputSource(request,task:task.id),
                   let entry = SpokenValue(item.action,spoken:words), !chain.latest.focus.secure {
                    let queued = session.plans.queuedReading
                    if entry.literal || (queued?.request == request && queued?.scope.task == task.id &&
                        queued?.scope.worker == run && queued?.step == task.steps.count + 1 &&
                        queued?.scope.derived(entry,in:chain.latest) == true) { return .image }
                }
                return .words
            case .launch, .webSearch, .visit, .erase, .recall, .recallMark, .display, .revise, .pause, .inspectHistory, .compareHistory,
                .handoff, .verifyIntent:
                return .metadata
            case .click, .modifiedClick, .hold(.button, _), .sustain(.button), .paint: return .words
            default: return .image
            }
        }
        return .image
    }

    private func askForUser(_ item: PlanItem, at scene: Snapshot, why: String, guide: Bool, token: UUID) async throws {
        try check(token)
        if policy.runsDirectly && !guide {
            // A request to resolve an inconsistency is not permission to guess.
            // In automatic mode never synthesize a user's answer or wait for
            // a hidden approval. Report the missing information instead.
            throw SailError("无法安全确定这一步，已停止。" + why)
        }
        let prompt = Checkpoint(item: item, why: why, on: scene)
        if guide { watchFrame = scene }
        defer { if run == token { watchFrame = nil } }
        checkpoint = prompt
        if let p = item.action.point { pointer = PointerCue(monitor: scene.monitor, position: p) }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            acknowledgement = continuation
            transition(guide ? .guiding : .approval, item.action.label)
            if guide, case .paint = item.action { startTracking() }
        }
        try check(token)
    }

    // A new utterance resets loop detection, not a successful write. Only
    // recover the most recent dispatch on the same page of the same worker.
    // This is evidence for verification, never an instruction to submit.
    private func writtenInput(in scene:Snapshot) -> SailAction? {
        if let lastInput { return lastInput }
        guard policy.continuousLive, let trip else { return nil }
        if let value = previousFields.onlyCompleteEntry(in:scene.focus),
           session.actions.resumedWrite(task:trip.id,in:scene,value:value) {
            return .text(value)
        }
        guard let sent = privateDispatch,
              sent.task == trip.id, sent.worker == run, sent.step == trip.steps.count,
              let entry = sent.writtenField, entry.screen == scene.monitor.id,
              entry.page == scene.browserTitleID,
              entry.focus == scene.focus || scene.confirmsWrite(sent.id,from:entry.focus),
              let text = previousFields.onlyCompleteEntry(in:scene.focus)
        else { return nil }
        return .text(text)
    }

    /// Even an uninterrupted form can yield a conflicting full-window OCR
    /// reading. Re-read only the whole field we filled, never a fragment of
    /// an existing document. Recheck the same recipient before dispatch.
    private func reviewDraftConflict(
        _ item: PlanItem, proposed: Snapshot, at first: Snapshot, goal: String, token: UUID,
        reviewSingleEntry: Bool
    ) async throws -> Snapshot {
        let rejected = SailError("表单中有已写入的栏位无法核对，未继续提交。")
        guard typing == nil, draftCompletion == nil, verifyAfterReturn == nil,
            let source = deliveryFocus, let screen = deliveryScreen,
            let text = previousFields.completeValue(in: source),
            !first.focus.editorArea.containsDraft(text, on: first.monitor, words: first.words),
            let reader = surface as? any TextCursorChecking
        else { throw rejected }
        let bareReturn: Bool
        if case .key(let key) = item.action { bareReturn = key.description == "return" }
        else { bareReturn = false }
        func verifyReadingTarget(_ input: Snapshot, since reference: Snapshot) throws {
            // This grants only a closer look. Both readings, the text
            // cursor and the ordinary delivery preflight must still agree.
            let stable = bareReturn && reviewSingleEntry && previousFields.onlyCompleteEntry(in: source) == text
                && writtenInput(in:input) == .text(text) && input.focus == source && input.alternateReading == nil
                && input.stableEditor(for:item.action, since:reference)
            // A blinking caret may change the pixels we are about to
            // re-read. This grants only a scoped read. The final delivery
            // still requires an exact value and a fresh submission check.
            if bareReturn, reviewSingleEntry, input.sameEditor(as:reference),
               input.focus == source, input.monitor.id == screen, !Boundary.sensitive(goal),
               previousFields.onlyCompleteEntry(in:source) == text, writtenInput(in:input) == .text(text),
               input.alternateReading == nil { return }
            try policy.boundary.verify(item, proposed:reference, current:input, automaticEntry:stable)
        }
        func checked(_ input: Snapshot) async throws -> Snapshot {
            try verifyReadingTarget(input, since:proposed)
            if case .click(let p, .single) = item.action {
                guard let label = FinalLabel.requested(goal),
                    let word = FinalLabel.exact(label, in: input),
                    word.area.contains(p)
                else { throw rejected }
            } else if case .key(let key) = item.action {
                guard key.key == "return" || key.description == "command+s" else { throw rejected }
            } else {
                throw rejected
            }
            let result = try await DraftReading.check(
                input, on: surface, source: source, screen: screen, expected: text, fullEntry: true,
                duringSubmissionReview: true)
            try check(token)
            try previousFields.verifyAll(in: result)
            guard reader.insertionAtEnd(ofUTF16: text.utf16.count, in: result.focus) else { throw rejected }
            return result
        }
        let preview = try await checked(first)
        if !policy.runsDirectly {
            try await askForUser(
                item, at: preview,
                why: "整页识别和已输入的文字不一致。放大两次核对后相符，请亲自核对原稿和提交目标。", guide: false, token: token)
        }
        transition(.verifying, "重新核对原稿和目标")
        try await waitForInput(token)
        let fresh = try await observe(.words, token)
        try verifyReadingTarget(fresh, since:preview)
        return try await checked(fresh)
    }

    private func requireScope(_ item:PlanItem,in frame:Snapshot) throws {
        guard let active = trip, item.action.changesDesktop else { return }
        if listEvidence.terminal, let scope = active.viewRule,
           listEvidence.owns(scope,task:active.id,in:frame) {
            throw SailError("已到滚动边界，仅核对了已见范围，已停止继续输入。")
        }
        let pendingRule = addition.flatMap { update -> ViewRequirement? in
            guard update.task == active.id else { return nil }
            if let evidence = policy.evidence { return evidence.scansList ? ViewRequirement(scan:update.goal) : nil }
            return ViewRequirement(update.goal)
        }
        for rule in [active.viewRule,pendingRule].compactMap({ $0 }) {
            var confirmed:Patch?
            if let mark = markOrigin, mark.task == active.id, active.markedTarget == mark.area,
               frame.canKeepCue(from:mark.frame), frame.browserTitleID == mark.frame.browserTitleID,
               frame.localChange(near:mark.area.center,from:mark.frame) == false {
                confirmed = mark.area
            }
            guard rule.allows(item,scene:frame,sorted:active.selectedSort,marked:confirmed) else {
                LatencyTrace.record(.scopePrevented,outcome:.blocked,task:active.id,step:active.steps.count+1,
                                    kind:item.action.latencyKind)
                throw SailError("原操作会改变指定的比较范围或目标已变化，未发送输入。")
            }
        }
    }

    package var awaitingSpelling:Bool {
        phase == .question && session.entryQuestion != nil && session.entryQuestion?.reply == nil
    }

    private func makeEntryQuestion(_ request:SpeechRequest,scene:Snapshot,token:UUID) -> EntryQuestion? {
        guard let trip, run == token, fromModel, policy.modelDirected, session.entryQuestion == nil,
              !hintsOnly, !readOnlyReturn, !localReturn, !trip.inspectionOnly, !trip.checkingPosition,
              checkpoint == nil, acknowledgement == nil, addition == nil, unresolvedSpeech == nil,
              !holdingForSpeech, !awaitingSpeechRevision, !awaitingPartial, !awaitingScreenAfterInput,
              !session.actions.pending(trip.id), trip.requests + 2 <= policy.requests,
              session.conversation.inputSource(request,task:trip.id) != nil else { return nil }
        return EntryQuestion(request:request,trip:trip,worker:token,scene:scene,surface:surface,now:uptime())
    }

    private func askSpelling(_ question:EntryQuestion) async throws {
        let message = "尚未核实输入内容，未写入。请单独说出要填写的完整内容，可以逐字说明。"
        session.conversation.block(question.original,message)
        session.entryQuestion = question
        releaseStream()
        trip?.execution?.close()
        session.plans.retireWorker()
        pending = []
        sequence = nil
        basis = nil
        pointer = nil
        writingNow = nil
        next = .observe
        let remaining = max(0,question.until - uptime())
        let timeout = Task { @MainActor [weak self] in
            do { try await Task.sleep(for:.seconds(remaining)) } catch { return }
            guard let self, self.run == question.worker, self.awaitingSpelling,
                  self.session.entryQuestion?.original == question.original else { return }
            self.finish(.failed,reason:"等待更正已超时，未写入或提交。请重新说明要求。")
        }
        defer { timeout.cancel() }
        try await waitForAnswer(message,token:question.worker)
        guard let reply = session.entryQuestion?.reply, reply == policy.evidence,
              trip?.id == question.task, trip?.steps.count == question.step,
              question.isCurrent(on:surface,now:uptime()) else {
            throw SailError("输入框或任务已变化，未写入更正内容。")
        }
        feedback = "之前的听写存在分歧，未输入。只按用户刚刚回答的完整文字填写同一个空输入框，不沿用旧拼写，不切换目标。本次只给输入这一步。"
    }

    private func acceptSpelling(_ request:SpeechRequest,words:String,policy limits:NavigationPolicy,
                                model:ModelPlanner,question:EntryQuestion) -> SpeechAcceptance {
        guard awaitingSpelling, let trip, question.worker == run, question.task == trip.id,
              question.step == trip.steps.count, question.original == policy.evidence,
              request.turn == limits.speechTurn, question.coversReply(request,words:words),
              trip.goal.count + words.count + 8 <= 8000,
              uptime() < question.until, checkpoint == nil, acknowledgement != nil,
              model === planner, model.isPrivateSession, limits.continuousLive, limits.runsDirectly,
              limits.displayID == policy.displayID, limits.displayID == question.monitor.id,
              session.conversation.owns(question.original,task:trip.id),
              !session.actions.pending(trip.id) else { return .ignored }
        let result = session.conversation.assign(request,words:words,trip:trip,display:limits.displayID,
                                                 phase:phase,now:uptime())
        switch result {
        case .append,.evaluate: break
        case .blocked(let message): return .blocked(message)
        case .ignored,.start: return .ignored
        }
        let revision = LiveRevision(trip:trip.id,spoken:words,extending:trip.goal)
        session.conversation.bind(request,to:revision)
        session.entryQuestion?.reply = request
        policy.evidence = request
        policy.speechTurn = request.turn
        policy.liveCommand = limits.liveCommand
        policy.planningRoute = request.route
        policy.modelReady = true
        resolveSpeech()
        supplement(words,turn:request.turn)
        return .updated(revision)
    }

    /// Coalesce a replacement of a discarded text proposal before capturing
    /// or paying for an intermediate request. Other openings stay immediate.
    private func mergePendingEntry(_ current: Trip, token: UUID) async throws -> Bool {
        guard let hint = session.plans.valuePreparation, hint.step == 0, current.steps.isEmpty,
              current.id == hint.request.task, hint.request == policy.evidence,
              hint.request.amendment, !hint.request.waitsForBoundary,
              !awaitingSpeechRevision, !holdingForSpeech, addition == nil,
              !session.actions.pending(current.id), !surface.inputIsHeld else { return false }
        let cadence = session.plans.policy
        let start = hint.request.receivedAt
        // The next delta can arrive during the first capture. Give an
        // actively speaking source the normal merge interval, never a
        // fresh interval after each wake. Settled input has no delay.
        if unresolvedSpeech == nil, speakingForTask?(current.id) == true,
           start + cadence.merge > .now {
            _ = try await awaitSpeech(token,message:nil,until:start + cadence.merge)
        }
        if addition == nil, unresolvedSpeech == current.id, unreviewedTurn == hint.request.turn,
           policy.evidence == hint.request, start + cadence.maximum > .now {
            _ = try await awaitSpeech(token,message:nil,until:start + cadence.maximum)
        }
        guard canConsumeAddition(token) else { return false }
        if let next = policy.evidence, next.continues(hint.request) {
            addition?.readingTarget = (hint.source,hint.page)
        }
        return applyAddition(token)
    }

    // A typed proposal that was replaced, or a verified focus transition,
    // can predict a read-only verification. The visual planner never
    // supplies an argument or any authority to enter it.
    private func prepareRevisedValue(_ model:ModelPlanner, in scene:Snapshot, for current:Trip, token:UUID) {
        defer { session.plans.valuePreparation = nil }
        if session.plans.valuePreparation == nil,
           let sent = privateDispatch, let target = sent.readingTarget,
           let request = policy.evidence, request.turn == sent.turn,
           sent.task == current.id, sent.worker == token, sent.issued != nil,
           !request.scansList, !request.checksPause, !request.checksCompletion,
           !Boundary.sensitive(current.goal) {
            let appended = request.purpose == .extend && request.amendment && request.task == current.id &&
                request.step == sent.step && request.correctionStart == nil
            // A corrected target has its own worker. Only after a fresh
            // focus receipt may it read the new utterance in parallel.
            // A value borrowed from a previous turn is never eligible.
            let correction = request.purpose == .repair && request.correctionStart != nil &&
                request.step == 0 && sent.step == 1 && request.task != nil &&
                !session.conversation.requiresRetainedInput(request,task:current.id) &&
                session.conversation.linkedFact(for:current.id,display:policy.displayID,now:uptime())?.id == request.task
            if (appended && request.preview != .worker) || correction {
                privateDispatch?.readingTarget = nil
                session.plans.valuePreparation = (request,target.source,target.page,sent.step)
            }
        }
        guard let hint = session.plans.valuePreparation, addition == nil,
              hint.source.matchesView(scene), hint.source.focus == scene.focus,
              hint.page == scene.browserTitleID, current.steps.count == hint.step,
              let scope = PlanCoordinator.current else { return }
        prepareReading(hint.request,model,in:scene,for:current,token:token,scope:scope,replacing:false)
    }

    private func prepareReading(_ request:SpeechRequest, _ model:ModelPlanner, in scene:Snapshot,
                                for current:Trip, token:UUID, scope:PlanCoordinator.Scope, replacing:Bool) {
        guard run == token, request == policy.evidence, scene.focus.textFocus == true,
              !scene.focus.secure, !Boundary.restricted(scene.focus.bundle),
              !surface.inputIsHeld, !policy.needsAssignment, !current.planFirst,
              !awaitingPartial, !awaitingScreenAfterInput, unresolvedSpeech == nil, session.entryQuestion == nil,
              !session.actions.pending(current.id), !session.plans.reviews.reviewing,
              let spoken = session.conversation.inputSource(request,task:current.id),
              canReadValue(spoken,request:request,task:current.id),
              let active = trip, active.id == current.id, active.requests + 1 < policy.requests,
              active.steps.count == current.steps.count, scope === session.plans.foreground,
              scope.worker == token, scope.task == current.id, scope.step == current.steps.count + 1,
              model.prepareValue(spoken,in:scope,replacing:replacing) else { return }
        trip?.requests += 1
    }

    private func canReadValue(_ spoken:String,request:SpeechRequest,task:UUID) -> Bool {
        switch policy.liveCommand?(spoken.trimmed) {
        case .ready: return true
        case .listening:
            // An accepted amendment may precede the input boundary by
            // one clock tick. A verified editor on the same page can
            // start a blind read now. Delivery still needs a fresh check.
            if let hint = session.plans.valuePreparation, hint.request == request,
               hint.step == request.step, request.step > 0 || request.waitsForBoundary, request.task == task,
               request.purpose == .extend, request.amendment, request.correctionStart == nil,
               !request.scansList, !request.checksPause, !request.checksCompletion {
                return true
            }
            return (request.waitsForBoundary && request.step > 0) ||
                (request.step == 0 && request.amendment && request.preservesFirst)
        case .none: return speakingForTask?(task) != true
        default: return false
        }
    }

    // A new range can become actionable while the planner is using
    // the current picture. If the keyboard already has a verified empty
    // recipient, read the speech in parallel, without granting any input.
    private func prepareEditorReading(_ request:SpeechRequest,in frame:Snapshot,
                                      token:UUID,model:ModelPlanner) {
        guard request == policy.evidence, request.step > 0, request.purpose == .extend,
              request.preview != .worker, !request.editorOnly, !request.scansList,
              request.correctionStart == nil, !request.checksCompletion, !request.checksPause,
              let current = trip, current.id == request.task, current.steps.count == request.step,
              run == token, !current.planFirst, !policy.needsAssignment, !current.missingGraphic,
              session.entryQuestion == nil, !session.actions.pending(current.id),
              !session.plans.reviews.reviewing, current.requests + 2 < policy.requests,
              !awaitingScreenAfterInput, !awaitingPartial, !surface.inputIsHeld,
              !holdingForSpeech, !awaitingSpeechRevision, !stopAfterDispatch,
              frame.sameEditor(as:frame), model.forecastStillCurrent(frame),
              !Boundary.sensitive(current.goal),
              let cursor = surface as? any TextCursorChecking,
              cursor.insertionAtEnd(ofUTF16:0,in:frame.focus),
              let spoken = session.conversation.inputSource(request,task:current.id),
              !ConversationHistory.privateContent(spoken),
              session.plans.queuedReading?.request != request else { return }
        let step = current.steps.count + 1
        let scope = PlanCoordinator.Scope(task:current.id,worker:token,step:step,
                                          turn:request.turn,deadline:.now + session.plans.policy.firstStep)
        guard model.prepareValue(spoken,in:scope) else { return }
        session.plans.cancelQueuedReading()
        session.plans.queuedReading = (request,scope,step)
        trip?.requests += 1
    }

    // A sequence may already name the next text operation. The reader
    // sees only the current speech, never the proposed value or pixels.
    // The later input still has to pass its own fresh editor preflight.
    private func prepareQueuedEntry(at point:Spot, in scene:Snapshot, token:UUID,
                                    issued:SpeechDispatch? = nil) {
        guard run == token, let current = trip,
              case .direct(let next)? = pending.dropFirst().first, !next.needsPermission,
              case .text = next.action, let request = policy.evidence, !request.editorOnly,
              scene.sameEditor(as:scene),
              case .bounds(let bounds) = scene.focus.editorArea, bounds.contains(scene.monitor.position(point)),
              policy.continuousLive, policy.runsDirectly, !rehearsal, !hintsOnly, !localReturn,
              !readOnlyReturn, !policy.needsAssignment, !current.inspectionOnly, !current.checkingPosition,
              !current.planFirst, !planRecovery.isRecovering, session.entryQuestion == nil,
              !session.plans.reviews.reviewing, !request.scansList,
              typing == nil, draftCompletion == nil, spokenForm == nil, verifyAfterReturn == nil,
              addition == nil, unresolvedSpeech == nil, !holdingForSpeech, !awaitingSpeechRevision,
              !surface.inputIsHeld, !stopAfterDispatch, !awaitingPartial, stepStream?.hasIssue != true,
              current.requests + 1 < policy.requests, !Boundary.sensitive(current.goal),
              !request.checksCompletion, !request.checksPause, request.correctionStart == nil,
              let words = session.conversation.inputSource(request,task:current.id),
              !ConversationHistory.privateContent(words),
              canReadValue(words,request:request,task:current.id),
              let entry = SpokenValue(next.action,spoken:words), !entry.literal,
              !ConversationHistory.privateContent(entry.value),
              let model = planner as? ModelPlanner, model.isPrivateSession else { return }
        // The text may have arrived in the stream after the focus click
        // was delivered. Bind it to that exact step in both orderings.
        let clickStep:Int
        if let issued {
            guard issued.worker == token, issued.task == current.id, issued.turn == request.turn,
                  issued.step == current.steps.count, issued.issued != nil else { return }
            clickStep = issued.step
        } else {
            guard !session.actions.pending(current.id) else { return }
            clickStep = current.steps.count + 1
        }
        if let queue = session.plans.queuedReading {
            guard queue.request == request, queue.scope.task == current.id,
                  queue.scope.worker == token, queue.step == clickStep,
                  queue.scope.step == clickStep, queue.scope.hasReading(for:entry) else { return }
            session.plans.queuedReading?.step = clickStep + 1
            return
        }
        let scope = PlanCoordinator.Scope(task:current.id,worker:token,step:clickStep + 1,
                                          turn:request.turn,deadline:.now + session.plans.policy.firstStep)
        guard model.prepareValue(words,in:scope) else { return }
        session.plans.queuedReading = (request,scope,clickStep + 1)
        trip?.requests += 1
    }

    private func checkSpokenValue(_ value:SpokenValue, trip current:Trip, scene:Snapshot,
                                  token:UUID) async throws -> SpokenValue.Reading? {
        guard !scene.focus.secure, !Boundary.restricted(scene.focus.bundle),
              !ConversationHistory.privateContent(value.spoken), !ConversationHistory.privateContent(value.value),
              let model = planner as? ModelPlanner, model.isPrivateSession else { return nil }
        let scope:PlanCoordinator.Scope
        let step = current.steps.count + 1
        let queued = session.plans.queuedReading
        session.plans.queuedReading = nil
        defer { queued?.scope.close() }
        if let queued, queued.request == policy.evidence, queued.scope.task == current.id,
           queued.scope.worker == token, queued.step == step, queued.scope.canValidate,
           queued.scope.hasReading(for:value) {
            scope = queued.scope
        } else if let live = session.plans.foreground, live.task == current.id, live.worker == token, live.step == step {
            guard live.canValidate else { return nil }
            scope = live
        } else {
            // A later item in a previously returned batch has no new
            // foreground proposal. Its check is still deadline bounded.
            scope = .init(task:current.id,worker:token,step:step,turn:policy.speechTurn,
                          deadline:.now + session.plans.policy.firstStep)
        }
        if !scope.hasReading(for:value) {
            guard current.requests < policy.requests else { return nil }
            trip?.requests += 1
        }
        do {
            return try await PlanCoordinator.$current.withValue(scope) {
                try await model.verifyValue(value,in:scene)
            }
        } catch {
            try check(token)
            return nil
        }
    }

    private func waitForAnswer(_ question:String, token:UUID) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            acknowledgement = continuation
            if let id = trip?.id { (planner as? ModelPlanner)?.presented(question,for:id,question:true) }
            if policy.continuousLive { trip?.notePlanning("等待用户回答") }
            transition(.question, question)
        }
        try check(token)
        try await surface.prepare()
        try check(token)
    }

    // A visual proposal may focus one AX-verified editor despite a
    // dangling quote. Only a new scored suffix on that same editor may
    // request input. The blind value check cannot authorize a submission.
    private func confirmedEmptyEditor(_ evidence:SpeechRequest, task:Trip, scene:Snapshot) -> EmptyEditor? {
        guard evidence.purpose == .extend, evidence.task == task.id, evidence.amendment,
              let posted = privateDispatch, posted.task == task.id, posted.step == 1,
              posted.issued != nil, posted.turn == evidence.turn, posted.clickEffect == .editor,
              task.steps.first?.delivery == .desktop, task.steps.dropFirst().allSatisfy({ $0.delivery == .reply }),
              let (head,editor) = posted.emptyOpening, evidence.step >= posted.step,
              evidence.extendsCoverage(of:head), editor.matches(scene), editor.isCurrent(on:surface),
              let source = session.conversation.inputSource(evidence,task:task.id),
              policy.liveCommand?(source.trimmed) == .ready else { return nil }
        return editor
    }

    private struct CheckedInput {
        enum Origin { case correction(SpeechDispatch.FocusedEditor), editor(EmptyEditor), deferred }
        let request:SpeechRequest
        let value:String
        let origin:Origin

        // Corrections and quoted fragments authorize only a write. A
        // continuation was planned anew with the latest instruction. Any
        // proposed next step still needs the normal fresh receipt checks.
        var endsAtEntry:Bool {
            if case .deferred = origin { return false }
            return true
        }
    }

    private func validInput(_ source:CheckedInput, scene:Snapshot, task:UUID) -> Bool {
        guard let evidence = policy.evidence, let previous = evidence.task,
              trip?.id == task, unresolvedSpeech == nil, addition == nil, source.request == evidence else { return false }
        switch source.origin {
        case .deferred:
            return trip?.steps.isEmpty == true &&
                session.conversation.deferredSource(evidence,task:task,value:source.value,in:scene,
                    surface:surface,ledger:session.actions,now:uptime()) != nil
        case .editor(let target):
            guard previous == task, evidence.editorOnly,
                  let words = session.conversation.inputSource(evidence,task:task),
                  policy.liveCommand?(words.trimmed) == .ready else { return false }
            return target.matches(scene) && target.isCurrent(on:surface)
        case .correction(let target):
            guard trip?.steps.count == 1, !session.actions.hasDeliveryOrClaim(previous),
                  let literal = session.conversation.retainedInput(evidence,task:task,display:policy.displayID,now:uptime()),
                  source.value.utf8.elementsEqual(literal.utf8) else { return false }
            return target.matches(scene,on:surface)
        }
    }

    private func doInput(_ item: PlanItem, scene: Snapshot, token: UUID, checkPrint: Bool,
                         submission: ActionLedger.Disposition, copiedValue:Bool, checkedInput:CheckedInput?,
                         earlyTarget:RetainedTarget?,recheckBoundary:Bool) async throws -> Bool {
        let checkSubmission = submission.requiresReview
        let action = item.action
        let policy = self.policy
        var timing = stepTiming(token, kind: action.latencyKind)
        defer { timing?.end(interruptedTiming(token)) }
        guard interruptedAction != action else {
            timing?.recordReplayBlock()
            throw SailError("上次操作可能已部分生效，已阻止原样重放。请核对后重新下达指令。")
        }
        let goal = trip?.goal ?? ""
        let checked =
            sequence == nil ? goal : ActionSequence.goalForCheck(goal, item: item, scene: scene, pending: pending)
        let decision = policy.decision(item, goal: checked, on: scene, guide: hintsOnly,
            uncertainReading: checkPrint, resumingText: typing != nil, generated: fromModel)
        switch decision {
        case .explain:
            try await askForUser(item, at: scene, why: item.reason.nilIfEmpty ?? "请亲自完成这一步", guide: true, token: token)
            try check(token)
            trip?.execution?.record(.manual)
            record(action.label, symbol: "hand.tap", detail: "由你操作")
            pointer = nil
            return true
        case .block(let message): throw SailError(message)
        case .approve(let why):
            let reason = typing.map { job -> String in
                if scene.shortRangeVerified {
                    let discrepancy = scene.alternateReading.map { "整页读作「\($0)」。" } ?? ""
                    return discrepancy + "已在本机核对原框中的「\(job.prefix)」。请确认只补写剩余 \(job.suffix.count) 个字符。"
                }
                if let raw = scene.alternateReading {
                    return "整页读成「\(raw)」，字形和局部复核为「\(job.prefix)」。请核对原稿，确认后只补写剩余 \(job.suffix.count) 个字符。"
                }
                return "原稿已有 \(job.prefix.count) 个字符。只补写剩余 \(job.suffix.count) 个字符，不重写前文。"
            } ?? (checkPrint ? item.reason : why)
            try await askForUser(item, at: scene, why: reason, guide: false, token: token)
        case .allow:
            guard !checkPrint else { throw SailError("字形推断需要你确认完整标签和位置。") }
            guard typing == nil || policy.runsDirectly else { throw SailError("补写原稿需要重新确认。") }
        }

        // Initial user approval is outside the timed preflight.
        timing?.begin(.preflight)
        let closeSet = fromModel && policy.runsDirectly && decision == .allow &&
            item.closesBrowserTab(in:scene.focus.bundle) && NavigationPolicy.requestsAllTabs(goal)
        var roster:BrowserTabRoster?
        if closeSet, let browser = surface as? any BrowserTabRouting {
            roster = await browser.tabs(in:scene)
            try check(token)
        }
        var visualDelay = 0
        if let p = action.point {
            if directCursor {
                pointer = nil
            } else if policy.continuousLive && policy.runsDirectly && policy.cadence.pipeline {
                startCue(p,on:scene.monitor,following:sequence != nil)
            } else {
                pointer = PointerCue(monitor: scene.monitor, position: p)
            }
            transition(.verifying, "正在核对 " + action.label)
            let previewed = nextCue.flatMap { cue -> Double? in
                guard cue.monitor == scene.monitor, cue.point == p else { return nil }
                return ProcessInfo.processInfo.systemUptime - cue.started
            }
            nextCue = nil
            let quick: Bool
            switch action {
            case .click(_, .single), .scroll: quick = lastInput != action && policy.mode == .automatic
            default: quick = false
            }
            if let flight = pointer?.flight {
                let remaining = flight.remaining(at:ProcessInfo.processInfo.systemUptime)
                // A fresh capture and the neutral-input check can overlap
                // the decorative flight. Never slow automatic input down to
                // wait for the last animation frame on the live overlay.
                let direct = policy.continuousLive && policy.runsDirectly && policy.cadence.pipeline &&
                    policy.pace != .gentle && decision == .allow && !checkPrint &&
                    policy.visualOpening == nil && !localReturn && held == nil && !surface.inputIsHeld
                switch action {
                case .click(_, .single), .hover, .scroll: visualDelay = direct ? 0 : remaining
                default: visualDelay = remaining
                }
            } else if !directCursor && !(quick && policy.runsDirectly && policy.cadence.pipeline && policy.pace != .gentle) {
                visualDelay = policy.cadence.actionPreview(
                    elapsedSeconds: previewed, pace: policy.pace,
                    grouped: sequence != nil, direct: quick)
            }
        } else {
            transition(.verifying, action.label)
        }
        if localReturn, action.point != nil {
            // Keep the recovered location visible long enough to change direction,
            // even when confirmation came from a voice shortcut.
            visualDelay = max(visualDelay, 440)
        }
        try check(token)
        let rangeRequest = policy.runsDirectly && !rehearsal &&
            SliderRangeRequest.ready(goal,delivered:trip?.speechCoverage.acted ?? "") ? SliderRangeRequest(goal) : nil
        if rangeRequest != nil && !ExecutionFeatures.driveRanges {
            throw SailError("已停用滑杆控制，未发送输入。")
        }
        let recheckForm = draftCompletion != nil || previousFields.beforeSubmission(item, in: scene, goal: goal)
        let fieldVersion:UUID?
        if case .fresh(let version) = submission { fieldVersion = version } else { fieldVersion = nil }
        func sameDelivery(_ frame:Snapshot) -> Bool {
            guard deliveryScreen == frame.monitor.id, let deliveryFocus else { return false }
            if deliveryFocus == frame.focus { return true }
            guard let fieldVersion, case .key(let chord) = action, chord.description == "return" else { return false }
            return frame.confirmsWrite(fieldVersion,from:deliveryFocus)
        }
        // Only a non-sensitive single field completely filled by this very
        // step can avoid a page-wide OCR pass. Recheck after every await.
        let nativeCandidate: String? = {
            guard recheckForm, policy.continuousLive, directInput(), decision == .allow,
                  draftCompletion == nil, !item.needsPermission, interruptedAction == nil,
                  !Boundary.sensitive(goal), surface is any OwnEntryChecking,
                  case .key(let key) = action, key.description == "return",
                  case .text(let text) = writtenInput(in:scene),
                  text == previousFields.onlyCompleteEntry(in:scene.focus),
                  sameDelivery(scene),
                  scene.sameEditor(as:scene) else { return nil }
            return text
        }()
        var exactEntry = false
        var updated: Snapshot
        if action.opensApplication {
            updated = scene
        } else {
            if visualDelay > 0 {
                if policy.cadence.pipeline {
                    async let idle: Void = waitForInput(token)
                    try await Task.sleep(for: .milliseconds(visualDelay))
                    try await idle
                } else {
                    try await Task.sleep(for: .milliseconds(visualDelay))
                    try await waitForInput(token)
                }
            } else {
                try await waitForInput(token)
            }
            try check(token)
            updated = try await observe(trip?.viewRule?.needsSortLabel != true && rangeRequest == nil && typing == nil && (!recheckForm || nativeCandidate != nil) && spokenForm == nil ? .image : .words, token)
            if let value = nativeCandidate, let reader = surface as? any OwnEntryChecking {
                var evidence:EntryEvidence = updated.sameWrittenEditor(as:scene) && canReviewEntry(updated)
                    ? reader.checkOwnEntry(value,in:updated.focus) : .changed
                // Web editors can publish their range before their value.
                // Re-sample once at the next capture, never retype and
                // never turn a known mismatch into an OCR-only success.
                if (evidence == .different || evidence == .selection || evidence == .completion || evidence == .unavailable),
                   !surface.inputIsHeld, !stopAfterDispatch, addition == nil,
                   !awaitingSpeechRevision, !holdingForSpeech {
                    let first = updated
                    let fresh = try await observe(evidence == .unavailable ? .words : .image, token,
                                                  confirmingWith:surface as? any SettlingSurface)
                    try check(token)
                    guard fresh.sameWrittenEditor(as:first), fresh.sameWrittenEditor(as:scene),
                          fresh.taken > first.taken, canReviewEntry(fresh),
                          !surface.inputIsHeld, !stopAfterDispatch, addition == nil,
                          !awaitingSpeechRevision, !holdingForSpeech,
                          writtenInput(in:fresh) == .text(value),
                          previousFields.onlyCompleteEntry(in:fresh.focus) == value else {
                        throw SailError("核对期间输入目标或要求发生变化，已保留输入，未提交。")
                    }
                    updated = fresh
                    let second = reader.checkOwnEntry(value,in:fresh.focus)
                    if second != .unavailable || evidence == .unavailable { evidence = second }
                }
                switch evidence {
                case .exact: exactEntry = true
                case .unavailable:
                    if updated.words.isEmpty { updated = try await observe(.words,token) }
                case .different, .changed, .completion, .selection:
                    try check(token)
                    if evidence != .changed, recoverSubmission(evidence.rawValue,scene:scene,updated:updated,
                        action:action,allowed:canReviewEntry(updated),token:token) {
                        timing?.end(.superseded)
                        return false
                    }
                    throw SailError("已输入文字，当前内容或焦点未核对通过，未提交。")
                }
            }
        }
        updated.verifiedTabSet = roster
        if checkPrint {
            let fresh = updated
            let same = await Task.detached(priority: .userInitiated) { fresh.identicalImage(to: scene) }.value
            try check(token)
            guard same else { throw SailError("确认后画面有变化，已取消这次点按。") }
        }
        let stationary: StationaryControl?
        if case .click(_, .single) = action, draftCompletion != nil || spokenForm != nil {
            let fresh = updated
            stationary = await Task.detached(priority: .userInitiated) {
                StationaryControl.review(item, proposed: scene, fresh: fresh)
            }.value
            try check(token)
        } else { stationary = nil }
        try spokenForm?.validate(
            item, remaining: pending.count, in: updated, on: surface, anchor: deliveryFocus, entries: previousFields,
            stationary: stationary)
        func directInput() -> Bool {
            policy.runsDirectly && typing == nil && spokenForm == nil && verifyAfterReturn == nil
                && !localReturn && !checkPrint && !readOnlyReturn && policy.visualOpening == nil
                && held == nil && !surface.inputIsHeld && decision == .allow
        }
        func canReviewEntry(_ frame: Snapshot) -> Bool {
            directInput() && recheckForm && draftCompletion == nil && !item.needsPermission
                && interruptedAction == nil && sameDelivery(frame)
        }
        if recheckForm && !exactEntry {
            do {
                try previousFields.verifyAll(in: updated)
            } catch {
                do {
                    updated = try await reviewDraftConflict(item, proposed:scene, at:updated, goal:goal, token:token,
                                                            reviewSingleEntry:canReviewEntry(updated))
                } catch let failure as SailError {
                    try check(token)
                    guard recoverSubmission("localRead",scene:scene,updated:updated,action:action,
                                            allowed:canReviewEntry(updated),token:token) else { throw failure }
                    timing?.end(.superseded)
                    return false
                }
                try check(token)
            }
        }
        try draftCompletion?.verify(item, on: updated, surface: surface, stationary: stationary)
        if let typing {
            guard updated.alternateReading == nil || updated.alternateReading == scene.alternateReading
            else { throw SailError("确认后出现了新的读数分歧，已暂停补写。") }
            try typing.verify(updated, on: surface)
            try verifyAfterReturn?.check(updated, text: true)
        } else if let task = verifyAfterReturn {
            try task.check(updated, text: false)
            if task.entered != nil {
                let identical = await Task.detached(priority: .userInitiated) { updated.identicalImage(to: scene) }
                    .value
                try check(token)
                if identical, !scene.words.isEmpty {
                    try task.check(scene, text: true)
                } else {
                    let renewed = try await observe(.words, token)
                    try task.check(renewed, text: true)
                    try policy.boundary.verify(item, proposed: scene, current: renewed)
                }
            }
        }
        // A range locator can only reach the guarded value/knob driver.
        // Its point must never fall through to a raw event or menu press.
        let rangeRoute: (SliderRangeRequest, any SliderRangeSurface)?
        if let rangeRequest {
            guard directInput(), !recheckForm, !checkSubmission, !hintsOnly,
                  trip?.inspectionOnly == false, trip?.viewRule == nil, trip?.rangeVerified == false, !Boundary.sensitive(goal),
                  let receiver = surface as? any SliderRangeSurface else {
                throw SailError("未取得滑杆调节条件，已停止坐标输入。")
            }
            try rangeRequest.verify(item,proposed:scene,current:updated)
            rangeRoute = (rangeRequest,receiver)
        } else { rangeRoute = nil }
        var deliveryItem = item
        if directInput(), fromModel, !recheckForm, !rehearsal, surface is any WorkspaceManaging,
           case .click(let point,.single) = action, updated.changed(near:point,from:scene),
           updated.stableMenuTitle(item,from:scene) {
            deliveryItem.requiresMenuPress = true
        }
        var rejection = "invalidAction"
        do {
            let verifiedEntry = canReviewEntry(updated) ? (fields:previousFields, input:writtenInput(in:updated)) : nil
            if lastInput == nil, let verifiedEntry, verifiedEntry.fields.confirmsReturn(
                item,after:verifiedEntry.input,from:scene,in:updated) {
                LatencyTrace.record(.entryRetained,task:trip?.id,step:(trip?.steps.count ?? 0)+1,kind:.key)
            }
            // verifyAll has already checked every field on the new frame.
            // Let only a complete single editor, filled by the immediately
            // preceding input, speak for itself when the background moves.
            if rangeRoute == nil {
                try policy.boundary.verify(deliveryItem, proposed: scene, current: updated,
                                           automaticEntry: directInput() && !recheckForm,
                                           reviewedEntry: verifiedEntry, exactEntry:exactEntry,
                                           rejected:{ rejection = $0 })
            }
        } catch let stale as SailError {
            if fromModel && directInput() && rejection == "targetPixels", let point = action.point,
               scene.monitor == updated.monitor, scene.focus.sameWindow(as:updated.focus),
               !updated.focus.secure, !Boundary.restricted(updated.focus.bundle),
               decision == .allow, held == nil, !surface.inputIsHeld, !awaitingPartial,
               !item.closesBrowserTab(in:scene.focus.bundle), !recheckForm, !checkPrint,
               !checkSubmission, !localReturn, !readOnlyReturn, interruptedAction == nil {
                let area = Patch(around:point,width:0.30,height:0.22)
                let same = trip?.attempts.tried("pixels",around:area,scene:updated) == true
                LatencyTrace.record(.methodExhausted,outcome:same ? .repeated : .unverified,
                                    task:trip?.id,step:trip?.steps.count,kind:action.latencyKind)
                if same { throw SailError("目标局部仍无法核实，未发出点击。已停止重复尝试相同位置。") }
                if retries == 0 {
                    timing?.end(.superseded)
                    reconsiderView("未按下。请核对局部与控件身份，改用可核实的控件或重新定位，不能重复猜测坐标。")
                    crop = area
                    return false
                }
            }
            // A new plan on another tab cannot inherit permission to close this one.
            if item.closesBrowserTab(in:scene.focus.bundle) {
                // A transient failure to identify a tab is not proof of a
                // navigation. Only a new plan may retry the unsent step.
                guard rejection == "tabUnknown", directInput(), decision == .allow, fromModel,
                      policy.continuousLive, retries == 0, !recheckForm, !item.needsPermission,
                      updated.canKeepCue(from:scene), updated.browserTitleID == scene.browserTitleID,
                      updated.focus.editorArea == scene.focus.editorArea,
                      trip?.checkingPosition != true, (trip?.requests ?? policy.requests) < policy.requests
                else { throw stale }
                timing?.end(.superseded)
                reconsiderView("该按键没有发出。当前窗口未切换，但无法确认标签页身份。根据新画面核对原目标并重新定位，不要重复已完成的动作。")
                return false
            }
            // A rejected position may be followed by a genuine window transition.
            // Spend one new observation on it even if the position was retried.
            // No approval, text, destructive shortcut or coordinate is transferred.
            if rejection == "window", retries == 1, directInput(), fromModel, policy.continuousLive,
               !recheckForm, !item.needsPermission, !checkSubmission, !issuedLastControl,
               !Boundary.sensitive(goal), interruptedAction == nil,
               draftCompletion == nil, addition == nil, trip?.checkingPosition != true,
               scene.monitor == updated.monitor, scene.monitors == updated.monitors,
               scene.focus.process == updated.focus.process, updated.focus.process > 0,
               scene.focus.bundle == updated.focus.bundle, updated.focus.launched != nil,
               scene.focus.launched == updated.focus.launched, !updated.focus.isDesktop,
               !updated.focus.secure, !Boundary.restricted(updated.focus.bundle),
               scene.focus.window != 0, updated.focus.window != 0,
               (trip?.requests ?? policy.requests) < policy.requests {
                timing?.end(.superseded)
                reconsiderView("同一应用的前台窗口已经改变，本步没有发出。先核对原目标是否已完成，再决定是否仍需操作。不要沿用原窗口的位置或按键。")
                return false
            }
            // No automatic transfer of a user's approval. Replanning is limited to unapproved actions.
            // Motion while a page is loading can invalidate more than one
            // proposal. Recover only before dispatch, in the original window.
            let refresh = policy.runsDirectly && (planner as? ModelPlanner)?.cloudSession == true &&
                policy.visualOpening == nil && !localReturn && !readOnlyReturn && !checkPrint &&
                typing == nil && draftCompletion == nil && spokenForm == nil && verifyAfterReturn == nil &&
                held == nil && updated.canKeepCue(from:scene) && trip?.checkingPosition != true &&
                (trip?.requests ?? policy.requests) < policy.requests
            if refresh, fromModel, decision == .allow, policy.continuousLive,
               rejection == "scene", case .key = action, let current = trip {
                guard recovery.permit(task:current.id,step:current.steps.lazy.filter { $0.delivery == .desktop }.count,in:updated,
                                      action:action,reason:rejection,goal:current.goal) else {
                    throw SailError("按键未发出，重新定位后仍无法确认接收窗口。已保留前面的操作。")
                }
                let noWindow = updated.focus.isDesktop || updated.focus.window == 0
                timing?.end(.superseded)
                status = noWindow ? "正在定位应用窗口，按键尚未发出。" : "正在重新定位控件，按键尚未发出。"
                reconsiderView(noWindow
                    ? "按键未发出。当前没有可用的前台窗口。请用应用启动或导航工具打开所需窗口，再观察。不要重复原按键。"
                    : "该窗口无法核实按键接收对象，按键未发出。根据最新画面改用可见控件或原生导航工具，不要重复原按键或已完成的动作。")
                return false
            }
            if fromModel && decision == .allow && retries < (refresh ? 2 : 1) && !updated.focus.secure {
                timing?.end(.superseded)
                reconsiderView("本步未发出。请按当前画面重新定位，保留之前的执行回执。" + stale.message)
                return false
            }
            throw stale
        }
        if fromModel, let reference = basis,
            reference.monitor != updated.monitor || !reference.focus.sameWindow(as: updated.focus)
        {
            if policy.continuousLive && policy.runsDirectly && decision == .allow && retries < 2 &&
                !updated.focus.secure && !Boundary.restricted(updated.focus.bundle) &&
                updated.monitor == reference.monitor && !recheckForm && !checkPrint && held == nil &&
                !localReturn && !readOnlyReturn && !issuedLastControl && spokenForm == nil &&
                typing == nil && draftCompletion == nil && verifyAfterReturn == nil && policy.visualOpening == nil &&
                (trip?.requests ?? policy.requests) < policy.requests && trip?.checkingPosition != true &&
                !surface.inputIsHeld && interruptedAction == nil {
                timing?.end(.superseded)
                reconsiderView("原方案的窗口已发生变化。这一步未发出。核对已完成的操作并在当前屏幕重新查找入口。")
                return false
            }
            throw SailError("原方案对应的窗口已变化，已取消剩余操作。")
        }
        if let recovery = scrollRecovery, recovery.run == token, action.changesDesktop,
           !recovery.permits(action,in:updated,goal:goal) {
            throw SailError("未找到同一页面上新的滚动位置，未发送其他操作。")
        }
        // A new utterance can renew one successful navigation action. Never
        // clear transaction history or carry the exception to another item.
        let renewed = consumeRenewal(item, in: updated, decision: decision)
        let checksReplay = policy.runsDirectly && fromModel && decision == .allow && typing == nil && !localReturn
        let closes = item.closesBrowserTab(in:updated.focus.bundle)
        let continuesTabs = closeSet && checksReplay && !item.needsPermission &&
            inputRun.continuesTabs(in:updated,roster:roster)
        let repeatedRun = checksReplay && !continuesTabs &&
            inputRun.repeats(item, pending:pending, in:updated, goal:goal) &&
            !(closes && followsObservedTab(item,in:updated,goal:goal))
        if checksReplay, !continuesTabs, repeatedRun ||
           (!renewed && automaticInputs.replay(item, in: updated, goal: goal, withinSequence: (sequence?.count ?? 0) > 0, proposed: scene, sequence: sequence,
               cursorAtEnd: { (surface as? TextCursorChecking)?.insertionAtEnd(ofUTF16: $0, in: updated.focus) == true })) {
            timing?.blockedReplay()
            guard !automaticInputs.reconsidered, retries == 0, held == nil, !readOnlyReturn, !recheckForm,
                  policy.visualOpening == nil, let trip, trip.requests < policy.requests else {
                throw SailError("这一步已发出，已阻止重复操作。请核对当前结果。")
            }
            automaticInputs.requestedObservation()
            if case .scroll = action {
                reconsiderView("上次同方向滚动后没有观察到移动。本次未再滚动。检查是否到底、列表未展开或滚动区域不对，改用其他入口。")
            } else {
                reconsiderView("之前已发出这一步，本次重复提议和后续步骤均未执行。核对当前结果，加载中先等待，已完成则继续剩余目标。不要重放原操作。")
            }
            if let target = action.point { crop = Patch(around: target, width: 0.29, height: 0.27) }
            return false
        }
        if policy.runsDirectly, fromModel, decision == .allow, typing == nil, !localReturn,
           !readOnlyReturn, !recheckForm, held == nil, policy.visualOpening == nil,
           (sequence?.count ?? 0) == 0, let point = action.point,
           let revisit = selectionTrail.returning(item, in: updated) {
            timing?.blockedReplay()
            guard case .inspect(let step) = revisit, retries == 0, let trip, trip.requests < policy.requests else {
                throw SailError("已多次回到同一选项，无法确认当前选择，已停止重复点按。")
            }
            reconsiderView("即将返回第 \(step) 步点过的控件，尚未再次点击。中间已滚动并点选。先看局部图、控件当前值、勾选或高亮。符合要求就继续剩余步骤，不为确认重开菜单。只在明确选错或已换成其他目标时再操作。")
            crop = Patch(around: point, width: 0.36, height: 0.32)
            return false
        }
        if repeats >= 2 && fromModel && lastInput == action && (sequence?.count ?? 0) == 0 {
            timing?.blockedReplay()
            throw SailError("同一操作反复没有效果，已停下。")
        }
        inserted = 0
        let spokenRemainder = spokenForm?.remainingLiteral(in: pending)
        let followup = pending.count == 2 && (trip?.steps.isEmpty == true || spokenRemainder != nil) ? pending[1] : nil
        writingNow =
            typing
            ?? TypingContinuation.beginning(
                goal: spokenRemainder ?? goal, item: item, at: updated, surface: surface,
                following: followup, proposed: scene)
        let startingEmpty: Bool
        if case .text(let literal) = action, typing == nil, pending.count > 1 || fromModel,
            updated.focus.textFocus == true, !updated.focus.secure, case .bounds = updated.focus.editorArea,
            (1...96).contains(literal.count), literal == literal.trimmed,
            !literal.contains(where: { $0.isNewline || $0 == "\t" }),
            let checker = surface as? any TextCursorChecking
        {
            startingEmpty = writingNow != nil || checker.insertionAtEnd(ofUTF16: 0, in: updated.focus)
            try check(token)
        } else {
            startingEmpty = false
        }
        // An invalidated stream may have closed during OCR, preview or
        // the last focus check. No key can be sent after that boundary.
        if stepStream?.hasIssue == true { timing?.end(.superseded); return false }
        if policy.continuousLive, applyAddition(token) { timing?.end(.superseded); return false }
        if let evidence = policy.evidence, let id = trip?.id, action.changesDesktop,
           held == nil, typing == nil, draftCompletion == nil, !surface.inputIsHeld {
            guard inputReadiness(evidence,task:id) == .ready,
                  session.conversation.inputSource(evidence,task:id) != nil else {
                throw SailError("语音要求已变化，未发出旧操作。")
            }
            if let question = session.entryQuestion {
                guard case .text = action, question.task == id, question.worker == token,
                      question.reply == evidence, question.matches(updated),
                      question.isCurrent(on:surface,now:uptime()) else {
                    throw SailError("原输入框已经变化，未写入更正内容。")
                }
            }
        }
        if let checkedInput {
            guard case .text(let value) = action, value.utf8.elementsEqual(checkedInput.value.utf8),
                  decision == .allow, let id = trip?.id, !item.needsPermission, !checkPrint, !checkSubmission,
                  validInput(checkedInput,scene:updated,task:id) else {
                throw SailError("核实过的输入位置已变化，未写入。")
            }
        }
        if copiedValue {
            guard case .text(let value) = action, !updated.focus.secure,
                  scene.monitor == updated.monitor, scene.focus.sameWindow(as:updated.focus),
                  scene.browserTitleID == updated.browserTitleID,
                  updated.words.contains(where:{ $0.text.utf8.elementsEqual(value.utf8) }) else {
                throw SailError("待复制的文字已无法在当前窗口核实，未输入。")
            }
        }
        let submittedValue = fieldVersion == nil ? nil : previousFields.onlyCompleteEntry(in:updated.focus)
        if checkSubmission {
            guard let id = trip?.id, session.actions.disposition(item,task:id,in:updated) == submission else {
                throw SailError("输入内容、焦点或页面已变化，未提交旧版本。")
            }
            if submission == .existing {
                guard ReceiptTarget(scene).matchesView(updated), scene.browserTitleID == updated.browserTitleID,
                      !updated.focus.secure, !updated.focus.isDesktop, updated.focus.window != 0,
                      scene.focus.field == updated.focus.field, scene.focus.textFocus == updated.focus.textFocus,
                      scene.focus.editorArea == updated.focus.editorArea else {
                    throw SailError("待提交的输入框已变化，未发出按键。")
                }
            }
            if let submittedValue, let reader = surface as? any OwnEntryChecking {
                switch reader.checkOwnEntry(submittedValue,in:updated.focus) {
                case .exact, .unavailable: break
                default: throw SailError("输入框与本次写入不一致，未提交旧内容。")
                }
            }
        }
        awaitingPartial = true
        // A preview precedes preflight and must not look like a delivered click.
        let cueOrigin = pointer?.flight?.from
        if let p = action.point, !directCursor {
            if case .click = action { pointer = PointerCue(monitor: scene.monitor, position: p) }
            else { pointer = PointerCue(monitor: scene.monitor, position: p, pressed: true) }
        }
        transition(.performing, action.label)
        try check(token)
        // Once transmission begins the old preview cannot be restored, even
        // if a handoff happens in the middle of the keyboard sequence.
        let resumingWindow = verifyAfterReturn != nil
        verifyAfterReturn = nil
        var searchClause: String?
        if let operation = liveOperation, operation.task == trip?.id {
            liveOperation = nil
            if addition != nil {
                awaitingPartial = false
                pending = []
                return false
            }
            let latest = policy.liveCommand?(operation.source) ?? .unavailable
            guard operation.command.canDispatch(latest, unresolved: unresolvedSpeech != nil) ||
                    (latest == .unavailable && canRetainOperation()),
                  operation.goal == trip?.goal, operation.command.instruction == pending.first,
                  operation.command.requiredBrowser.map({ (surface as? BrowserChecking)?.browserIsFrontmost($0) == true }) ?? true
            else {
                awaitingPartial = false
                throw SailError("语音或目标窗口已变化，未执行旧操作。")
            }
            if let clause = operation.command.completedSearchClause,
               let prior = operation.goal.range(of:operation.source,options:[.literal,.anchored,.backwards]) {
                searchClause = String(operation.goal[..<prior.lowerBound]) + clause
            }
        }
        if !fromModel, let browser = trip?.searchFocus, case .key(let chord) = action,
           chord.description == "command+l",
           (surface as? BrowserChecking)?.browserIsFrontmost(browser) != true {
            awaitingPartial = false
            throw SailError("前台浏览器已切换，未聚焦搜索栏。")
        }
        if case .webSearch = action, let inheritedBrowser, inheritedBrowser.task == trip?.id,
           (surface as? BrowserChecking)?.browserIsFrontmost(inheritedBrowser.app) != true {
            awaitingPartial = false
            throw SailError("前台浏览器已变更，未发出搜索。请说明要在哪个应用里搜索。")
        }
        // Capture the ordering at dispatch. The final packet can arrive
        // while the driver is still typing. Only record successful sends.
        let activationStart = action.opensApplication ? ProcessInfo.processInfo.systemUptime : nil
        try requireScope(deliveryItem,in:updated)
        stepStream?.beginDispatch()
        let streamed = action.changesDesktop && stepStream?.finished == false
        let beforeQuiet = action.changesDesktop && trip.map { speakingForTask?($0.id) == true } == true
        timing?.end()
        timing?.begin(.dispatch)
        let rangeMoment = rangeRoute == nil ? nil : InputMoment()
        var rangeResult: SliderRangeResult?
        var workspaceResult: WorkspaceResult?
        let previousDispatch = privateDispatch
        let previousFirst = firstDispatchAt
        let dispatchEvidence = policy.evidence
        var searchTargetLost = false
        var heardBeforePosting = false
        let sending: SpeechDispatch?
        if policy.continuousLive, let trip, (planner as? ModelPlanner)?.isPrivateSession == true {
            let moment = rangeMoment ?? InputMoment.tracking(action)
            let sent = SpeechDispatch(task: trip.id, worker: token, turn: dispatchTurn(for: trip.id),
                                      step: trip.steps.count + 1, moment: moment)
            if previousDispatch?.task != sent.task || previousDispatch?.turn != sent.turn || previousDispatch?.worker != token {
                firstDispatchAt = sent.began
            }
            let taskID = sent.task, owner = sent.turn, number = sent.step, kind = action.latencyKind
            let ledger = session.actions
            let proposal = session.plans.foreground
            try ledger.claim(sent,item:deliveryItem,scene:updated,intent:policy.evidence?.id,expected:fieldVersion)
            let actionID = sent.id
            moment?.onFirst = { [weak self] at in
                ledger.issued(actionID,at:at)
                self?.session.conversation.issued(actionID,task:taskID,evidence:dispatchEvidence)
                (self?.planner as? ModelPlanner)?.invalidatePreparation()
                if proposal?.worker == token, proposal?.step == number { proposal?.issued() }
                LatencyTrace.record(.dispatchReceipt,task:taskID,step:number,kind:kind)
                self?.onReceipt?(taskID, owner, at, false)
            }
            let stamp = session.revision, dispatchID = sent.id, dependency = InputDependency(action)
            let answering = session.entryQuestion
            // Revalidate after cursor travel, OCR, tab lookup and AX waits.
            // A retained prefix must have its own explicit step allowance.
            moment?.permitsFirstInput = { [weak self] in
                guard let self, self.run == token, self.trip?.id == taskID,
                      dispatchEvidence == nil || self.unresolvedSpeech == nil || earlyTarget?.protectsHead == true,
                      self.trip?.steps.count == number - 1, !self.stopAfterDispatch,
                      !self.holdingForSpeech, !self.awaitingSpeechRevision,
                      self.stepStream?.hasIssue != true else { return false }
                if let dispatchEvidence {
                    guard let bound = self.policy.evidence,
                          self.inputReadiness(bound,task:taskID) == .ready,
                          let source = self.session.conversation.inputSource(bound,task:taskID),
                          bound == dispatchEvidence ||
                            (!dispatchEvidence.requiresBoundaryCheck && dependency.allowsRetainedHead &&
                             self.addition?.retainedTarget != nil)
                    else { return false }
                    // Local voice may have resumed during pointer travel,
                    // even before a new transcript fragment arrives.
                    let state = self.policy.liveCommand?(source.trimmed)
                    if state == .awaitingTranscript {
                        heardBeforePosting = true
                        return false
                    }
                    if recheckBoundary, self.speakingForTask?(taskID) == true,
                       state != .ready { return false }
                }
                if let checkedInput, !self.validInput(checkedInput,scene:updated,task:taskID) { return false }
                if let answering {
                    guard let latest = self.session.entryQuestion, latest.reply == answering.reply,
                          latest.matches(updated), latest.isCurrent(on:self.surface,now:self.uptime()) else { return false }
                }
                if let proof = self.addition?.retainedTarget ?? earlyTarget {
                    guard proof.stillAuthorized?() != false else { return false }
                    if !proof.matches(deliveryItem,in:updated) {
                        searchTargetLost = proof.existingSearch
                        return false
                    }
                }
                return ledger.owns(actionID) && self.session.permits(dispatchID,revision:stamp,dependency:dependency)
            }
            privateDispatch = sent
            sending = sent
        } else { sending = nil }
        defer {
            if let sending {
                session.actions.close(sending.id)
                session.conversation.reconcile(sending.id,task:sending.task,evidence:dispatchEvidence,
                                               uncertain:session.actions.pending(sending.task))
            }
            if case .scroll = action, let sending, let moment = sending.moment {
                let receiver = moment.first == nil && moment.scrollReceiver == .ok
                    ? LatencyOutcome.failed : moment.scrollReceiver
                LatencyTrace.record(.scrollReceiver,outcome:receiver,
                                    task:sending.task,step:sending.step,kind:.scroll)
                moment.sameScrollPane = nil
                moment.readDisplacement = nil
            }
        }
        func withdrawDispatch() {
            guard let sending, run == sending.worker, trip?.id == sending.task,
                  privateDispatch?.id == sending.id else { return }
            privateDispatch = previousDispatch
            firstDispatchAt = previousFirst
        }
        do {
            try await InputMoment.$current.withValue(rangeMoment ?? sending?.moment) {
                if let (request,receiver) = rangeRoute {
                    do {
                        rangeResult = try await receiver.adjustRange(request,hint:action,in:updated) {
                            self.run == token && self.trip?.goal == goal && self.trip?.rangeVerified == false && self.trip?.viewRule == nil &&
                            self.addition == nil && self.unresolvedSpeech == nil && self.phase == .performing &&
                            !self.stopAfterDispatch && self.stepStream?.hasIssue != true &&
                            !self.awaitingSpeechRevision && !self.holdingForSpeech
                        }
                    } catch {
                        if rangeMoment?.first != nil { rangeResult = .unknown }
                        else {
                            try check(token)
                            withdrawDispatch()
                            timing?.end(.unverified)
                            awaitingPartial = false
                            trip?.execution?.close()
                            throw SailError(error.localizedDescription)
                        }
                    }
                    return
                }
                if action == .manageWorkspace {
                    guard directInput(), !rehearsal, !hintsOnly, addition == nil, sequence == nil,
                          pending.count == 1, trip?.steps.isEmpty == true, trip?.inspectionOnly == false,
                          let command = WorkspaceCommand(goal), let manager = surface as? any WorkspaceManaging,
                          !policy.continuousLive || command.permitsDispatch(policy.liveCommand?(goal)) || canRetainOperation(),
                          manager.supportsWorkspace(command) else {
                        throw SailError("未能将这次应用操作与当前完整要求对应，未发送。")
                    }
                    workspaceResult = try await manager.manage(command, in:updated) {
                        self.run == token && self.trip?.goal == goal && self.addition == nil &&
                            self.unresolvedSpeech == nil && self.phase == .performing
                    }
                    return
                }
                let moment = InputMoment.current
                if let version = fieldVersion, version == moment?.entryVersion {
                    moment?.submittingEntry = submittedValue
                }
                defer { moment?.submittingEntry = nil }
                try await surface.perform(deliveryItem, verified: updated) { [weak self] count in
                    guard let self, run == token else { return }
                    inserted = count
                }
            }
        } catch is InputMoment.Superseded {
            try check(token)
            guard sending?.moment?.first == nil else { throw SailError("输入已开始，正在核对实际结果。") }
            withdrawDispatch()
            timing?.end(.superseded)
            awaitingPartial = false
            // The speech fence may close between the preflight and key
            // down. Treat it like the same fence at the top of the loop.
            // Keep only the last proposal, never its lease or approval.
            // On wake the normal speech, target and value checks run again.
            if heardBeforePosting, !searchTargetLost, !stopAfterDispatch, !surface.inputIsHeld,
               let sending, session.actions.owns(sending.id), let fieldVersion,
               updated.editorWrite == fieldVersion, exactEntry, fromModel, decision == .allow,
               !item.needsPermission, pending.count == 1, stepStream?.finished != false,
               stepStream?.hasIssue != true, addition == nil, unresolvedSpeech == nil,
               let evidence = dispatchEvidence, evidence == self.policy.evidence,
               session.conversation.owns(evidence,task:sending.task),
               let source = session.conversation.inputSource(evidence,task:sending.task),
               self.policy.liveCommand?(source.trimmed) == .awaitingTranscript {
                releaseStream()
                basis = updated
                return false
            }
            trip?.execution?.close()
            releaseStream()
            pending = []
            sequence = nil
            basis = nil
            pointer = nil
            next = .observe
            // A lost search witness cannot degrade into an ordinary Return
            // after the next quiet timer. No key reached the driver.
            if searchTargetLost, addition == nil, let evidence = dispatchEvidence,
               evidence == policy.evidence, let task = trip?.id {
                session.conversation.lostTarget(evidence,task:task)
                throw SailError("输入目标已变化，未提交。请确认当前目标。")
            }
            if applyAddition(token) { return false }
            // The microphone can resume before the first new word arrives.
            // The old proposal is gone and no event was posted. Wait for a
            // new decision or an intact boundary before planning again.
            var resumedSpeech: SpeechRequest?
            if let evidence = dispatchEvidence,
               evidence == self.policy.evidence, let id = trip?.id, unresolvedSpeech == nil,
               session.conversation.owns(evidence, task:id),
               let source = session.conversation.inputSource(evidence,task:id) {
                let state = policy.liveCommand?(source.trimmed)
                if state == .awaitingTranscript ||
                   (recheckBoundary && speakingForTask?(id) == true && state == .listening) {
                    resumedSpeech = evidence
                }
            }
            // A transcript may arrive during this wait. Its own expiry
            // must be able to retire the worker before the final timeout.
            if let current = trip, unresolvedSpeech == current.id || resumedSpeech != nil {
                let resumed = try await awaitSpeech(token,message:"已撤回未发出的动作，正在核对最新语音。",
                                                    input:resumedSpeech)
                guard resumed else { throw SailError("未确认补充内容，旧动作没有发出。") }
                _ = applyAddition(token)
            }
            if let evidence = dispatchEvidence, evidence.requiresBoundaryCheck, evidence == self.policy.evidence,
               let id = trip?.id, inputReadiness(evidence,task:id) != .ready {
                throw SailError("输入前语音授权已失效，未发送预备操作。")
            }
            return false
        } catch let edge as ScrollBoundary {
            try check(token)
            awaitingPartial = false
            guard let sending, sending.issued == nil, sending.moment?.scrollReceiver == .paneBoundary,
                  case .scroll = action else { throw edge }
            withdrawDispatch()
            timing?.end(.paneBoundary)
            guard let current = trip, let scope = current.viewRule, scope.scope == .list,
                  listEvidence.owns(scope,task:current.id,in:updated), !listEvidence.terminal,
                  addition == nil, !surface.inputIsHeld, !stopAfterDispatch else { throw edge }
            // No wheel was posted. Give the planner one read-only summary
            // pass. Do not retry at a different pointer or replay the row.
            listEvidence.reachedBoundary()
            releaseStream()
            trip?.execution?.close()
            pending = []
            sequence = nil
            basis = nil
            pointer = nil
            nextCue = nil
            next = .observe
            fromModel = true
            feedback = edge.localizedDescription + "请按已核对的范围回答，说明缺失依据，不再操作。"
            return false
        } catch let error as ApplicationNotFound {
            // Resolution failed before NSWorkspace received anything. Only
            // this failure is safe to replan; an activation timeout is not.
            try check(token)
            withdrawDispatch()
            timing?.end(.missingApp)
            awaitingPartial = false
            trip?.execution?.close()
            guard case .launch = action, policy.continuousLive, policy.runsDirectly,
                  policy.visualOpening == nil, decision == .allow, !localReturn, !resumingWindow,
                  held == nil, sequence == nil, trip?.missingApplication == nil,
                  (planner as? ModelPlanner)?.isPrivateSession == true,
                  (trip?.requests ?? policy.requests) < policy.requests else { throw error }
            trip?.missingApplication = error.name
            trip?.liveOpening = nil
            trip?.searchFocus = nil
            openTurn = nil
            pending = []
            basis = nil
            fromModel = true
            next = .observe
            feedback = "未找到应用「\(error.name)」，没有执行。根据当前屏幕寻找其他入口或可用应用，不能重复同名启动。无法继续时说明缺少的条件。"
            return false
        } catch let error as ObstructedTarget {
            try check(token)
            // A pointer may already have gone down when a driver reports an
            // obstruction. Only a known pre-dispatch miss can be relocated.
            guard sending?.issued == nil, sending?.moment?.first == nil else { throw error }
            withdrawDispatch()
            switch error.reason {
            case .covered: timing?.end(.covered)
            case .missing: timing?.end(.missingWindow)
            case .outside: timing?.end(.outside)
            case .unresolved: timing?.end(.unverified)
            case .unknown: timing?.end(.blocked)
            }
            awaitingPartial = false
            trip?.execution?.close()
            let point: Spot, operation: String
            var relocatingScroll = false
            switch action {
            case .click(let target, _):
                trip?.blockedClick = error.reason
                point = target
                operation = "点击"
            case .hover(let target):
                guard !surface.inputIsHeld else { throw error }
                point = target
                operation = "移动鼠标"
            case .scroll(let lines,let target?):
                // Only a known pre-dispatch miss may trigger relocation.
                // A real window or tab change cannot inherit this plan.
                if let moment = sending?.moment, moment.scrollReceiver == .unverified {
                    switch error.reason {
                    case .covered: moment.scrollReceiver = .covered
                    case .outside: moment.scrollReceiver = .outside
                    case .missing: moment.scrollReceiver = .missingWindow
                    default: break
                    }
                }
                guard let sending, sending.moment != nil, sending.issued == nil,
                      !surface.inputIsHeld, retries == 0, !stopAfterDispatch, !item.needsPermission,
                      policy.continuousLive, policy.runsDirectly,
                      fromModel || SpeechSyntax.satisfiedByScroll(goal,lines:lines) else { throw error }
                let live = try await observe(.image, token, confirmingWith:surface as? any SettlingSurface)
                guard live.canKeepCue(from:updated), live.windowBounds == updated.windowBounds,
                      live.browserTitleID == updated.browserTitleID, !live.focus.secure,
                      addition == nil, unresolvedSpeech == nil, trip?.goal == goal else { throw error }
                scrollRecovery = ScrollRecovery(run:token,goal:goal,place:AttemptMemory.Place(live),
                                                window:live.windowBounds,point:target,lines:lines)
                relocatingScroll = true
                point = target
                operation = "滚动"
            default: throw error
            }
            // No press was sent. Obtain one fresh proposal, never
            // replay the old coordinates or transfer a manual approval.
            guard policy.visualOpening == nil, fromModel || relocatingScroll, decision == .allow, policy.runsDirectly,
                  (planner as? ModelPlanner)?.isPrivateSession == true, retries == 0, held == nil,
                  inserted == 0, !checkPrint, !localReturn, !resumingWindow, spokenForm == nil,
                  draftCompletion == nil, typing == nil, !readOnlyReturn, trip?.checkingPosition != true,
                  (trip?.requests ?? policy.requests) < policy.requests else { throw error }
            releaseStream()
            sequence = nil
            trip?.execution?.close()
            feedback = "坐标 \(ModelRequest.coord(point)) 没有发出\(operation)。" + error.reason.rawValue
            if relocatingScroll {
                fromModel = true
                feedback += " 保持原目标和方向，依据新画面重定位同一列表的可滚动正文，避开浮层、固定栏和原落点。无法确认时说明原因。"
            } else if updated.monitor.position(point).y - updated.monitor.bounds.minY < 44 {
                feedback += " 顶部目标未能核对为前台应用菜单项。请核对应用状态，改用已确认的窗口操作或可见控件，不要重试同一位置。"
            } else {
                feedback += " 根据最新画面重新找入口，不要重复原位置。"
            }
            retries += 1
            pending = []
            pointer = nil
            nextCue = nil
            next = .observe
            basis = nil
            return false
        }
        try check(token)
        timing?.end()
        awaitingPartial = false
        if let sending {
            if sending.moment == nil {
                session.actions.issued(sending.id,at:sending.began)
                session.conversation.issued(sending.id,task:sending.task,evidence:dispatchEvidence)
            }
            session.actions.delivered(sending.id,item:deliveryItem,scene:updated)
        }
        if let sending, sending.moment == nil, action.opensApplication {
            LatencyTrace.record(.dispatchReceipt,task:sending.task,step:sending.step,kind:action.latencyKind)
            onReceipt?(sending.task,sending.turn,uptime(),false)
        }
        if case .scroll = action { scrollRecovery = nil }
        else if action.changesDesktop { scrollPath = ScrollPath() }
        if let result = rangeResult {
            let issued = rangeMoment?.first != nil
            if !issued { withdrawDispatch() }
            if issued, result.verified, let sending {
                session.actions.observed(sending.id)
                onReceipt?(sending.task, sending.turn, uptime(), true)
            }
            if issued {
                if let receipt = trip?.execution?.record(.sent) {
                    trip?.execution?.observed(receipt,changed:result.verified)
                }
                trip?.speechCoverage.delivered(goal,step:(trip?.steps.count ?? 0)+1,launching:nil)
                automaticInputs.delivered(item,in:updated,proposed:scene)
                inputRun.sent(item,in:updated,roster:nil)
            }
            LatencyTrace.record(.inputVerified,outcome:result.verified ? .ok : (result == .unchanged ? .unchanged : .unverified),
                                task:trip?.id,step:(trip?.steps.count ?? 0)+1,
                                kind:issued ? (rangeMoment?.first?.kind == .control ? .native : .drag) : .observe)
            releaseStream()
            sequence = nil
            pointer = nil
            pending = Array(pending.prefix(1))
            basis = nil
            trip?.execution?.close()
            trip?.rangeVerified = result.verified
            feedback = result.detail
            record("核对滑杆",symbol:"slider.horizontal.3",detail:result.detail,streamed:issued && streamed,
                   beforeQuiet:issued && beforeQuiet,delivery:issued ? (result.verified ? .desktop : .unverified) : .observation)
            guard result.verified else { throw SailError(result.detail) }
            next = .complete
            fromModel = false
            return true
        }
        if let result = workspaceResult {
            let verified = result.count > 0 && result.completed == result.count
            if result.sent == 0 { withdrawDispatch() }
            if result.sent > 0 {
                trip?.execution?.record(.sent)
                trip?.speechCoverage.delivered(goal,step:1,launching:nil)
            }
            record(action.label, symbol:action.icon, detail:result.detail,
                   delivery:result.sent == 0 ? .observation : (verified ? .desktop : .unverified))
            feedback = result.detail
            basis = nil
            deliveryFocus = nil
            windowBookmark = nil
            next = .complete
            fromModel = false
            guard verified else { throw SailError(result.detail) }
            if let sending { session.actions.observed(sending.id) }
            return true
        }
        if policy.runsDirectly {
            automaticInputs.delivered(item, in: updated, proposed: scene)
            inputRun.sent(item, in: updated, roster:roster)
            if let sending, sending.worker == token, sending.task == trip?.id,
               privateDispatch?.id == sending.id, decision == .allow, !Boundary.sensitive(goal),
               !checkPrint, !recheckForm, !localReturn, !readOnlyReturn, !resumingWindow,
               !surface.inputIsHeld, held == nil, policy.visualOpening == nil {
                privateDispatch?.receipt = SpeechDispatch.NavigationReceipt(item, in: updated)
            }
        }
        if case .click = action {
            trip?.blockedClick = nil
            if case .sort = trip?.viewRule?.scope { trip?.selectedSort = true }
            if trip?.viewRule?.scope == .openMarked { trip?.markedTarget = nil; markOrigin = nil }
        }
        if case .webSearch(let search) = action, let planner {
            inheritedBrowser = nil
            launchedBrowser = nil
            searchOwner = planner
            recentSearch = (search.query, policy.displayID, uptime() + 120)
        } else if case .launch(let name) = action, let browser = BrowserSearch.Browser.exactName(name),
                  let model = planner as? ModelPlanner, model.isPrivateSession {
            recentSearch = nil
            searchOwner = model
            launchedBrowser = (browser, policy.displayID, uptime() + 120)
        } else if recentSearch != nil || launchedBrowser != nil {
            endConversation()
        }
        let completedTyping = typing
        let deliveredCharacters = completedTyping == nil ? inserted : 0
        writingNow = nil
        typing = nil
        draftCompletion = nil
        inserted = 0
        awaitingScreenAfterInput = true
        localReturn = false
        // Keeping an editor active while ticking a flag must not discard
        // the submitted draft. It must be checked again on a later return.
        let editContinues =
            updated.focus.textFocus == true && updated.focus.field != nil
            && deliveryFocus?.field == updated.focus.field
            && deliveryFocus?.sameWindow(as: updated.focus) == true
        identifyWindow(updated.focus, on: updated.monitor.id)
        remainingLabel = nil
        issuedLastControl = false
        if policy.continuousLive, let current = trip {
            let seen: String
            if case .launch = action, current.steps.isEmpty, let opening = current.liveOpening,
               current.goal.hasPrefix(opening.prefix) { seen = opening.prefix }
            else if case .webSearch = action, let searchClause {
                seen = searchClause
                self.trip?.speechCoverage.accepted(searchClause, steps:current.steps.count)
            }
            else if item.requiresNativePress, let press = ClickAlignment.openingPress(current),
                    press.button.normalized == item.target?.normalized { seen = press.spokenThrough }
            else { seen = current.goal }
            let launched:String?
            if case .launch(let name) = action { launched = name } else { launched = nil }
            self.trip?.speechCoverage.delivered(seen,step:current.steps.count+1,launching:launched)
            if policy.runsDirectly { liveEntries.delivered(action,in:updated) }
            if case .text = action {
                speechControls.removeAll()
                fencedSpeechControls.removeAll()
            }
        }
        if !enteredTexts.isEmpty {
            let receipts = SubmissionReceipt.attempted(item, current: scene, original: sequence?.original)
            sentControls.formUnion(receipts)
            if policy.continuousLive { speechControls.formUnion(receipts) }
            if fromModel, pending.count == 1, let trip {
                issuedLastControl = receipts.contains { $0.isFinal(in: trip.goal) }
            }
        }
        if case .text(let value) = action {
            let whole = (completedTyping?.prefix ?? "") + value
            lastEntry = whole
            previousFields.record(whole, at: updated.focus, startedEmpty: startingEmpty || completedTyping != nil)
            if let sending, privateDispatch?.id == sending.id, completedTyping == nil,
               startingEmpty, previousFields.onlyCompleteEntry(in:updated.focus) == whole {
                privateDispatch?.writtenField = (updated.monitor.id,updated.browserTitleID,updated.focus)
            }
            enteredTexts.insert(whole)
            if let target = completedTyping?.completion {
                // Recreate only the user-named locator. This is a second
                // checkpoint, also if the previous approval was interrupted.
                draftCompletion = target
                pending.append(target.plan)
                basis = nil
            }
            if !policy.preferPlanner, let trip, let chain = sequence, pending.count == 2 {
                remainingLabel = FinalLabel.extract(from: pending[1], goal: trip.goal, scene: chain.original)
            }
        } else if !editContinues {
            lastEntry = nil
        } else {
            switch action {
            case .click, .modifiedClick, .scroll, .hover: break
            default: lastEntry = nil
            }
        }
        if case .sustain(let input) = action { try guardHeldInput(input, token: token) }
        landedCue = nil
        if policy.continuousLive, policy.runsDirectly, policy.cadence.pipeline,
           let point = action.point, let trip {
            let segment: (Spot?, Spot)
            if case .drag(let start, let end) = action { segment = (start, end) }
            else { segment = (cueOrigin, point) }
            landedCue = (updated.monitor, segment.0, segment.1, trip.steps.count + 1, ProcessInfo.processInfo.systemUptime)
        }
        pointer = nil
        let description =
            item.target.map { target in
                if case .click(_, let how) = action { return how.title + "「" + target + "」" }
                return action.label
            } ?? action.label
        if fromModel, (planner as? ModelPlanner)?.isPrivateSession == true, case .click = action,
           let goal = trip?.goal, let position = ScreenReference.position(in:goal) {
            trip?.issuedPosition = position
        }
        stepStream?.record(action)
        incompleteRow = nil
        collectSteps()
        let delivered = trip?.execution?.record(.sent)
        var outcome = rehearsal ? "在练习区操作" : "已发出操作"
        if delivered != nil, !rehearsal, fromModel, let reply = trip?.execution?.reply,
           case .click(let point, let kind) = action,
           let count = trip?.clicks.record(point, kind:kind, reply:reply, on:updated.monitor, in:updated.focus) {
            outcome = "本任务在此窗口同一位置附近已执行「\(kind.title)」\(count) 次，请核对是否有进展。"
        }
        if policy.runsDirectly, selectionTrail.delivered(item, in: updated, step: (trip?.steps.count ?? 0) + 1) {
            outcome += "。滚动后已点按，先核对当前选中值；若已满足要求，继续剩余步骤，勿重选。"
        }
        let batchID = trip?.execution?.reply
        trip?.progressInterval.delivered(reply:batchID)
        record(description, symbol: action.icon, detail: outcome, streamed:streamed,beforeQuiet:beforeQuiet,delivery:.desktop)
        try check(token)
        if policy.continuousLive, case .text = action, case .key(let chord) = lastInput,
           chord.focusesBrowserAddress, BrowserNavigation.supports(updated.focus.bundle), completedTyping == nil, startingEmpty {
            let step = trip?.steps.last?.id
            trip?.addressEntryStep = step
        }
        if !rehearsal, !resumingWindow, decision == .allow, held == nil, !surface.inputIsHeld,
           !hintsOnly, !readOnlyReturn, spokenForm == nil {
            let duration = activationStart.map { ProcessInfo.processInfo.systemUptime - $0 } ?? 0
            settlingHistory.dispatched(action, in: updated, run: token, policy: policy, elapsed: duration)
        }
        if action.opensApplication {
            // The old window cannot become a resume point for the app being opened.
            deliveryFocus = nil
            deliveryScreen = policy.continuousLive ? updated.monitor.id : nil
            windowBookmark = nil
            basis = nil
            if case .webSearch = action, let sent = sending, let moment = sent.moment,
               moment.first != nil || moment.searchLanding != nil {
                // Browser acceptance proves dispatch only. A missing probe
                // leaves an uncertain receipt, just like a pending result.
                transition(.waiting,"已发出搜索，正在核对结果页。")
                let landing = try await moment.reviewSearch {
                    self.run == token && self.trip?.id == sent.task && self.privateDispatch?.id == sent.id &&
                    self.unresolvedSpeech == nil && self.addition == nil && self.policy.evidence == dispatchEvidence &&
                    !self.surface.inputIsHeld && !self.stopAfterDispatch
                }
                try check(token)
                switch landing {
                case .redirectLoop:
                    throw SailError("搜索页反复重定向，未显示结果。可在设置中选择其他搜索服务，未自动重试。")
                case .pending, nil:
                    throw SailError("已向浏览器发送搜索，尚未核实结果页。未重复提交。")
                case .results: break
                }
            }
            if let sending { session.actions.observed(sending.id) }
            if fromModel {
                if case .webSearch = action {
                    feedback = "搜索请求已处理。依据当前结果页完成未做的后续要求，不要重复搜索或另开相同页面。"
                } else { feedback = "应用已启动，依据新窗口重新规划。" }
                pending = Array(pending.prefix(1))
                next = .observe
            }
            return true
        }
        // Only the passive visual cursor can move ahead. Its destination is checked
        // against the next fresh observation before any input is sent.
        if policy.cadence.pipeline, sequence != nil, pending.count > 1,
            case .direct(let nextStep) = pending[1], let point = nextStep.action.point
        {
            startCue(point, on: scene.monitor, following: true)
        }
        transition(.waiting, "正在检查操作结果")
        timing?.begin(.settling)
        var after:Snapshot
        var verifiedSubmission = false
        if checkSubmission, let sending, let at = sending.issued, let posted = sending.moment?.posted,
           session.actions.submitted(sending.id), !rehearsal, !resumingWindow, policy.runsDirectly,
           surface is any SettlingSurface {
            // A field submission has its own read-only path. A brief capture
            // failure must not park the goal or recreate the submission.
            let review = ReceiptReview(issued:at,baseline:updated)
            if let result = try await reviewSubmission(review,posted:posted,value:submittedValue,
                                                       dispatch:sending,evidence:dispatchEvidence,token:token) {
                after = result.frame
                verifiedSubmission = true
                // Keep the versioned receipt and input fences. A new form
                // cannot include fields from a completed submission.
                previousFields = DraftFields()
                lastEntry = nil
                // Coordinates and streaming steps predate the navigation.
                releaseStream()
                sequence = nil
                if pending.count > 1 { next = .observe }
                else if result.fulfilled { next = .complete }
                pending = Array(pending.prefix(1))
                basis = nil
                viewCache = nil
                feedback = "已核对本次提交对应的结果。不得重复该提交。仅在新画面确认后处理剩余要求。"
            } else {
                try check(token)
                timing?.end(.uncertain)
                releaseStream()
                sequence = nil
                viewCache = nil
                awaitingScreenAfterInput = false
                if let delivered { trip?.execution?.uncertain(delivered) }
                if let index = trip?.steps.indices.last { trip?.steps[index].delivery = .unverified }
                throw SailError("已发出提交，尚未确认结果。已保留任务记录，未重复提交。")
            }
        } else {
            after = try await settle(updated, token: token, following: action,
                                     canAdapt: !resumingWindow && decision == .allow,
                                     destination: sending?.moment?.createdWindow ?? item.destinationWindow, delivered: deliveredCharacters)
        }
        try check(token)
        if policy.continuousLive, closes, !updated.focus.sameWindow(as:after.focus),
           !BrowserNavigation.supports(after.focus.bundle) {
            departedBrowser = (updated.monitor.id,uptime())
        } else if action.changesDesktop { departedBrowser = nil }
        var scrollAdvanced = false
        var scrollOffset:Double?
        if case .scroll(let lines,let point) = action, policy.runsDirectly {
            let moment = sending?.moment
            let pane = moment?.scrollPane ?? ScrollContent.neighborhood(
                updated.visibleWindowPatch ?? .full, at: point ?? updated.scrollAnchor ?? Spot(0.5,0.5),
                sample: updated.sample)
            // A composited list or its AX bar can settle after the first
            // stable image. Give a delayed compositor a bounded read-only
            // recovery window. Only the final sample enters the history.
            let delays: [Duration] = [.milliseconds(140), .milliseconds(280)]
            for pass in 0...delays.count {
                guard after.canKeepCue(from:updated), after.browserTitleID == updated.browserTitleID,
                      after.windowBounds == updated.windowBounds, !after.focus.secure else {
                    moment?.scrollReceiver = .pageChanged
                    break
                }
                guard moment?.sameScrollPane?() != false else {
                    moment?.scrollReceiver = .paneChanged
                    break
                }
                scrollOffset = moment?.readDisplacement?()
                var history = trip?.attempts ?? AttemptMemory()
                scrollAdvanced = history.scroll(lines,at:point,from:updated,to:after,pane:pane,offset:scrollOffset)
                if scrollAdvanced || pass == delays.count || (scrollOffset ?? 0) != 0 ||
                    unresolvedSpeech != nil || holdingForSpeech ||
                    sending?.issued == nil || addition != nil || stopAfterDispatch || surface.inputIsHeld ||
                    !(surface is any SettlingSurface) {
                    trip?.attempts = history
                    break
                }
                let start = ContinuousClock.now
                try await Task.sleep(for:delays[pass])
                try check(token)
                after = try await observe(.image,token,confirmingWith:surface as? any SettlingSurface)
                LatencyTrace.record(.scrollRecheck,LatencyTrace.ms(since:start),
                                    task:sending?.task,step:sending?.step,kind:.scroll)
            }
            let opposite = (scrollOffset ?? 0) * Double(lines.signum()) > 0
            LatencyTrace.record(scrollOffset == nil ? .scrollContent : .scrollOffset,
                                outcome:scrollAdvanced ? .ok : opposite ? .opposite : .unchanged,
                                task:sending?.task,step:sending?.step,kind:.scroll)
        }
        if case .scroll = action, policy.runsDirectly,
           !after.canKeepCue(from:updated) || after.browserTitleID != updated.browserTitleID ||
           after.windowBounds != updated.windowBounds || after.focus.secure ||
           sending?.moment?.scrollReceiver == .paneChanged {
            timing?.end(.unverified)
            releaseStream()
            sequence = nil
            viewCache = nil
            if let delivered { trip?.execution?.observed(delivered, changed:false) }
            throw SailError("滚动后接收窗口、焦点或页面已变化，未继续旧页面的步骤。")
        }
        // An activation can pass through a windowless frame. Separate the
        // dispatch receipt from deciding where the next plan may start.
        // Never send the rest of the old row to a newly activated app.
        var freshActivation = false
        if let created = sending?.moment?.createdWindow {
            guard after.focus.window == created, after.focus.process == updated.focus.process,
                  after.focus.launched == updated.focus.launched, after.focus.bundle == updated.focus.bundle,
                  after.monitor == updated.monitor, !after.focus.secure else {
                throw SailError("刚创建的窗口已不在前台，未继续输入。")
            }
            freshActivation = true
        }
        if case .click(let point,.single) = action, let sending, privateDispatch?.id == sending.id,
           policy.runsDirectly, fromModel, policy.visualOpening == nil, decision == .allow,
           !item.needsPermission, !checkPrint, !checkSubmission, !resumingWindow, !readOnlyReturn,
           !recheckForm, !surface.inputIsHeld, held == nil, spokenForm == nil, !stopAfterDispatch,
           !Boundary.sensitive(goal), !updated.focus.secure, !Boundary.restricted(updated.focus.bundle),
           !updated.focus.sameWindow(as:after.focus), after.monitor == updated.monitor,
           after.monitors == updated.monitors, !after.focus.secure, !Boundary.restricted(after.focus.bundle) {
            let exterior = updated.windowBounds?.contains(updated.monitor.position(point)) == false
            let opening = LiveOpening.namedDestination(RequestContinuity.latest(goal)) != nil
            let expected = item.destinationWindow != nil && item.destinationWindow == after.focus.window
            if exterior || opening || expected || updated.focus.isDesktop || after.focus.window == 0 {
                for _ in 0..<2 {
                    if after.focus.window == 0 || after.focus.isDesktop {
                        try await Task.sleep(for:.milliseconds(90))
                    }
                    let fresh = try await observe(.image, token, confirmingWith:surface as? any SettlingSurface)
                    try check(token)
                    guard fresh.monitor == updated.monitor, fresh.monitors == updated.monitors,
                          !fresh.focus.secure, !Boundary.restricted(fresh.focus.bundle),
                          !surface.inputIsHeld, !stopAfterDispatch else {
                        throw SailError("窗口环境已变化，已停止旧窗口的后续操作。")
                    }
                    let stable = fresh.focus.sameWindow(as:after.focus)
                    after = fresh
                    if stable, fresh.focus.process > 0, fresh.focus.window != 0, !fresh.focus.isDesktop {
                        freshActivation = (exterior || opening || updated.focus.isDesktop ||
                            item.destinationWindow == fresh.focus.window) &&
                            (item.destinationWindow == nil || item.destinationWindow == fresh.focus.window)
                        break
                    }
                }
            }
        }
        // A slow web view can paint after settle() returns a stable pair.
        // Reobserve only. Never synthesize another press for a missing receipt.
        if case .click(let point,.single) = action, !verifiedSubmission, let sending, sending.issued != nil,
           policy.continuousLive, policy.runsDirectly, decision == .allow, !item.needsPermission,
           !resumingWindow, !stopAfterDispatch, addition == nil, unresolvedSpeech == nil,
           !surface.inputIsHeld, let observer = surface as? any SettlingSurface,
           after.canKeepCue(from:updated), !after.focus.secure, after.browserTitleID == updated.browserTitleID,
           !SpeechDispatch.ClickEffect.inspect(point,before:updated,after:after,
                    sceneChanged:after.significantlyDiffers(from:updated)).observed {
            try await Task.sleep(for:.milliseconds(180))
            try check(token)
            if addition == nil, !stopAfterDispatch, unresolvedSpeech == nil {
                let sample = try await observe(.image,token,confirmingWith:observer)
                try check(token)
                guard sample.monitor == updated.monitor, sample.monitors == updated.monitors,
                      !sample.focus.secure, !Boundary.restricted(sample.focus.bundle) else {
                    throw SailError("点击后的界面已改变，未继续旧步骤。")
                }
                after = sample
            }
        }
        var clickEffect:SpeechDispatch.ClickEffect?
        let sceneChanged = after.significantlyDiffers(from:updated)
        // A single spoken turn can contain both navigation and a read-only
        // suffix. Arm its scope only after a submitted navigation has evidence.
        if sceneChanged && trip?.viewRule == nil && policy.runsDirectly,
           let tail = ViewRequirement.afterSubmission(goal,action:action) {
            trip?.resumedComparison = tail
            releaseStream()
            pending = Array(pending.prefix(1))
            sequence = nil
            next = .observe
        }
        if case .click(let point,.single) = action, let sending,
           privateDispatch?.id == sending.id, !resumingWindow, decision == .allow,
           !item.needsPermission, !checkPrint, !checkSubmission, !after.focus.secure {
            let evidence = SpeechDispatch.ClickEffect.inspect(point,before:updated,after:after,sceneChanged:sceneChanged)
            clickEffect = evidence
            privateDispatch?.clickEffect = evidence
            if evidence == .editor, let request = dispatchEvidence, request == policy.evidence,
               request.revisedOpening, request.purpose == .extend, request.step == 0,
               request.task == sending.task, request.turn == sending.turn, sending.step == 1,
               sending.issued != nil, request.correctionStart == nil, !request.checksPause,
               after.focus.field != nil, !Boundary.sensitive(goal), unresolvedSpeech == nil,
               addition == nil || (addition?.worker == token && addition?.retainedTarget != nil) {
                session.plans.valuePreparation = (request,ReceiptTarget(after),after.browserTitleID,sending.step)
            } else if evidence == .editor, let request = dispatchEvidence,
                      request.turn == sending.turn, sending.issued != nil,
                      after.focus.field != nil, !after.focus.secure, !Boundary.sensitive(goal) {
                privateDispatch?.readingTarget = (ReceiptTarget(after),after.browserTitleID)
            }
            if evidence == .editor, let request = dispatchEvidence, request.editorOnly,
               sending.issued != nil, sending.step == 1, request.turn == sending.turn,
               let editor = EmptyEditor(scene:after,surface:surface) {
                privateDispatch?.emptyOpening = (request,editor)
            }
            if evidence == .editor, policy.evidence?.purpose == .repair,
               let editor = EmptyEditor(scene:after,surface:surface),
               let target = (surface as? any EditableTargetChecking)?.editableTarget(at:point,in:after) {
                privateDispatch?.focusedEditor = .init(editor:editor,sameElement:target)
            }
            if policy.continuousLive, evidence == .page || evidence == .window {
                privateDispatch?.enteredPage = SearchSurface.Page(after)
            }
            if evidence == .page || evidence == .window, let goal = trip?.speechCoverage.acted,
               let completed = PlanningFocus.navigation(goal) {
                trip?.speechCoverage.observedNavigation = completed
            }
            if evidence.observed {
                privateDispatch?.clickedName = item.requiresNativePress ? item.target?.normalized :
                    updated.controlName(at:point,proposed:scene)
            }
        }
        let effect = ActionEvidence.inspect(action,before:updated,after:after,redraw:sceneChanged,click:clickEffect)
        if !rehearsal, let count = trip?.steps.count {
            trip?.lastEffect = ActionEvidence(step:count,kind:action.latencyKind,change:effect)
        }
        let crossed = !after.focus.sameWindow(as:updated.focus) || updated.monitor != after.monitor
        if crossed, (sequence != nil && (pending.count > 1 || stepStream != nil)) || freshActivation {
            timing?.end()
            // A click can legitimately open another window. Retire the entire
            // old row, including not-yet-arrived steps, before replanning.
            let sameApp = after.focus.process == updated.focus.process && after.focus.bundle == updated.focus.bundle
                && after.focus.launched == updated.focus.launched
            let desktopClick: Bool
            if case .click = action { desktopClick = policy.continuousLive && updated.focus.isDesktop }
            else { desktopClick = false }
            guard policy.runsDirectly, fromModel, policy.visualOpening == nil,
                  !resumingWindow, !readOnlyReturn, spokenForm == nil, held == nil,
                  after.monitor == updated.monitor, after.monitors == updated.monitors,
                  sameApp || desktopClick || freshActivation, after.focus.window != 0,
                  !after.focus.secure, !Boundary.restricted(after.focus.bundle)
            else { throw SailError("操作中窗口已切换，已暂停剩余步骤。") }
            incompleteRow = (token, stepStream?.delivered ?? [action])
            releaseStream()
            priorText.formUnion(enteredTexts)
            priorControls.formUnion(sentControls)
            if let delivered { trip?.execution?.observed(delivered, changed: true) }
            if let sending { session.actions.observed(sending.id) }
            automaticInputs.observed(action, changed:true, after:after)
            trip?.execution?.close()
            feedback = "操作已发出，新窗口已出现。旧窗口的后续动作已丢弃，请按新画面继续，不要重复已完成的步骤。"
            if clickEffect == .inconclusive {
                feedback += "应用切换不能证明已完成目标，先根据新画面核对，不得重放刚才的点击。"
            }
            pending = Array(pending.prefix(1))
            sequence = nil
            basis = nil
            nextCue = nil
            pointer = nil
            next = .observe
            identifyWindow(after.focus, on: after.monitor.id)
            lastInput = action
            return true
        }
        sequence?.delivered(after, at: policy.runsDirectly && policy.cadence.pipeline ? action.point : nil, item: item)
        // Two tabs can have nearly identical pixels. A different known
        // title is also evidence of navigation, never permission to repeat.
        let changedTab = item.closesBrowserTab(in: updated.focus.bundle) &&
            updated.browserTitleID != nil && after.browserTitleID != nil &&
            after.browserTitleID != updated.browserTitleID
        if closes, let sending, privateDispatch?.id == sending.id, decision == .allow, fromModel,
           !checkPrint, !checkSubmission, !resumingWindow, !recheckForm, !localReturn, !readOnlyReturn,
           !Boundary.sensitive(goal), policy.runsDirectly {
            privateDispatch?.tabChange = ObservedTabChange(item,before:updated,after:after,observedAt:uptime())
        }
        // A broad redraw still invalidates screen assumptions. Only
        // target-specific evidence can consume a later spoken reminder.
        var changed = verifiedSubmission || changedTab || sceneChanged || clickEffect?.observed == true ||
            (effect != .unchanged && effect != .unknown)
        if case .scroll(let lines,_) = action, policy.runsDirectly {
            changed = scrollAdvanced
            LatencyTrace.record(.scrollProgress,outcome:changed ? .ok : .unchanged,
                                task:trip?.id,step:trip?.steps.count,kind:.scroll)
            if !changed {
                // Neither a redraw nor a prior winner can satisfy a request
                // to inspect additional content. Never retry uncertain input.
                releaseStream()
                sequence = nil
                viewCache = nil
                timing?.end(.unchanged)
                if policy.runsDirectly { automaticInputs.observed(action,changed:false,after:after) }
                if let delivered { trip?.execution?.observed(delivered,changed:false) }
                if let offset = scrollOffset, offset != 0 { throw SailError("列表位移证据不一致，已停止后续步骤。") }
                throw SailError("已发出滚动，未确认目标区域前进，未重复输入或使用旧画面。")
            }
            if let sending, let evidence = dispatchEvidence, policy.keepPictures, policy.continuousLive,
               fromModel, !rehearsal, !readOnlyReturn, !localReturn, sending.task == trip?.id {
                scrollPath.advanced(task:sending.task,evidence:evidence,pane:sending.moment?.scrollPane,
                                    from:updated,to:after)
            } else { scrollPath = ScrollPath() }
            if let current = trip, let scope = current.viewRule, scope.scope == .list,
               listEvidence.owns(scope,task:current.id,in:updated) {
                listEvidence.moved(in:sending?.moment?.scrollPane,range:sending?.moment?.scrollRange,
                                   offset:scrollOffset)
            }
            if policy.continuousLive, SpeechSyntax.satisfiedByScroll(goal,lines:lines) {
                trip?.speechCoverage.observedNavigation = goal
            }
            if fromModel, policy.continuousLive, trip?.goal == goal,
               trip?.viewRule == nil, addition == nil, pendingInspection == nil,
               SpeechSyntax.satisfiedByScroll(goal,lines:lines) {
                // A wheel receipt exhausts a single movement request, even
                // when the planner streamed more steps on the old frame.
                releaseStream()
                sequence = nil
                pending = Array(pending.prefix(1))
                next = .complete
            }
        }
        if let sending, sending.issued != nil {
            let verified: Bool
            switch action {
            case .scroll: verified = changed
            case .click: verified = verifiedSubmission || clickEffect?.observed == true
            default: verified = verifiedSubmission || changedTab || (action.opensApplication && effect == .application)
            }
            if verified { session.actions.observed(sending.id) }
            else if !checkSubmission { session.actions.acknowledged(sending.id) }
            if verified { onReceipt?(sending.task,sending.turn,uptime(),true) }
        }
        if let clickEffect {
            LatencyTrace.record(.inputVerified,outcome:clickEffect.observed ? .ok : .unverified,
                                task:trip?.id,step:trip?.steps.count,kind:.click)
        }
        timing?.end(changed ? .ok : .unchanged)
        if policy.runsDirectly { automaticInputs.observed(action, changed: changed, after: after) }
        if let delivered { trip?.execution?.observed(delivered, changed:changed) }
        if !changed {
            repeats = action == lastInput ? repeats + 1 : 1
            if fromModel {
                feedback = "没有观察到明显变化，先检查实际结果。相同操作连续无明显效果 \(repeats) 次。"
                if let p = action.point { crop = Patch(around: p, width: 0.29, height: 0.27) }
            }
        } else {
            repeats = 0
        }
        lastInput = action
        return true
    }
}

extension Navigator {
    private func waitForInput(_ token: UUID) async throws {
        try check(token)
        try await surface.awaitNeutralInput()
    }

    private func samplingCadence(for scene: Snapshot) -> Cadence {
        let rate = (surface as? any AdaptiveCaptureSurface)?.activeBurstRate(for: scene.monitor.id)
        return policy.cadence.sampling(at: rate)
    }

    private func reviewSubmission(_ review:ReceiptReview, posted:Date, value:String?,
                                  dispatch:SpeechDispatch, evidence:SpeechRequest?, token:UUID) async throws
        -> (frame:Snapshot, fulfilled:Bool)? {
        let start = ContinuousClock.now
        // The receipt belongs to the already posted action. An incoming
        // addendum neither changes its goal nor cancels a read-only check.
        guard let issued = trip, issued.id == dispatch.task else { throw CancellationError() }
        let events = ReceiptReview.Events()
        (planner as? ModelPlanner)?.subscribe(events)
        var passive = false
        // A suffix queued behind this key shares its receipt. The passive
        // window may consume frames but never start another desktop action.
        func sameSubmission() -> Bool {
            guard !holdingForSpeech, !awaitingSpeechRevision, trip?.steps.count == issued.steps.count else { return false }
            if unresolvedSpeech == nil, addition == nil { return true }
            guard let evidence, let latest = policy.evidence, dispatch.turn == evidence.turn,
                  latest.turn == evidence.turn, latest.id == evidence.id, latest.revision >= evidence.revision,
                  latest.correctionStart == nil, latest.purpose != .repair,
                  unresolvedSpeech == nil || (unresolvedSpeech == issued.id && unreviewedTurn == evidence.turn)
            else { return false }
            guard let addition else { return true }
            return addition.worker == token && addition.task == issued.id && addition.priorTurn == evidence.turn &&
                latest.purpose == .extend && latest.amendment
        }
        // Only a final, unmodified Return on our own complete entry can
        // close the task from a receipt. Check ownership both when asking
        // and after comparing the answer with the latest screen. A new
        // clause still gets its own plan, even for a successful submission.
        func canFinish() -> Bool {
            guard let evidence, policy.continuousLive, policy.modelDirected, policy.runsDirectly,
                  policy.evidence == evidence, evidence.turn == dispatch.turn, !policy.needsAssignment,
                  session.conversation.owns(evidence,task:issued.id), run == token, fromModel,
                  let current = trip, current.id == issued.id, current.steps.count == issued.steps.count,
                  privateDispatch?.id == dispatch.id, current.goal.utf8.elementsEqual(issued.goal.utf8),
                  current.coversSubmission(value,after:lastInput), !awaitingTail(current),
                  speakingForTask?(issued.id) != true,
                  sameSubmission(), unresolvedSpeech == nil, addition == nil, pendingInspection == nil,
                  !stopAfterDispatch, !readOnlyReturn, !localReturn, !hintsOnly, spokenForm == nil,
                  held == nil, checkpoint == nil, !awaitingPartial, stepStream?.finished != false,
                  stepStream?.hasIssue != true, next == .observe, pending.count == 1,
                  case .direct(let item) = pending.first, !item.needsPermission,
                  case .key(let key) = item.action, key.key == "return", key.modifiers.isEmpty else { return false }
            if let check = policy.liveCommand {
                guard let bound = session.conversation.intents[evidence.id]?.revision, bound.trip == issued.id,
                      check(bound.spoken.trimmed) == .ready else { return false }
            }
            return true
        }
        var fulfilled = false
        var asked = false
        let result = try await review.confirm(posted:posted,events:events,fulfilled:{ fulfilled = true },pending:{
            guard let model = self.planner as? ModelPlanner, model.isPrivateSession,
                  self.policy.continuousLive, sameSubmission(), self.run == token,
                  self.privateDispatch?.id == dispatch.id else { return false }
            passive = true
            self.transition(.waiting,"已发出提交，结果尚未确认。正在留意页面变化，不会重复提交。")
            return true
        },valid:{
            try check(token)
            return trip?.id == dispatch.task && privateDispatch?.id == dispatch.id &&
                session.actions.state(dispatch.id) == .issued && !surface.inputIsHeld &&
                held == nil && !stopAfterDispatch && phase == .waiting &&
                (!passive || sameSubmission())
        },capture:{ [weak self] in
            guard let self else { throw CancellationError() }
            return try await self.observe(.image,token,confirmingWith:self.surface as? any SettlingSurface)
        },matches:{ frame in
            guard let value, !value.trimmed.isEmpty else { return false }
            return (surface as? any ResultChecking)?.matchesSubmission(value,in:frame) == true
        },interpret:{ [weak self] frame in
            guard let self, let current = self.trip, current.id == dispatch.task, self.run == token,
                  current.requests < self.policy.requests, let model = self.planner as? ModelPlanner,
                  model.isPrivateSession, self.privateDispatch?.id == dispatch.id, !self.stopAfterDispatch,
                  current.steps.count == issued.steps.count, !ConversationHistory.privateContent(issued.goal),
                  !asked || (sameSubmission() && current.requests + 1 < self.policy.requests),
                  !frame.focus.secure,
                  !Boundary.restricted(frame.focus.bundle), frame.image != nil else { return nil }
            // An already approved control can require a read-only check
            // even if the operation itself needed explicit consent. This
            // channel has no tool, action or approval response.
            var request = PlanningContext(trip:issued,scene:frame)
            request.verifyReceiptOnly = true
            request.receipt = canFinish() ? .goal : .submission
            request.allowHedge = false
            asked = true
            self.trip?.requests += 1
            return try await model.predict(request).receiptReading
        })
        LatencyTrace.record(.submissionReview,LatencyTrace.ms(since:start),
                            outcome:result == nil ? .uncertain : .ok,task:dispatch.task,step:dispatch.step)
        guard let result else { return nil }
        return (result,fulfilled && canFinish())
    }

    private func settle(_ before: Snapshot, token: UUID, following action: SailAction? = nil,
                        canAdapt: Bool = false, destination: UInt32? = nil,
                        budget: TimeInterval? = nil, delivered: Int = 0) async throws -> Snapshot {
        if rehearsal {
            let delay = policy.pace == .brisk ? 0.020 : 0.160
            try await Task.sleep(for: .seconds(min(delay, max(0, budget ?? delay))))
            return try await observe(.image, token)
        }
        var last = before
        let timing = samplingCadence(for: before)
        let direct = policy.runsDirectly && timing.pipeline && policy.pace != .gentle && action != nil
        let source = surface as? any SettlingSurface
        let adaptive = timing.adaptiveSettling && timing.fps > 0
        var trial: SettlingTrial?
        var evidence: SettlingEvidence?
        var dependency = SettlingEvidence.Need.other
        var checkedWrite = false
        var awaitingDependency = false
        if direct, adaptive || policy.continuousLive, canAdapt, let action, source != nil, held == nil, !surface.inputIsHeld,
           !hintsOnly, !readOnlyReturn, spokenForm == nil {
            var measured = policy
            measured.cadence = timing
            if adaptive {
                trial = settlingHistory.track(run: token, in: before, action: action, policy: measured,
                                              destination: destination)
            }
            awaitingDependency = true
        }
        var verifying = false
        var local: LocalResponse?
        var following: NextStepWait?
        let t = ProcessInfo.processInfo.systemUptime
        let responsive = timing.pipeline && policy.mode == .automatic && policy.pace != .gentle && sequence != nil
        var monitor = SettlingMonitor(timing, direct: direct, responsive: responsive, trial: trial, budget: budget)
        var sampling = FramePacing(timing)
        let adjust = adaptive && direct && canAdapt
        let accelerate = adjust && responsive && 3 * sampling.period <= timing.detector.quiet
            && timing.detector.quiet * 2 <= timing.detector.minimum
        var pause = timing.pipeline ? timing.tickMS : max(82, timing.tickMS)
        while true {
            try check(token)
            if budget != nil && addition?.worker == token { return last }
            let delay = SettlingDelay(elapsed: ProcessInfo.processInfo.systemUptime - t,
                                      intervalMS: pause, deadline: monitor.deadline, trial: monitor.trial)
            if delay.milliseconds > 0 { try await Task.sleep(for: .milliseconds(delay.milliseconds)) }
            let afterSleep = ProcessInfo.processInfo.systemUptime - t
            if budget != nil, afterSleep >= monitor.deadline || addition?.worker == token { return last }
            let proofDue = evidence?.due.map { $0 <= afterSleep } == true
            let confirm = (delay.confirm || proofDue) && afterSleep < monitor.deadline
            let newer = try await observe(.image, token, confirmingWith: confirm ? source : nil)
            let elapsed = ProcessInfo.processInfo.systemUptime - t
            if adjust { sampling.captured(in: elapsed - afterSleep) }
            // A second step can arrive while we observe feedback from the
            // first. Read it here as well as at the next dispatch boundary.
            if accelerate, following == nil, let action, let chain = sequence, addition == nil {
                collectSteps()
                if pending.count > 1, stepStream?.hasIssue != true {
                    let next = pending[1]
                    local = LocalResponse(last:action, next:next, chain:chain)
                    following = policy.runsDirectly ? NextStepWait.select(after:action, next:next, chain:chain) : .full
                    if case .direct(let step) = next, let point = step.action.point, nextCue?.point != point {
                        startCue(point, on: before.monitor, following: true)
                        onChange?()
                        try check(token)
                    }
                }
            }
            // Never assume a streaming prefix was the final step. Resolve its
            // dependency once, as soon as the next instruction or end arrives.
            if awaitingDependency, pending.count <= 1, addition == nil,
               stepStream?.hasIssue != true { collectSteps() }
            if awaitingDependency, let action, addition == nil, stepStream?.hasIssue != true,
               pending.count > 1 || stepStream?.finished != false {
                if pending.count <= 1 { collectSteps() }
                awaitingDependency = false
                dependency = .select(after: action, next: pending.dropFirst().first, chain: sequence)
                if dependency == .type, case .click(let point,.single) = action,
                   let sent = privateDispatch, sequence != nil, newer.sameEditor(as:before) {
                    prepareQueuedEntry(at:point,in:newer,token:token,issued:sent)
                }
                evidence = SettlingEvidence(action, after: before, next: dependency,
                                             delivered: delivered, timing: timing)
                verifying = adaptive && evidence != nil
                if !verifying { evidence = nil }
            }
            if direct, canAdapt, policy.continuousLive, let action, !awaitingDependency,
               held == nil, addition == nil, !surface.inputIsHeld, !stopAfterDispatch,
               !hintsOnly, !readOnlyReturn, stepStream?.hasIssue != true, spokenForm == nil {
                var effect = SettlingEvidence.localEffect(action,needs:dependency,before:before,prior:last,now:newer)
                // A fresh, empty AX editor after a focus shortcut is
                // enough to request the next observation. It grants no
                // write and does not certify that a new tab was created.
                if dependency == .observe || dependency == .type,
                   case .key(let key) = action, key.focusesBrowserAddress,
                   newer.taken > before.taken, newer.monitor == before.monitor,
                   newer.monitors == before.monitors, newer.focus.sameWindow(as:before.focus),
                   newer.windowBounds == before.windowBounds, newer.focus.launched != nil,
                   BrowserNavigation.supports(newer.focus.bundle), newer.sameEditor(as:newer),
                   newer.focus.field != before.focus.field || newer.browserTitleID != before.browserTitleID,
                   EmptyEditor(scene:newer,surface:surface) != nil {
                    try check(token)
                    return newer
                }
                // A queued keystroke needs a recipient, not a quiet page.
                // The focused field may already have been empty when the
                // click landed. This ends the wait only. Always run the
                // ordinary fresh preflight and speech check for the write.
                if dependency == .type, case .click(let point,.single) = action,
                   newer.taken > before.taken, newer.sameEditor(as:before),
                   case .bounds(let field) = newer.focus.editorArea,
                   field.contains(newer.monitor.position(point)),
                   let cursor = surface as? any TextCursorChecking,
                   cursor.insertionAtEnd(ofUTF16:0,in:newer.focus) {
                    try check(token)
                    return newer
                }
                if case .scroll(let lines,let spot?) = action, dependency == .observe,
                   elapsed >= 0.16, last.taken > before.taken, newer.taken > last.taken,
                   newer.canKeepCue(from:last), newer.canKeepCue(from:before),
                   newer.browserTitleID == before.browserTitleID, last.browserTitleID == newer.browserTitleID,
                   let pane = privateDispatch?.moment?.scrollPane ?? before.visibleWindowPatch,
                   let a = before.sample, let b = last.sample, let c = newer.sample,
                   c.difference(from:b,area:pane) < 0.005,
                   c.difference(from:a,area:pane) > 0.025,
                   AttemptMemory.moved(a,c,at:spot,lines:lines,pane:pane) {
                    // Stop sampling only. The dispatch still needs a receipt,
                    // including the scroll bar when the control exposes it.
                    return newer
                }
                if !checkedWrite, dependency == .submit || dependency == .observe,
                   case .text(let text) = action, !text.isEmpty, text.count == delivered,
                   (dependency == .submit || last.taken > before.taken),
                   (newer.taken > last.taken && newer.sameEditor(as:before) && newer.sameEditor(as:last)) ||
                        privateDispatch.map({ $0.worker == token && $0.issued != nil &&
                            newer.capturedAfter(last) && newer.witnessedWrite($0.id,since:before) }) == true,
                   previousFields.onlyCompleteEntry(in:newer.focus) == text,
                   !Boundary.sensitive(trip?.goal ?? ""), let reader = surface as? any OwnEntryChecking {
                    let entry = reader.checkOwnEntry(text,in:newer.focus)
                    checkedWrite = last.taken > before.taken || entry == .exact
                    if entry == .exact { effect = "written" }
                }
                if effect != nil {
                    try check(token)
                    return newer
                }
            }
            if verifying, addition == nil, stepStream?.hasIssue != true, !surface.inputIsHeld,
               evidence?.ready(newer, after: before, previous: last, elapsed: elapsed, fresh: confirm,
                               cursor: { (surface as? TextCursorChecking)?.insertionAtEnd(ofUTF16: $0, in: newer.focus) == true }) == true,
               dependency != .separate || sequence.map({ following?.ready(newer, after: before, in: $0) == true }) == true {
                try check(token)
                return newer
            }
            // A confirmation frame cannot prove that the action stream
            // has ended. Keep the dependency and its local witness live.
            if confirm && !awaitingDependency && evidence?.due == nil {
                evidence = nil
                verifying = false
            }
            if !verifying, let following, let chain = sequence, following.ready(newer, after:before, in:chain) {
                return newer
            }
            if !verifying, local?.stable(newer, after: before) == true, elapsed >= Double(timing.tickMS) * 0.00095 {
                return newer
            }
            let editing = adaptive && direct && action.map {
                if case .text = $0 { return newer.stableEditor(for: $0, since: before) }
                return false
            } == true
            if monitor.ready(newer, previous: last, original: before, action: action, elapsed: elapsed,
                             checkFocus: !verifying && (following == .focus || editing), fresh: confirm) {
                if let trial = monitor.trial {
                    settlingHistory.finish(trial, reachedDeadline: monitor.reachedDeadline)
                }
                return newer
            }
            last = newer
            if timing.pipeline {
                let now = ProcessInfo.processInfo.systemUptime - t
                pause = monitor.interval(elapsed: now, tick: timing.tickMS)
                if adjust {
                    let probe = local != nil && elapsed < timing.detector.quiet
                    let normal = probe ? sampling.period : Double(pause) / 1_000
                    let period = min(normal, (evidence?.due ?? .infinity) - now)
                    pause = Int((sampling.rest(for: period) * 1_000).rounded(.up))
                }
            }
        }
    }

    private func retryWithoutReceipt(_ current:Trip) throws {
        let turn = admittedSpeech(for:current.id)
        // A confirmed prefix is an immutable receipt. It permits reviewing
        // the unserved suffix, never reissuing an unsettled desktop event.
        let prefixDelivered:Bool
        if current.awaitingEffect, current.desktopCount > 0,
           let sent = privateDispatch, sent.task == current.id, sent.issued != nil,
           let state = session.actions.state(sent.id) {
            prefixDelivered = state == .acknowledged || state == .observed
        } else { prefixDelivered = false }
        guard current.onlyObservedLatestRequest || current.awaitingEffect,
              prefixDelivered || privateDispatchBegan(for:current.id,turn:turn) == nil, !session.actions.pending(current.id),
              !current.exploredAlternative, !current.checkingPosition, !current.inspectionOnly,
              pendingInspection == nil, addition == nil, interruptedAction == nil, lastInput == nil,
              verifyAfterReturn == nil, !awaitingScreenAfterInput, !awaitingPartial, !surface.inputIsHeld,
              !holdingForSpeech, !awaitingSpeechRevision else {
            throw SailError(current.desktopCount > 0 ? "已保留执行记录，后续要求尚未完成。" : "规划没有返回操作，本次未执行。")
        }
        try redirectInquiry(current:current)
        trip?.notePlanning("正在核对剩余要求")
        let gap = current.desktopCount > 0 ? "最新要求尚未下发操作。保留首步，结合 speechProgress 和回执继续。" : "本轮没有下发桌面操作。"
        feedback = gap + "根据完整要求和当前画面给出实际下一步。区分另建对象与已有状态，继续新对象内的后续要求。仅要求达到的状态已经满足时用 reply 的 satisfied 陈述可见依据。确实无法执行用 blocked 说明阻碍。勿重复已发出的动作。"
    }

    private func retryMissingGraphic(_ current: Trip) throws {
        guard !current.exploredAlternative, !current.forcedInspection, !current.checkingPosition,
              current.requests < policy.requests, current.steps.count < policy.steps,
              !hintsOnly, !localReturn, !readOnlyReturn, held == nil, !surface.inputIsHeld,
              interruptedAction == nil, !awaitingPartial, policy.visualOpening == nil else {
            throw SailError("没有在画面上标出目标。")
        }
        try redirectInquiry(current:current)
        trip?.inspectionOnly = true
        trip?.notePlanning("尚无图形标注，仅重新定位目标")
        feedback = "本次要求在画面上标出目标，尚未显示图形。按用户已给的范围和标准，从可见内容中选择并用 point_out 或 draw 标出。只做观察和标注，找不到可核实的目标请说明障碍。"
    }

    /// Do not turn a stale planner question into either an approval or
    /// an indefinite pause. Only a new user goal can reset this allowance.
    private func redirectInquiry(current: Trip) throws {
        releaseStream()
        trip?.execution?.record(.skipped)
        guard !current.exploredAlternative, current.requests < policy.requests,
              current.steps.count < policy.steps, (!current.inspectionOnly || current.missingGraphic && !current.forcedInspection),
              !hintsOnly, !readOnlyReturn, !localReturn, held == nil, !surface.inputIsHeld,
              typing == nil, spokenForm == nil, draftCompletion == nil, policy.visualOpening == nil,
              interruptedAction == nil, !awaitingPartial,
              policy.evidence != nil || !LocalIntent.isAsideOrRefusal(current.goal) else {
            throw SailError("目前无法确定下一步，未继续操作。")
        }
        trip?.exploredAlternative = true
        trip?.notePlanning("自动重新查看画面")
        feedback = "上次请求没有交给用户，也没有获得新的授权。结合本轮完整目标、最新画面、上下文和已执行回执，直接做能做的下一步。不重复操作，不再询问。确实无法继续时只简述缺少的条件并结束。"
        pending.removeAll()
        next = .observe
        basis = nil
        sequence = nil
        pointer = nil
        nextCue = nil
        awaitingScreenAfterInput = false
        retries = 0
        LatencyTrace.record(.retry, outcome: .started, task: current.id, step: current.steps.count, kind: .clarification)
    }

    /// A result is published only once. OCR may finish long after the
    /// model's frame, and another update can arrive during the re-read.
    private func verifyRank(_ item:PlanItem, areas:[Patch], original:Snapshot,
                            now:Snapshot, task:Trip, token:UUID) async throws -> (PlanItem,Snapshot) {
        let proof = viewCache.flatMap { frame -> ComparisonFrame? in
            guard frame.matches(now,task:task.id), frame.intent == task.viewRule,
                  frame.scene.taken == original.taken else { return nil }
            return frame
        }
        func stillOwned() throws {
            try check(token)
            guard addition == nil, trip?.id == task.id, trip?.viewRule == task.viewRule else {
                throw UpdatedWindow(change:.content)
            }
        }
        func stale(keeping fresh:ComparisonFrame? = nil) -> UpdatedWindow {
            // Reuse measurements only, never the failed proposal. The next
            // capture must still match task, intent, window and exact pixels.
            viewCache = fresh
            LatencyTrace.record(.metricStale,outcome:.superseded,task:task.id,kind:.annotation)
            return UpdatedWindow(change:.content)
        }
        // Protect every numeric cell, including competitors. An identical
        // OCR string is not proof that a tiny digit edit did not occur.
        let guardedAreas = areas + (proof?.comparison.reviewAreas ?? [])
            + (proof?.comparison.candidates.map(\.valueArea) ?? [])
        let delta = await ComparisonFrame.change(now,original,watching:guardedAreas)
        try stillOwned()
        guard let delta else { return (item,now.withLabels(original.words)) }
        guard let proof, let reader = surface as? any ScreenTextReading else { throw stale() }

        let begin = ContinuousClock.now
        let words = try await proof.refreshed(now,band:delta.band,using:reader)
        try stillOwned()
        LatencyTrace.record(.metricRecheck,LatencyTrace.ms(since:begin),task:task.id,kind:.annotation)
        guard let updated = MetricComparison.evaluate(goal:proof.intent.words,words:words) else { throw stale() }
        let population = proof.comparison.population(comparedTo:updated)
        if population == .replaced {
            viewCache = nil
            LatencyTrace.record(.metricReplaced,outcome:.superseded,task:task.id,kind:.annotation)
            throw SailError("当前列表的比较对象已全部更换，未将原标注移到新列表。")
        }

        let current = ComparisonFrame(task:task.id,scene:now.withLabels(words),intent:proof.intent,comparison:updated)
        var verified = item
        let stage: LatencyStage
        if !delta.evidenceChanged, !updated.candidates.isEmpty,
           (updated.unresolved == nil || !delta.motion.isEmpty),
           proof.comparison.sameReadings(as:updated) {
            stage = .metricRetained
        } else if case .paint(let pins,let replace,let follow) = item.action,
                  proof.localAnswer != nil, proof.comparison.winners.map(\.area) == areas,
                  let targets = proof.comparison.relocated(in:updated) {
            verified.action = .paint(zip(pins,targets).map { pin,target in
                var p = pin
                p.area = target.area
                return p
            },replace:replace,follow:follow)
            stage = .targetRebound
        } else if population == .retained, let answer = current.localAnswer, proof.intent.mark,
                  policy.runsDirectly, !task.forcedInspection, !task.deliveredGraphic,
                  !task.exploredAlternative, returning == nil, crop == nil,
                  !awaitingSpeechRevision, unresolvedSpeech == nil, held == nil, !surface.inputIsHeld,
                  pending.count == 1, case .paint(let pins,let replace,let follow) = item.action,
                  pins.count == 1, let template = pins.first, template.style == .ring,
                  template.caption.isEmpty, template.attachedTo == nil, template.path.isEmpty,
                  template.origin == nil, updated.winners.count == 1, let winner = updated.winners.first {
            // Only a standalone, plain ring may change its subject. Never
            // retarget clicks or carry a model caption across a rank change.
            var pin = template
            pin.area = winner.area
            verified.action = .paint([pin],replace:replace,follow:follow)
            verified.reason = answer
            verified.target = nil
            try policy.boundary.validate(verified.action)
            stage = .metricReranked
        } else {
            throw stale(keeping:current)
        }

        let final = try await observe(.image,token,confirmingWith:surface as? any SettlingSurface)
        try stillOwned()
        guard current.matches(final,task:task.id) else {
            throw SailError("复核期间目标窗口或页面已切换，未发出旧标注。")
        }
        // A blinking clock outside the evidence must not keep a task
        // alive. Allow only the same small moving cells, never a new
        // change, a text box, the proposed position or an unread area.
        var protected = current.comparison.reviewAreas + guardedAreas
        protected.append(contentsOf:words.map(\.area))
        if case .paint(let pins,_,_) = verified.action { protected += pins.map(\.area) }
        let last = await ComparisonFrame.change(final,now,watching:protected)
        try stillOwned()
        if let last, !last.repeatsMotion(of:delta) { throw stale() }
        LatencyTrace.record(stage,task:task.id,kind:.annotation,count:areas.count)
        viewCache = current
        return (verified,current.scene)
    }

    /// Verify the planned object before handing it to the overlay. Fresh
    /// screen pixels may invalidate a target, never authorize another one.
    private func checkedMark(_ proposed:PlanItem, scene original:Snapshot, token:UUID) async throws -> (PlanItem,Snapshot) {
        guard fromModel, let task = trip, task.viewRule != nil || task.voiceView != nil, !rehearsal else {
            return (proposed,original)
        }
        var item = proposed
        let areas:[Patch]
        if case .paint(let pins,_,_) = item.action { areas = pins.map(\.area) }
        else if let pin = item.replyPin { areas = [pin.area] }
        else { return (item,original) }
        guard !areas.isEmpty else { return (item,original) }
        let now = try await observe(.image,token,confirmingWith:surface as? any SettlingSurface)
        guard now.canKeepCue(from:original), now.browserTitleID == original.browserTitleID,
              addition == nil, task.id == trip?.id else { throw SailError("目标窗口已切换，没有在新页面沿用标注。") }
        // A stable bounding box proves position, not rank. Recheck the
        // complete source set if the rest of the ranking may have changed.
        if task.viewRule?.comparison == true || task.voiceView != nil {
            return try await verifyRank(item,areas:areas,original:original,now:now,task:task,token:token)
        }
        if let a = now.sample, let b = original.sample, a.width == b.width, a.height == b.height,
           areas.allSatisfy({ $0.valid && now.localChange(near:$0.center,from:original) == false &&
               a.difference(from:b,area:$0) < 0.025 }) {
            return (item,original)
        }
        // A model-identified card can move as lazy content loads. Require
        // a unique visual patch in both frames, never just its old coordinate.
        if areas.count == 1, let old = areas.first, old.w >= 0.025, old.h >= 0.02,
           original.sample != nil, now.sample != nil {
            let pair = await Task.detached(priority:.userInitiated) {
                Landmark(old,in:original.withLabels([])).locate(in:now.withLabels([]))
            }.value
            try check(token)
            if case .shifted(let center) = pair, addition == nil, center.valid {
                let area = Patch(center.x-old.w/2,center.y-old.h/2,old.w,old.h)
                guard area.valid else { throw SailError("原目标已离开可见范围。") }
                if case .paint(var pins,let replace,let follow) = item.action,
                   pins.count == 1 && pins[0].style == .ring {
                    pins[0].area = area
                    item.action = .paint(pins,replace:replace,follow:follow)
                } else if item.replyPin?.style == .ring { item.replyPin?.area = area }
                else { throw SailError("原图形的锚点已移动，未绘制旧标注。") }
                LatencyTrace.record(.targetRebound,task:task.id,kind:.annotation,count:1)
                return (item,now)
            }
        }
        throw SailError("候选区域已变化，无法确认仍是原结果，没有在旧位置标注。")
    }

    private struct PendingComparisonSpeech:Error {}
    private func comparisonMark(_ item:PlanItem,in task:Trip) -> Bool {
        guard fromModel, policy.continuousLive, policy.evidence != nil,
              task.viewRule?.comparison == true || task.voiceView == .list else { return false }
        if case .paint = item.action { return true }
        return item.replyPin != nil
    }
    private func checkSelectionSpeech(_ task:Trip) throws {
        if trip?.id == task.id, held == nil,
           unresolvedSpeech == task.id || addition?.task == task.id {
            throw PendingComparisonSpeech()
        }
    }

    private func verifyBoundedSelection(_ item:PlanItem, scene:Snapshot, token:UUID) async throws -> Bool {
        guard policy.continuousLive, policy.keepPictures, policy.runsDirectly, !readOnlyReturn,
              let task = trip, task.voiceView == .list, task.requests < policy.requests,
              let owner = policy.evidence, session.conversation.owns(owner,task:task.id),
              unresolvedSpeech == nil, addition == nil, !surface.inputIsHeld, !holdingForSpeech,
              !session.actions.pending(task.id), !Boundary.sensitive(task.goal),
              let model = planner as? ModelPlanner, model.isPrivateSession else { return false }
        let targets:[Patch]
        if case .paint(let pins,_,_) = item.action { targets = pins.map(\.area) }
        else if let pin = item.replyPin { targets = [pin.area] }
        else { return false }
        let eligible = pages.filter { canRecall($0,on:scene) }
        guard let rule = task.viewRule, listEvidence.owns(rule,task:task.id,in:scene),
              let audit = scrollPath.review(in:scene,task:task,evidence:owner,pages:eligible,targets:targets)
        else { return false }
        let version = pictureVersion
        var query = PlanningContext(trip:task,scene:scene)
        query.verifyReceiptOnly = true
        query.allowHedge = false
        query.scanReview = audit
        trip?.requests += 1
        let verdict = try await model.predict(query)
        try check(token)
        try checkSelectionSpeech(task)
        guard verdict.boundedSelection, verdict.instructions.isEmpty,
              version == pictureVersion, policy.keepPictures else { return false }
        let fresh = try await observe(.image,token,confirmingWith:surface as? any SettlingSurface)
        guard fresh.canKeepCue(from:scene), fresh.windowBounds == scene.windowBounds,
              fresh.browserTitleID == scene.browserTitleID, !fresh.focus.secure,
              await ComparisonFrame.change(fresh,scene,watching:targets) == nil else {
            throw UpdatedWindow(change:.content)
        }
        try check(token)
        try checkSelectionSpeech(task)
        guard trip?.id == task.id, trip?.goal == task.goal, policy.evidence == owner,
              unresolvedSpeech == nil, addition == nil, !surface.inputIsHeld, !holdingForSpeech,
              version == pictureVersion, policy.keepPictures,
              audit.sources.allSatisfy({ canRecall($0,on:fresh) }) else { throw CancellationError() }
        return true
    }

    private func interpret(_ sourceItem: PlanItem, scene sourceScene: Snapshot, token: UUID) async throws -> String? {
        let (item,scene) = try await checkedMark(sourceItem,scene:sourceScene,token:token)
        if let task = trip, comparisonMark(item,in:task) { try checkSelectionSpeech(task) }
        var partialRank = fromModel && trip.map { current in
            guard let scope = current.viewRule, scope.scope == .list, scope.comparison else { return false }
            return !listEvidence.owns(scope,task:current.id,in:scene) || !listEvidence.connected
        } == true
        if partialRank, try await verifyBoundedSelection(item,scene:scene,token:token) { partialRank = false }
        var detail = item.reason
        var output: String?
        let action = item.action
        let boardBefore = ink.visible
        if fromModel && policy.continuousLive {
            try ink.checkEdit(action,offered:offeredMarks,on:scene.monitor)
        }
        switch action {
        case .releasePressed:
            guard held != nil, surface.inputIsHeld else { throw SailError("没有需要松开的按键或鼠标。") }
            dropHeldInput()
            feedback = "已松开，请核对界面。"
            detail = feedback
        case .pause(let ms):
            var timing = stepTiming(token, kind: .wait)
            timing?.begin(.settling)
            defer { timing?.end(interruptedTiming(token)) }
            transition(.waiting, action.label)
            try await Task.sleep(for: .milliseconds(ms))
            timing?.end(run == token ? .ok : .cancelled)
        case .awaitChange(let requested):
            var timing = stepTiming(token, kind: .wait)
            timing?.begin(.settling)
            defer { timing?.end(interruptedTiming(token)) }
            let bounded = fromModel && policy.runsDirectly && !rehearsal && held == nil &&
                !readOnlyReturn && !hintsOnly && ScreenWait.implicit(goal:trip?.goal ?? "")
            trip?.screenWait.begin(in:scene,implicit:bounded)
            if bounded, trip?.screenWait.redirect(on:scene) == true {
                timing?.end(.superseded)
                detail = "该目标已经观察过，跳过重复等待。请核对是否完成，或换方法。"
                feedback = detail
                break
            }
            let wake = lastVisualWake
            lastVisualWake = nil
            screenNotified = wake?.id == trip?.id && wake?.count == trip?.steps.count &&
                (wake?.at.timeIntervalSince(scene.taken) ?? -1) > 0 && (wake?.at.timeIntervalSinceNow ?? -2) > -1
            if screenNotified && wake?.think == true { trip?.planFirst = true }
            let activation = settlingHistory.activationInterval(run: token, in: scene, policy: policy)
            let sees = policy.liveSeesScreen?() ?? false
            let history = trip?.screenWait ?? ScreenWait()
            var review = WaitReview(waits: history.unchanged, sees: sees, cadence: samplingCadence(for: scene),
                                    pace: policy.pace, baseline: scene, observedQuiet: history.quiet)
            watchFrame = scene
            defer {
                if run == token {
                    watchFrame = nil
                    waitingForNewFrame = false
                    waitTick = nil
                }
            }
            let limit = policy.cadence.watchSeconds
            let seconds = fromModel ? history.seconds(requested: requested, limit: limit, sees: sees) : limit
            let budget = bounded ? min(Double(seconds), max(0.5,policy.cadence.detector.deadline)) : Double(seconds)
            transition(.waiting, bounded ? "正在核对操作结果" : "正在等待画面更新，最多 \(seconds) 秒")
            let start = ProcessInfo.processInfo.systemUptime
            let deadline = start + budget
            var moved = false
            var previous: Snapshot?
            while ProcessInfo.processInfo.systemUptime < deadline {
                try check(token)
                if addition?.worker == token || trip?.screenWait.expedited == true { break }
                // Capture immediately when the model could have been thinking
                // while a page was loading. A second sample confirms a real change.
                // A video notification can arrive while a capture is in flight.
                // Preserve the wake, but don't poll faster than the source.
                waitingForNewFrame = true
                let requestedAt = ProcessInfo.processInfo.systemUptime
                let current = try await observe(.image, token)
                let receivedAt = ProcessInfo.processInfo.systemUptime
                guard receivedAt < deadline, addition?.worker != token, trip?.screenWait.expedited != true else { break }
                let canReview = review.allows(current, elapsed: receivedAt - start,
                                              notified: screenNotified, capture: receivedAt - requestedAt)
                if review.fresh { screenNotified = false }
                if canReview {
                    if (planner as? ModelPlanner)?.alreadySettled(from:scene, confirmedBy:current) == true {
                        moved = true
                        break
                    }
                    if let prior = previous, current.taken > prior.taken,
                       current.persistentChange(comparedWith: scene, also: prior) {
                        let left = deadline - ProcessInfo.processInfo.systemUptime
                        guard left > 0 else { break }
                        let last = try await settle(current, token: token, budget: left)
                        try check(token)
                        if addition?.worker == token { break }
                        if last.taken > current.taken, ProcessInfo.processInfo.systemUptime <= deadline,
                           last.persistentChange(comparedWith: scene, also: current) {
                            moved = true
                            break
                        }
                    }
                    previous = current.motionReference(keepingWords: current.sample == nil)
                } else if review.fresh {
                    previous = nil
                }
                let stride = review.interval(elapsed: receivedAt - start, pending: previous != nil,
                                             allowed: canReview, activation: activation)
                let due = min(deadline, receivedAt + stride)
                let floor = min(due, receivedAt + review.minimumRest)
                let rest = floor - ProcessInfo.processInfo.systemUptime
                if rest > 0 { try await Task.sleep(for: .seconds(rest)) }
                let delay = due - ProcessInfo.processInfo.systemUptime
                guard delay > 0, waitingForNewFrame, addition?.worker != token, trip?.screenWait.expedited != true else { continue }
                if (planner as? ModelPlanner)?.isPrivateSession == true {
                    let tick = Task { try await Task.sleep(for: .seconds(delay)) }
                    waitTick = tick
                    _ = await tick.result
                    try check(token)
                    waitTick = nil
                } else { try await Task.sleep(for: .seconds(delay)) }
            }
            try check(token)
            let expedited = trip?.screenWait.expedited == true
            timing?.end(addition?.worker == token || expedited ? .superseded : (moved ? .ok : .timeout))
            if fromModel && moved && policy.continuousLive { stalled = 0 }
            if addition?.worker != token { trip?.screenWait.finish(changed: moved, observedQuiet: review.quiet) }
            detail = addition?.worker == token ? "已收到补充，提前结束画面等待" :
                expedited ? "已收到催促，立即按当前画面继续原任务" :
                (moved ? "画面已经变化" : "在等待时间内没有明显变化")
            feedback = detail
        case .paint(let supplied, let replace, let follow):
            if partialRank {
                throw SailError("目前只核对了部分列表，无法确认全列表排名，未标注未经核实的结果。")
            }
            let automatic = policy.runsDirectly && (fromModel || !rehearsal)
            let rendering = InkPresentation(goal: trip?.goal ?? "", automatic: automatic)
            let pins = present(supplied, using: rendering, on: scene.monitor)
            guard !pins.isEmpty else {
                // Never clear the board for a filtered label-only reply.
                let result = supplied.map(\.caption).filter { !$0.isEmpty }.joined(separator: "\n")
                output = result.nilIfEmpty
                detail = "文字结果已保存在本次任务中。"
                break
            }
            let trackingEnabled = follow && policy.followMarks
            let placed = placeMarks(pins, using:rendering, in:scene, replace:replace, follow:trackingEnabled)
            try await confirmMarks(placed,in:scene,token:token)
            if trackingEnabled {
                let added = placed.filter(\.follows)
                let batch = UUID()
                let landmarks = await Task.detached(priority:.utility) {
                    added.map { Landmark($0.pin.area,in:scene) }
                }.value
                try check(token)
                for (mark,landmark) in zip(added,landmarks) {
                    let point = mark.pin.area
                    if ink.visible.contains(where: { $0.revision == mark.revision }) {
                        tracking[mark.id] = TrackedMark(
                            batch:batch, landmark: landmark, original: point.center, version: mark.revision)
                    }
                }
            }
            scheduleFade()
            output = "已标出 \(pins.count) 处，按两次 Esc 可清除。"
        case .erase(let id):
            ink.clear(id)
            trimTracking()
        case .revise(let change):
            if fromModel, policy.runsDirectly, let id = change.textTarget,
               ink.visible.contains(where: { $0.id == id && $0.shapeOnly }),
               InkPresentation(goal: trip?.goal ?? "", automatic: true).quiet {
                detail = "保留无文字的标记。"
                break
            }
            let eligible = Set(ink.visible.filter { shareableMarks.contains($0.revision) }.map(\.id))
            let beforeEdit = ink.visible
            try ink.revise(change)
            scheduleFade()
            if fromModel && policy.continuousLive {
                // Rebind only the revisions changed by this edit, not an
                // unrelated replacement made while the plan was pending.
                offeredMarks = offeredMarks.compactMap { old in
                    guard beforeEdit.contains(old) else { return old }
                    return ink.visible.first { $0.id == old.id && $0.monitor == old.monitor }
                }
            }
            if case .relocate(let id,_) = change, eligible.contains(id),
               let moved = ink.visible.first(where:{ $0.id == id && !$0.hidden && $0.monitor == scene.monitor }) {
                shareableMarks.insert(moved.revision)
            }
            trimTracking()
        case .recall, .recallMark:
            if fromModel {
                guard trip?.goal.normalized.hasAny(["重看", "再看", "再显示", "恢复标注", "刚才说", "showagain", "restore"]) == true
                else {
                    throw SailError("需要你明确要求恢复标注。")
                }
            }
            if case .recallMark(let key) = action {
                try ink.restore(on: scene.monitors, id: key)
            } else if ink.archived.isEmpty, let message = lastExplanation {
                output = message
            } else {
                try ink.restore(on: scene.monitors)
            }
            scheduleFade()
        case .display(let n):
            guard scene.monitors.indices.contains(n - 1) else { throw SailError("找不到第 \(n) 块显示器。") }
            if (planner as? ModelPlanner)?.isPrivateSession == true, scene.monitors[n-1].id != policy.displayID {
                throw SailError("当前只共享选中的显示器。要查看其他屏幕，请重新选择后开始对话。")
            }
            if fromModel && scene.monitors[n - 1].id != scene.monitor.id {
                let requested = scene.monitors[n - 1]
                try await askForUser(
                    item, at: scene, why: "允许模型查看「" + requested.label + "」？", guide: false, token: token)
                try check(token)
                let fresh = try await observe(.metadata, token)
                guard fresh.monitors == scene.monitors else { throw SailError("显示器布局已变更，未切换。") }
            }
            display = scene.monitors[n - 1].id
            let new = try await observe(.words, token)
            try await remember(new, token)
            detail = new.monitor.label
            if !fromModel { page = pages.last }
        case .zoom(let area):
            if trip?.attempts.tried("detail",around:area,scene:scene) == true {
                LatencyTrace.record(.methodExhausted,outcome:.repeated,task:trip?.id,kind:.observe)
                throw SailError("已核对同一局部，仍没有足够信息确认目标。")
            }
            crop = area
        case .compareHistory(let indexes):
            let group = try indexes.map { number in
                guard let match = pages.first(where: { $0.id == number && $0.availableLocally }),
                    !fromModel || canRecall(match,on:scene)
                else {
                    throw SailError("所选画面已过期或未向这次会话开放。")
                }
                return match
            }
            if fromModel {
                comparisonsLeft = PageHistory.turns(group, live: policy.continuousLive,
                                                    remaining: policy.requests - (trip?.requests ?? 0),
                                                    cadence: policy.cadence)
                recalledSet = group
                recalled = nil
            } else {
                comparison = group
                page = group.first
            }
            detail = group.map { "#\($0.id) " + $0.app }.joined(separator: " · ")
            output = detail
        case .inspectHistory(let n):
            guard let found = pages.first(where: { $0.id == n && $0.availableLocally }) else { throw SailError("这张画面已不在本次内存记录里。") }
            if fromModel {
                guard canRecall(found,on:scene) else { throw SailError("该画面仅供你在本机查看。") }
                comparisonsLeft = PageHistory.turns([found], live: policy.continuousLive,
                                                    remaining: policy.requests - (trip?.requests ?? 0),
                                                    cadence: policy.cadence)
                recalledSet = []
                recalled = found
            } else {
                page = found
            }
            detail = found.app
        case .handoff(let hint):
            try await askForUser(item, at: scene, why: hint, guide: true, token: token)
            try check(token)
            detail = guidedChange ? "画面已变化，请核对用户是否完成当前步骤。" : "用户已接手操作，下一步重新查看画面"
            guidedChange = false
            feedback = detail
        case .verifyIntent(let reason):
            try await askForUser(item, at: scene, why: "只确认继续了解这一意图。具体操作仍会单独核对。", guide: false, token: token)
            try check(token)
            detail = "用户同意继续讨论，不代表授权其他操作。"
            feedback = reason + " · " + detail
        case .ask(let question):
            try await waitForAnswer(question,token:token)
            next = .observe
            detail = "已收到补充"
        case .answer(let response):
            trip?.replyOutcome = item.replyOutcome
            let text = partialRank ? "仅限已查看的区域，尚未核实全列表排名。\n" + response : response
            let automatic = fromModel && policy.runsDirectly
            let rendering = InkPresentation(goal: trip?.goal ?? "", automatic: automatic)
            let displayed = partialRank ? nil : item.replyPin.flatMap { present([$0], using: rendering, on: scene.monitor).first }
            let marked = ink.visible.contains { newMarks.contains($0.revision) && $0.shapeOnly }
            if policy.continuousLive, displayed == nil, item.isFinding, !marked {
                finding = String(text.prefix(140))
            } else { finding = nil }
            if let pin = displayed {
                let posted = placeMarks([pin], using:rendering, in:scene)
                try await confirmMarks(posted,in:scene,token:token)
                scheduleFade()
            }
            if let id = trip?.id { (planner as? ModelPlanner)?.presented(text,for:id,question:false) }
            lastExplanation = text
            output = text
        default: throw SailError("无法处理该步骤。")
        }
        try check(token)
        let delivery: TravelStep.Delivery
        switch action {
        case .paint, .revise, .recall, .recallMark, .erase, .answer:
            if ink.visible != boardBefore { delivery = .annotation }
            else if case .answer = action { delivery = .reply }
            else { delivery = .observation }
        default: delivery = .observation
        }
        let highlighted = item.replyPin?.style == .ring && delivery == .annotation
        let line = highlighted ? "圈出目标" : action.label
        trip?.execution?.record(.handled)
        record(String(line.prefix(200)), symbol: highlighted ? "circle.dashed" : action.icon, detail: detail,
               delivery:delivery)
        return output
    }

    private func trimTracking() {
        let visible = Set(ink.visible.map(\.revision))
        shareableMarks.formIntersection(visible.union(ink.archived.joined().map(\.revision)))
        let active = Set(ink.visible.filter(\.follows).map(\.revision))
        tracking = tracking.filter { active.contains($0.value.version) }
        if tracking.isEmpty {
            anchorWork?.cancel()
            anchorWork = nil
        }
    }
    private func scheduleFade() {
        fading?.cancel()
        let deadlines = ink.visible.compactMap(\.until) + ink.archived.compactMap { $0.first?.inArchiveUntil }
        guard let earliest = deadlines.min() else { return }
        fading = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(0.05, earliest.timeIntervalSinceNow))) } catch { return }
            guard let self else { return }
            ink.expire()
            trimTracking()
            onChange?()
            scheduleFade()
        }
    }
    private var reviewableMarks:[OverlayItem] {
        ink.visible.filter { mark in
            mark.monitor.id == display && shareableMarks.contains(mark.revision) &&
                (mark.until ?? .distantFuture) > Date()
        }
    }
    private func startReview(_ changed:Set<UUID>) {
        guard policy.continuousLive, policy.runsDirectly, policy.canReviewMarks != nil,
              trip != nil, !reviewableMarks.isEmpty,
              (planner as? ModelPlanner)?.isPrivateSession == true else { return }
        reviewState.begin(reviewableMarks,changed:changed,at:uptime())
        scheduleMarkReview()
    }

    private func scheduleMarkReview(minimum: TimeInterval = 0.17) {
        guard reviewWork == nil, phase == .finished, let job = trip, job.requests < policy.requests,
              let wait = reviewState.delay(for: reviewableMarks, tracking: anchorWork != nil, at: uptime())
        else { return }
        let token = run, id = job.id
        reviewWork = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(minimum, wait))) } catch { return }
            guard let self, !Task.isCancelled, run == token, trip?.id == id, phase == .finished else { return }
            defer {
                // Never clear a replacement worker or start a second review
                // while a previous prediction is still in flight.
                if !Task.isCancelled && run == token {
                    reviewWork = nil
                    scheduleMarkReview(minimum: 0.6)
                }
            }
            guard (trip?.requests ?? policy.requests) < policy.requests else { return }
            guard policy.canReviewMarks?() == true else {
                reviewState.unavailable()
                return
            }
            if let reason = reviewState.next(reviewableMarks, at: uptime()) {
                try? await reviewMarks(reason, token: token, epoch: reviewEpoch)
            }
        }
    }

    private func reviewMarks(_ reason:MarkReview.Reason, token:UUID, epoch:UUID) async throws {
        guard let model = planner as? ModelPlanner, let job = trip else { return }
        func current() throws {
            try check(token)
            guard phase == .finished, trip?.id == job.id, reviewEpoch == epoch, planner === model,
                  policy.canReviewMarks?() == true else { throw CancellationError() }
            if reason == .tidy, !reviewState.matchesBatch(reviewableMarks) { throw CancellationError() }
        }
        try current()
        let shot = try await surface.observe(.image,displayID:display)
        try current()
        guard shot.monitor.id == display, shot.image != nil,
              !shot.focus.secure, !Boundary.restricted(shot.focus.bundle) else { return }
        let offered = reviewableMarks.filter {
            guard $0.monitor == shot.monitor else { return false }
            if reason == .tidy { return reviewState.tidyOffer.contains($0.revision) && MarkReview.canTidy($0) }
            return reason == .lost || !$0.hidden
        }
        guard !offered.isEmpty, reason != .lost || offered.contains(where:\.hidden),
              job.requests < policy.requests else { return }
        var request = PlanningContext(trip:job,scene:shot,markup:offered)
        request.allowHedge = false
        request.avoidMarks = textRegions[shot.monitor.id] ?? []
        request.markReview = reason
        trip?.requests += 1
        if let ended = job.ended, let count = trip?.requests,
           let index = history.firstIndex(where: { $0.id == job.id && $0.ended == ended }) {
            history[index].requests = count
            onReviewRequest?(job.id, ended, count)
        }
        let proposal = try await model.predict(request)
        try current()
        guard proposal.instructions.contains(where: {
            guard case .direct(let step) = $0 else { return false }
            switch step.action { case .revise,.erase: return true; default: return false }
        }) else { return }
        let fresh = try await surface.observe(.image,displayID:display)
        try current()
        guard fresh.image != nil, fresh.canKeepCue(from:shot),
              !fresh.focus.secure, !Boundary.restricted(fresh.focus.bundle),
              !fresh.significantlyDiffers(from:shot), offered.allSatisfy(reviewableMarks.contains) else { return }
        var copy = ink
        let edits = try copy.applyReview(proposal,reason:reason,offered:offered,on:shot.monitor)
        ink = copy
        shareableMarks.formUnion(edits)
        trimTracking()
        scheduleFade()
        onChange?()
    }

    private func startTracking() {
        trimTracking()
        guard policy.followMarks, anchorWork == nil, !tracking.isEmpty else { return }
        let timestamp = run
        anchorWork = Task { [weak self] in
            let end = Date() + Double(self?.policy.cadence.trackingSeconds ?? 180)
            while !Task.isCancelled && Date() < end {
                do {
                    try await Task.sleep(for: .milliseconds(580))
                    guard let self, run == timestamp, !tracking.isEmpty else { break }
                    try await updateTracking(token: timestamp)
                } catch { break }
            }
            if self?.run == timestamp && !Task.isCancelled { self?.anchorWork = nil }
        }
    }
    private func updateTracking(token: UUID) async throws {
        let groups = Dictionary(grouping: ink.visible.filter { tracking[$0.id] != nil }, by: \.monitor.id)
        var changed = false
        defer { if changed && run == token { onChange?() } }
        for (monitorID, marks) in groups {
            try check(token)
            let shot = try await surface.observe(.words, displayID: monitorID)
            try check(token)
            guard shot.monitor.id == monitorID, !shot.focus.secure && !Boundary.restricted(shot.focus.bundle) else {
                continue
            }
            let current = marks.compactMap { mark -> (String,TrackedMark)? in
                guard let track = tracking[mark.id], track.version == mark.revision else { return nil }
                return (mark.id,track)
            }
            let matches = await Task.detached(priority:.utility) {
                var results:[(String,UUID,TrackingResult)] = []
                for batch in Dictionary(grouping:current,by:{ $0.1.batch }).values {
                    let values = Landmark.locateGroup(batch.map { $0.1.landmark },in:shot)
                    for (entry,result) in zip(batch,values) { results.append((entry.0,entry.1.version,result)) }
                }
                return results
            }.value
            try check(token)
            let regions = shot.words.prefix(220).map(\.area)
            if textRegions[monitorID] != regions {
                textRegions[monitorID] = regions
                changed = true
            }
            // Apply a frame to the latest board after suspension. Stationary
            // observations can restore a hidden mark or bring it back home.
            var board = ink
            for (id,version,match) in matches {
                guard let track = tracking[id], track.version == version,
                      let value = tracking[id]?.filter.accept(match) else { continue }
                board.follow(value,id:id,version:version,original:track.original)
            }
            if board.visible != ink.visible {
                ink = board
                changed = true
            }
        }
    }
}

extension SailAction {
    fileprivate var latencyKind: LatencyKind {
        switch self {
        case .click, .modifiedClick: return .click
        case .text: return .type
        case .key, .hold(.combo, _), .hold(.modifier, _), .sustain(.combo), .sustain(.modifier): return .key
        case .scroll: return .scroll
        case .launch, .webSearch, .visit, .manageWorkspace: return .launch
        case .drag: return .drag
        case .hover, .hold(.button, _), .sustain(.button): return .pointer
        case .paint, .revise, .erase, .recallMark: return .annotation
        case .pause, .awaitChange: return .wait
        default: return .other
        }
    }

    fileprivate var isObservationRequest: Bool {
        switch self {
        case .display, .inspectHistory, .compareHistory, .handoff, .verifyIntent, .zoom, .ask, .awaitChange: return true
        default: return false
        }
    }
}

public struct ProposalError: LocalizedError, Equatable, Sendable {
    static let invalidMark = ProposalError("标注未生效。请重新核对目标，rect 必须是千分坐标 [左,上,宽,高]，宽高为正且不越界。point_out 给出 1 到 140 字的依据。不要用 done 代替标注。")
    public var message: String
    public var errorDescription: String? { message }
    public init(_ message: String) { self.message = message }
}

extension Navigator {
    /// Optional on-device preview. This path has no planner, no history, no input, and
    /// cannot activate an application. The final command must obtain a current observation.
    public func previewSpeech(_ text: String, displayID: UInt32?) {
        guard !running, !text.isEmpty, text.count <= 240, let steps = try? Commands.parse(text),
            case .locate(let target, _) = steps.first, (2...40).contains(target.count),
            ConversationCue.recognize(text) == nil
        else {
            clearSpeechTarget()
            return
        }
        let key = "\(displayID ?? 0) \(target)"
        guard key != draftName else { return }
        clearSpeechTarget()
        draftName = key
        let ticket = draftTicket
        draftWork = Task { [weak self] in
            guard let self, draftTicket == ticket, !running else { return }
            defer {
                if draftTicket == ticket {
                    let visible = speechTarget != nil
                    clearSpeechTarget()
                    if visible { onChange?() }
                }
            }
            do {
                // Bind the phrase to the foreground before waiting for a
                // stable fragment. A later window must not inherit it.
                try Task.checkCancellation()
                let anchor = try await surface.observe(.metadata, displayID: displayID)
                guard !anchor.focus.secure, !Boundary.restricted(anchor.focus.bundle),
                    displayID == nil || displayID == anchor.monitor.id else { return }
                try await Task.sleep(for: .milliseconds(125))
                guard !running, draftTicket == ticket else { return }
                let shot = try await surface.observe(.words, displayID: displayID)
                try Task.checkCancellation()
                guard !running, draftTicket == ticket, shot.canKeepCue(from: anchor) else { return }
                let result = try WordLocator.locate(target, in: shot.words)
                let current = try await surface.observe(.metadata, displayID: displayID)
                try Task.checkCancellation()
                guard draftTicket == ticket, !running, current.canKeepCue(from: anchor) else { return }
                speechTarget = PointerCue(monitor: shot.monitor, position: result.area.center)
                onChange?()
                // While visible, read only metadata. A focus change must
                // retire the cue even when the transcript stops updating.
                let ends = ContinuousClock.now + .seconds(2)
                while ContinuousClock.now < ends {
                    try await Task.sleep(until: min(ends, ContinuousClock.now + .milliseconds(165)), clock: .continuous)
                    guard draftTicket == ticket, !running, ContinuousClock.now < ends else { return }
                    let now = try await surface.observe(.metadata, displayID: displayID)
                    try Task.checkCancellation()
                    guard draftTicket == ticket, now.canKeepCue(from: anchor) else { return }
                }
            } catch {
                // Failure only clears this preview. It does not start a task.
            }
        }
    }
    public func clearSpeechTarget() {
        draftTicket = UUID()
        draftWork?.cancel()
        draftWork = nil
        draftName = nil
        if speechTarget != nil { speechTarget = nil }
    }
}

extension Navigator {
    private func clearReturnState() {
        returning = nil
        resumeID = nil
        returnName = nil
        windowBookmark = nil
        deliveryFocus = nil
        deliveryScreen = nil
        lastEntry = nil
        unanswered = nil
        issuedLastControl = false
        readOnlyReturn = false
        typing = nil
        draftCompletion = nil
        spokenForm = nil
        writingNow = nil
        enteredTexts = []
        previousFields = DraftFields()
        remainingLabel = nil
        localReturn = false
        verifyAfterReturn = nil
        priorText.removeAll()
        liveEntries = LiveEntryReceipts()
        automaticInputs = AutomaticInputReceipts()
        inputRun = InputRun()
        selectionTrail = SelectionTrail()
        priorControls.removeAll()
        sentControls.removeAll()
        fencedSpeechControls.removeAll()
        speechControls.removeAll()
    }

    public func forgetTasks() {
        if returning != nil || verifyAfterReturn != nil {
            cancelWorker()
            pending = []
            trip = nil
            transition(.stopped, "已取消恢复任务。")
        }
        shelfTimer?.cancel()
        shelfTimer = nil
        savedRuns.removeAll()
        parked = []
        clearReturnState()
    }

    public func discardTask(_ id: UUID) {
        session.conversation.revoke(id)
        if (returning ?? verifyAfterReturn)?.row.id == id {
            cancelWorker()
            pending = []
            trip = nil
            clearReturnState()
            transition(.stopped, "已放弃恢复。")
        }
        savedRuns.removeAll { $0.row.id == id }
        publishTasks()
    }

    private func pruneTasks() {
        let now = uptime()
        let prior = savedRuns.count
        savedRuns.removeAll { $0.expired(at: now) || ($0.model && $0.service == nil) }
        if let source = returning ?? verifyAfterReturn, source.expired(at: now) {
            cancelWorker()
            pending = []
            trip = nil
            basis = nil
            lastScreen = nil
            crop = nil
            recalled = nil
            clearReturnState()
            detachSession()
            publishTasks()
            transition(.failed, "原任务的暂存时间已到，已取消找回和旧确认。")
        } else if savedRuns.count != prior {
            publishTasks()
        }
    }
    private func publishTasks() {
        parked = savedRuns.map(\.row).sorted { $0.number < $1.number }
        shelfTimer?.cancel()
        shelfTimer = nil
        var times = savedRuns.map(\.deadline)
        if let preview = verifyAfterReturn { times.append(preview.deadline) }
        if let earliest = times.min() {
            let delay = max(0.25, earliest - uptime())
            shelfTimer = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                self?.pruneTasks()
            }
        }
        onChange?()
    }

    /// A live task is a goal and receipts, never a suspended queue of inputs.
    /// A draft or uncertain delivery still needs its original field/window.
    private var canParkAsContext: Bool {
        guard policy.continuousLive, policy.runsDirectly, let trip, trip.mode == .automatic,
              !outsideConversation.contains(trip.id), (planner as? ModelPlanner)?.isPrivateSession == true,
              (deliveryScreen ?? policy.displayID) != nil, !hintsOnly, !readOnlyReturn, !issuedLastControl,
              typing == nil, draftCompletion == nil, spokenForm == nil, lastEntry == nil,
              interruptedAction == nil, !awaitingPartial, verifyAfterReturn == nil,
              !Boundary.sensitive(trip.goal) else { return false }
        // An explicit field insertion is bound to the editor that was
        // focused when requested, even before any text was sent.
        if let parsed = try? Commands.parse(trip.goal), case .direct(let first) = parsed.first,
           case .text = first.action { return false }
        if let focus = deliveryFocus { return !focus.secure && !Boundary.restricted(focus.bundle) }
        return trip.steps.isEmpty || deliveryScreen != nil
    }

    @discardableResult public func parkForReplacement() -> Bool {
        parkForReplacement(preserving:nil)
    }

    private func parkForReplacement(preserving target: UUID?, keepingWrite:UUID? = nil) -> Bool {
        guard phase.active else { return true }
        if phase != .paused { interruptWorker("已交还控制，准备切换任务。",changeAt:nil,keepingWrite:keepingWrite) }
        if returning != nil {
            // The old record is still parked while the window is being verified.
            cancelWorker()
            pending = []
            trip = nil
            clearReturnState()
            transition(.stopped, "已取消切回操作。")
            return true
        }
        pruneTasks()
        guard phase.active else { return true }
        let contextual = canParkAsContext
        let unobserved = Focus(application:"尚未定位",bundle:"",process:0,window:0)
        guard let trip, let identity = deliveryFocus ?? (contextual ? unobserved : nil),
            let screen = deliveryScreen ?? (contextual ? policy.displayID : nil),
            contextual || (identity.process > 0 && identity.window > 0 && !identity.secure && !Boundary.restricted(identity.bundle)
                && (fromModel ? planner != nil : (!pending.isEmpty && pending.allSatisfy(ShelvedRun.replayable))))
        else {
            stop(clearMarks: false)
            return true
        }
        // Rotate only ordinary tasks of this call, never the requested target
        // or a draft that needs an exact window to verify delivery.
        if contextual, resumeID == nil, savedRuns.count >= ParkedTask.numbers.count {
            var protected = outsideConversation
            if let target { protected.insert(target) }
            if let index = ShelvedRun.evictionIndex(in:savedRuns,service:planner,protecting:protected) {
                savedRuns.remove(at:index)
            }
        }
        let occupied = Set(savedRuns.map(\.row.number))
        guard let number = resumeID ?? ParkedTask.numbers.first(where: { !occupied.contains($0) }) else {
            // Do not silently replace an unfinished ninth task or evict an older
            // draft. Keep the current work paused until the user frees a slot.
            transition(.paused, "已暂存 8 个任务。请先完成当前任务，或在指令台移除一项暂存后再切换。")
            return false
        }
        let state: ParkedTask.State =
            typing != nil
            ? .unfinishedText
            : interruptedAction != nil
                ? .uncertain : readOnlyReturn ? .checkResult : unanswered != nil ? .question : .draft
        let now = uptime()
        if policy.continuousLive, !outsideConversation.contains(trip.id) {
            session.conversation.keep(trip,display:policy.displayID,now:now,detail:status,
                                      unresolved:session.actions.pending(trip.id) || interruptedAction != nil || issuedLastControl || typing != nil,
                                      ledger:session.actions,fields:previousFields)
        }
        let row = ParkedTask(
            state: state, writing: .init(continuation: typing, completion: draftCompletion),
            id: trip.id, number: number, title: String(trip.title.prefix(64)),
            app: identity.application, steps: trip.steps.count, since: verifyAfterReturn?.row.since ?? Date(),
            nickname: returnName)
        var slot = ShelvedRun(
            row: row, trip: trip, window: identity, screen: screen,
            local: fromModel ? [] : pending, model: fromModel, service: fromModel ? planner : nil,
            uncertain: interruptedAction, typing: typing, draftCompletion: draftCompletion, spokenForm: spokenForm,
            previousFields: row.readOnly ? DraftFields() : previousFields,
            entered: row.readOnly ? nil : lastEntry, wasGuide: hintsOnly,
            stepLimit: policy.steps, requestLimit: policy.requests, received: enteredTexts, receipts: sentControls,
            remainingLabel: remainingLabel, question: unanswered,
            timestamp: verifyAfterReturn?.timestamp ?? now, parkedAt: now, bookmark: windowBookmark)
        slot.evidence = ResumeReceipts(entries:liveEntries,inputs:automaticInputs,run:inputRun)
        if contextual {
            slot.contextual = true
            slot.trip.screenWait = ScreenWait()
            slot.trip.clicks = DeliveredClicks()
            slot.local = []
            slot.model = true
            slot.service = planner
            slot.bookmark = nil
            _ = (planner as? ModelPlanner)?.remember(slot.trip,status:unanswered ?? "已暂存，未发出的动作已取消。")
        } else if policy.keepPictures, fromModel, let model = planner as? ModelPlanner, model.isPrivateSession {
            slot.returnView = model.leavingView(for:identity,on:screen,since:trip.started)
            if slot.returnView == nil, let last = lastScreen, last.focus.sameWindow(as:identity),
               last.monitor.id == screen, let page = pages.last, page.time >= trip.started,
               page.monitorID == screen, shareablePages.contains(page.id), let image = page.thumbnail,
               image.count <= 450_000 { slot.returnView = image }
        }
        savedRuns.removeAll { $0.row.id == trip.id }
        savedRuns.append(slot)
        cancelWorker(keepingWrite:keepingWrite)
        pending = []
        self.trip = nil
        basis = nil
        clearReturnState()
        detachSession()
        publishTasks()
        transition(.stopped, "已暂存任务 \(number)，可说「\(row.command)」。")
        return true
    }

    public var taskChoices: TaskChoices { TaskChoices(savedRuns, now: uptime()) }

    /// Only a direct edit in the task list can create a name. The task's
    /// original request and planner context are unchanged.
    public func nameTask(_ id: UUID, _ label: String) throws {
        pruneTasks()
        guard let index = savedRuns.firstIndex(where: { $0.row.id == id }), returning?.row.id != id else {
            throw SailError("任务已变化，请重新选择。")
        }
        let value = label.trimmed
        if !value.isEmpty {
            guard let key = TaskReference.key(for: value), TaskReference.parse("返回名为" + value + "的任务") == key else {
                throw SailError("取 2 至 12 个字、字母或数字，避开操作指令。")
            }
            let existing = taskChoices[key]
            guard existing == nil || existing == id, returnName.flatMap(TaskReference.key(for:)) != key else {
                throw SailError("已有任务使用这个名字，请换一个。")
            }
        }
        savedRuns[index].row.nickname = value.nilIfEmpty
        publishTasks()
    }

    public func needsServiceForReturn(_ reference: TaskReference) -> Bool {
        guard let id = taskChoices[reference] else { return false }
        return savedRuns.first(where: { $0.row.id == id })?.model == true
    }

    /// Looking up a partial sentence is a read-only operation. Do not prune
    /// the shelf, raise a window, read its contents or contact any service.
    public func previewReturn(_ text: String, since previous: TaskChoices? = nil, partial: Bool = false) -> ParkedTask?
    {
        let choices = taskChoices
        guard let select = partial ? TaskReference.hint(text) : TaskReference.parse(text), let id = choices[select],
            previous.map({ !choices.changed(select, since: $0) }) ?? true
        else { return nil }
        return parked.first { $0.id == id }
    }

    private func restoreTask(
        _ select: TaskReference, request: String, policy: NavigationPolicy, service: ScreenPlanner?,
        revision: SpokenOffer? = nil
    ) {
        guard let id = taskChoices[select], var saved = savedRuns.first(where: { $0.row.id == id }) else {
            if phase.active { pause("没有匹配的暂存任务。") } else { transition(.failed, "没有匹配的暂存任务，可能已完成或过期。") }
            return
        }
        guard saved.matches(service), policy.displayID == nil || policy.displayID == saved.screen else {
            if phase.active { pause("模型连接或显示器与原任务不一致。") } else { transition(.failed, "模型连接或显示器与原任务不一致，未恢复。") }
            return
        }
        if saved.contextual {
            guard policy.continuousLive, policy.runsDirectly, !outsideConversation.contains(id),
                  (service as? ModelPlanner)?.isPrivateSession == true else {
                if phase.active { pause("请在原自动操作通话中继续。") }
                else { transition(.failed,"请在原自动操作通话中继续。") }
                return
            }
        }
        let priorQuestion = saved.question
        if let revision {
            // Only edit the candidate. Until a fresh frame proves the original
            // window and draft, the retained record is left untouched.
            guard let service, saved.acceptsRevision, revision.intent == .change || revision.intent == .extend else { return }
            saved.trip.goal += "\n" + revision.intent.label + "（以此为准） " + revision.words
            saved.question = nil
            saved.remainingLabel = nil
            saved.local.removeAll()
            saved.model = true
            saved.service = service
        }
        if phase.active && !parkForReplacement(preserving:id) { return }
        cancelWorker()
        updateResultVisibility(RequestContinuity(previous: nil, request: request), newTask: true)
        clearReturnState()
        if policy.keepPictures { clearActivePictures() }
        else {
            forgetPictures()
            saved.returnView = nil
        }
        detachSession()
        self.planner = saved.model ? service : nil
        var limits = policy
        if saved.trip.mode == .coach || saved.wasGuide {
            limits.mode = .coach
        } else if saved.trip.mode == .review && limits.mode == .automatic && !limits.runsDirectly {
            limits.mode = .review
        }
        limits.steps = min(limits.steps, saved.stepLimit)
        limits.requests = min(limits.requests, saved.requestLimit)
        limits.cadence = limits.cadence.normalized
        self.policy = limits
        display = saved.screen
        self.trip = saved.trip
        self.trip?.progressInterval.newRequest()
        if limits.visualIntent, (service as? ModelPlanner)?.isPrivateSession == true { self.trip?.planFirst = true }
        self.trip?.phase = .preparing
        self.trip?.result = ""
        self.trip?.ended = nil
        if saved.contextual {
            saved.question = nil
            saved.remainingLabel = nil
            clearPreviousPlan()
        }
        unanswered = saved.question
        pending = saved.question.map { [.doAction(.ask($0))] } ?? saved.local
        fromModel = saved.model
        next = saved.model ? .observe : .complete
        basis = nil
        lastInput = nil
        lastEntry = saved.entered
        previousFields = saved.previousFields
        enteredTexts = saved.received
        sentControls = saved.receipts
        liveEntries = saved.evidence.entries
        automaticInputs = saved.evidence.inputs
        inputRun = saved.evidence.run
        remainingLabel = saved.remainingLabel
        interruptedAction = saved.uncertain
        typing = saved.typing
        draftCompletion = saved.draftCompletion
        spokenForm = saved.spokenForm
        readOnlyReturn = saved.row.readOnly
        hintsOnly = saved.wasGuide
        retries = 0
        repeats = 0
        stalled = 0
        crop = nil
        returning = saved
        resumeID = saved.row.number
        returnName = saved.row.nickname
        let command: String
        if case .named = select { command = saved.row.command } else { command = request }
        feedback = "用户要求「\(command)」。正在返回原任务。只依据当前画面和已发出的步骤继续，跳过已经做过的事。先核实当前进度。"
        if saved.contextual {
            feedback += " 暂存时所在应用「\(saved.row.app)」。从当前画面重新定位，必要时先打开或切换应用，不沿用旧坐标。"
            if let priorQuestion { feedback += " 上次待澄清的问题「\(priorQuestion)」。从最新对话中提取已补充的要求。" }
        }
        if let revision {
            feedback += revision.intent == .change
                ? " 用户已更正要求。以最新要求为准，取消所有尚未发出的旧动作。"
                : " 保留原进度，结合用户刚才补充的条件重新判断下一步。"
        }
        if readOnlyReturn {
            feedback += " 上次输入可能已经生效。现在只核对并说明观察到的结果，不允许进行任何输入。无法判断时请提问。"
        }
        launchWorker()
    }

    private func clearPreviousPlan() {
        trip?.screenWait = ScreenWait()
        trip?.liveOpening = nil
        trip?.searchFocus = nil
        trip?.blockedClick = nil
        trip?.missingApplication = nil
        trip?.addressEntryStep = nil
        policy.visualOpening = nil
        policy.focusBrowser = nil
        inheritedBrowser = nil
        endConversation()
        recalled = nil
        recalledSet = []
        comparisonsLeft = 0
        crop = nil
        lastScreen = nil
        (planner as? ModelPlanner)?.resumeFromCurrentScreen()
    }

    private func verifyWindowForReturn(_ task: ShelvedRun, token: UUID) async throws {
        transition(.verifying, "正在找回「\(task.row.title)」的窗口")
        if policy.mode != .coach, let control = surface as? any WindowReturning {
            if let bookmark = task.bookmark {
                try await bookmark(task.window)
            } else {
                try await control.returnToWindow(task.window)
            }
        }
        try check(token)
        let metadata = try await observe(.metadata, token)
        try task.check(metadata, text: false)
        let candidate =
            task.question == nil && task.entered != nil && task.uncertain == nil && !policy.preferPlanner
            && task.remainingLabel != nil
        if task.question != nil && task.entered == nil {
            takeBack(task)
            basis = metadata
        } else if !task.model || candidate || task.question != nil {
            let updated = try await observe(.words, token)
            try task.check(updated, text: true)
            try task.typing?.verify(updated, on: surface)
            if candidate, let label = task.remainingLabel {
                guard FinalLabel.exact(label, in: updated) != nil else {
                    throw SailError("原任务的最后一个按钮缺失或重名，请先核对。")
                }
                pending = [.locate(label, .click(.single, []))]
                basis = updated
                fromModel = false
                localReturn = true
                next = .complete
            }
            takeBack(task)
        }
    }

    private func takeBack(_ task: ShelvedRun) {
        if !task.contextual {
            deliveryFocus = task.window
            deliveryScreen = task.screen
            windowBookmark = task.bookmark
            verifyAfterReturn = task
        }
        savedRuns.removeAll { $0.row.id == task.row.id }
        returning = nil
        priorText = task.received
        priorControls = task.receipts
        publishTasks()
    }
}

private extension ShelvedRun {
    var acceptsRevision: Bool {
        !row.readOnly && uncertain == nil && typing == nil && draftCompletion == nil && spokenForm == nil
            && trip.goal.count < 8000
    }
}

extension Navigator {
    public var spokenContext: SpokenContext {
        let choices = outsideConversation.isEmpty ? taskChoices :
            TaskChoices(savedRuns.filter { !outsideConversation.contains($0.row.id) },now:uptime())
        var slots = [SpokenContext.Slot]()
        if let trip, !outsideConversation.contains(trip.id), phase.active, returning == nil {
            slots.append(.init(slot: 0, title: trip.title,
                               progress: (phase == .question ? status : unanswered).map { String($0.prefix(120)) }
                                   ?? "\(phase.title) · \(trip.steps.count) 步",
                               latest: String(trip.goal.suffix(180))))
        }
        for row in parked where !outsideConversation.contains(row.id) && choices[.number(row.number)] == row.id {
            let position = choices.position(of: row) ?? ""
            let goal = savedRuns.first { $0.row.id == row.id }?.trip.goal ?? row.title
            slots.append(.init(slot: row.number, title: (row.nickname.map { $0 + " " } ?? "") + row.title,
                               progress: row.progress + " " + position, latest: String(goal.suffix(180))))
        }
        return SpokenContext(generation: run, current: phase.active && slots.first?.slot == 0 ? trip?.id : nil,
                             phase: phase, choices: choices, slots: slots)
    }

    /// A locally running conversation cannot route a revision to a cloud planner.
    /// A manual review can never substitute for a later selected-mode check.
    public func confirmSpoken(_ offer: SpokenOffer, policy: NavigationPolicy, local: ModelPlanner?) throws {
        guard local == nil || local?.settings.onDevice == true else { throw SailError("双工任务仅可交给本机模型。") }
        try applySpoken(offer, policy: policy, service: local)
    }

    /// A new scored range can complete an independent tool request.
    /// Previous window coordinates are never inherited by this path.
    private func routeRevision(_ goal: String, replacing: Bool, visual: Bool) {
        policy.visualOpening = nil
        trip?.progressInterval.newRequest()
        if let current = trip, policy.toolAfterActivation(current), !session.actions.pending(current.id),
           interruptedAction == nil, !awaitingPartial, !readOnlyReturn, !hintsOnly {
            trip?.recheckIntent = true
            trip?.planFirst = false
            policy.visualIntent = false
            return
        }
        let launched = trip?.steps.count == 1 && trip?.liveOpening?.followsWithSearch(goal) == true
        let browserTool = !policy.continuousLive && !policy.preferPlanner && BrowserClause(goal)?.browser != nil
        let routedTool = policy.modelDirected && policy.planningRoute.text && !policy.needsAssignment
        let direct = replacing && (routedTool || !visual || browserTool) && (trip?.steps.isEmpty == true || launched) &&
            trip?.execution == nil && interruptedAction == nil && !issuedLastControl &&
            !awaitingPartial && !awaitingScreenAfterInput && !readOnlyReturn &&
            (routedTool || (!goal.contains("\n") && !ScreenReference.needsScreen(goal)))
        trip?.recheckIntent = direct
        trip?.planFirst = visual && !(direct && routedTool)
        let search = !visual && policy.liveCommand != nil && !awaitingPartial &&
            !awaitingScreenAfterInput && !issuedLastControl && interruptedAction == nil &&
            trip.flatMap { BrowserClause.followingActivation($0,provider:policy.searchProvider) } != nil
        policy.visualIntent = !direct && !search
    }

    private func followsObservedTab(_ item:PlanItem, in scene:Snapshot, goal:String) -> Bool {
        guard let followUp, let sent = privateDispatch, let current = trip, policy.continuousLive,
              pending.count == 1, (sequence?.count ?? 0) == 0, policy.visualOpening == nil,
              addition == nil, unresolvedSpeech == nil, checkpoint == nil,
              !surface.inputIsHeld, held == nil, !readOnlyReturn, verifyAfterReturn == nil,
              interruptedAction == nil, spokenForm == nil, draftCompletion == nil,
              !Boundary.sensitive(goal) else { return false }
        return followUp.covers(item,in:scene,goal:goal,after:sent,task:current.id,worker:run,
                               turn:dispatchTurn(for:current.id),step:current.steps.count,now:uptime())
    }

    private func consumeRenewal(_ item: PlanItem, in scene: Snapshot, decision: ActionDecision) -> Bool {
        defer { renewedDispatch = nil }
        guard let renewedDispatch, let sent = privateDispatch, sent.id == renewedDispatch,
              let trip, sent.step == trip.steps.count, sent.precedes(admittedSpeech(for: trip.id), task: trip.id, worker: run),
              decision == .allow, policy.runsDirectly, policy.continuousLive, fromModel,
              addition == nil, unresolvedSpeech == nil, checkpoint == nil, !surface.inputIsHeld,
              !readOnlyReturn, !localReturn, verifyAfterReturn == nil, interruptedAction == nil,
              held == nil, typing == nil, spokenForm == nil, draftCompletion == nil,
              policy.visualOpening == nil, !Boundary.sensitive(trip.goal), pending.count == 1,
              (sequence?.count ?? 0) == 0 else { return false }
        return sent.receipt?.matches(item, in: scene) == true
    }

    /// A non-contradictory addition can arrive between two actions. The
    /// executor consumes it at its next planning boundary. Never let an old
    /// batch continue for more than two steps without re-observing.
    private func applyAddition(_ token:UUID) -> Bool {
        if addition?.worker == token, session.plans.queuedReading?.request != policy.evidence {
            session.plans.cancelQueuedReading()
        }
        guard canConsumeAddition(token), let update = addition, let current = trip else { return false }
        // A verified opening may have landed on behalf of this exact
        // revision. The next step can use its editor receipt once.
        if update.retainedTarget == nil || update.through != current.steps.count ||
           session.plans.valuePreparation?.request != policy.evidence {
            session.plans.valuePreparation = nil
        }
        if let target = update.readingTarget, update.retainedTarget == nil,
           update.through == 0, current.steps.isEmpty, pending.isEmpty,
           let next = policy.evidence, next.task == current.id, next.step == 0, next.waitsForBoundary,
           next.amendment, next.explicitContinuation, next.preservesFirst, !next.revisedOpening,
           next.correctionStart == nil, !next.scansList, !next.checksPause, !next.checksCompletion {
            session.plans.valuePreparation = (next,target.source,target.page,0)
        }
        if let evidence = policy.evidence, evidence.task == current.id, evidence.purpose == .extend,
           evidence.amendment, !evidence.scansList, evidence.correctionStart == nil,
           !evidence.waitsForBoundary || evidence.canPrepareReplacementValue,
           current.steps.isEmpty, fromModel, let scene = basis, !scene.focus.secure, scene.focus.field != nil,
           case .direct(let item) = pending.first, case .text = item.action, !item.needsPermission,
           let spoken = session.conversation.inputSource(evidence,task:current.id),
           let input = SpokenValue(item.action,spoken:spoken), !input.literal,
           !ConversationHistory.privateContent(input.value) {
            session.plans.valuePreparation = (evidence, ReceiptTarget(scene), scene.browserTitleID, current.steps.count)
        }
        renewedDispatch = nil
        if let id = update.renewedDispatch, let sent = privateDispatch, sent.id == id,
           sent.receipt != nil, sent.step == current.steps.count,
           sent.precedes(admittedSpeech(for: current.id), task: current.id, worker: token),
           !awaitingPartial, !awaitingScreenAfterInput, interruptedAction == nil, !issuedLastControl,
           checkpoint == nil, !surface.inputIsHeld, !readOnlyReturn, verifyAfterReturn == nil,
           !Boundary.sensitive(update.goal) {
            renewedDispatch = id
        }
        liveOperation = nil
        retainedOperation = nil
        if let browser = current.searchFocus, current.steps.count == (current.liveOpening == nil ? 1 : 2),
           !current.hasPlanRequests, policy.liveCommand != nil {
            inheritedBrowser = (current.id,browser)
        }
        addition = nil
        landedCue = nil
        releaseStream()
        incompleteRow = nil
        trip?.execution?.close()
        pending = []
        if policy.continuousLive && policy.runsDirectly {
            liveEntries.markAddition()
            fencedSpeechControls = speechControls
        } else {
            priorText.formUnion(enteredTexts)
            priorControls.formUnion(sentControls)
        }
        trip?.blockedClick = nil
        finding = nil
        trip?.searchFocus = nil
        trip?.inspectionOnly = false
        trip?.screenWait = ScreenWait()
        planRecovery = PlanRecovery()
        updateResultVisibility(RequestContinuity(previous: current.goal, request: update.goal))
        trip?.adoptScope(policy.evidence)
        trip?.adoptGoal(update.goal)
        routeRevision(update.goal, replacing:update.replacesUtterance, visual:update.planFirst)
        selectionTrail = SelectionTrail()
        trip?.notes.append("说话过程中补充了目标，保留前面操作的结果。")
        feedback = String((feedback + "\n用户在操作期间补充了要求。核对已完成的步骤，仅做剩余部分。").suffix(1100))
        if renewedDispatch != nil {
            feedback += " 新一轮语音明确再次请求上一次导航操作。根据当前画面判断，只处理这一次新请求。"
        }
        next = .observe
        fromModel = true
        pointer = nil
        basis = nil
        sequence = nil
        crop = nil
        retries = 0
        stalled = 0
        // Count no-effect loops inside a plan, not across fresh user
        // instructions. Delivery and submission receipts still apply.
        repeats = 0
        lastInput = nil
        return true
    }

    /// A direct answer to a question resumes the exact waiting continuation.
    /// It is never a confirmation and cannot dismiss an operation checkpoint.
    public func answerPrivate(_ offer:SpokenOffer, askedIn original:SpokenContext, planner service:ModelPlanner, turn:Int? = nil) -> Bool {
        guard session.entryQuestion == nil, service.isPrivateSession, planner === service, offer.intent == .extend, offer.slot == 0,
              phase == .question, acknowledgement != nil, original == spokenContext, offer.context == original,
              let current = trip, current.id == original.current, !offer.words.trimmed.isEmpty,
              current.goal.count + offer.words.count + 8 <= 8000, ConversationCue.recognize(offer.words) == nil
        else { return false }
        supplement(offer.words,turn:turn)
        return true
    }

    package enum Reminder { case separate, matchingPrefix, sameRequest }

    /// A queued revision owns a separate delivery boundary. A receipt
    /// for an earlier clause must not make the new request look issued.
    package func reminder(_ words:String, task:UUID, turn:Int,
                          matchesTurn:@escaping @MainActor () -> Bool = { false }) -> Reminder {
        // A nudge is not a new action. This includes the intervals spent
        // locating a control, validating it and watching for its effect.
        if policy.continuousLive, policy.runsDirectly, running, let current = trip,
           current.id == task, addition == nil, checkpoint == nil, !awaitingSpeechRevision,
           !surface.inputIsHeld, held == nil, !hintsOnly, !readOnlyReturn,
           !current.inspectionOnly || (!current.forcedInspection && current.viewRule?.comparison == true),
           interruptedAction == nil, let owner = admittedSpeech(for:task), turn > owner,
           [.reading,.planning,.verifying,.performing,.waiting].contains(phase) {
            let selected = pending.first.map { instruction -> Bool in
                switch instruction {
                case .locate: return true
                case .direct(let item): return item.action.changesDesktop
                default: return false
                }
            } ?? false
            let unissued = current.onlyObservedLatestRequest ||
                (phase == .performing && pending.first == .doAction(.manageWorkspace)) ||
                (selected && !awaitingPartial && !awaitingScreenAfterInput && phase != .performing) ||
                (current.steps.last?.delivery == .observation && lastInput != nil && repeats > 0)
            let activeGoal = RequestContinuity.latest(current.goal)
            let echo = StepContinuity.ongoing(words, goal:activeGoal)
            if case .growing = echo { return .matchingPrefix }
            if echo == .same || StepContinuity.reminder(words,of:activeGoal,unissued:unissued) {
                if liveOperation?.task == task, liveOperation?.goal == current.goal {
                    retainedOperation = (task,run,matchesTurn)
                }
                if watchFrame != nil, phase == .waiting, ScreenWait.implicit(goal:current.goal) {
                    trip?.screenWait.expedite()
                    waitTick?.cancel()
                }
                return .sameRequest
            }
        }
        guard policy.continuousLive, policy.runsDirectly, running, let current = trip,
              current.id == task, phase == .planning || phase == .reading,
              checkpoint == nil, pending.isEmpty, !awaitingPartial, !surface.inputIsHeld,
              liveOperation == nil, held == nil, interruptedAction == nil,
              !current.forcedInspection, !awaitingScreenAfterInput, !awaitingSpeechRevision,
              !staleSpeech(turn,for:task), !LiveRevision.literal(words),
              !Boundary.sensitive(words), !ConversationCue.hasReplacement(words),
              !LocalIntent.isAsideOrRefusal(words) else { return .separate }
        let unissued:Bool
        let goal:String
        if let update = addition {
            guard update.task == task, update.worker == run, update.openingGoal == nil,
                  update.through == current.steps.count, update.renewedDispatch == nil,
                  let owner = admittedSpeech(for:task), owner < turn,
                  !current.steps.contains(where:{ $0.delivery == .partialInput || $0.delivery == .unverified }),
                  current.onlyObservedLatestRequest || update.goal.hasPrefix(current.goal + LiveRevision.additionSeparator)
            else { return .separate }
            goal = RequestContinuity.latest(update.goal)
            unissued = true
        } else {
            goal = RequestContinuity.latest(current.goal)
            unissued = current.onlyObservedLatestRequest
        }
        if unissued {
            switch PlanningFocus.pendingEcho(words,goal:goal) {
            case .same: return .sameRequest
            case .growing: return .matchingPrefix
            case .unrelated: break
            }
            switch PlanningFocus.progress(words,goal:goal) {
            case .same: return .sameRequest
            case .growing: return .matchingPrefix
            case .unrelated: break
            }
        }
        if unissued, !LiveRevision.literal(goal), !Boundary.sensitive(goal),
           !LiveRevision.isCorrection(words), PlanningFocus.urgency(words), !SpokenContinuation.needsObject(goal) {
            return .sameRequest
        }
        let prepared = current.steps.count == (current.liveOpening == nil ? 1 : 2)
            && inheritedBrowser?.task == task && current.steps.allSatisfy { $0.delivery == .desktop }
        guard unissued || prepared else { return .separate }
        if prepared, let app = inheritedBrowser?.app,
           (surface as? BrowserChecking)?.browserIsFrontmost(app) != true { return .separate }
        let echo:BrowserClause.Echo
        let intent = current.preparedQuery?.completion(goal) ?? goal
        if let prior = BrowserClause.restatement(intent), !prior.partial {
            echo = prior.clause.echo(words)
        } else if let prior = PlanningFocus.Search(goal), !prior.term.isEmpty,
                  let next = PlanningFocus.Search(words), prior.scope == next.scope {
            echo = prior.term == next.term ? .same : prior.term.hasPrefix(next.term) ? .growing : .unrelated
        } else { return .separate }
        switch echo {
        case .same: return .sameRequest
        case .growing: return .matchingPrefix
        case .unrelated: return .separate
        }
    }

    /// Include additions still queued behind an in-flight action. A later
    /// revision replaces only the newest utterance, never another turn.
    public func pendingGoal(for id: UUID) -> String? {
        guard let trip, trip.id == id else { return nil }
        if let addition, addition.task == id, addition.worker == run { return addition.goal }
        return trip.goal
    }

    /// A positive admission may arrive just after the first plan completed.
    /// Keep its receipts and accounting, never its pending controls or frame.
    public func continueRecent(_ words:String, for id:UUID, revision:LiveRevision? = nil,
                               policy limits:NavigationPolicy, planner model:ModelPlanner, turn:Int? = nil) -> LiveRevision? {
        continueRecent(words,for:id,revision:revision,policy:limits,planner:model,turn:turn,open:nil)
    }

    private func continueRecent(_ words:String, for id:UUID, revision:LiveRevision?,
                                policy limits:NavigationPolicy, planner model:ModelPlanner, turn:Int?,
                                open:OpenSpeech?, accepted:LiveRevision? = nil) -> LiveRevision? {
        let turn = turn ?? limits.speechTurn
        let now = uptime()
        guard phase == .finished, let recent = recentCompletion, recent.task == id,
              now <= max(recent.until, recent.resultUntil),
              !staleSpeech(turn, for: id),
              let previous = trip, previous.id == id, !outsideConversation.contains(id),
              model === planner, model.isPrivateSession, policy.displayID == limits.displayID,
              limits.continuousLive, limits.runsDirectly, !words.trimmed.isEmpty,
              !Boundary.sensitive(words), !ConversationHistory.privateContent(words),
              previous.steps.count < min(policy.steps,limits.steps),
              previous.requests < min(policy.requests,limits.requests) else { return nil }
        let updated: LiveRevision
        var priorResult: PreviousResult?
        if let accepted, let evidence = limits.evidence {
            // A model-authorized continuation keeps the trip's execution
            // receipts even if a reply finished between two microphone
            // deltas. Never replay coordinates or the prior input batch.
            guard accepted.trip == id, evidence.turn == turn, now <= recent.until,
                  !previous.forcedInspection, !session.actions.pending(id),
                  !surface.inputIsHeld, held == nil, !awaitingPartial,
                  accepted.spoken.utf8.elementsEqual(words.utf8),
                  evidence.purpose == .extend || evidence.amendment else { return nil }
            updated = accepted
        } else {
            guard !LocalIntent.isAsideOrRefusal(words), !ConversationCue.hasReplacement(words),
                  spokenContext.explicit(words) == nil, spokenContext.interruptedTopic(words) == nil else { return nil }
            if let revision {
                guard now <= recent.until else { return nil }
                // An inspection observed the newer words, but issued no input
                // for them. Only a new admission of that exact revision may
                // reopen it. A different turn cannot promote an unjudged tail.
                let observed = previous.forcedInspection ? words : revision.spoken
                guard revision.trip == id, previous.goal == revision.goal(for:observed) else { return nil }
                switch revision.compare(words) {
                case .added:
                    break
                case .replaced:
                    // A growing noun or query can finish *after* the first
                    // action. Preserve its receipts just as for an added clause.
                    guard !previous.forcedInspection, !previous.steps.isEmpty,
                          LiveRevision.continues(words, after: revision.spoken) else { return nil }
                case .unchanged:
                    return nil
                }
                updated = revision.revised(words)
            } else {
                let associated = open?.task == id && open?.turn == turn && open?.step == previous.steps.count &&
                    open?.words.trimmed.utf8.elementsEqual(words.utf8) == true && now <= recent.until
                guard !previous.forcedInspection,
                      associated || !RequestContinuity(previous:previous.goal,request:words).independent else { return nil }
                let chained = associated || LiveRevision.linkedClause(words) != nil
                let refinesView = previous.viewRule != nil && RequestContinuity.comparisonFollowUp(words,after:previous.goal)
                if now <= recent.resultUntil, let turn, let prior = speechAdmission, prior.task == id,
                   turn == prior.turn + 1, !surface.inputIsHeld, held == nil, !awaitingPartial,
                   !LiveRevision.literal(words), !ConversationHistory.privateContent(words),
                   refinesView || previous.dependsOnResult(words) || (chained && now <= recent.until) {
                    priorResult = PreviousResult(previous)
                }
                guard priorResult != nil || (now <= recent.until && chained) else { return nil }
                if !refinesView, priorResult != nil, model.hasVisualDraft(words,policy:limits) { return nil }
                if refinesView { priorResult = nil }
                updated = LiveRevision(trip:id,spoken:words,extending:previous.goal)
            }
        }
        let goal = updated.goal(for:words)
        guard goal.count <= 8000 else { return nil }
        updateResultVisibility(RequestContinuity(previous: previous.goal, request: goal))
        recentCompletion = nil
        history.removeAll { $0.id == id }
        var transfer:OpenLocator?
        if let draft = openLocator, draft.admitted, draft.worker == run, draft.speech.task == id,
           draft.speech.step == previous.steps.count, draft.speech.turn == turn,
           draft.goal.utf8.elementsEqual(goal.utf8) {
            transfer = draft
            openLocator = nil
        }
        cancelWorker()
        model.abandonDrafts()
        policy.steps = min(policy.steps,limits.steps)
        policy.requests = min(policy.requests,limits.requests)
        policy.liveCommand = limits.liveCommand
        policy.modelReady = limits.modelReady
        policy.evidence = limits.evidence
        policy.planningRoute = limits.planningRoute
        priorText = recent.text
        enteredTexts = recent.allText
        liveEntries = recent.entries
        automaticInputs = recent.inputs
        inputRun = recent.run
        liveEntries.markAddition()
        priorControls = recent.controls
        speechControls = recent.lastEntry
        fencedSpeechControls = recent.lastEntry
        trip?.ended = nil
        trip?.result = ""
        trip?.inspectionOnly = false
        trip?.screenWait = ScreenWait()
        trip?.blockedClick = nil
        if let priorResult {
            trip?.previousResult = priorResult
            trip?.issuedPosition = nil
            trip?.speechCoverage = SpeechCoverage()
            selectionTrail = SelectionTrail()
        }
        trip?.adoptScope(limits.evidence)
        trip?.adoptGoal(goal)
        trip?.searchFocus = nil
        routeRevision(goal,replacing:false,visual:limits.visualIntent)
        recalledSet = []
        comparisonsLeft = 0
        stalled = 0
        retries = 0
        repeats = 0
        lastInput = nil
        feedback = previous.forcedInspection
            ? "刚才只查看了补充要求，未替它发出操作。现在已收到该要求，请根据当前画面和已有回执完成余下部分。已经做过的标注和操作不要重复。"
            : "前面已完成。只处理新补充的部分，根据当前画面继续，已执行的操作不要重做。"
        fromModel = true
        next = .observe
        launchWorker(speechTurn: turn)
        transfer?.worker = run
        openLocator = transfer
        return updated
    }

    /// An already populated native search field needs no future argument.
    /// This applies only to the first standalone query. An amendment,
    /// pending write or alternative key can never use this proof.
    private func existingSearch(_ item:PlanItem, in scene:Snapshot, task:Trip,
                                evidence:SpeechRequest) -> RetainedTarget? {
        guard case .key(let key) = item.action, key.description == "return",
              policy.continuousLive, policy.modelDirected, policy.runsDirectly, !policy.needsAssignment,
              evidence.anchoredFirst, evidence.purpose == .plan, !evidence.amendment,
              !evidence.waitsForBoundary, !evidence.scansList, evidence.correctionStart == nil,
              evidence.step == 0, task.steps.isEmpty, fromModel, task.id == trip?.id,
              !item.needsPermission, !task.inspectionOnly, !task.checkingPosition, !task.missingGraphic,
              !task.forcedInspection, !hintsOnly, !readOnlyReturn, !localReturn, !awaitingPartial,
              !surface.inputIsHeld, !awaitingScreenAfterInput, !holdingForSpeech, !awaitingSpeechRevision,
              session.entryQuestion == nil, interruptedAction == nil, addition == nil, checkpoint == nil,
              !session.actions.hasDeliveryOrClaim(task.id), session.conversation.owns(evidence,task:task.id),
              session.actions.disposition(item,task:task.id,in:scene) == .existing,
              !ConversationHistory.privateContent(task.goal),
              policy.decision(item,goal:task.goal,on:scene,guide:false,uncertainReading:false,
                              resumingText:false,generated:true) == .allow,
              !BrowserNavigation.supports(scene.focus.bundle) || scene.browserTitleID != nil,
              let model = planner as? ModelPlanner, model.forecastStillCurrent(scene),
              let check = (surface as? any SearchTargetChecking)?.currentSearch(in:scene) else { return nil }
        // currentSearch captured a valid AX identity. Bind it now and check
        // again at the input boundary, including after any driver waits.
        return RetainedTarget(action:item.action,frame:scene,current:check,existingSearch:true)
    }

    // An incomplete continuation leaves the tail unresolved. Only the
    // first previously admitted, independently identified location can
    // pass. The very next input is held even if it came in the same batch.
    private func protectedHead(_ item:PlanItem, in scene:Snapshot, task:Trip) -> RetainedTarget? {
        // Activating a named, installed application has no dependency on
        // the current pixels. A browser query or shortcut still does.
        let activation:Bool
        if case .launch = item.action { activation = true } else { activation = false }
        guard let vote = session.continuity, !vote.activationOnly || activation,
              vote.task == task.id, task.steps.isEmpty,
              vote.head == policy.evidence, unreviewedTurn == vote.head.turn, .now < vote.until,
              session.conversation.inputSource(vote.head,task:task.id) != nil,
              fromModel || (activation && item.selectedApplication),
              !policy.needsAssignment, !task.inspectionOnly, !task.checkingPosition,
              !task.missingGraphic, !vote.head.scansList, !item.needsPermission, !scene.focus.secure,
              scene.focus.textFocus != true || scene.focus.field != nil,
              activation || !BrowserNavigation.supports(scene.focus.bundle) || scene.browserTitleID != nil,
              !hintsOnly, !readOnlyReturn, !localReturn, !surface.inputIsHeld,
              interruptedAction == nil, held == nil, checkpoint == nil, !task.forcedInspection,
              addition == nil, !awaitingPartial, !awaitingScreenAfterInput,
              !session.actions.pending(task.id), !holdingForSpeech, !awaitingSpeechRevision,
              let model = planner as? ModelPlanner,
              activation || model.forecastStillCurrent(scene) else { return nil }
        let proof:RetainedTarget
        switch item.action {
        case .launch:
            guard vote.head.anchoredFirst, vote.head.correctionStart == nil,
                  !vote.head.revisedOpening, !vote.head.checksPause, !vote.head.editorOnly,
                  !Boundary.sensitive(task.goal), !LiveRevision.literal(task.goal),
                  let app = retentionCandidate(item,in:scene,independent:true),
                  app.matches(item,in:scene) else { return nil }
            proof = app
        case .click(_, .single), .scroll(_, .some):
            guard !Boundary.sensitive(task.goal), !LiveRevision.literal(task.goal),
                  let location = retentionCandidate(item,in:scene,independent:true),
                  location.matches(item,in:scene) else { return nil }
            proof = location
        case .key:
            guard let search = existingSearch(item,in:scene,task:task,evidence:vote.head) else { return nil }
            proof = search
        default: return nil
        }
        return RetainedTarget(action:item.action,frame:scene,current:proof.current,
                              requiresIndependentStep:true,protectsHead:true,existingSearch:proof.existingSearch,
                              stillAuthorized:{ [weak self] in
            guard let self else { return false }
            return self.session.continuity == vote && self.policy.evidence == vote.head &&
                self.unresolvedSpeech == vote.task && self.unreviewedTurn == vote.head.turn &&
                self.trip?.steps.isEmpty == true && .now < vote.until
        })
    }

    private func retentionCandidate(_ item:PlanItem, in scene:Snapshot, independent:Bool) -> RetainedTarget? {
        if case .launch(let name) = item.action {
            guard independent, policy.modelDirected, let task = trip, task.steps.isEmpty,
                  !item.needsPermission, policy.recognizesApplication(name,in:task.goal) else { return nil }
            let id = task.id, original = task.goal
            return RetainedTarget(action:item.action,frame:scene,current:{ [weak self] in
                guard let self, self.trip?.id == id, self.trip?.steps.isEmpty == true else { return false }
                return self.policy.recognizesApplication(name,in:self.addition?.goal ?? original)
            },requiresIndependentStep:true)
        }
        if case .click(let point,.single) = item.action, let target = surface as? any EditableTargetChecking,
           let check = target.editableTarget(at:point,in:scene) {
            return RetainedTarget(action:item.action,frame:scene,current:check)
        }
        guard independent, let target = surface as? any NavigationTargetChecking,
              let check = target.navigationTarget(item.action,in:scene) else { return nil }
        return RetainedTarget(action:item.action,frame:scene,current:check,requiresIndependentStep:true)
    }

    private func verifiedOpening(_ instruction: Instruction, in scene:Snapshot,
                               after prior:SpeechRequest, for next:SpeechRequest, task:Trip) -> RetainedTarget? {
        guard next.task == task.id, next.step == task.steps.count, next.continues(prior),
              task.steps.allSatisfy({ $0.delivery != .partialInput && $0.delivery != .unverified }),
              !task.inspectionOnly, !task.checkingPosition, !task.missingGraphic,
              !scene.focus.secure, scene.focus.textFocus != true || scene.focus.field != nil,
              (!BrowserNavigation.supports(scene.focus.bundle) || scene.browserTitleID != nil),
              !session.actions.pending(task.id), !surface.inputIsHeld, !awaitingPartial, !awaitingScreenAfterInput,
              !holdingForSpeech, !awaitingSpeechRevision, !hintsOnly, !readOnlyReturn, !localReturn,
              interruptedAction == nil, held == nil, checkpoint == nil,
              case .direct(let item) = instruction,
              !item.needsPermission, item.destinationWindow == nil, !item.requiresMenuPress,
              !item.requiresNativePress, !item.reuseLinkTab, item.browserNavigation == nil,
              item.replyPin == nil, !Boundary.sensitive(task.goal),
              let model = planner as? ModelPlanner, model.forecastStillCurrent(scene) else { return nil }
        if let proof = addition?.retainedTarget {
            guard !proof.requiresIndependentStep || next.preservesFirst else { return nil }
            return proof.matches(item,in:scene) ? proof : nil
        }
        let independent = next.preservesFirst && !next.scansList
        if let proof = waitingTarget {
            guard !proof.requiresIndependentStep || independent else { return nil }
            return proof.matches(item,in:scene) ? proof : nil
        }
        return retentionCandidate(item,in:scene,independent:independent)
    }

    public func addPrivate(_ text:String, for expected:UUID, replacement:Bool, planner service:ModelPlanner,
                           planFirst:Bool = false, turn:Int? = nil, renewed:Bool = false,
                           admission:NavigationPolicy? = nil) -> Bool {
        guard service.isPrivateSession, planner === service, let current = trip, current.id == expected,
              !staleSpeech(turn, for: expected),
              phase.active, ![.paused,.question,.approval,.guiding].contains(phase),
              typing == nil, draftCompletion == nil, spokenForm == nil, returning == nil, verifyAfterReturn == nil,
              !text.trimmed.isEmpty, text.count <= LiveOperator.speechLimit else { return false }
        let previous = addition?.goal ?? current.goal
        let goal = replacement ? text : previous + LiveRevision.additionSeparator + text
        guard goal.count <= 8000 else { return false }
        if admission?.modelReady != true, !renewed, speechHold == nil, policy.continuousLive, policy.runsDirectly,
           [.planning,.reading,.preparing].contains(phase), !current.forcedInspection,
           (!replacement || text.hasPrefix(previous)), PlanningFocus.comparisonReminder(text,of:previous) {
            resolveSpeech()
            LatencyTrace.record(.revisionBatch,outcome:.unchanged,task:expected,kind:.visual)
            return true
        }
        // A status nudge carries no new action. Keep the exact pending
        // plan and its turn, while allowing later words to revise it.
        if admission?.modelReady != true, !replacement, !renewed, phase == .planning, speechFlights != nil,
           policy.continuousLive, policy.runsDirectly, !LiveRevision.literal(previous),
           PlanningFocus.urgency(text), !SpokenContinuation.needsObject(RequestContinuity.latest(previous)) {
            resolveSpeech()
            LatencyTrace.record(.revisionBatch,outcome:.unchanged,task:expected,kind:.visual)
            return true
        }
        if speechHold != nil {
            // No worker is left to consume an addition. Resume through the
            // same guarded replanning path as an accepted correction.
            guard let turn else { return false }
            var limits = policy
            if let evidence = admission?.evidence {
                limits.evidence = evidence
                limits.modelReady = true
                limits.planningRoute = evidence.route
            }
            if turn != limits.speechTurn { limits.liveCommand = nil }
            limits.visualIntent = planFirst
            do {
                try updatePrivate(goal, for: expected, policy: limits, planner: service, turn: turn)
                return true
            } catch { return false }
        }
        // Only a replay of this turn's unissued revision can join it. A new
        // utterance, even with identical words, has its own admission.
        if replacement, samePendingPlan(goal, think: planFirst, current: current, turn: turn) {
            return true
        }
        var repeatID: UUID?
        if renewed, !replacement, addition == nil, policy.continuousLive, policy.runsDirectly,
           let sent = privateDispatch, sent.precedes(turn, task: expected, worker: run),
           sent.turn == admittedSpeech(for: expected),
           current.goal.components(separatedBy: LiveRevision.additionSeparator).last?.utf8.elementsEqual(text.utf8) == true {
            repeatID = sent.id
        }
        let waitingForPage = phase == .waiting && watchFrame != nil
        // Once the first clause has won, later deltas in its unfinished
        // tail must not withdraw it during OCR or the final target check.
        // Never extend the allowance beyond that one already selected step.
        let opening: String?
        if admission?.evidence == nil, policy.continuousLive, policy.runsDirectly, replacement, !renewed, !waitingForPage,
           let turn, admittedSpeech(for:expected) == turn, let update = addition,
           update.task == expected, update.worker == run, update.planFirst == planFirst,
           let head = update.openingGoal, update.through == current.steps.count + 1,
           (update.goal.utf8.elementsEqual(goal.utf8) || LiveRevision.continues(goal,after:update.goal)),
           !Boundary.sensitive(goal),
           !LocalIntent.isAsideOrRefusal(goal),
           (SpeechFlights.Request(goal:goal,think:planFirst,turn:turn).retains(head)
            || PlanningFocus.fieldExtension(goal,after:head)) {
            opening = head
        } else {
            opening = nil
        }
        let finishHead:Bool
        var proof:RetainedTarget?
        if let next = admission?.evidence {
            defer { waitingTarget = nil }
            // The UI trims the displayed goal. Retention must compare the
            // admitted microphone bytes, including any leading whitespace.
            if let prior = policy.evidence, let first = pending.first, let scene = basis, !waitingForPage,
               !planFirst, fromModel, !renewed, let bound = session.conversation.intents[prior.id]?.revision,
               bound.trip == current.id, goal.utf8.starts(with:bound.goal(for:bound.spoken).utf8) {
                proof = verifiedOpening(first,in:scene,after:prior,for:next,task:current)
            }
            finishHead = proof != nil
        } else if policy.continuousLive, policy.runsDirectly, !renewed, !waitingForPage,
           !current.inspectionOnly, !hintsOnly, !readOnlyReturn, !awaitingPartial,
           interruptedAction == nil, !surface.inputIsHeld, held == nil, liveOperation == nil,
           policy.visualOpening == nil, fromModel, let first = pending.first,
           let turn, let owner = admittedSpeech(for:expected), turn >= owner,
           addition == nil || (owner == turn && addition?.through == current.steps.count + 1) {
            let before = RequestContinuity.latest(current.goal)
            let after = RequestContinuity.latest(text)
            let retainField = replacement && owner == turn && !Boundary.sensitive(goal)
                && StepContinuity.reusableFocus(first) && PlanningFocus.fieldExtension(goal,after:current.goal)
            finishHead = retainField || !SpokenSubject.changesLocation(goal,after:current.goal) &&
                StepContinuity.keepsHead(first,previous:before,revised:after,
                replacing:replacement && !text.hasPrefix(current.goal + LiveRevision.additionSeparator))
        } else { finishHead = false }
        let limit: Int
        if opening != nil || finishHead {
            limit = current.steps.count + 1
        } else if policy.continuousLive {
            // Preserve a pending app launch but don't drain an old keyboard
            // batch with a shorter query before the next look.
            let starting = !fromModel && liveOperation == nil &&
                (current.liveOpening != nil || (current.searchFocus != nil &&
                    !SpokenSubject.changesLocation(goal,after:current.goal)))
            limit = current.steps.count + (starting ? pending.count : 0)
        } else {
            limit = waitingForPage ? current.steps.count : (addition?.through ?? current.steps.count + min(pending.count,2))
        }
        pendingInspection = nil
        resolveSpeech()
        let priorTurn = dispatchTurn(for: expected)
        policy.planningRoute = admission?.planningRoute ?? .automatic
        policy.modelReady = admission?.modelReady == true
        if let evidence = admission?.evidence { policy.evidence = evidence }
        // Do not let a previous turn authorize a new literal query.
        // Carry only the verifier, never mode, budget or permissions.
        if let turn, turn != policy.speechTurn, policy.continuousLive {
            policy.liveCommand = nil
            policy.speechTurn = turn
            if let admission, admission.speechTurn == turn, admission.allowsLiveShortcut,
               admission.displayID == policy.displayID, admission.searchProvider == policy.searchProvider {
                policy.liveCommand = admission.liveCommand
            }
        }
        admitSpeech(turn, for: expected)
        repairDelay?.cancel()
        addition = LiveAddition(task:expected,worker:run,goal:goal,through:limit,planFirst:planFirst,
                                replacesUtterance:replacement,renewedDispatch:repeatID,priorTurn:priorTurn,
                                openingGoal:opening,retainedTarget:proof)
        listeningAfterLaunch?.cancel()
        if current.liveOpening != nil || current.searchFocus != nil || policy.visualOpening != nil { finishSpeaking() }
        if waitingForPage { waitTick?.cancel() }
        if opening != nil || finishHead {
            LatencyTrace.record(.openingKept, task:expected, step:limit)
            return true
        }
        if pending.isEmpty { stepStream?.fail(CancellationError()) }
        if phase == .planning, pending.isEmpty, held == nil {
            // The in-flight assignment may still answer which task owns
            // this prefix. Keep one pending update, never its old gesture.
            if let base = policy.assessment, let next = admission?.evidence,
               next.continues(base.request), goal.utf8.starts(with:base.words.utf8) {
                return true
            }
            // Completing an application name unlocks the normal launch path.
            // Re-enter plan immediately instead of waiting for either model.
            let canLaunch = admission?.evidence == nil && !planFirst && policy.localIntents && !policy.preferPlanner && current.steps.isEmpty
                && current.missingApplication == nil && (
                    LiveOpening.leadingApp(goal,names:policy.liveApplicationNames) != nil ||
                    (surface as? BrowserChecking)?.desktopLaunchNames.map { LiveOpening.desktop(goal,names:$0) != nil } == true)
            var revised = current
            revised.goal = goal
            revised.planFirst = planFirst
            let canSearch = admission?.evidence == nil && policy.allowsLiveShortcut && policy.liveCommand != nil &&
                BrowserClause.followingActivation(revised,provider:policy.searchProvider) != nil
            // A visual flight can refresh its frame, but cannot select a
            // newly requested text tool. Let the normal planner consume
            // that revision with the activation receipt still attached.
            let switchToTool = admission?.modelDirected == true && admission?.planningRoute == .tools &&
                !policy.needsAssignment && (current.steps.isEmpty || admission?.toolAfterActivation(revised) == true)
            if let speechFlights, !canLaunch, !canSearch, !switchToTool,
               !speechFlights.latest.goal.utf8.elementsEqual(goal.utf8),
               speechFlights.append(goal,think:planFirst,turn:turn,
                                    speaking:speakingForTask?(expected) == true,evidence:admission?.evidence) { return true }
            speechFlights?.cancel()
            service.supersedePlan()
        }
        return true
    }

    private func samePendingPlan(_ goal: String, think: Bool, current: Trip, turn: Int?) -> Bool {
        guard let turn, admittedSpeech(for: current.id) == turn,
              policy.continuousLive, !awaitingScreenAfterInput,
              phase == .preparing || phase == .reading || phase == .planning,
              pending.isEmpty, checkpoint == nil, !awaitingPartial, interruptedAction == nil,
              !issuedLastControl, typing == nil, draftCompletion == nil, spokenForm == nil, held == nil,
              !current.inspectionOnly, pendingInspection == nil, !readOnlyReturn,
              policy.visualOpening == nil, !planRecovery.isRecovering else { return false }
        if let addition {
            return addition.worker == run && addition.task == current.id && addition.planFirst == think &&
                addition.goal.utf8.elementsEqual(goal.utf8)
        }
        // An identical revision may arrive while planning step N, after the
        // executor already recorded earlier steps. It never renews them.
        return current.planFirst == think && current.goal.utf8.elementsEqual(goal.utf8)
    }

    /// A correction of the current utterance replaces its unissued plan.
    /// Keep the same Trip, receipts, accounting and active display. Never
    /// convert a revision into approval of a queued operation.
    public func updatePrivate(_ newGoal:String, for expected:UUID, policy limits:NavigationPolicy,
                              planner service:ModelPlanner, turn:Int? = nil, replacingRequest:Bool = false) throws {
        let turn = turn ?? limits.speechTurn
        var limits = limits
        limits.speechTurn = turn
        guard let current = trip, current.id == expected, phase.active,
              !staleSpeech(turn, for: expected),
              service.isPrivateSession, planner === service, self.policy.displayID == limits.displayID,
              self.policy.mode == limits.mode, returning == nil, verifyAfterReturn == nil,
              !newGoal.trimmed.isEmpty, newGoal.count <= 8000 else { throw SailError("上次任务已变化，已丢弃过期的指令。") }
        if replacingRequest {
            guard let turn, awaitingReplacement(turn:turn) else { throw SailError("任务已变化，未使用旧的更正。") }
        }
        if !replacingRequest, ForecastPolicy(limits) == ForecastPolicy(policy), limits.pace == policy.pace,
           limits.liveApplicationNames == policy.liveApplicationNames, limits.visualOpening == nil,
           samePendingPlan(newGoal, think: limits.visualIntent, current: current, turn: turn) {
            return
        }
        let fromHold = holdingForSpeech
        if let hold = speechHold {
            guard fromHold, let turn, turn >= hold.currentTurn, .now < hold.expires,
                  limits.continuousLive, limits.runsDirectly,
                  checkpoint == nil, !surface.inputIsHeld else { throw SailError("任务已变化，请重新说明要求。") }
        } else if phase != .paused { pause("已收到同一句话的新内容。") }
        guard (phase == .paused || fromHold), !readOnlyReturn, interruptedAction == nil, !issuedLastControl,
              typing == nil, draftCompletion == nil, spokenForm == nil, held == nil else {
            throw SailError("前一步可能已发出，已保留进度，下一步需要先核对画面。")
        }
        priorText.formUnion(enteredTexts)
        priorControls.formUnion(sentControls)
        service.abandonDrafts()
        unanswered = nil
        basis = nil
        pending = []
        remainingLabel = nil
        crop = nil
        stalled = 0
        retries = 0
        trip?.blockedClick = nil
        trip?.inspectionOnly = false
        trip?.screenWait = ScreenWait()
        updateResultVisibility(RequestContinuity(previous: current.goal, request: newGoal))
        trip?.adoptGoal(newGoal)
        if replacingRequest { trip?.retireRequest() }
        if fromHold {
            worker?.cancel()
            resolveSpeech()
            LatencyTrace.record(.speechResumed, outcome: .ok, task: expected, step: current.steps.count)
            policy.liveCommand = limits.liveCommand
            trip?.searchFocus = nil
            finding = nil
            liveEntries.markAddition()
            fencedSpeechControls = speechControls
        }
        routeRevision(newGoal, replacing: !fromHold || current.steps.isEmpty, visual:limits.visualIntent)
        feedback = "用户正在补充或更正同一句话。以最新请求为准。已发出的动作看步骤回执和当前画面，不得重复。"
        fromModel = true
        next = .observe
        launchWorker(speechTurn: turn)
    }

    public func confirmPrivate(_ offer: SpokenOffer, policy: NavigationPolicy, planner: ModelPlanner,
                               opening: VisualOpening? = nil, turn: Int? = nil) throws {
        guard planner.isPrivateSession else { throw SailError("请先接通实时对话。") }
        // A stale confirmation must not discard a draft already bound to
        // the accepted trip while its worker is waiting to read the screen.
        guard canAdmit(offer) else { throw SailError("任务或进度已变，请重新说明要做的事。") }
        var policy = policy
        policy.speechTurn = turn ?? policy.speechTurn
        if let opening {
            guard policy.runsDirectly, policy.cadence.pipeline, !policy.visualIntent,
                  offer.intent == .begin, !offer.context.hasTargets, !phase.active,
                  opening.words.utf8.elementsEqual(offer.words.utf8), ink.visible.isEmpty else {
                throw SailError("这句提前操作已失效。")
            }
            policy.visualOpening = opening
        }
        let previous = trip?.id
        if offer.intent == .begin {
            let found = planner.selectDraft(offer.words,policy:policy)
            guard found || opening == nil else { throw SailError("提前看屏的结果已过期。") }
        } else { planner.abandonDrafts() }
        do { try applySpoken(offer, policy:policy, service:planner) }
        catch { planner.abandonDrafts(); throw error }
        if offer.intent == .begin {
            guard let active = trip, active.id != previous, self.planner === planner, running,
                  active.goal.utf8.elementsEqual(offer.words.utf8) else {
                planner.abandonDrafts()
                return
            }
            planner.bindSelectedDraft(to: active.id, policy: self.policy)
        }
        if let id = trip?.id, self.planner === planner, running { admitSpeech(policy.speechTurn, for: id) }
    }

    private func canAdmit(_ offer: SpokenOffer) -> Bool {
        spokenContext == offer.context && offer.actionable && !running && returning == nil
    }

    func applySpoken(_ offer: SpokenOffer, policy requested: NavigationPolicy, service: ScreenPlanner?) throws {
        let stale = SailError("任务或进度已变，请重新说明要做的事。")
        let protected = SailError("上次输入可能已生效，请先核对原稿。原进度已保留。")
        guard canAdmit(offer) else { throw stale }
        var limits = requested
        if limits.mode == .automatic && !limits.runsDirectly { limits.mode = .review }
        // If a switch comes before the first observation, the ongoing
        // private screen stream may already have a verifiable window. Keep
        // the request, never unissued input or an old coordinate.
        if phase == .paused, deliveryFocus == nil, trip?.steps.isEmpty == true,
           let live = service as? ModelPlanner, live === planner, live.isPrivateSession,
           limits.displayID == self.policy.displayID, let frame = live.privateAnchor(on:limits.displayID) {
            identifyWindow(frame.focus,on:frame.monitor.id)
            if offer.intent != .returnTo || offer.slot != 0 {
                fromModel = true
                pending = []
                next = .observe
            }
        }
        func canPark() throws {
            guard phase.active, !canParkAsContext else { return }
            if deliveryFocus == nil, trip?.steps.isEmpty == true, offer.intent == .begin,
               let live = service as? ModelPlanner, live === planner, live.isPrivateSession {
                // No verified window or delivered step exists. The abandoned
                // draft may be stopped, but must never be replayed later.
                return
            }
            guard let focus = deliveryFocus, deliveryScreen != nil, focus.process > 0, focus.window != 0,
                !focus.secure, !Boundary.restricted(focus.bundle),
                fromModel ? planner != nil : (!pending.isEmpty && pending.allSatisfy(ShelvedRun.replayable))
            else { throw SailError("还未核对原窗口，无法安全暂存当前进度。请先结束或恢复当前任务。") }
        }
        if offer.intent == .begin {
            guard ConversationCue.recognize(offer.words) == nil, TaskReference.parse(offer.words) == nil,
                TaskChange.parse(offer.words) == nil else { throw stale }
            let parsed = try limits.continuousLive && service != nil ? nil : Commands.parse(offer.words)
            guard service != nil || parsed != nil else { throw SailError("这条指令需要启用本机任务模型。") }
            try canPark()
            guard parkForReplacement() else { throw SailError(status) }
            start(offer.words, policy: limits, planner: service)
            return
        }
        let editing = offer.intent == .change || offer.intent == .extend
        guard let slot = offer.slot, editing || offer.intent == .returnTo else { throw stale }
        let mismatch = SailError("原任务所用模型或显示器不同，请先结束通话再处理原任务。")
        if editing && service == nil { throw SailError("修改原任务需要本机任务模型。") }
        let target: UUID
        if slot == 0 {
            guard phase == .paused, let current = trip else { throw stale }
            guard (!fromModel || (planner != nil && planner === service)),
                  limits.displayID == nil || limits.displayID == deliveryScreen || (canParkAsContext && limits.displayID == self.policy.displayID) else { throw mismatch }
            if !editing {
                if self.policy.mode != .coach {
                    self.policy.mode = limits.mode
                    self.policy.stepReview = limits.stepReview
                }
                resume()
                return
            }
            guard !readOnlyReturn, interruptedAction == nil, !issuedLastControl, typing == nil,
                draftCompletion == nil, spokenForm == nil, current.goal.count < 8000 else { throw protected }
            try canPark()
            guard parkForReplacement() else { throw SailError(status) }
            target = current.id
        } else {
            guard let id = taskChoices[.number(slot)] else { throw stale }
            target = id
        }
        guard let saved = savedRuns.first(where: { $0.row.id == target }),
            taskChoices[.number(saved.row.number)] == target else { throw stale }
        guard saved.matches(service), limits.displayID == nil || limits.displayID == saved.screen,
              !saved.contextual || (limits.continuousLive && limits.runsDirectly) else { throw mismatch }
        guard !editing || saved.acceptsRevision else { throw protected }
        try canPark()
        if phase.active, !parkForReplacement(preserving:target) { throw SailError(status) }
        restoreTask(.number(saved.row.number), request: saved.row.command, policy: limits, service: service,
                    revision: editing ? offer : nil)
    }
}

extension Navigator {
    /// A proposal is local to one screen and one exact spoken addition.
    /// Finishing a task, renewing it or issuing another input invalidates it.
    private struct OpenLocator {
        let speech:OpenSpeech
        var worker:UUID
        let basis:Snapshot
        let gesture:Instruction?
        let review:OpenReview?
        let goal:String
        var admitted = false

        init(_ speech:OpenSpeech, worker:UUID, basis:Snapshot, previous:String,
             gesture:Instruction? = nil, review:OpenReview? = nil) {
            self.speech = speech
            self.worker = worker
            self.basis = basis
            self.gesture = gesture
            self.review = review
            let base = previous.components(separatedBy:LiveRevision.additionSeparator)
            let prefix = speech.prefix.isEmpty ? base[...] : base.dropLast()
            goal = (Array(prefix) + [speech.words.trimmed]).joined(separator:LiveRevision.additionSeparator)
        }
    }

    package func closeOpenTask() {
        session.tailQuestion = nil
        session.continuity = nil
        openTask.reset()
        openLocator?.review?.cancel()
        openLocator = nil
    }

    package func withdrawOpenSpeech() {
        session.tailQuestion = nil
        session.continuity = nil
        openTask.withdraw()
        if openLocator?.admitted != true { openLocator = nil }
    }

    package func openTaskOwns(turn:Int) -> Bool { openTask.latest?.turn == turn && openTask.reviewing }

    // The desktop step has a receipt but the user may still be finishing
    // the same sentence. Only a terminal, non-interactive answer can be
    // released. This path cannot drain a batch or authorize a new click.
    private func canReviewDelivery(_ speech:OpenSpeech) -> Bool {
        guard speech.checksDelivery, speech.quiet, !speech.retainOnly, !speech.awaitingVerdict,
              !speech.prefix.isEmpty, fromModel, running, phase == .waiting, next == .complete,
              pending.count == 1, case .direct(let item) = pending.first,
              case .answer = item.action, item.replyPin == nil, (sequence?.count ?? 0) == 0,
              !holdingForSpeech, !awaitingSpeechRevision, !stopAfterDispatch,
              waitingInput == nil, pendingInspection == nil, !reviewedOutput,
              unresolvedSpeech == speech.task, unreviewedTurn == speech.turn,
              let prior = policy.evidence, prior.turn == speech.turn,
              prior.revision < speech.revision, prior.step + 1 == speech.step,
              session.conversation.owns(prior,task:speech.task) else { return false }
        return hasAcknowledgedStep(speech)
    }

    private func hasAcknowledgedStep(_ speech:OpenSpeech) -> Bool {
        guard let sent = privateDispatch, sent.task == speech.task, sent.worker == run,
              sent.turn == speech.turn, sent.step == speech.step, sent.issued != nil,
              !session.actions.pending(speech.task), !session.actions.submitted(sent.id),
              session.actions.state(sent.id) == .acknowledged || session.actions.state(sent.id) == .observed
        else { return false }
        return true
    }

    // A repeat can close a delivered turn but never release queued work.
    // Use the same desktop receipt for spoken and screen-backed reviews.
    private func settledRepeat(_ speech:OpenSpeech, _ reading:OpenTaskReading) -> Bool {
        guard reading.relation == .duplicate, !reading.planFirst, reading.gesture == nil,
              speech.quiet, !speech.awaitingVerdict, !speech.prefix.isEmpty,
              phase == .waiting, pending.isEmpty, stepStream == nil, planTicket == nil,
              !fromModel || next == .complete, waitingInput == nil, pendingInspection == nil,
              speech.step > 0, trip?.steps.last?.delivery == .desktop else { return false }
        return hasAcknowledgedStep(speech)
    }

    private func ownsOpenSpeech(_ speech:OpenSpeech, model:ModelPlanner) -> Bool {
        let localVote = speech.retainOnly && !speech.quiet && speech.continuity != nil
        guard let current = trip, current.id == speech.task, current.steps.count == speech.step,
              let prior = policy.speechTurn, prior <= speech.turn,
              !outsideConversation.contains(current.id), planner === model, model.isPrivateSession,
              policy.continuousLive, policy.runsDirectly, !rehearsal, !hintsOnly, !readOnlyReturn,
              !current.inspectionOnly, !current.forcedInspection,
              !current.checkingPosition || speech.checksDelivery,
              localVote || (!Boundary.sensitive(current.goal) && !LiveRevision.literal(current.goal)),
              !ConversationHistory.privateContent(current.goal),
              !speech.checksTail || (!Boundary.sensitive(speech.words) && !ConversationHistory.privateContent(speech.words)),
              checkpoint == nil, returning == nil, verifyAfterReturn == nil,
              interruptedAction == nil, typing == nil, draftCompletion == nil, spokenForm == nil,
              held == nil, !surface.inputIsHeld, !awaitingSpeechRevision,
              ![.approval,.guiding,.paused,.question].contains(phase) else { return false }
        if speech.prefix.isEmpty {
            guard prior < speech.turn ||
                  (holdingForSpeech && ConversationCue.revisedRequest(speech.words) != nil) else { return false }
        } else {
            guard prior == speech.turn, let base = pendingGoal(for:current.id),
                  RequestContinuity.latest(base).trimmed.utf8.elementsEqual(speech.prefix.trimmed.utf8)
            else { return false }
        }
        if phase == .finished {
            guard let recent = recentCompletion, recent.task == current.id,
                  !current.steps.isEmpty, uptime() <= recent.until,
                  uptime() - lastTaskActivity <= ConversationCoordinator.lifetime else { return false }
        } else if !running { return false }
        return true
    }

    package func receiveOpenSpeech(_ speech:OpenSpeech?, model:ModelPlanner,
                                   deliver:@escaping @MainActor (OpenSpeech,OpenTaskReading) -> Void) {
        guard let speech, ownsOpenSpeech(speech,model:model) else {
            withdrawOpenSpeech()
            return
        }
        if let old = openLocator, !old.speech.sameSource(speech) {
            old.review?.cancel()
            openLocator = nil
        }
        // Even the paths that skip speculative planning must invalidate
        // the previous revision's permission before returning.
        let priorVote = session.continuity
        session.continuity = nil
        // While an admitted tool owns this prefix, an unscored suffix
        // cannot supply a location for it. A new route or the pause will
        // republish the latest source through the same queue.
        if speech.awaitingVerdict, !speech.prefix.isEmpty,
           policy.evidence?.route == .tools, policy.evidence?.turn == speech.turn,
           phase == .planning || phase == .waiting {
            openTask.withdraw()
            return
        }
        if !speech.retainOnly, running, unresolvedSpeech == nil, !holdingForSpeech {
            // A new microphone turn may have no prior admission yet.
            // Protect the existing task before the next input check.
            heardMore(for:speech.task,turn:speech.turn)
        }
        // An unbound worker cannot use an ordinary open-task answer:
        // that reader has neither the candidate list nor its receipts.
        // New covered speech replaces the pending assignment in receive.
        if policy.needsAssignment, !speech.checksTail, !speech.checksDelivery {
            openTask.withdraw()
            return
        }
        if let vote = speech.continuity, !speech.quiet || vote.activationOnly,
           vote.task == speech.task, vote.head.turn == speech.turn, vote.revision == speech.revision,
           speech.step == 0, !speech.prefix.isEmpty, vote.head == policy.evidence,
           unresolvedSpeech == speech.task, unreviewedTurn == speech.turn {
            session.continuity = vote
            if vote != priorVote, listeningAfterLaunch?.isCancelled == false,
               case .direct(let head) = pending.first, let trip {
                // A lightweight proposal has no stored screenshot. Wake the
                // worker to re-sample metadata and verify the same application.
                if head.selectedApplication, case .launch = head.action, waitingInput == vote.head {
                    listeningAfterLaunch?.cancel()
                } else if let scene = basis, protectedHead(head,in:scene,task:trip) != nil {
                    listeningAfterLaunch?.cancel()
                }
            }
        }
        // A continuity vote can only release a verified first target. It
        // cannot open an additional model lane for protected payloads.
        if speech.retainOnly, let goal = trip?.goal,
           Boundary.sensitive(goal) || LiveRevision.literal(goal) || Boundary.sensitive(speech.words) {
            openTask.withdraw()
            return
        }
        let worker = run
        openTask.submit(speech,prepare:{ [weak self, weak model] pending in
            guard let self, let model, worker == run, ownsOpenSpeech(pending,model:model),
                  let current = trip, current.requests + 1 < policy.requests,
                  current.steps.count < policy.steps else { return .closed }
            // While a foreground request is outstanding, a settled addition
            // may use one read-only lane. Never start a parallel review of a
            // transient syllable or interfere with recovery of the old plan.
            let busy = planTicket != nil || speechFlights != nil || model.foregroundBusy
            let settled = pending.quiet && unresolvedSpeech == current.id && phase == .planning &&
                current.requests + 2 < policy.requests && !planRecovery.isRecovering &&
                stepStream?.claimedAction != true && model.canReviewAlongsidePlan
            guard !awaitingPartial, !awaitingScreenAfterInput, phase != .performing, phase != .verifying,
                  !issuedLastControl, reviewWork == nil, addition == nil, !busy || settled else { return .busy }
            if pending.checksTail {
                // This lane supplies no locator. A missing, rotating or
                // resized screen must not block a microphone-only review.
                guard !pending.checksDelivery, !pending.awaitingVerdict,
                      current.mode == .automatic, !AutomaticInquiry.explicitlyRequested(in:current.goal),
                      let evidence = policy.evidence, evidence.turn == pending.turn,
                      evidence.revision < pending.revision, session.conversation.owns(evidence,task:current.id)
                else { return .closed }
                self.trip?.requests += 1
                self.trip?.speechReviews += 1
                return .transcript { [weak model] in
                    guard let model else { throw CancellationError() }
                    return try await model.reviewTail(pending)
                }
            }
            guard let frame = model.privateAnchor(on:policy.displayID), frame.image != nil else { return .busy }
            if policy.evidence == nil {
                guard !SpokenContinuation.preamble(pending.words),
                      !LiveRevision.trailingOnly(pending.words,after:pending.prefix),
                      spokenContext.explicit(pending.words) == nil else { return .closed }
            } else if pending.words.utf8.elementsEqual(pending.prefix.utf8) {
                return .closed
            }
            var context = PlanningContext(trip:current,scene:frame)
            context.automaticOperation = true
            context.duringSpeech = true
            context.incomingSpeechTurn = pending.turn
            guard context.directOperation else { return .closed }
            if pending.checksDelivery {
                guard canReviewDelivery(pending) else { return .busy }
                context.receipt = .delivery(pending)
                context.verifyReceiptOnly = true
            } else { context.openSpeech = pending }
            context.allowHedge = false
            self.trip?.requests += 1
            self.trip?.speechReviews += 1
            return .ready(context)
        },read:{ [weak model] context in
            guard let model else { throw CancellationError() }
            let proposal = try await model.predict(context)
            if case .delivery = context.receipt {
                guard let result = proposal.receiptReading, proposal.instructions.isEmpty else { throw CancellationError() }
                return .delivery(result)
            }
            guard let result = proposal.openReading else { throw CancellationError() }
            return result
        },deliver:{ [weak self,weak model] current,reading,scene in
            guard let self, let model, run == worker, ownsOpenSpeech(current,model:model),
                  !awaitingPartial, !awaitingScreenAfterInput, !issuedLastControl,
                  phase != .performing, phase != .verifying, addition == nil, let trip else { return }
            if current.checksTail {
                guard current.quiet, !current.awaitingVerdict, !current.checksDelivery,
                      running, !holdingForSpeech, !awaitingSpeechRevision,
                      current.turn == unreviewedTurn, unresolvedSpeech == current.task,
                      !session.actions.pending(current.task), let evidence = policy.evidence,
                      evidence.turn == current.turn, evidence.revision < current.revision,
                      session.conversation.owns(evidence,task:current.task),
                      reading.gesture == nil, reading.candidate == nil else { return }
                if reading.relation == .extend && reading.complete == true || reading.relation == .aside {
                    deliver(current,reading)
                } else if reading.complete == false, settledRepeat(current,reading) {
                    deliver(current,reading)
                    finishSpeaking()
                } else if reading.relation == .incomplete || reading.relation == .extend || reading.relation == .duplicate {
                    session.tailQuestion = current
                    listeningAfterLaunch?.cancel()
                }
                return
            }
            guard let scene, let live = model.privateAnchor(on:policy.displayID),
                  live.matchesForecast(from:scene,completed:nil) else { return }
            if current.checksDelivery {
                guard canReviewDelivery(current), reading.reviewedEffect != nil else { return }
                deliver(current,reading)
                return
            }
            if reading.relation == .unaffected || reading.relation == .duplicate {
                guard current.quiet, !holdingForSpeech, !awaitingSpeechRevision, running,
                      unreviewedTurn == current.turn, !session.actions.pending(trip.id) else { return }
                if let evidence = policy.evidence {
                    guard session.conversation.owns(evidence,task:trip.id),
                          evidence.turn <= current.turn, !current.prefix.isEmpty || evidence.turn < current.turn else { return }
                }
                if settledRepeat(current,reading) {
                    deliver(current,reading)
                    finishSpeaking()
                    return
                }
                // Release only the already authorized proposal. No new
                // words, parameters, gestures or intent enter the plan.
                resolveSpeech()
                return
            }
            if reading.relation == .aside { return }
            guard (reading.relation == .extend && !holdingForSpeech) ||
                  (reading.relation == .correct && awaitingReplacement(turn:current.turn)) else { return }
            // Never convert a new site lookup into a revision of the click
            // that opened the site. The normal route owns its scope receipt.
            if phase == .finished, privateDispatch?.enteredPage != nil, SearchSurface.unqualified(current.words) { return }
            if let gesture = reading.gesture, reading.relation == .extend, !reading.planFirst {
                self.openLocator = OpenLocator(current,worker:worker,basis:scene,previous:trip.goal,gesture:gesture)
            }
            deliver(current,reading)
        })
    }

    package func claimOpenSpeech(turn:Int, revision:Int, words:String) {
        func matches(_ speech:OpenSpeech) -> Bool {
            speech.task == trip?.id && speech.step == trip?.steps.count && speech.turn == turn &&
                speech.revision == revision && speech.words.utf8.elementsEqual(words.utf8)
        }
        if let current = openTask.latest, matches(current), let trip, let review = openTask.claim(current),
           let scene = review.scene {
            openLocator = OpenLocator(current,worker:run,basis:scene,previous:trip.goal,review:review)
        }
        if let draft = openLocator, draft.worker == run, matches(draft.speech) {
            openLocator?.admitted = true
        } else {
            openLocator?.review?.cancel()
            openLocator = nil
        }
        openTask.reset()
    }

    private func takeOpenLocator(for context:PlanningContext, token:UUID, retrying:Bool) async -> Proposal? {
        guard let draft = openLocator, draft.admitted else { return nil }
        openLocator = nil
        defer { draft.review?.cancel() }
        let current = context.trip
        guard draft.worker == token, draft.speech.task == current.id, draft.speech.step == current.steps.count,
              admittedSpeech(for:current.id) == draft.speech.turn, current.goal.utf8.elementsEqual(draft.goal.utf8),
              !retrying, !current.planFirst, !current.forcedInspection, !current.inspectionOnly,
              !current.checkingPosition, !current.missingGraphic, current.viewRule == nil,
              pendingInspection == nil, unresolvedSpeech == nil, !planRecovery.isRecovering,
              held == nil, checkpoint == nil, !readOnlyReturn, !hintsOnly,
              policy.continuousLive, policy.runsDirectly, policy.visualOpening == nil,
              !ScreenReference.needsScreen(current.goal), GeneralEntry(context) == nil,
              context.crop == nil, context.markup.isEmpty, context.recalled == nil,
              context.scene.image != nil, context.scene.taken >= draft.basis.taken,
              draft.basis.taken.timeIntervalSinceNow >= -3,
              context.scene.matchesForecast(from:draft.basis,completed:nil),
              let model = planner as? ModelPlanner, model.privateAnchor(on:policy.displayID) != nil,
              model.forecastStillCurrent(draft.basis), model.forecastStillCurrent(context.scene)
        else { return nil }
        let gesture:Instruction?
        if let review = draft.review {
            gesture = await review.join(until:.now + .milliseconds(240))
        } else { gesture = draft.gesture }
        guard let gesture, !Task.isCancelled, run == token, unresolvedSpeech == nil, !holdingForSpeech,
              trip?.id == current.id, trip?.steps.count == current.steps.count,
              planner === model, model.privateAnchor(on:policy.displayID) != nil,
              model.forecastStillCurrent(draft.basis), model.forecastStillCurrent(context.scene) else { return nil }
        LatencyTrace.record(.planJoined,task:current.id,step:current.steps.count+1,kind:.visual)
        return Proposal([gesture])
    }

    /// The open route may attach to its original task only. There is no
    /// fallback here that could turn stale or unrelated speech into a new job.
    package func continueOpen(_ speech:OpenSpeech, words:String, prior:LiveRevision?,
                              policy limits:NavigationPolicy, planner model:ModelPlanner) -> LiveRevision? {
        guard ownsOpenSpeech(speech,model:model), words.utf8.elementsEqual(speech.words.trimmed.utf8),
              limits.continuousLive, limits.runsDirectly, limits.speechTurn == speech.turn,
              limits.displayID == policy.displayID, !holdingForSpeech, !ConversationCue.hasReplacement(words),
              spokenContext.explicit(words) == nil, let base = pendingGoal(for:speech.task) else { return nil }
        let extending = !speech.prefix.isEmpty
        if extending {
            guard let prior, prior.trip == speech.task, prior.spoken.utf8.elementsEqual(speech.prefix.trimmed.utf8),
                  words.utf8.starts(with:prior.spoken.utf8), words.utf8.count > prior.spoken.utf8.count else { return nil }
        }
        if phase == .finished {
            return continueRecent(words,for:speech.task,revision:extending ? prior : nil,policy:limits,
                                  planner:model,turn:speech.turn,open:speech)
        }
        let revision = extending ? prior?.revised(words) : LiveRevision(trip:speech.task,spoken:words,extending:base)
        guard let revision, addPrivate(extending ? revision.goal(for:words) : words,for:speech.task,
                                      replacement:extending,planner:model,planFirst:limits.visualIntent,
                                      turn:speech.turn,admission:limits) else { return nil }
        return revision
    }
}

extension Navigator {
    package enum SpeechAcceptance {
        case started(LiveRevision), updated(LiveRevision), ignored, blocked(String)
    }

    /// Synchronous ingress. The microphone revision has an owner before a
    /// network, timer or driver callback can run. Worker IDs remain private.
    package func receive(_ request: SpeechRequest, words: String, policy limits: NavigationPolicy,
                         model: ModelPlanner) -> SpeechAcceptance {
        if let hold = speechHold, holdingForSpeech {
            // The timer and an incoming decision can become runnable on
            // the same actor turn. The deadline wins in either order.
            if ContinuousClock.now >= hold.expires {
                expireSpeechRevision(turn:hold.currentTurn)
                return .ignored
            }
            guard request.turn >= hold.currentTurn, request.receivedAt >= hold.began else { return .ignored }
        }
        if let question = session.entryQuestion, phase == .question {
            return acceptSpelling(request,words:words,policy:limits,model:model,question:question)
        }
        let coordinator = session.conversation
        if let current = trip, phase.active, !outsideConversation.contains(current.id),
           policy.continuousLive, planner === model, policy.displayID == limits.displayID,
           request.purpose == .resolve || request.purpose == .plan || request.purpose == .repair {
            coordinator.keep(current,display:policy.displayID,now:uptime(),detail:status,
                             unresolved:session.actions.pending(current.id),ledger:session.actions,fields:previousFields)
        }
        let assignment = coordinator.assign(request,words:words,trip:trip,display:limits.displayID,
                                            phase:phase,now:uptime(),ledger:session.actions)
        func blocked(_ reason: String) -> SpeechAcceptance {
            coordinator.block(request,reason)
            return .blocked(reason)
        }
        guard limits.continuousLive, limits.runsDirectly, model.isPrivateSession,
              limits.speechTurn == request.turn, limits.displayID != nil, checkpoint == nil,
              !rehearsal, returning == nil, verifyAfterReturn == nil else {
            return blocked("通话范围或操作权限发生变化，请重新确认。")
        }
        var nextPolicy = limits
        nextPolicy.evidence = request
        nextPolicy.planningRoute = request.route
        nextPolicy.modelReady = true
        switch assignment {
        case .ignored: return .ignored
        case .blocked(let reason): return .blocked(reason)
        case .append(let proposed):
            guard let current = trip, current.id == proposed.trip, planner === model,
                  policy.displayID == limits.displayID, !outsideConversation.contains(current.id) else {
                return blocked("原任务的窗口或会话已经变化。")
            }
            if phase == .finished {
                let original = coordinator.intents[request.id]?.revision
                let anchored = OpenSpeech(task:current.id,step:current.steps.count,turn:request.turn,
                                          revision:request.revision,words:words,prefix:original?.spoken ?? "",quiet:true)
                if let resumed = continueRecent(words,for:current.id,revision:original,policy:nextPolicy,
                                                planner:model,turn:request.turn,open:anchored,accepted:proposed) {
                    coordinator.bind(request,to:resumed,boundary:limits.liveCommand)
                    return .updated(resumed)
                }
                // No worker can be resumed. Let the same stage as an
                // unbound request use facts without reusing old authority.
                nextPolicy.assessment = .init(request:request,words:words,
                    candidates:coordinator.candidateFacts(display:limits.displayID,now:uptime()),
                    deadline:uptime() + ConversationCoordinator.lifetime)
            } else {
                let replacement = request.amendment
                let goal = replacement ? proposed.goal(for:words) : words
                guard addPrivate(goal,for:current.id,replacement:replacement,planner:model,
                                 planFirst:limits.visualIntent,turn:request.turn,admission:nextPolicy) else {
                    return blocked("已保留原任务，当前步骤需要先核对才能接收补充。")
                }
                // A resumed worker or a still valid identical proposal may
                // bypass the normal addition queue. Commit its authority
                // together with the conversation revision in every path.
                policy.evidence = request
                policy.planningRoute = request.route
                policy.modelReady = true
                if let prior = policy.assessment {
                    if coordinator.replacesCompletion(prior,with:request,words:words,task:current,
                                                       display:limits.displayID,now:uptime(),ledger:session.actions) {
                        policy.assessment = nil
                        policy.preferPlanner = limits.preferPlanner
                        policy.visualIntent = limits.visualIntent
                        policy.liveCommand = limits.liveCommand
                    } else {
                        policy.assessment = .init(request:request,words:words,candidates:prior.candidates,
                                                  deadline:prior.deadline)
                        if policy.assessment?.offersTool == true { policy.liveCommand = limits.liveCommand }
                    }
                    // Only a reusable independent prefix may finish. Close
                    // the obsolete evaluation even if its transport ignores
                    // cancellation. The addition owns a new planning budget.
                    if policy.assessment == nil || !request.continues(prior.request),
                       let scope = session.plans.foreground, scope.task == current.id,
                       scope.worker == run, scope.turn == request.turn,
                       scope.attempts.last?.lane == .evaluation {
                        scope.close()
                    }
                }
                coordinator.bind(request,to:proposed,boundary:limits.liveCommand)
                if let question = session.entryQuestion, question.worker == run,
                   question.coversReply(request,words:words),
                   coordinator.owns(request,task:question.task) {
                    session.entryQuestion?.reply = request
                }
                return .updated(proposed)
            }
        case .evaluate(let assessment):
            if request.checksCompletion {
                guard let task = request.task, task == trip?.id, planner === model,
                      policy.displayID == limits.displayID, policy.continuousLive,
                      !outsideConversation.contains(task), !session.actions.hasDeliveryOrClaim(task),
                      !holdingForSpeech, !awaitingSpeechRevision, limits.liveCommand != nil else {
                    return blocked("原任务状态已变化，未沿用这条指令。")
                }
            }
            nextPolicy.assessment = assessment
        case .start: break
        }
        guard !surface.inputIsHeld, !awaitingPartial, held == nil, typing == nil, draftCompletion == nil,
              !phase.active || (interruptedAction == nil && !issuedLastControl && !awaitingScreenAfterInput) else {
            return blocked("上一步可能已发出，请核对后再继续。")
        }
        if nextPolicy.needsAssignment || request.purpose == .observe {
            if !request.requiresBoundaryCheck && !request.checksCompletion &&
                nextPolicy.assessment?.unsubmittedEntry == nil && nextPolicy.assessment?.offersTool != true {
                nextPolicy.liveCommand = nil
            }
            nextPolicy.planningRoute = .visual
            nextPolicy.visualIntent = true
            nextPolicy.preferPlanner = true
            model.discardPreviews()
        }
        let old = trip?.id
        let selected = !nextPolicy.needsAssignment && request.purpose != .observe &&
            model.selectDraft(words,policy:nextPolicy)
        start(words,policy:nextPolicy,planner:model)
        guard let current = trip, current.id != old, running, self.planner === model else {
            model.abandonDrafts()
            return blocked(status.isEmpty ? "当前操作无法开始，请核对目标。" : status)
        }
        let revision = LiveRevision(trip:current.id,spoken:words)
        coordinator.bind(request,to:revision,boundary:limits.liveCommand)
        if selected { model.bindSelectedDraft(to:current.id,policy:nextPolicy) }
        return .started(revision)
    }

    private func clarifiesAssignment(_ item:PlanItem, task:UUID) -> Bool {
        guard case .ask = item.action, let evidence = policy.evidence,
              item.clarificationFor == evidence.id, policy.continuousLive,
              !awaitingSpeechRevision, !holdingForSpeech, unresolvedSpeech == nil, addition == nil
        else { return false }
        return session.conversation.owns(evidence,task:task)
    }

    /// Unbound speech uses a structured relation and optional first gesture
    /// in one evaluation. No proposal can select an unlisted task or convert
    /// an uncertain delivery into authority to replay an earlier operation.
    private func understand(_ assessment: ConversationCoordinator.Assessment,
                            in context: PlanningContext, token: UUID) async throws -> Proposal? {
        let request = assessment.request
        let current = context.trip
        guard let model = planner as? ModelPlanner, model.isPrivateSession,
              current.requests < policy.requests, session.conversation.owns(request,task:current.id),
              context.directOperation, context.scene.image != nil, !context.scene.focus.secure,
              !context.trip.inspectionOnly, uptime() < assessment.deadline else {
            throw SailError("暂时无法确认这句补充的对象，请说明要操作的目标。")
        }
        var review = context
        review.duringSpeech = true
        review.incomingSpeechTurn = request.turn
        review.assignment = assessment
        review.stepStream = nil
        review.preparedSteps = nil
        review.requestAnother = nil
        review.openSpeech = OpenSpeech(task:current.id,step:current.steps.count,turn:request.turn,
                                        revision:request.revision,words:assessment.words,prefix:"",quiet:false)
        review.allowHedge = false
        self.trip?.requests += 1
        self.trip?.speechReviews += 1
        let priorSpeech:PriorUtterance?
        if request.checksCompletion {
            guard assessment.candidates.count == 1, let fact = assessment.candidates.first,
                  fact.id == request.task, !session.actions.hasDeliveryOrClaim(fact.id),
                  session.conversation.stillValid(fact,display:policy.displayID,now:uptime())
            else { throw SailError("原任务已有进展或状态变化，未重新操作。") }
            priorSpeech = PriorUtterance(request:request,words:fact.entry.request,correction:assessment.words)
        } else if assessment.candidates.count == 1, let fact = assessment.candidates.first,
           !session.actions.hasDeliveryOrClaim(fact.id) {
            priorSpeech = session.conversation.priorUtterance(request,task:current.id,fact:fact,
                                                             display:policy.displayID,now:uptime())
        } else { priorSpeech = nil }
        let result:OpenTaskReading?
        if let priorSpeech, let speech = review.openSpeech {
            do { result = try await model.assessCorrection(priorSpeech,current:speech) }
            catch is ModelPlanner.UnconfirmedCorrection { result = nil }
        } else {
            do { result = try await model.predict(review).openReading }
            catch is ProposalError {
                // A rejected binding is not a failed action. In particular,
                // never send the same outdated prefix to plan recovery.
                result = nil
            }
        }
        try check(token)
        if unresolvedSpeech == current.id, addition == nil {
            // A transcript can overtake a successful assignment reply.
            // Preserve the reply until its authorization is settled. The
            // next covered revision wakes this worker via applyAddition.
            _ = try await awaitSpeech(token,message:"正在核对补充要求。")
            if unresolvedSpeech != nil && addition == nil {
                throw SailError("还未确认补充的目标，已保留进度。")
            }
        }
        guard trip?.id == current.id, trip?.steps.count == current.steps.count,
              uptime() < assessment.deadline else { throw CancellationError() }
        func clarify(_ message:String) -> Proposal {
            var item = PlanItem(.ask(message))
            item.clarificationFor = request.id
            return Proposal([.direct(item)])
        }
        guard let reading = result, let slot = reading.candidate, (0...assessment.candidates.count).contains(slot)
        else {
            // A missing correction field is not a new task. Keep the
            // unanswered turn available for clarification, without copying
            // any target or text from the interrupted proposal.
            guard addition == nil, unresolvedSpeech == nil, policy.assessment?.request == request,
                  session.conversation.owns(request,task:current.id) else { throw CancellationError() }
            policy.assessment = nil
            if request.checksCompletion { return clarify("还没确认完整的操作目标。要操作哪一项？") }
            if request.correctionStart == nil {
                return clarify("还没确认这句话对应的任务，请说明要操作的目标。")
            }
            return clarify("还没确认更正后的要求，请说一下完整内容和操作位置。")
        }
        if let update = addition, update.worker == token, update.task == current.id {
            if let newer = policy.assessment, newer.request.continues(request),
               session.conversation.owns(newer.request,task:current.id),
               newer.words.utf8.starts(with:assessment.words.utf8),
               update.goal.utf8.elementsEqual(newer.words.utf8),
               reading.relation == .separate, slot == 0, reading.complete == true {
                // Bind the standalone prefix once. Carry a focus action
                // only with a new, local identity witness for its field.
                policy.assessment = nil
                if unresolvedSpeech == nil, !reading.planFirst, !update.planFirst,
                   let gesture = reading.gesture,
                   let proof = verifiedOpening(gesture,in:context.scene,after:request,for:newer.request,task:current) {
                    addition?.through = current.steps.count + 1
                    addition?.retainedTarget = proof
                    return Proposal([gesture],after:.observe)
                }
            }
            throw CancellationError()
        }
        guard session.conversation.owns(request,task:current.id), policy.assessment?.request == request,
              unresolvedSpeech == nil else { throw CancellationError() }
        policy.assessment = nil
        let prior = slot > 0 ? assessment.candidates[slot-1] : nil
        if request.correctionStart != nil {
            guard let quote = reading.replacementQuote, let addition = request.correction(in:assessment.words),
                  request.purpose == .repair || (request.purpose == .resolve && slot == 0 && reading.relation == .separate),
                  Data(addition.utf8).range(of:Data(quote.utf8)) != nil,
                  !(request.checksPause || request.checksCompletion) || addition.utf8.elementsEqual(quote.utf8),
                  model.forecastStillCurrent(context.scene) else {
                return clarify("已停止原操作，请说明更正后的目标。")
            }
        }
        if request.purpose == .repair {
            guard let prior, prior.id == request.task, reading.relation == .correct,
                  !request.checksCompletion || !session.actions.hasDeliveryOrClaim(prior.id),
                  reading.complete == true, reading.gesture == nil else {
                return clarify("旧操作已中断，请确认要更正的要求。")
            }
        }
        if let prior {
            guard session.conversation.stillValid(prior,display:policy.displayID,now:uptime()) else {
                throw SailError("目标或任务状态已变化，未继续之前的操作。")
            }
            if prior.uncertain {
                guard reading.confirmsPriorResult, model.forecastStillCurrent(context.scene),
                      session.actions.confirmSubmission(task:prior.id,on:context.scene) else {
                    throw SailError("上一步的结果尚未确认，已保留本次补充，未重复执行。")
                }
            }
            if let text = reading.unchangedText {
                guard let priorSpeech, priorSpeech.contains(text),
                      !session.actions.hasDeliveryOrClaim(prior.id),
                      priorSpeech == session.conversation.priorUtterance(request,task:current.id,fact:prior,
                                                                         display:policy.displayID,now:uptime()) else {
                    return clarify("请说出更正后要填写的完整文字。")
                }
                session.conversation.retainInput(text,from:priorSpeech,for:request,task:current.id)
            }
            session.conversation.link(current.id,to:prior,confirmed:prior.uncertain,
                                      extending:reading.relation == .extend && reading.complete == true)
        }
        switch reading.relation {
        case .unaffected: throw SailError("无法为新任务使用旧的操作授权。")
        case .aside: return Proposal([.doAction(.answer("已忽略这段非操作内容。"))],after:.complete)
        case .duplicate:
            guard let prior else { throw SailError("未找到对应的执行记录。") }
            // A duplicate is settled by the original receipt. An untyped
            // answer here would trigger the no-action recovery planner.
            guard request.effect != .fresh else {
                return clarify("这一步已有记录，请确认是否要重新执行。")
            }
            let detail:String
            if case .submitted = prior.editor {
                detail = "已核对上一步提交的结果，没有重复提交。"
            } else if prior.entry.phase == TravelPhase.finished.rawValue || prior.uncertain {
                detail = "这一步已有完成回执。"
            } else {
                return clarify("已收到相同要求。上一步尚未完成，请确认要继续的操作。")
            }
            var item = PlanItem(.answer(detail))
            item.replyOutcome = .satisfied
            return Proposal([.direct(item)],after:.complete)
        case .incomplete: return clarify("请说明要继续操作哪个目标。")
        case .extend,.correct,.separate: break
        }
        guard reading.complete == true else { return clarify("请补充完整的操作目标。") }
        if reading.submitEntry {
            // Resolve the reference and propose the key in one inference.
            // No old coordinates, keys, approvals or unverified text cross
            // tasks. The normal preflight and the driver must both agree.
            let frame = context.scene
            guard let prior, reading.relation == .extend,
                  assessment.pendingEntry(in:frame) == slot,
                  case .unsubmitted(let write,let range) = prior.editor,
                  !current.inspectionOnly, !current.checkingPosition, !readOnlyReturn,
                  current.steps.isEmpty, !planRecovery.isRecovering,
                  !Boundary.sensitive(current.goal), !ConversationHistory.privateContent(current.goal),
                  let reader = surface as? any OwnEntryChecking,
                  let value = String(data:Data(prior.entry.request.utf8)[range],encoding:.utf8),
                  reader.checkOwnEntry(value,in:frame.focus) == .exact,
                  !surface.inputIsHeld, !stopAfterDispatch,
                  session.actions.continueEntry(write,from:prior.id,to:current.id,in:frame,value:value)
            else { return clarify("没有确认原输入框和内容，未提交。请确认当前目标。") }
            deliveryFocus = frame.focus
            deliveryScreen = frame.monitor.id
            previousFields.record(value,at:frame.focus,startedEmpty:true)
            lastEntry = value
            return Proposal([.doAction(.key(try Chord("return")))],after:.observe)
        }
        if let prior {
            feedback = prior.uncertain ?
                "已核对之前的提交结果。仅处理新增要求，不要重发。" :
                "仅按新要求处理剩余部分。之前的执行事实 " + prior.entry.result
        }
        policy.planningRoute = reading.route
        policy.visualIntent = reading.planFirst
        if let selection = reading.selection {
            // A prior activation cannot authorize a second launch. A
            // changed receipt invalidates both the selection and the link.
            guard assessment.offersTool, reading.route == .tools, !reading.planFirst,
                  current.steps.isEmpty, !current.checkingPosition, !readOnlyReturn,
                  !planRecovery.isRecovering, policy.liveCommand != nil,
                  !session.actions.hasDeliveryOrClaim(current.id),
                  let words = session.conversation.inputSource(request,task:current.id),
                  words.trimmed.utf8.elementsEqual(current.goal.trimmed.utf8),
                  !Boundary.sensitive(words), !ConversationHistory.privateContent(words),
                  assessment.candidates.allSatisfy({ fact in
                      session.conversation.stillValid(fact,display:policy.displayID,now:uptime()) &&
                        !session.actions.pending(fact.id) &&
                        (fact.activatedOnly || !session.actions.hasDeliveryOrClaim(fact.id))
                  }) else { return clarify("上一步状态已变化，请确认当前操作。") }
            let intent = selection.resolve(in:words,preferred:policy.searchProvider,activation:nil)
            guard intent.isSearch || !assessment.candidates.contains(where:\.activatedOnly),
                  let action = intent.instruction else { return clarify("请确认还需要执行的操作和目标。") }
            return Proposal([action],after:.complete)
        }
        if let gesture = reading.gesture, !reading.planFirst, !current.checkingPosition,
           !current.missingGraphic, !planRecovery.isRecovering, !readOnlyReturn,
           model.forecastStillCurrent(context.scene), context.scene.taken.timeIntervalSinceNow >= -3 {
            return Proposal([gesture])
        }
        return nil
    }
}
