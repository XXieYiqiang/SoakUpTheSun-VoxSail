import CoreGraphics
import Foundation

/// Only a surface's preflight, before entering its input driver, may
/// report this condition. An in-flight failure never has this meaning.
public struct ApplicationNotFound: LocalizedError, Sendable {
    public let name: String
    public init(_ name: String) { self.name = name }
    public var errorDescription: String? { "未找到「\(name)」。请使用应用程序文件夹中的名称。" }
}

public struct ObstructedTarget: LocalizedError, Sendable {
    public enum Reason: String, Sendable {
        case unknown = "目标不在当前前台窗口。请先切换到目标窗口，或移开遮挡物。"
        case missing = "目标已离开前台窗口。"
        case outside = "目标不在前台窗口内，请检查共享的显示器。"
        case covered = "目标被其他窗口遮挡，请移开后重试。"
        case unresolved = "无法确认点击会落在目标窗口。"
    }
    public let reason: Reason
    public var errorDescription: String? { reason.rawValue }
    public init(reason: Reason = .unknown) { self.reason = reason }
}

/// A surface supplies observations and is the only component with an input capability.
/// The practice surface never owns a reference to a Mac input driver.
@MainActor public protocol WorkSurface: AnyObject {
    var rehearsal: Bool { get }
    func prepare() async throws
    func awaitNeutralInput() async throws
    func observe(_ need: CaptureNeed, displayID: UInt32?) async throws -> Snapshot
    func refine(_ term: String, in scene: Snapshot) async throws -> [WordBox]
    func perform(_ item: PlanItem, verified: Snapshot, progress: @escaping @MainActor (Int) -> Void) async throws
    var inputIsHeld: Bool { get }
    func releaseInputs()
}

/// For screenshot-capable connections, OCR may run while that exact image is being
/// processed by the planner. No different frame may be substituted for this task.
@MainActor public protocol ScreenTextReading: WorkSurface {
    func readLabels(in scene: Snapshot) async throws -> [WordBox]
}

/// Coordinate-only operations can check the target band on the original
/// frame instead of waiting for unrelated text elsewhere on the screen.
@MainActor public protocol TargetTextReading: ScreenTextReading {
    func readTarget(near point: Spot, in scene: Snapshot) async throws -> [WordBox]
}

/// A separate, user-reviewed path for a lone, explicitly named click.
/// Results are never appended to the text a model or form sees.
@MainActor public protocol CaptionReviewing: WorkSurface {
    func printedCaptions(_ literal: String, in scene: Snapshot) async throws -> [WordBox]
}

extension WorkSurface {
    public var inputIsHeld: Bool { false }
    public func refine(_ term: String, in scene: Snapshot) async throws -> [WordBox] { scene.words }
    public func awaitNeutralInput() async throws { try Task.checkCancellation() }
}

public enum TravelPhase: String, Sendable {
    case ready, preparing, reading, planning, verifying, approval, guiding, performing, waiting, question, paused,
        finished, failed, stopped
    public var title: String {
        switch self {
        case .ready: return "就绪"
        case .preparing: return "准备中"
        case .reading: return "正在看屏幕"
        case .planning: return "正在规划"
        case .verifying: return "核对目标"
        case .approval: return "等你确认"
        case .guiding: return "轮到你了"
        case .performing: return "正在操作"
        case .waiting: return "等待画面"
        case .question: return "需要补充"
        case .paused: return "已暂停"
        case .finished: return "已结束"
        case .failed: return "未完成"
        case .stopped: return "已停止"
        }
    }
    public var active: Bool {
        ![.ready, .finished, .failed, .stopped].contains(self)
    }
}

public struct TravelStep: Hashable, Identifiable, Sendable {
    public enum Delivery: Sendable { case desktop, annotation, reply, observation, partialInput, unverified }
    public internal(set) var delivery: Delivery
    public let id = UUID()
    public let label: String
    public let symbol: String
    public let detail: String
    public let time: Date
    /// True only for an input handed to the driver before the complete
    /// proposal was received and verified. No timings or speech are stored.
    public let streamed: Bool
    /// Independent of model streaming. The voice activity detector may
    /// signal quiet later than the speaker's actual last syllable.
    public let beforeQuiet: Bool
    public init(_ label: String, symbol: String, detail: String = "", time: Date = Date(),
                streamed: Bool = false, beforeQuiet: Bool = false, delivery: Delivery = .observation) {
        self.delivery = delivery
        self.label = label
        self.symbol = symbol
        self.detail = detail
        self.time = time
        self.streamed = streamed
        self.beforeQuiet = beforeQuiet
    }
}

public struct Trip: Identifiable, Sendable {
    enum VoiceView: Sendable { case directed, current, list }
    // A stamped speech request supplies its own scope. A matching word
    // later in the transcript must not change permission on the first step.
    private(set) var voiceView: VoiceView?
    private(set) var effect: SpeechRequest.Effect = .unspecified
    private var effectTurn: Int?
    private(set) var applicationSpelling: SpeechEnvelope.ApplicationSpelling?
    var replyOutcome: ReplyOutcome?
    mutating func adoptScope(_ evidence: SpeechRequest?) {
        guard let evidence else { return }
        if evidence.turn != effectTurn || !evidence.amendment || evidence.purpose == .repair ||
           evidence.purpose == .observe || evidence.correctionStart != nil || evidence.revisedOpening {
            effect = evidence.effect
        } else if evidence.effect == .fresh || effect == .unspecified {
            effect = evidence.effect
        }
        replyOutcome = nil
        effectTurn = evidence.turn
        applicationSpelling = evidence.applicationSpelling
        if evidence.purpose == .observe { voiceView = .current }
        else if evidence.scansList { voiceView = .list }
        else if voiceView == nil || !evidence.amendment { voiceView = .directed }
        requestedView = nil
        resumedComparison = nil
    }
    public let id: UUID
    public var goal: String {
        didSet {
            guard oldValue != goal else { return }
            let updated = voiceView == nil ? ViewRequirement(goal) : nil
            if updated != nil || !goal.hasPrefix(oldValue) { resumedComparison = nil }
            if updated != requestedView {
                selectedSort = false
                markedTarget = nil
            }
            requestedView = updated
            if RequestContinuity.latest(goal) != RequestContinuity.latest(oldValue) { rangeVerified = false }
        }
    }
    private(set) var requestedView: ViewRequirement?
    var selectedSort = false
    var markedTarget: Patch?
    var resumedComparison:ViewRequirement?
    var rangeVerified = false
    var attempts = AttemptMemory()
    public var title: String
    static func defaultTitle(for goal: String) -> String { String(goal.prefix(40)) }

    /// Adopt an accepted revision as one update. A provisional screen look
    /// can still use a different goal without overwriting the displayed title.
    mutating func adoptGoal(_ words: String) {
        if words != goal {
            lastEffect = nil
            if let old = previousResult, !words.utf8.starts(with:old.prefix.utf8) {
                previousResult = nil
            }
            if lookupPage != nil, !words.hasPrefix(goal) || !SearchSurface.unqualified(words) { lookupPage = nil }
            if let context = preparedQuery,
               !words.hasPrefix(goal) || context.completion(words) == nil { preparedQuery = nil }
            if !carriesDrawingReceipt(to:words) {
                exploredAlternative = false
                deliveredGraphic = false
            }
            // Only an appended, distinct spoken request starts a new
            // interval. Spelling updates keep existing receipts.
            if !steps.isEmpty, words.hasPrefix(goal + LiveRevision.additionSeparator),
               RequestContinuity.latest(words).normalized != RequestContinuity.latest(goal).normalized {
                requestBoundary = steps.count
            }
        }
        goal = words
        title = Self.defaultTitle(for: words)
    }

    mutating func remember(_ reply:Proposal) {
        if reply.clearsTitle { title = Self.defaultTitle(for: goal) }
        else if let label = reply.title?.trimmed.nilIfEmpty { title = String(label.prefix(42)) }
        if let note = reply.memo?.trimmed.nilIfEmpty { notes.append(String(note.prefix(600))) }
    }
    public let started: Date
    public var ended: Date?
    public var steps = [TravelStep]()
    private(set) var requestBoundary = 0
    private(set) var revisedAfterStep: Int?

    // Keep all physical receipts and usage. Neither the abandoned query
    // nor observations that satisfied it count against this new request.
    mutating func retireRequest() {
        requestBoundary = steps.count
        effect = .unspecified
        effectTurn = nil
        replyOutcome = nil
        revisedAfterStep = requestBoundary
        attempts = AttemptMemory()
        resumedComparison = nil
        rangeVerified = false
        previousResult = nil
        preparedQuery = nil
        speechCoverage = SpeechCoverage()
        exploredAlternative = false
        deliveredGraphic = false
    }
    var previousResult: PreviousResult?
    var desktopCount: Int {
        steps.dropFirst(requestBoundary).filter { $0.delivery == .desktop }.count
    }
    var awaitingEffect: Bool {
        guard effect != .unspecified, requestBoundary <= steps.count,
              !steps.contains(where: { $0.delivery == .partialInput || $0.delivery == .unverified }) else { return false }
        let recent = steps.dropFirst(requestBoundary)
        guard !recent.contains(where: { $0.delivery == .annotation }) else { return false }
        guard recent.contains(where: { $0.delivery == .desktop }) else { return true }
        // Opening the application can finish while the very same utterance
        // is still arriving. Its receipt covers only the delivered prefix.
        if effect == .fresh, speechCoverage.launched != nil { return true }
        let reached = speechCoverage.acted
        return !reached.isEmpty && goal.utf8.count > reached.utf8.count &&
            goal.utf8.starts(with:reached.utf8) && !SpeechEnvelope.displayTail(goal,after:reached)
    }
    func needsAction(insteadOf item: PlanItem) -> Bool {
        guard case .answer = item.action, item.replyPin?.style != .ring,
              item.replyOutcome != .blocked, awaitingEffect else { return false }
        // A state target may already be satisfied on the current screen.
        // A request to cause a new effect can never be satisfied that way.
        return effect == .fresh || item.replyOutcome != .satisfied
    }
    /// A zoom or screen read alone cannot fulfil a request for input.
    /// Never retry over an uncertain delivery, even across utterances.
    var onlyObservedLatestRequest:Bool {
        guard requestBoundary <= steps.count,
              !steps.contains(where:{ $0.delivery == .partialInput || $0.delivery == .unverified })
        else { return false }
        return steps.dropFirst(requestBoundary).allSatisfy { $0.delivery == .observation }
    }
    /// Keep step indices intact for plan receipts. A zoom, a wait or a
    /// reply is useful context but is not a dispatched desktop operation.
    public var deliveryStatus: String {
        guard mode == .automatic, !rehearsal, phase == .failed || phase == .finished else { return phase.title }
        if steps.contains(where: { $0.delivery == .unverified }) { return "未能验证" }
        if phase == .finished, desktopCount == 0 {
            if replyOutcome == .satisfied { return "已符合要求" }
            if replyOutcome == .answer { return "已答复" }
        }
        if phase == .failed, steps.contains(where: {
            $0.delivery == .partialInput || $0.delivery == .desktop || $0.delivery == .annotation
        }) { return "已执行部分" }
        return phase.title
    }

    public var deliverySummary: String {
        let inputs = steps.filter { $0.delivery == .desktop }.count
        let marks = steps.filter { $0.delivery == .annotation }.count
        var parts = [String]()
        if inputs > 0 { parts.append("\(inputs) 次操作") }
        if marks > 0 { parts.append("\(marks) 次标注") }
        if steps.contains(where: { $0.delivery == .partialInput }) { parts.append("部分输入已发出") }
        if steps.contains(where: { $0.delivery == .unverified }) { parts.append("操作待核对") }
        if !parts.isEmpty {
            if requestBoundary > 0, requestBoundary <= steps.count {
                let suffix = steps.dropFirst(requestBoundary)
                if suffix.allSatisfy({ $0.delivery == .observation || $0.delivery == .reply }) {
                    parts.append(suffix.contains(where:{ $0.delivery == .reply }) ? "后续仅回复" :
                                    suffix.isEmpty ? "后续未执行" : "后续仅查看")
                }
            }
            return parts.joined(separator:" · ")
        }
        if replyOutcome == .satisfied { return "状态已满足 · 未重复操作" }
        if steps.contains(where: { $0.delivery == .reply }) { return "仅文字回复" }
        return steps.isEmpty ? "未执行" : "仅查看"
    }
    // Ephemeral diagnostics only. Never add these to model context or usage records.
    public private(set) var planningEvents = [String]()
    mutating func notePlanning(_ event:String) {
        let seconds = max(0,Int(Date().timeIntervalSince(started)))
        let line = "+\(seconds)s  " + event
        if planningEvents.last != line { planningEvents.append(line) }
        if planningEvents.count > 24 { planningEvents.removeFirst(planningEvents.count - 24) }
    }
    var execution: ExecutionReport?
    var speechCoverage = SpeechCoverage()
    // Retain only a fixed category in the in-memory journal across a replan or stop.
    public internal(set) var blockedClick: ObstructedTarget.Reason?
    var missingApplication: String?
    var addressEntryStep: UUID?
    var clicks = DeliveredClicks()
    var screenWait = ScreenWait()
    var lastEffect: ActionEvidence?
    var progressInterval = ActionInterval()
    // Tied to one task, including when it is parked and resumed. A fresh
    // request for the same ordinal on a later page is a separate task.
    var issuedPosition: String?
    var checkingPosition: Bool {
        guard let issuedPosition else { return false }
        return ScreenReference.position(in:goal) == issuedPosition
    }
    // Requested only by the live route for the first accepted plan of
    // a goal or substantive revision. Not inferred from the model name.
    var planFirst = false
    // Persists across observations, transport retries and task parking.
    var exploredAlternative = false
    // Set only after the board accepts a shape, never by a tool call or
    // a textual prediction. The receipt outlives fading and frame reviews.
    var deliveredGraphic = false
    func carriesDrawingReceipt(to updated:String) -> Bool {
        guard deliveredGraphic, updated.hasPrefix(goal), !goal.isEmpty,
              !updated.dropFirst(goal.count).contains(where:\.isNewline) else { return false }
        let earlier = RequestContinuity.latest(goal), latest = RequestContinuity.latest(updated)
        return ScreenReference.requestsAnnotation(earlier) &&
            (latest == earlier || LiveRevision.trailingOnly(latest,after:earlier) ||
             ScreenReference.repeatsDrawingVerb(latest,after:earlier))
    }
    var missingGraphic: Bool { !deliveredGraphic && (viewRule?.mark ?? ScreenReference.requestsAnnotation(goal)) }
    // A missing judgment can only request an observation after the
    // authorized prefix. It cannot enable input or a new task.
    var forcedInspection = false
    var inspectionOnly: Bool {
        get {
            if forcedInspection || voiceView == .current { return true }
            guard let viewRule else { return false }
            switch viewRule.scope {
            case .visible: return true
            case .sort: return selectedSort
            case .list: return false
            case .openMarked: return markedTarget == nil
            }
        }
        set { forcedInspection = newValue }
    }
    // A revised, still unissued instruction can take the same language-only
    // path as a new request. Never erase the prior model accounting for it.
    var recheckIntent = false
    var liveOpening: LiveOpening?
    var searchFocus: BrowserSearch.Browser?
    // Context for a newly admitted argument after a successful focus. It
    // cannot supply a query, issue a keypress or restore a previous plan.
    struct PreparedQuery: Sendable {
        let turn:Int
        let browser:BrowserSearch.Browser
        let provider:BrowserSearch.Provider
        func completion(_ words:String) -> String? {
            BrowserClause.completingSearch(words,provider:provider)
        }
    }
    var preparedQuery: PreparedQuery?
    var lookupPage: SearchSurface.Page?
    func searchSurface(for words:String) -> SearchSurface {
        if lookupPage != nil, SearchSurface.unqualified(words) { return .site }
        return SearchSurface(words)
    }
    public var notes = [String]()
    public var phase: TravelPhase
    public var result = ""
    public var requests = 0
    // Include reviews in the spending limit, but they have never executed a plan.
    var speechReviews = 0
    var hasPlanRequests:Bool { requests > speechReviews }
    public let mode: DriveMode
    public let rehearsal: Bool
    public var duration: TimeInterval { (ended ?? Date()).timeIntervalSince(started) }
    public init(goal: String, mode: DriveMode, rehearsal: Bool) {
        self.init(goal:goal,mode:mode,rehearsal:rehearsal,evidence:nil)
    }
    init(goal: String, mode: DriveMode, rehearsal: Bool, evidence: SpeechRequest?) {
        self.id = UUID()
        self.goal = goal
        self.requestedView = evidence == nil ? ViewRequirement(goal) : nil
        self.title = Self.defaultTitle(for: goal)
        self.started = Date()
        self.mode = mode
        self.rehearsal = rehearsal
        self.phase = .preparing
        adoptScope(evidence)
    }
}

public struct Checkpoint: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let item: PlanItem
    public let why: String
    public let since: Date
    public let app: String
    public let monitor: Monitor

    public init(item: PlanItem, why: String, on scene: Snapshot) {
        self.id = UUID()
        self.since = Date()
        self.item = item
        self.why = why
        self.app = scene.focus.application
        self.monitor = scene.monitor
    }
}

public struct PointerCue: Identifiable, Equatable, Sendable {
    public let id = UUID()
    public let monitor: Monitor
    public let position: Spot
    public let pressed: Bool
    public let flight: PointerFlight?
    public init(monitor: Monitor, position: Spot, pressed: Bool = false, flight: PointerFlight? = nil) {
        self.flight = flight
        self.monitor = monitor
        self.position = position
        self.pressed = pressed
    }
}

public struct RememberedPage: Sendable, Identifiable {
    // Absolute privacy boundary, independent of shorter task and activity budgets.
    static let livePrivacyLimit: TimeInterval = 30 * 60
    var availableLocally: Bool { !live || isCurrent(on: monitorID, since: .distantPast) }

    func isCurrent(on display: UInt32, since start: Date, now: Date = Date()) -> Bool {
        monitorID == display && time >= start && time <= now && now.timeIntervalSince(time) < Self.livePrivacyLimit
    }

    public let id: Int
    public let app: String
    public let time: Date
    public let thumbnail: Data?
    public let words: [WordBox]
    public let monitorID: UInt32
    // Local selection metadata. Never serialize these keys or use them for input.
    let task: UUID?
    let live: Bool
    let step: Int?
    let view: PageHistory.View
    let bytes: Int

    public init(id: Int, snapshot: Snapshot, thumbnail: Data?) {
        self.init(id: id, snapshot: snapshot, thumbnail: thumbnail, task: nil, live: false, step: nil)
    }
    init(id: Int, snapshot: Snapshot, thumbnail: Data?, task: UUID?, live: Bool, step: Int?) {
        self.id = id
        self.app = snapshot.focus.application
        self.time = snapshot.taken
        self.words = Array(snapshot.words.prefix(160))
        self.thumbnail = thumbnail
        self.monitorID = snapshot.monitor.id
        self.task = task
        self.live = live
        self.step = step
        self.view = PageHistory.View(snapshot)
        self.bytes = words.reduce((thumbnail?.count ?? 0) + app.utf8.count) {
            $0 + MemoryLayout<WordBox>.stride + $1.text.utf8.count
        }
    }
}

public struct PlanningContext: Sendable {
    public var trip: Trip
    public var scene: Snapshot
    public var recent: [Trip]
    public var markup: [OverlayItem]
    public var pages: [RememberedPage]
    public var recalled: RememberedPage?
    public var comparison: [RememberedPage] = []
    var historyFrames: [RememberedPage] = []
    var labelReading: Task<[WordBox], Error>?
    var metricHint:String?
    var metricRegions:[Patch] = []
    var returnView: Data?
    var markReview: MarkReview.Reason?
    var verifyReceiptOnly = false
    var receipt:ReceiptReading.Inquiry?
    var readsEffect:Bool { receipt != nil }
    var scanReview: ScanReview?
    var missedAt: Spot?
    var avoidMarks: [Patch] = []
    public var crop: Patch?
    public var feedback: String
    var reportTools: (@MainActor @Sendable (String) -> Void)?
    var allowHedge = true
    var retryingPlan = false
    var incomingSpeechTurn: Int?
    var currentUtterance:String?
    var automaticOperation = false
    var directOperation: Bool {
        automaticOperation && trip.mode == .automatic && !AutomaticInquiry.explicitlyRequested(in: trip.goal)
    }
    var mayHedge: (@MainActor @Sendable (String) -> Bool)?
    var requestAnother: (@MainActor @Sendable () throws -> Void)?
    // Exists only for an admitted foreground operation. A passive preview,
    // a background draft or the model itself cannot enable this channel.
    var stepStream: StepStream?
    var preparedSteps: PreparedSteps?
    var visualOpening: VisualOpening?
    var duringSpeech = false
    var openSpeech:OpenSpeech?
    var assignment:ConversationCoordinator.Assessment?
    var relatedTask: ConversationCoordinator.Fact?
    var resumingElsewhere = false
    var taskSlots: [SpokenContext.Slot] = []
    public var canAct: Bool { trip.mode != .coach }
    public init(
        trip: Trip, scene: Snapshot, recent: [Trip] = [], markup: [OverlayItem] = [],
        pages: [RememberedPage] = [], recalled: RememberedPage? = nil, crop: Patch? = nil, feedback: String = ""
    ) {
        self.trip = trip
        self.scene = scene
        self.recent = recent
        self.markup = markup
        self.pages = pages
        self.recalled = recalled
        self.crop = crop
        self.feedback = feedback
    }
}

public struct Proposal: Sendable, Equatable {
    public enum Outcome: String, Sendable { case observe, complete, guide }
    public var title: String?
    var clearsTitle: Bool
    public var memo: String?
    public var instructions: [Instruction]
    public var after: Outcome
    // The ID comes from our own transport. No model output sets this field.
    var privateReply: UUID?
    var openReading:OpenTaskReading?
    var receiptReading:ReceiptReading?
    var boundedSelection = false
    // A light first look cannot consume the live model's request to
    // reason about the remainder of a longer task.
    var preservePlanning = false
    public var sequence: Bool
    public init(
        _ actions: [Instruction], after: Outcome = .observe, title: String? = nil, memo: String? = nil,
        sequence: Bool = false, clearsTitle: Bool = false
    ) {
        self.clearsTitle = clearsTitle
        self.sequence = sequence
        instructions = actions
        self.after = after
        self.title = title
        self.memo = memo
    }
}

extension Proposal {
    // A drawing is a visible change. A keyboard or pointer request that
    // follows it in the same reply is based on an unseen version of the UI.
    // Keep its receipt slot as skipped and require a new observation.
    var untilNextView: ArraySlice<Instruction> {
        var ink = false
        for (index,step) in instructions.enumerated() {
            switch step {
            case .direct(let item):
                if ink && item.action.changesDesktop { return instructions[..<index] }
                switch item.action {
                case .paint,.revise,.erase,.recall,.recallMark: ink = true
                default: if item.replyPin != nil { ink = true }
                }
            case .locate(_, .mark): ink = true
            case .locate,.holdPointer: if ink { return instructions[..<index] }
            case .read: break
            }
        }
        return instructions[...]
    }
}

@MainActor public protocol ScreenPlanner: AnyObject {
    var continuity: Bool { get }
    var requestsImageFirst: Bool { get }
    var usesNamedControls: Bool { get }
    var checksExplicitEntries: Bool { get }
    func endTurn()
    func disconnect()
    func propose(_ context: PlanningContext, preview: @escaping @MainActor (PlanProgress) -> Void) async throws
        -> Proposal
}

extension ScreenPlanner {
    public var continuity: Bool { false }
    public var requestsImageFirst: Bool { false }
    public var usesNamedControls: Bool { false }
    public var checksExplicitEntries: Bool { false }
    public func endTurn() { disconnect() }
    public func disconnect() {}
}

public enum InputTouch: Sendable {
    case tap(CGPoint)
    case scroll, key
}

public enum Pace: String, CaseIterable, Codable, Sendable, Identifiable {
    case gentle, regular, brisk
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .gentle: return "舒缓"
        case .regular: return "适中"
        case .brisk: return "快速"
        }
    }
    public var travelMilliseconds: Int {
        switch self {
        case .gentle: return 420
        case .regular: return 220
        case .brisk: return 85
        }
    }
}

/// The desktop honors the selected drive mode. Rehearsals and clients that
/// have made no such selection retain the additional risk-based checkpoints.
public enum StepReview: Sendable { case sensitiveActions, selectedMode }

public struct NavigationPolicy: Sendable {
    public var stepReview: StepReview = .sensitiveActions
    public var runsDirectly: Bool { mode == .automatic && stepReview == .selectedMode }
    public var mode: DriveMode
    public var pace: Pace
    public var steps: Int
    public var requests: Int
    public var displayID: UInt32?
    public var localIntents = false
    package var typedSite: WebsiteVisit?
    public var visualIntent = false
    /// Continuous conversation alone never authorizes a local submission.
    public var continuousLive = false
    package var planningRoute: PlanningRoute = .automatic
    package var modelReady = false
    var evidence: SpeechRequest?
    var assessment: ConversationCoordinator.Assessment?
    var needsAssignment: Bool { assessment != nil }
    var modelDirected: Bool { continuousLive && runsDirectly && evidence != nil }

    /// Keep the model's tool route when a longer scored request follows
    /// an activation on the same turn. Never carry it across a new task,
    /// a correction, a submission, or a request to create a new object.
    func toolAfterActivation(_ trip:Trip) -> Bool {
        guard modelDirected, !needsAssignment, planningRoute == .tools,
              let request = evidence, request.route == planningRoute, request.amendment,
              request.turn == speechTurn, request.task == trip.id, request.purpose == .extend,
              request.correctionStart == nil, !request.checksPause, !request.checksCompletion,
              !request.editorOnly, !request.scansList, trip.effect != .fresh,
              trip.steps.count == 1, trip.steps.first?.delivery == .desktop,
              trip.speechCoverage.launched != nil, !trip.inspectionOnly, !trip.checkingPosition
        else { return false }
        let prefix = trip.speechCoverage.acted
        return !prefix.isEmpty && trip.goal.utf8.count > prefix.utf8.count &&
            trip.goal.utf8.starts(with:prefix.utf8) && !SpeechEnvelope.displayTail(trip.goal,after:prefix)
    }

    /// Only for a lightweight planner's own output. A review requested
    /// by a visual proposal is never changed here. The same automatic
    /// mode and boundary still apply immediately before dispatch.
    func openingTool(_ proposed: Instruction, spoken: String) -> Instruction {
        guard modelDirected, !needsAssignment, let evidence, evidence.step == 0,
              evidence.anchoredFirst, evidence.effect != .fresh, !evidence.revisedOpening,
              evidence.correctionStart == nil, !evidence.checksPause, !evidence.editorOnly,
              case .direct(var item) = proposed, item.selectedApplication, case .launch(let name) = item.action,
              !Boundary.sensitive(spoken), recognizesApplication(name,in:spoken)
        else { return proposed }
        item.needsPermission = false
        item.reason = ""
        return .direct(item)
    }

    func recognizesApplication(_ name:String,in source:String) -> Bool {
        guard Boundary.permitsAppName(name), liveApplicationNames.contains(name.normalized) else { return false }
        let text = source.localizedCaseInsensitiveContains(name) ? source :
            (evidence?.applicationSpelling?.lookup(in:source) ?? source)
        guard let match = text.range(of:name,options:[.literal,.caseInsensitive]) else { return false }
        // Do not let a shorter app claim the beginning of another name.
        let tail = String(text[match.lowerBound...]).normalized
        let key = name.normalized
        return !liveApplicationNames.contains { $0.count > key.count && $0.hasPrefix(key) && tail.hasPrefix($0) }
    }

    /// An explicit screen handoff owns the next decision. Preview filtering,
    /// initial dispatch and a revised utterance must agree on this boundary.
    var allowsNativeOpening: Bool {
        !modelDirected && !needsAssignment && evidence?.purpose != .observe && runsDirectly && localIntents && !preferPlanner &&
            (!continuousLive || (!visualIntent && visualOpening == nil && planningRoute != .visual && planningRoute != .parallel))
    }

    var allowsLiveShortcut: Bool { continuousLive && allowsNativeOpening }

    // Compatibility for a whole native command when the wire supplies
    // no route. A keyed tool, screen or parallel decision always wins.
    var allowsWholeCommand: Bool {
        guard modelDirected, modelReady, localIntents, !preferPlanner, !needsAssignment,
              !visualIntent, visualOpening == nil, planningRoute == .automatic,
              let evidence, evidence.route == .automatic else { return false }
        return evidence.purpose == .plan || evidence.purpose == .extend
    }

    /// Local speech identity, never included in provider prompts.
    package var speechTurn: Int?
    // Set on the short-lived preview copy only, never on an execution policy.
    package var previewPositionHint: String?
    package var liveCommand: (@MainActor @Sendable (String) -> LiveCommand.State)?
    public var canReviewMarks: (@MainActor @Sendable () -> Bool)?
    public var liveSeesScreen: (@MainActor @Sendable () -> Bool)?
    var focusBrowser: BrowserSearch.Browser?
    var visualOpening: VisualOpening?
    /// Filled only for an active speaking turn after a duplex verdict.
    public var liveApplicationNames: Set<String> = []
    public var searchProvider: BrowserSearch.Provider = .bing
    public var preferPlanner: Bool
    public var keepPictures: Bool
    public var followMarks: Bool
    public var cadence = Cadence()
    public var boundary: Boundary
    public init(
        mode: DriveMode = .review, pace: Pace = .regular, steps: Int = 40, requests: Int = .max,
        displayID: UInt32? = nil, preferPlanner: Bool = false, keepPictures: Bool = true, followMarks: Bool = true,
        boundary: Boundary = Boundary()
    ) {
        self.mode = mode
        self.pace = pace
        self.steps = max(1, min(steps, 120))
        // The item count still participates in reporting and saved-task
        // reconciliation. An unlimited policy imposes no per-trip cutoff.
        self.requests = requests == .max ? .max : max(1, min(requests, 60))
        self.displayID = displayID
        self.preferPlanner = preferPlanner
        self.keepPictures = keepPictures
        self.followMarks = followMarks
        self.boundary = boundary
    }
}
