import AVFoundation
import AppKit
import Combine
import OSLog
import SailCore

/// Operator progress is sent to the active API session by name.
public enum DuplexStatus: Sendable {
    case review, paused, accepted, done, failed, withdrawn
}

/// Both modes use Live. Only the explicit operator session has a planner.
@MainActor public final class ScreenCall: ObservableObject {
    public enum State: Equatable { case idle, connecting, sharing }
    @Published public private(set) var state = State.idle
    @Published public private(set) var remaining = 0
    @Published public private(set) var untimed = false
    public var timeLabel: String {
        if routeWait != nil { return "线路恢复中" }
        if state == .connecting { return "接通后请说话" }
        let n = remaining
        let clock =
            n < 3600
            ? String(format: "%02d:%02d", n / 60, n % 60)
            : String(format: "%d:%02d:%02d", n / 3600, n / 60 % 60, n % 60)
        return untimed ? "已通话 " + clock : clock
    }
    @Published public private(set) var monitor: Monitor?
    @Published public private(set) var caption = ""
    @Published public private(set) var draft = ""
    @Published public private(set) var notice = ""
    @Published public private(set) var error = false
    @Published public private(set) var operating = false
    @Published public private(set) var hearing = false
    @Published public private(set) var separateAudio = false
    @Published public private(set) var inputLevel = 0.0
    @Published public private(set) var longAnswer = false
    @Published public private(set) var heard = ""
    @Published public private(set) var delegated = ""
    @Published public private(set) var intent: LiveIntent?
    public var active: Bool { state != .idle }
    public var localInspection: ((String) -> Void)?
    package var localSpeechReviewed: ((Int) -> Void)?
    package var openTaskInput: ((OpenSpeech?) -> Void)?
    package private(set) var openAdmission:OpenSpeech?
    package private(set) var speechRequest:SpeechRequest?
    package var usesModelStream:Bool { stream?.usesModelStream == true }
    package var planningRoute: PlanningRoute { stream?.planningRoute ?? .automatic }
    package var modelReady: Bool { stream?.modelReady == true }
    package var allowsForecast: Bool { stream?.allowsForecast != false }

    private func publishOpenSpeech() {
        guard openTaskInput != nil else { return }
        guard state == .sharing, operating, linkedTasks, quietOperation?() == true,
              conversation?.acceptsUpdates == true, localReview == nil, routeWait == nil,
              !failedPeer, let speech = stream?.openReview, speech.turn == speechTurn,
              speech.task == lastTask?.0, speech.step == lastTask?.1 else { openTaskInput?(nil); return }
        openTaskInput?(speech)
    }

    package func receiveOpenReading(_ reading:OpenTaskReading, for speech:OpenSpeech, session:UUID) {
        guard generation == session, state == .sharing, operating, linkedTasks,
              speech.turn == speechTurn, quietOperation?() == true,
              conversation?.acceptsUpdates == true, localReview == nil, routeWait == nil,
              !failedPeer, speech.task == lastTask?.0, speech.step == lastTask?.1 else { return }
        syncSpeechContext()
        if speech.checksDelivery {
            // Retire only this exact microphone spelling. The navigator
            // still owns its receipt and may publish only its final answer.
            guard !hearing, !voiceContinues, awaitingDecision,
                  let confirmed = stream?.reviewedDelivery(reading,for:speech),
                  let localSpeechReviewed else { return }
            stream?.invalidate()
            openTaskInput?(nil)
            if confirmed {
                conversation?.closeTurn()
                localSpeechReviewed(speech.turn)
            } else {
                serviceHint = "上一步已发出，未确认是否满足补充要求。没有重复操作。"
                forward(.expireRevision(speech.turn))
            }
            return
        }
        guard let effect = stream?.acceptOpen(reading,for:speech) else { return }
        switch effect {
        case .admit,.prepare: handle(effect,run:session)
        default: break
        }
    }
    package var repeatedRequest: ((UUID,Int) -> Void)?
    package var waitingForContinuation: ((UUID,Int) -> Bool)?
    package var inputBoundaryChanged: ((UUID,Int) -> Void)?
    package var preservingFirst:Bool { stream?.preservingFirst == true }
    package var pendingFirst:SpeechRequest? {
        if let first = stream?.pendingFirst { return first }
        // Silence near the source span can justify a read, never a write.
        // Only matchesSpeech or the normal boundary can release input.
        guard mayRefreshLocation, heardQuietInterval else { return nil }
        return stream?.pendingProgress
    }
    package var mayRefreshLocation:Bool {
        !voiceContinues && lastWords.duration(to:.now) >= SpeechRechecks.continuation
    }
    private var heardQuietInterval:Bool {
        // A full quiet interval measured in microphone samples can
        // overlap a pending review even when its caption arrived late.
        guard let pause = localPause else { return false }
        return Duration.seconds(pause.lastSample - pause.time) >= SpeechRechecks.quiet
    }

    /// The worker and the decision can become ready in either order.
    /// Query the live waiter, never remember demand after a stop or a rebind.
    package func offerContinuation() {
        guard state == .sharing, operating, linkedTasks, quietOperation?() == true,
              !failedPeer, localReview == nil, routeWait == nil, speechRequest == nil,
              stream?.pendingAmendment == true, conversation?.acceptsUpdates == true,
              let (task, _, phase) = lastTask, phase.active else { return }
        syncSpeechContext()
        let refresh = mayRefreshLocation
        let review = phase == .waiting && refresh && heardQuietInterval
        if (phase == .planning || phase == .waiting), refresh, let model = sessionPlanner,
           let effect = stream?.planAmendment(for:task,model:model,planning:phase == .planning,
                                              reviewCorrection:review),
           effect != .none {
            handle(effect,run:generation)
            return
        }
        guard let model = sessionPlanner, waitingForContinuation?(task,speechTurn) == true else { return }
        if let next = stream?.resumeWorker(for:task,turn:speechTurn,model:model), next != .none {
            handle(next,run:generation)
        }
    }
    public var localDeclined: (() -> Void)?
    public var localEffect: ((DuplexConversation.Effect) -> Void)?
    public var localTaskStop: (() -> Void)?
    public var localEnded: (() -> Void)?
    public var localObservation: ((UUID, Int, TravelPhase, Snapshot, Bool) -> Void)?
    public var localInsight: ((UUID, Int, TravelPhase, String) -> Void)?
    public private(set) var needsPlanning = false
    // The provisional route belongs to one transcript revision. Keep it
    // separate from the effort already committed to the active task.
    package var draftNeedsPlanning: Bool { stream?.draftPlanFirst ?? needsPlanning }
    public var speechTurn: Int { conversation?.turn ?? 0 }
    package func resolvingSelection(_ text:String) -> String {
        stream?.resolvingSelection(text) ?? text
    }
    package var admittedScope:LiveOperator.ScopeCorrection? { stream?.admittedScope }
    package var collectingArgument:Bool { stream?.argumentInterval != nil }
    public var awaitingDecision: Bool { conversation?.awaitingDecision == true }
    package var speechTraceID: ((Int) -> UUID?)?
    public var localTurn: ((DuplexConversation.Signal) -> Void)?
    public var reviewPrompt: (() -> Checkpoint?)?
    public var hasQuickMarks: (() -> Bool)?
    public var acceptsQuickTool: (() -> Bool)?
    public var markHint: ((String) -> VoiceMarkHint?)?
    public var reviewAnswer: ((UUID, SpokenStepReview.Answer) -> Void)?
    private var localReview: SpokenStepReview?
    private var reviewDelay: Task<Void, Never>?
    public var localDecision: ((VoiceLog.Decision) -> Void)?
    public var localScores: ((VoiceLog.Scores) -> Void)?
    public var quietOperation: (() -> Bool)?
    public var localFeedback: ((Bool) -> Void)?
    @Published private var feedback = DuplexFeedback()
    private var microphoneCheck = DuplexInputCheck()
    private var inputTiming = LiveInputTiming()
    #if VOX_RTC && canImport(VoxRTC)
    private var nativePump: NativeVoicePump?
    #endif

    private func claimSpeechOnset(_ offset: Int?) -> TimeInterval? {
        #if VOX_RTC && canImport(VoxRTC)
        if let nativePump { return nativePump.timing.claimOnset(offset) }
        #endif
        return inputTiming.claimOnset(mediaMS:offset,at:ProcessInfo.processInfo.systemUptime)
    }
    private var latestOnset:TimeInterval? {
        #if VOX_RTC && canImport(VoxRTC)
        if let nativePump { return nativePump.timing.latestOnset }
        #endif
        return inputTiming.latestOnset
    }
    private func speechTiming() -> VoiceLog.InputTiming? {
        #if VOX_RTC && canImport(VoxRTC)
        if let nativePump { return nativePump.timing.caption() }
        #endif
        return inputTiming.caption(at:ProcessInfo.processInfo.systemUptime)
    }
    /// One local monotonic estimate per utterance, independent of when the
    /// model's final decision arrives. A missing signal is never fabricated.
    package private(set) var speechOnset: TimeInterval?
    public var localInputTiming: ((VoiceLog.InputTiming) -> Void)?
    public var localInputStatus: ((VoiceLog.InputStatus, Int) -> Void)?
    @Published public private(set) var microphoneHint: String?
    @Published public private(set) var captionsOnly = false
    private func receivedWords() {
        microphoneCheck.wordsArrived()
        if microphoneHint != nil { microphoneHint = nil }
    }
    public var responsePrompt: String? { feedback.prompt() }
    public var conversationText: String { feedback.line }
    package func commandState(for words: String, turn: Int) -> LiveCommand.State {
        guard operating, state == .sharing, speechTurn == turn else { return .unavailable }
        // A fresh microphone run may precede the next transcript by an
        // entire network round trip. It can suspend an old permission,
        // never supply an instruction, cancel a task or approve input.
        if !hearing, sessionReady, capture != nil, routeWait == nil, !failedPeer,
           let caption = lastCaptionUptime, let onset = latestOnset, onset > caption {
            return .awaitingTranscript
        }
        guard !draft.isEmpty, draft.trimmed.utf8.elementsEqual(words.utf8) else { return .unavailable }
        let state = conversation?.commandState(for:words) ?? .unavailable
        guard state == .listening, !awaitingDecision,
              lastWords.duration(to:.now) >= SpeechRechecks.continuation,
              localPause?.matchesSpeech == true else { return state }
        return .ready
    }
    // A worker may already be asleep when commandState becomes ready.
    // Reuse the two existing checks. This is not an end-of-turn event.
    private func checkInputBoundary(_ turn: Int) {
        guard let inputBoundaryChanged, operating, linkedTasks, quietOperation?() == true,
              let (task, _, phase) = lastTask, phase == .waiting, hearing,
              !awaitingDecision, !voiceContinues, localPause?.matchesSpeech == true else { return }
        inputBoundaryChanged(task, turn)
    }
    // Local voice can defer a false end-of-turn. It cannot approve input,
    // invalidate a stop, or delay an admitted independent first step.
    private var voiceContinues:Bool {
        guard stream != nil, sessionReady, capture != nil, routeWait == nil, !failedPeer,
              quietOperation?() == true else { return false }
        return activeMicrophone(at:ProcessInfo.processInfo.systemUptime)
    }
    private func activeMicrophone(at now:TimeInterval) -> Bool {
        #if VOX_RTC && canImport(VoxRTC)
        if let nativePump { return nativePump.timing.ongoing(at:now) }
        #endif
        return inputTiming.ongoing(at:now)
    }
    // Called synchronously while consuming a transcript. Use only the
    // capture clock here. A fresh run or a stalled input cannot join text.
    private func matchesCapture(_ onset:TimeInterval, _ span:TimeInterval) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        return capture != nil && routeWait == nil && !failedPeer && now - onset >= span &&
            activeMicrophone(at:now) && latestOnset == onset
    }
    private var localPause: LiveInputTiming.Pause? {
        guard sessionReady, capture != nil, routeWait == nil, !failedPeer,
              let onset = speechOnset, let span = stream?.heardSpan else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        #if VOX_RTC && canImport(VoxRTC)
        if let nativePump {
            return nativePump.timing.pause(onset:onset,span:span,now:now)
        }
        #endif
        return inputTiming.pause(onset:onset,span:span,now:now)
    }
    public var conversationSource: String { feedback.source }
    public var remoteSpelling: Bool { linkedTasks && !feedback.spelling && feedback.recovering }
    public var missingSpelling: Bool { linkedTasks && !feedback.spelling && !feedback.recovering }
    public private(set) var sessionPlanner: ModelPlanner?
    public private(set) var latestFrame: Snapshot?
    @Published public private(set) var watching = false
    @Published public private(set) var waitingForWindow = false
    @Published public private(set) var processingMilliseconds: Int?
    @Published public private(set) var queueDepth = 0
    @Published public private(set) var processedViews = 0
    private var lastVisualInput: ContinuousClock.Instant?
    public var seesScreen: Bool {
        guard watching, let lastVisualInput else { return false }
        return lastVisualInput.duration(to: .now) <= .seconds(4)
    }
    @Published public private(set) var routeName = ""
    public var sessionID: UUID { generation }
    private var linkedTasks = false
    private var prepareFrames = false
    private var prepareFromAudio = false
    private var conversation: DuplexConversation?
    public private(set) var screenQuestion: DuplexConversation.ScreenQuestion?
    public var focusSearch: ((String) -> Bool)?
    public var searchFocusNeedsWindow: Bool { stream?.hasSearchLead == true }
    public private(set) var admittedOpening: VisualOpening?
    private func clearVisualDraft() {
        screenQuestion = nil
        admittedOpening = nil
    }

    public var onChange: (() -> Void)?
    private let read = ScreenReader(media:true)

    func liveReader(on display:Monitor) -> ScreenReader? {
        guard state == .sharing, operating, sessionReady, watching, !failedPeer, monitor == display else { return nil }
        return read
    }

    func planningSample(on display:Monitor) -> PlanningSample? {
        guard let latestFrame, latestFrame.monitor == display else { return nil }
        return liveReader(on:display)?.offer(latestFrame)
    }
    private var peer: MediaPeer?
    private struct ChannelOptions {
        let screen:Monitor?
        let policy:ListeningPolicy
        let microphone:String?
        let classify:Bool
        let api:LiveAPI
        let transport:CallTransport
        let credential:@MainActor () async throws -> String
    }
    private var channel:ChannelOptions?
    private var recovery = LiveRecovery()
    private var restoring:Task<Void,Never>?
    private var routeWait:Task<Void,Never>?
    private var pendingProgress:String?
    private var reopening:Task<Void,Never>?
    private var micEpoch = UUID()
    private var nameWitness: NameWitness?
    private var nameCheckTurn: (turn:Int,label:NameAgreement.Label)?
    private var alignedSpeech: String? {
        guard sessionReady, capture != nil, quietOperation?() == true,
              lastTask?.2 != .question, routeWait == nil, !failedPeer else { return nil }
        return nameWitness?.aligned(onset:speechOnset,span:stream?.heardSpan)
    }
    package func disputesSpelling(_ evidence:SpeechRequest, words:String, value:String) -> Bool {
        guard operating, state == .sharing, sessionReady, capture != nil, !failedPeer,
              routeWait == nil, quietOperation?() == true, lastTask?.2 != .question,
              speechTurn == evidence.turn, let span = stream?.heardSpan,
              NameWitness.enabled, let nameWitness else { return false }
        let now = ProcessInfo.processInfo.systemUptime
        if let onset = speechOnset, let pause = spellingPause(onset:onset,span:span,now:now),
           pause.matchesSpeech {
            return spellingDisagreement(nameWitness,evidence,words:words,value:value,onset:onset,pause:pause)
        }
        return disputedTail(nameWitness,evidence,words:words,value:value,span:span,now:now)
    }
    // When the clocks diverge, do not assign an onset. Only the same
    // measured run between consecutive captions may support a veto.
    func disputedTail(_ witness:NameWitness, _ evidence:SpeechRequest, words:String, value:String,
                      span:TimeInterval, now:TimeInterval) -> Bool {
        guard let interval = captionBoundary, let lastCaptionUptime,
              let run = settledRun(now:now), speechOnset == nil || speechOnset == run,
              stream?.coversWholeTurn(evidence,spoken:words) == true else { return false }
        return witness.disputedTail(value,in:words,boundary:interval,run:run,span:span,
                                    lastCaption:lastCaptionUptime,now:now)
    }
    private func settledRun(now:TimeInterval) -> TimeInterval? {
        #if VOX_RTC && canImport(VoxRTC)
        if let nativePump { return nativePump.timing.settledRun(now:now) }
        #endif
        return inputTiming.settledRun(now:now)
    }
    func spellingDisagreement(_ witness:NameWitness, _ evidence:SpeechRequest, words:String, value:String,
                              onset:TimeInterval, pause:LiveInputTiming.Pause) -> Bool {
        witness.disputes(value,in:words,onset:onset,pause:pause) { [stream] prefix in
            stream?.matchesDiscardedPrefix(prefix,for:evidence,spoken:words) == true
        }
    }
    private func spellingPause(onset:TimeInterval,span:TimeInterval,now:TimeInterval) -> LiveInputTiming.Pause? {
        #if VOX_RTC && canImport(VoxRTC)
        if let nativePump { return nativePump.timing.spellingPause(onset:onset,span:span,now:now) }
        #endif
        return inputTiming.spellingPause(onset:onset,span:span,now:now)
    }
    private var failedPeer = false
    private enum MediaDrop: Error { case peer }
    private var generation = UUID()
    private var callTiming: CallTiming?
    private var captions: LiveCaptions?
    private var capture: AVAudioEngine?
    private var routeObserver: NSObjectProtocol?
    private var connecting: Task<Void, Never>?
    private var audio: Task<Void, Never>?
    private var pictures: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var seconds: Task<Void, Never>?
    public init() {}

    #if DEBUG
    // An in-memory session uses the real ingress, timers and callbacks.
    // No peer, capture, audio engine, credential or user interface is created.
    package func replaySession(on display:Monitor, planner:ModelPlanner, policy:ListeningPolicy,
                               currentProtocol:Bool = false, frame:Snapshot? = nil) throws {
        precondition(!active && peer == nil && capture == nil)
        generation = UUID()
        monitor = display
        sessionPlanner = planner
        operating = true
        linkedTasks = true
        captionsOnly = true
        conversation = DuplexConversation(policy,rapid:true,judged:true)
        stream = LiveOperator(id:"offline", currentProtocol:currentProtocol)
        latestFrame = frame
        watching = true
        state = .sharing
        try replayPacket(Data(#"{"type":"session.started","session":{"id":"offline","store":false}}"#.utf8))
    }

    package func replayPacket(_ data:Data) throws {
        precondition(state == .sharing && peer == nil && capture == nil && stream != nil)
        try receiveOperator(data,run:generation)
    }
    #endif

    public func start(
        on screen: Monitor?, duration: Int, policy: ListeningPolicy, microphoneID: String? = nil,
        classify: Bool = false,
        meter: UsageLog, limits: ModelSettings? = nil,
        api: LiveAPI = LiveAPI(),
        transport: CallTransport = .system,
        plannerKey: (@MainActor () async throws -> String)? = nil,
        credential: @escaping @MainActor () async throws -> String,
        prepare: @escaping @MainActor () async throws -> Void
    ) {
        guard !active else { return }
        let run = UUID()
        generation = run
        remaining = duration
        monitor = screen
        error = false
        if limits != nil {
            guard screen != nil else { return }
            prepareFrames = UserDefaults.standard.object(forKey:"VoxSailFramePreparation") as? Bool ?? true
            prepareFromAudio = prepareFrames && NameWitness.enabled
            Applications.prepareLiveNames()
            operating = true
            linkedTasks = true
            captionsOnly = true
            feedback.recovering = true
            conversation = DuplexConversation(policy, rapid: true, judged: true)
        }
        callTiming = CallTiming(id: run)
        state = .connecting
        notice = screen == nil ? "正在准备仅语音通话…" : "正在准备实时看屏…"
        onChange?()
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(48)) } catch { return }
            guard let self, generation == run else { return }
            callTiming?.finish(.timeout)
            callTiming = nil
            end("连接通话超时。", failed: true)
        }
        connecting = Task { [weak self] in
            guard let self else { return }
            do {
                try check(run)
                let initial = MediaPeer()
                peer = initial
                let selected = transport.selected(operating: operating, video: screen != nil, omni: api.wire == .omni)
                let key = try await measureLink(.callPreparation, run:run) {
                    guard LocalCallClock.valid(duration) else { throw SailError("通话时长无效。") }
                    try await self.measureLink(.callPermissions, run:run) {
                        guard screen == nil || SystemView.canReadScreen() else { throw SailError("请先开启屏幕录制权限。") }
                        guard VoiceInput.micStatus == .authorized else { throw SailError("请先允许麦克风。") }
                        _ = try Microphone.selection(microphoneID)
                    }
                    try self.check(run)
                    if selected == .system { initial.prepareSystemPage() }
                    let key = try await self.measureLink(.callCredentials, run:run) { try await credential() }
                    try SpeechChannel.validateKey(key)
                    try self.check(run)
                    if let limits {
                        guard let plannerKey else { throw SailError("尚未配置规划密钥。") }
                        // Official live and planning endpoints use one keychain item.
                        // A custom service always keeps its own credential.
                        let shared = try api.scope() == CloudEndpoint.shared && limits.plannerScope() == CloudEndpoint.shared
                        let secret = shared ? key : try await plannerKey()
                        try self.check(run)
                        self.sessionPlanner = try ModelPlanner(
                            session: LivePlannerAPI(key: secret, meter: meter, limits: limits))
                    }
                    try await prepare()
                    try self.check(run)
                    if !self.operating { try self.validateTarget(screen) }
                    return key
                }
                try check(run)
                let options = ChannelOptions(screen:screen,policy:policy,microphone:microphoneID,classify:classify,
                                             api:api,transport:selected,credential:credential)
                recovery = LiveRecovery()
                if operating && api.wire == .live { channel = options }
                sessionPlanner?.prepareSpeechTransport()
                try await join(options,key:key,run:run,reconnecting:false,adapter:initial)
                try check(run)
                guard let adapter = peer else { throw MediaDrop.peer }
                try beginMicrophone(adapter,id:microphoneID,run:run)
                deadline?.cancel()
                beginClock(duration, run: run, meter: meter)
                state = .sharing
                notice = screen == nil ? "正在共享麦克风，未共享画面" : "正在共享屏幕和麦克风"
                callTiming?.complete(.callLink)
                sessionPlanner?.warmLiveSession()
                if let screen {
                    if operating {
                        sendOperatorImages(screen, run: run)
                    } else {
                        sendImages(adapter, screen: screen, run: run)
                    }
                }
                onChange?()
            } catch {
                if generation == run, !Task.isCancelled {
                    if let expired = error as? MediaHandshake.Expired {
                        callTiming?.finish(.timeout)
                        end(expired.message, failed: true)
                    } else {
                        end((error as? SailError)?.message ?? "实时媒体连接建立失败。", failed:true)
                    }
                }
            }
        }
    }

    private func measureLink<T>(_ stage: LatencyStage, run: UUID, operation: () async throws -> T) async throws -> T {
        let began = ContinuousClock.now
        var outcome = LatencyOutcome.failed
        defer {
            LatencyTrace.record(stage, LatencyTrace.ms(since: began),
                                outcome: Task.isCancelled ? .cancelled : outcome, request: run)
        }
        let result = try await operation()
        outcome = .ok
        return result
    }

    private func join(_ options:ChannelOptions,key:String,run:UUID,reconnecting:Bool,adapter:MediaPeer) async throws {
        let screen = options.screen, api = options.api
        peer = adapter
        failedPeer = false
        adapter.event = { [weak self,weak adapter] packet in
            guard let self, let adapter, self.peer === adapter else { return }
            receive(packet,run:run)
        }
        adapter.failed = { [weak self,weak adapter] reason in
            guard let self, generation == run, let adapter, self.peer === adapter else { return }
            if state == .connecting { failedPeer = true; return }
            lostMedia(adapter,run:run,reason:reason)
        }
        func valid() throws {
            try check(run)
            guard peer === adapter, !failedPeer else { throw MediaDrop.peer }
        }
        // Negotiate without a microphone source. A capture lease belongs
        // only to the acknowledged peer, even when reconnecting.
        notice = reconnecting ? "连接中断，正在恢复…" : "建立加密媒体通道，尚未收音…"
        onChange?()
        try valid()
        let offer = try await measureLink(.liveOffer, run: run) {
            try await adapter.offer(testOnly:false,withVideo:screen != nil,operating:operating,omni:api.wire == .omni,
                                    preferred:options.transport, request:run)
        }
        try valid()
        LatencyTrace.record(.mediaPath, outcome:.started, request:run, kind:adapter.path.kind)
        if !operating { try validateTarget(screen) }
        _ = try Microphone.selection(options.microphone)
        if !reconnecting { notice = "正在向实时服务申请会话…" }
        onChange?()
        try valid()
        let agreement = try await measureLink(.liveAnswer, run: run) {
            try await LiveSession.start(offer:offer,key:key,wake:options.policy.wake,
                video:screen != nil,classify:options.classify,operating:operating,api:api,reconnecting:reconnecting)
        }
        try valid()
        if api.wire == .omni {
            omni = OmniSession(operating:operating,wake:options.policy.wake)
        } else if operating {
            stream = LiveOperator(id:agreement.id,decisions:api.usesLuna,afterTurn:speechTurn,currentProtocol:true,planningPercent:api.effectivePlanningPercent,
                                  measuringSelection:agreement.measuresSelection,allowContinuity:agreement.usesContinuity)
        } else {
            captions = LiveCaptions(id:agreement.id,policy:options.policy,classify:options.classify)
        }
        if !reconnecting { notice = "已收到服务端应答，正在连接音视频…" }
        onChange?()
        try valid()
        do {
            try await adapter.establish(agreement.answer, callID: run) {
                try valid()
                return sessionReady
            }
        } catch is MediaHandshake.Expired where reconnecting {
            throw MediaDrop.peer
        }
        try valid()
        guard VoiceInput.micStatus == .authorized, screen == nil || SystemView.canReadScreen() else {
            throw SailError("共享权限已变更。")
        }
        if !operating || reconnecting { try validateTarget(screen) }
        if channel != nil {
            adapter.routeChanged = { [weak self, weak adapter] ready in
                guard let self, let adapter, generation == run, peer === adapter else { return }
                handleRoute(ready, link:adapter, run:run)
            }
        }
    }

    // Keep the authenticated peer and its original call deadline through
    // transient ICE loss. Neither duplicate notices nor progress extend it.
    private func handleRoute(_ ready:Bool, link:MediaPeer, run:UUID) {
        guard state == .sharing, let channel, let display = channel.screen else { return }
        if !ready {
            guard routeWait == nil else { return }
            callTiming?.begin(.callRecovery)
            routeWait = Task { [weak self,weak link] in
                do { try await Task.sleep(for:.milliseconds(1600)) } catch { return }
                guard let self, let link, generation == run, peer === link,
                      link.transport.suspended, !Task.isCancelled else { return }
                lostMedia(link,run:run,reason:"原通话线路没有恢复。")
            }
            link.microphone(active:false)
            detachInterruptedMedia(retainPeer:true)
            guard generation == run, peer === link else { return }
            serviceHint = "线路波动，已暂停收音和看屏。"
            onChange?()
            return
        }
        guard routeWait != nil else { return }
        routeWait?.cancel()
        routeWait = nil
        do {
            try validateTarget(display)
            stream?.invalidate()
            try beginMicrophone(link,id:channel.microphone,run:run)
        } catch is MediaDrop {
            lostMedia(link,run:run,reason:"原通话通道不可用。")
            return
        } catch {
            end((error as? SailError)?.message ?? "未能恢复原麦克风，已停止共享。",failed:true)
            return
        }
        callTiming?.complete(.callRecovery)
        serviceHint = nil
        microphoneHint = nil
        microphoneCheck = DuplexInputCheck()
        sendOperatorImages(display,run:run)
        if let progress = pendingProgress {
            pendingProgress = nil
            lastProgress = ""
            sendProgress(progress)
        }
        onChange?()
    }

    private func detachInterruptedMedia(retainPeer:Bool = false) {
        closeMicrophone()
        pictures?.cancel()
        progressJob?.cancel()
        progressJob = nil
        quietJob?.cancel()
        handoffJob?.cancel()
        meanwhileJob?.cancel()
        meanwhileJob = nil
        cancelReview()
        clearVisualDraft()
        if hearing { forward(.quiet(speechTurn)) }
        conversation?.closeTurn()
        localDeclined?()
        hearing = false
        heard = ""
        delegated = ""
        draft = ""
        caption = ""
        needsPlanning = false
        lastQuick = nil
        lastLook = nil
        lastInspection = nil
        lastPreview = nil
        if retainPeer { stream?.invalidate() } else { stream = nil }
        latestFrame = nil
        lastVisualInput = nil
        watching = false
        sessionPlanner?.mediaInterrupted()
        read.clear()
    }

    #if DEBUG
    package func replayInterruption() throws {
        precondition(state == .sharing && peer == nil && capture == nil)
        state = .connecting
        detachInterruptedMedia()
        state = .sharing
        watching = true
        stream = LiveOperator(id:"offline",afterTurn:speechTurn)
        try replayPacket(Data(#"{"type":"session.started","session":{"id":"offline","store":false}}"#.utf8))
    }
    #endif

    private func lostMedia(_ link:MediaPeer, run:UUID,reason:String, interruptedAudio:Bool = false) {
        guard generation == run, active, peer === link, restoring == nil else { return }
        let detached = routeWait != nil
        routeWait?.cancel()
        routeWait = nil
        if let progress = pendingProgress { lastProgress = progress; pendingProgress = nil }
        callTiming?.begin(.callRecovery)
        guard operating, let channel, let display = channel.screen, state == .sharing else {
            end(reason,failed:true)
            return
        }
        // Fence callbacks first. Retain the clock, accepted task and receipt,
        // while discarding media, drafts, tentative steps and stale verdicts.
        state = .connecting
        peer = nil
        link.close()
        if detached { stream = nil } else { detachInterruptedMedia() }
        guard generation == run, state == .connecting else { return }
        notice = "语音连接中断，正在重连。"
        serviceHint = "正在重连，暂时停止收音和看屏。"
        restoring = Task { [weak self] in
            guard let self else { return }
            while generation == run, !Task.isCancelled, let pause = recovery.mediaDelay() {
                do {
                    if pause > .zero { try await Task.sleep(for:pause) }
                    try check(run)
                    try validateTarget(display)
                    _ = try Microphone.selection(channel.microphone)
                    let key = try await channel.credential()
                    try check(run)
                    try SpeechChannel.validateKey(key)
                    sessionPlanner?.prepareSpeechTransport()
                    try await join(channel,key:key,run:run,reconnecting:true,adapter:MediaPeer())
                    try check(run)
                    guard let adapter = peer else { throw MediaDrop.peer }
                    try beginMicrophone(adapter,id:channel.microphone,run:run)
                    restoring = nil
                    recovery.mediaReady()
                    state = .sharing
                    callTiming?.complete(.callRecovery)
                    serviceHint = interruptedAudio ? "刚才的收音中断了，请完整重说。" : nil
                    microphoneCheck = DuplexInputCheck()
                    feedback = DuplexFeedback()
                    notice = "通话已恢复。"
                    sendOperatorImages(display,run:run)
                    let progress = Self.delegationProgress(lastProgress,receipt:lastReceipt)
                    lastProgress = ""
                    sendProgress(progress)
                    onChange?()
                    return
                } catch {
                    guard generation == run, !Task.isCancelled else { return }
                    let retry = error is MediaDrop || error is LiveSession.RetryableLinkFailure
                    peer?.close()
                    peer = nil
                    stream = nil
                    if !retry { end((error as? SailError)?.message ?? reason, failed:true); return }
                }
            }
            if generation == run, !Task.isCancelled { end("实时连接未恢复，已停止共享。",failed:true) }
        }
        onChange?()
    }

    private var omni: OmniSession?
    @Published public private(set) var serviceHint: String?
    private static let liveLog = Logger(subsystem:"net.voxsail.mac", category:"live")
    private var stream: LiveOperator?
    private var handoffJob: Task<Void, Never>?
    private var meanwhileJob: Task<Void, Never>?
    private var quietJob: Task<Void, Never>?
    private var progressJob: Task<Void, Never>?
    private var lastProgress = ""
    private var lastReceipt = ""
    private var lastWords = ContinuousClock.now
    // Same monotonic clock as the microphone. Never compare capture
    // timestamps to provider media offsets or a wall clock.
    private var lastCaptionUptime: TimeInterval?
    private var captionBoundary: Range<TimeInterval>?
    private var lastPreview: ContinuousClock.Instant?
    private var lastQuick: String?
    private var lastLook: String?
    private var lastInspection: String?
    private var lastTask: (UUID, Int, TravelPhase)?
    /// Only visible during synchronous delivery of an already admitted
    /// signal. Neither previews nor an unrelated utterance may borrow it.
    package private(set) var admittedReplacementOwner:UUID?
    private var selectionOwner:UUID?
    package func selectionBelongs(to task:UUID?) -> Bool {
        guard let task, let receipt = lastTask else { return false }
        return selectionOwner == task && receipt.0 == task &&
            (receipt.2.active || receipt.2 == .finished)
    }
    private var sessionReady: Bool { omni?.ready ?? (operating ? stream?.ready == true : captions?.ready == true) }
    private func syncSpeechContext(answeredOpening:Bool = false) {
        let phase = lastTask?.2 ?? .ready
        stream?.updateSpeechContext(task: lastTask?.0, step: lastTask?.1 ?? 0, phase: phase,
                                    automatic: quietOperation?() == true,
                                    reviewing: localReview != nil || phase == .approval,
                                    selecting: selectionBelongs(to:lastTask?.0),applicationNames:Applications.liveNames,
                                    answeredOpening:answeredOpening)
    }

    private func receiveOperator(_ packet: Data, run: UUID) throws {
        do {
            syncSpeechContext()
            let automatic = state == .sharing && quietOperation?() == true && conversation?.acceptsUpdates == true
            let priorDraft = stream?.draftSpelling
            let priorAdmission = stream?.admittedLength
            let priorRevision = stream?.spellingRevision
            let priorTurn = speechTurn
            let held = stream?.waitingOnCoverage == true
            let wasCollecting = stream?.collectingFragment == true
            guard let effect = try stream?.consume(packet, automaticAfterPause:automatic,
                                                    matchesCapture: matchesCapture,
                                                    claimOnset: claimSpeechOnset) else { return }
            if !wasCollecting && stream?.collectingFragment == true {
                localInputStatus?(.collecting,speechTurn)
            }
            handle(effect, run: run)
            if case .words = effect, generation == run, conversation?.acceptsUpdates == true, let matched = stream?.takeMatchedDecision() {
                handle(matched,run:run)
            }
            if let stream, generation == run {
                let sameTurn = priorTurn == speechTurn
                let revised = priorRevision != stream.spellingRevision || !sameTurn
                let judged = stream.assessedRevision != nil
                if revised || judged {
                    publishOpenSpeech()
                    if stream.pendingAmendment { offerContinuation() }
                    if stream.pendingAmendment, !voiceContinues, !hearing || localPause?.matchesSpeech == true {
                        // A positive verdict has already covered the entire
                        // amendment. A matching microphone clock can release
                        // it before the ordinary transcript quiet timer.
                        revisit(speechTurn,paused:true,run:run)
                    }
                }
                let waiting = stream.waitingOnCoverage
                let stage:LatencyStage?
                if !held && waiting { stage = .speechGap }
                else if held && !waiting && sameTurn && judged &&
                    ["directed","growingArgument","pendingEvidence","missingObject"].contains(stream.routingReason ?? "") {
                    stage = .speechRecovered
                }
                else if sameTurn, let priorDraft, !stream.draftSpelling.hasPrefix(priorDraft) { stage = .speechRollback }
                else if judged && stream.routingReason == "earlierSpelling" && effect == .none { stage = .speechVerdictIgnored }
                else if revised || judged || priorAdmission != stream.admittedLength { stage = .speechSpan }
                else { stage = nil }
                if let stage {
                    LatencyTrace.record(stage, outcome:stage == .speechRollback ? .superseded : waiting ? .paused : .ok,
                        turn:speechTraceID?(speechTurn), revision:stream.spellingRevision,
                        span:SpeechSpan(source:stream.sourceLength,draft:stream.draftLength,
                                        admitted:stream.admittedLength,eventRevision:judged ? stream.assessedRevision : nil))
                }
            }
            if handoffJob != nil, stream?.handoffDeadline == nil {
                handoffJob?.cancel()
                handoffJob = nil
            }
        } catch let issue as SailError {
            Self.liveLog.error("\(issue.message, privacy: .public)")
            throw issue
        }
    }
    private func revisit(_ turn:Int, paused:Bool, run:UUID) {
        syncSpeechContext()
        let localEnd = paused && !voiceContinues && localPause?.matchesSpeech == true
        guard generation == run, state == .sharing, speechTurn == turn,
              quietOperation?() == true, conversation?.acceptsUpdates == true,
              let effect = stream?.reconsiderSpeech(for:turn, paused:paused,
                  localEnd:localEnd) else { return }
        // An unscored new spelling may get a read-only look. Schedule a
        // given tail only once even when the verdict crosses a pause.
        if let phrase = stream?.draftForLook(turn) {
            if let addition = stream?.unseenClause(for:turn), lastInspection != addition,
               watching || waitingForWindow {
                lastInspection = addition
                localInspection?(addition)
            }
            if allowsForecast, effect == .none, watching, lastLook != phrase, acceptsQuickTool?() == true {
                lastLook = phrase
                localEffect?(.preflight(phrase,visual:true))
            }
        }
        handle(effect,run:run)
    }

    @discardableResult
    private func recordFocusedSearch(_ effect: LiveOperator.Effect?) -> Bool {
        guard case .admit(let turn, let revision, let text, _)? = effect else { return false }
        forward(.admitted(turn, revision, text, transcript:true, correcting:false),
                plan:false, timing:decisionDelay(since:stream?.activeDecisionAt), openingHandled:true)
        return true
    }

    private func claimScoredOpening(_ turn: Int) -> Bool {
        guard turn == speechTurn, state == .sharing, conversation?.acceptsUpdates == true,
              let current = stream, let prefix = current.scoredOpening, current.leadingContext.isEmpty,
              (watching || waitingForWindow), quietOperation?() == true else { return false }
        let clause = conversation?.earlierClause(current,mode:.automatic)
        let ticket = clause ?? ((hearing && acceptsQuickTool?() == true)
            ? conversation?.quickOpening(prefix,mode:.automatic,names:Applications.liveNames) : nil)
        guard let ticket, !NameAgreement.disputes(prefix,local:alignedSpeech),
              stream?.takeScoredOpening(for:turn,words:prefix) == true else { return false }
        forward(.quick(ticket),plan:clause != nil && current.scoredEffort,
                timing:decisionDelay(since:current.scoredAt))
        return true
    }

    private func decisionDelay(since start: ContinuousClock.Instant? = nil) -> Double {
        let duration = (start ?? lastWords).duration(to:.now).components
        return Double(duration.seconds) * 1000 + Double(duration.attoseconds) / 1e15
    }

    // A timer can finish sleeping while its main-actor continuation is
    // still queued. Another fragment in the same turn retires that timer,
    // even when sleep has already returned successfully.
    private func ownsPauseClock(_ run: UUID, turn: Int, since start: ContinuousClock.Instant) -> Bool {
        !Task.isCancelled && generation == run && state == .sharing && speechTurn == turn && lastWords == start
    }

    private func handle(_ effect: LiveOperator.Effect, run: UUID) {
        if routeWait != nil {
            if case .stop = effect { end("本次对话已结束。") }
            return
        }
        switch effect {
        case .none, .ready: return
        case .warning(let hint):
            Self.liveLog.warning("\(hint, privacy: .public)")
            serviceHint = hint
        case .stop:
            end("本次对话已结束。")
            return
        case .words(let turn, let text):
            if serviceHint != nil { serviceHint = nil }
            // Preserve the original quiet deadline and foreground request.
            // The raw bytes stay in the stream for the next real delta.
            if turn == speechTurn, stream?.trailingSeparator == true,
               conversation?.hasAdmission == true, conversation?.awaitingDecision == false {
                receivedWords()
                feedback.heard(turn,text:text,fromMac:false,final:false)
                forward(.heard(turn,text,final:false),notify:false)
                return
            }
            clearVisualDraft()
            let opensTurn = turn != speechTurn
            let firstWordAt = ProcessInfo.processInfo.systemUptime
            if opensTurn {
                captionBoundary = lastCaptionUptime.flatMap { $0 < firstWordAt ? $0..<firstWordAt : nil }
            }
            lastCaptionUptime = firstWordAt
            if opensTurn {
                speechOnset = stream?.turnOnset
                sessionPlanner?.prepareSpeechTransport()
                read.heard(at:speechOnset,now:firstWordAt)
                conversation?.verifiedRestart(onset: speechOnset)
                meanwhileJob?.cancel()
                meanwhileJob = nil
                lastQuick = nil
                lastLook = nil
                lastInspection = nil
                lastPreview = nil
                needsPlanning = false
                // Keep the turn callbacks synchronous but render only the
                // final spelling, never the blank intermediate state.
                if hearing { forward(.quiet(speechTurn),notify:false) }
                feedback.speech(turn)
                if !caption.isEmpty { caption = "" }
                forward(.speech(turn),notify:false)
                prepareSpeechView()
            }
            lastWords = .now
            sessionPlanner?.transcriptArrived()
            receivedWords()
            feedback.heard(turn, text: text, fromMac: false, final: false)
            let sample = speechTiming()
            let measurement = stream == nil ? sample : VoiceLog.InputTiming.fragment(
                first:opensTurn,onset:speechOnset,at:firstWordAt,sample:sample)
            if let measurement { localInputTiming?(measurement) }
            forward(.heard(turn, text, final: false),notify:false)
            guard generation == run else { return }
            // Reserve the task lane before a generic preview can start.
            publishOpenSpeech()
            // A completed conjunction can release a previously scored
            // first step. The tail still needs its own verdict and timers.
            let opened = stream?.scoredOpening != nil && claimScoredOpening(turn)
            guard generation == run else { return }
            // Use the first directed fragment to establish the audience.
            // Later words can race their own verdict without waiting for silence.
            if allowsForecast, !opened, !collectingArgument, stream?.addressedDraft == true, stream?.leadingContext.isEmpty != false, acceptsQuickTool?() == true,
               let question = conversation?.screenQuestion(text, mode:.automatic),
               LiveOperator.enoughForQuick(text,withMarks:hasQuickMarks?() == true), lastQuick != text,
               LiveOperator.canPreview(question.words) {
                lastQuick = text
                // Route the first grounded screen request to the visual
                // worker while its own verdict is in flight. A words-only
                // worker can only resolve a launch. This path cannot claim
                // an opening or send input before admission.
                if watching, (lastLook == nil || sessionPlanner?.canRefineScreen(question.words,turn:turn) == true),
                   quietOperation?() == true, hasQuickMarks?() != true,
                   stream?.canPrepareScreen(question.words,for:turn) == true {
                    lastLook = text
                    localEffect?(.preflight(question.words, visual:true))
                } else {
                    localEffect?(.preflight(question.words, visual:false))
                }
            }
            // Start from the first unseen word. New deltas move only the pause timers.
            if stream != nil, meanwhileJob == nil, quietOperation?() == true {
                // Keep the look tied to the first packet in a burst. It
                // never substitutes an earlier verdict for the latest words.
                let recheck = stream?.addressedDraft == true ? LiveOperator.handoffWait : SpeechRechecks.first
                meanwhileJob = Task { [weak self] in
                    do { try await Task.sleep(for:recheck) } catch { return }
                    guard let self, !Task.isCancelled, generation == run, speechTurn == turn else { return }
                    meanwhileJob = nil
                    if hearing { revisit(turn,paused:false,run:run) }
                }
            }
            quietJob?.cancel()
            let checks = stream?.rechecks ?? SpeechRechecks()
            // A growing payload has one deadline. Neither an earlier
            // lexical check nor a separate quiet notification may release it.
            let payloadInterval = stream?.payloadInterval
            let valueInterval = payloadInterval == nil ? stream?.argumentInterval : nil
            let checkContinuation = stream?.usesModelStream == true && payloadInterval == nil && valueInterval == nil
            let start = lastWords
            quietJob = Task { [weak self] in
                // A waiter without a stable native target can request one
                // new location after a burst. This does not end speech or
                // make a missing decision ready. New deltas cancel the job.
                if checkContinuation {
                    do { try await Task.sleep(until:start + SpeechRechecks.continuation,clock:.continuous) }
                    catch { return }
                    guard let self, ownsPauseClock(run,turn:turn,since:start) else { return }
                    if stream?.pendingAmendment == true { offerContinuation() }
                    checkInputBoundary(turn)
                }
                if let valueInterval {
                    do { try await Task.sleep(until:start.advanced(by:valueInterval),clock:.continuous) }
                    catch { return }
                    guard let self, ownsPauseClock(run,turn:turn,since:start) else { return }
                    // The microphone can still be active when the spelling
                    // settles. Catch its trailing edge before the general
                    // recheck. New speech cancels this revision's quietJob.
                    let limit = start.advanced(by:SpeechRechecks.first)
                    while voiceContinues, stream?.argumentInterval != nil, ContinuousClock.now < limit {
                        do { try await Task.sleep(for:.milliseconds(40)) } catch { return }
                        guard ownsPauseClock(run,turn:turn,since:start) else { return }
                    }
                    if !voiceContinues, quietOperation?() == true, conversation?.acceptsUpdates == true {
                        syncSpeechContext()
                        if let action = stream?.closeArgument(for:turn) { handle(action,run:run) }
                    }
                }
                if let early = checks.early {
                    do { try await Task.sleep(until: start.advanced(by: early), clock:.continuous) }
                    catch { return }
                    guard let self, ownsPauseClock(run,turn:turn,since:start) else { return }
                    if stream?.canReviewEarly == true { revisit(turn, paused:true, run:run) }
                }
                do { try await Task.sleep(until: start.advanced(by: SpeechRechecks.first), clock:.continuous) }
                catch { return }
                guard let self, ownsPauseClock(run,turn:turn,since:start) else { return }
                if checkContinuation, stream?.preservingFirst == true { offerContinuation() }
                if !voiceContinues { revisit(turn,paused:true,run:run) }
                if checkContinuation { checkInputBoundary(turn) }
                // A fresh, matching end on the local audio clock can
                // remove the jitter allowance, never the ordinary pause.
                let matched = payloadInterval != nil && localPause?.matchesSpeech == true
                let gap = matched ? SpeechRechecks.quiet : payloadInterval ?? SpeechRechecks.quiet
                do { try await Task.sleep(until: start.advanced(by:gap), clock:.continuous) }
                catch { return }
                guard ownsPauseClock(run,turn:turn,since:start) else { return }
                let grace = start.advanced(by:checks.followUp)
                if voiceContinues, stream?.canExtendBreath == true {
                    repeat {
                        do { try await Task.sleep(for:.milliseconds(60)) } catch { return }
                        guard ownsPauseClock(run,turn:turn,since:start) else { return }
                    } while voiceContinues && ContinuousClock.now < grace
                }
                stream?.markQuiet()
                feedback.quiet(turn)
                if !voiceContinues, linkedTasks, conversation?.hasAdmission == true,
                   stream?.withdrawsActiveTask == true, let localTaskStop {
                    localTaskStop()
                    return
                }
                forward(.quiet(turn))
                if payloadInterval != nil || stream?.usesModelStream == true { revisit(turn,paused:true,run:run) }
                publishOpenSpeech()
                do { try await Task.sleep(until:start.advanced(by:checks.followUp),clock:.continuous) }
                catch { return }
                guard ownsPauseClock(run,turn:turn,since:start) else { return }
                revisit(turn,paused:true,run:run)
                if serviceHint == nil, !voiceContinues, quietOperation?() == true,
                   stream?.waitingForRepair == true {
                    serviceHint = "已停下原操作，正在等改口后的完整目标。"
                }
                // A passive look is useful now. Leave the same decision
                // token live for a delayed verdict, just as on a first turn.
                if awaitingDecision, quietOperation?() == true, let words = stream?.unseenClause(for:turn),
                   lastInspection != words {
                    lastInspection = words
                    localInspection?(words)
                }
                if awaitingDecision, quietOperation?() == true, let (id, _, phase) = lastTask, phase.active {
                    if let words = stream?.visualRefinement(for:turn,task:id), lastInspection != words {
                        lastInspection = words
                        localInspection?(words)
                    }
                    if stream?.unreviewedTail == true {
                        LatencyTrace.record(.tailProtected,task:id)
                    } else {
                        localSpeechReviewed?(turn)
                    }
                }
                if stream?.unresolvedSpeech == true && serviceHint == nil {
                    serviceHint = "正在等本轮目标确认，可以继续补充。"
                    onChange?()
                }
                let expiry: Duration = stream?.usesModelStream == true ? .seconds(5) :
                    (stream == nil ? .milliseconds(3900) : LiveOperator.chatterLifetime)
                do { try await Task.sleep(until:start.advanced(by:expiry),clock:.continuous) }
                catch { return }
                guard ownsPauseClock(run,turn:turn,since:start), !voiceContinues else { return }
                if stream?.unresolvedSpeech == true {
                    serviceHint = "这次要求尚未确认，已暂停相关操作，请补充目标。"
                    onChange?()
                }
                if awaitingDecision || stream?.waitingForRepair == true {
                    // Expiry may withdraw pending work, never authorize input.
                    let admitted = awaitingDecision
                    stream?.invalidate()
                    openTaskInput?(nil)
                    omni?.invalidate()
                    if admitted { forward(.expireRevision(turn)) }
                    else { localEffect?(.revisionExpired) }
                    return
                }
                guard conversation?.hasAdmission != true else { return }
                stream?.expireSpeechToken()
                omni?.invalidate()
                if feedback.prompt() != nil, caption.isEmpty {
                    feedback.resolve()
                    if quietOperation?() == true { localFeedback?(false) }
                    else { caption = "还没确认要执行的操作，可以继续说。" }
                    onChange?()
                }
            }
        case .admit(let n, let revision, let text, let think), .review(let n, let revision, let text, let think):
            speechRequest = stream?.request
            defer { speechRequest = nil }
            openAdmission = stream?.openAdmission
            defer { openAdmission = nil }
            guard state == .sharing, n == speechTurn, conversation?.acceptsUpdates == true else { return }
            if serviceHint == "已停下原操作，正在等改口后的完整目标。" { serviceHint = nil }
            if let label = NameAgreement.Label(text), sessionPlanner?.checkName(text,local:alignedSpeech,turn:n) == true {
                nameCheckTurn = (n,label)
            } else if nameCheckTurn?.turn != n || nameCheckTurn?.label != NameAgreement.Label(text) {
                nameCheckTurn = nil
            }
            meanwhileJob?.cancel()
            meanwhileJob = nil
            let ms = decisionDelay(since:stream?.activeDecisionAt)
            defer { clearVisualDraft() }
            if let topic = stream?.subjectContext, quietOperation?() == true {
                sessionPlanner?.stageLookup(topic,admitted:text,local:alignedSpeech,for:n)
            } else if let prior = stream?.leadingContext, !prior.isEmpty, quietOperation?() == true {
                sessionPlanner?.stageSpeechContext(prior,for:n)
                sessionPlanner?.discardPreviews()
            } else if let prior = stream?.repairOwner, prior == lastTask?.0, quietOperation?() == true,
                      let phase = lastTask?.2, phase == .finished || (phase.active && phase != .paused && phase != .approval) {
                sessionPlanner?.stageSpeechRepair(of:prior,for:n)
                sessionPlanner?.discardPreviews()
                if !think, phase == .finished, stream?.explicitReplacementOwner == prior {
                    admittedReplacementOwner = prior
                }
            }
            defer { admittedReplacementOwner = nil }
            forward(
                .admitted(n, revision, text, transcript: true, correcting: admittedScope != nil || ConversationCue.hasReplacement(text)),
                plan: think || nameCheckTurn?.turn == n, timing: ms)
        case .prepare(let n, let words):
            if stream?.usesModelStream == true {
                guard n == speechTurn, state == .sharing, conversation?.acceptsUpdates == true,
                      quietOperation?() == true else { return }
                // An unclosed argument may warm the authorised picture but
                // cannot go through the legacy quick-action or focus route.
                prepareSpeechView()
                localInputStatus?(.collecting,n)
                return
            }
            // The prefix has its own source revision. Failure to claim it
            // cannot fall through into a forecast or approval of the tail.
            if let current = stream, let first = current.scoredOpening {
                if first.utf8.elementsEqual(words.utf8), current.repairOwner == nil {
                    _ = claimScoredOpening(n)
                }
                return
            }
            if stream?.hasAssessment == true { localInputStatus?(.assessed,n) }
            if let scores = stream?.scores { localScores?(scores) }
            guard n == speechTurn, conversation?.acceptsUpdates == true else { return }
            guard stream?.leadingContext.isEmpty != false, stream?.repairOwner == nil, !SpokenContinuation.preamble(words),
                  !SpokenContinuation.scopeOnly(words) else { return }
            // A query without its argument can only move focus. It cannot
            // reach the tool, annotation or visual preview branches below.
            if stream?.hasSearchLead == true {
                guard hearing, watching, quietOperation?() == true,
                      conversation?.hasAdmission == false, let frame = latestFrame,
                      !frame.focus.isDesktop, frame.focus.window != 0 else { return }
                let started = focusSearch?(words) == true
                if started { recordFocusedSearch(stream?.focusedLead(for:n,words:words)) }
                return
            }
            if modelReady, allowsForecast, planningRoute != .automatic, hearing,
               conversation?.hasAdmission == false, quietOperation?() == true,
               watching || planningRoute == .tools {
                localEffect?(.preflight(words,visual:planningRoute != .tools))
                return
            }
            guard !collectingArgument else { return }
            if recordFocusedSearch(stream?.refreshFocusedSearch(for:n,words:words)) { return }
            guard hearing else { return }
            let eligible = (watching || waitingForWindow) && stream?.canOfferOpening == true && quietOperation?() == true
            if eligible, focusSearch?(words) == true {
                // The focus step already owns the receipt. Register the
                // spelling too, so a missing verdict on the query can use
                // the same continuation path as any other early step.
                recordFocusedSearch(stream?.takeOpening(for:n,words:words))
                return
            }
            guard conversation?.hasAdmission == false, LiveOperator.canPreview(words) else { return }
            if eligible, watching, conversation?.acceptsQuickMark(words,mode:.automatic) == true,
               markHint?(words) != nil, let effect = stream?.takeOpening(for:n,words:words) {
                handle(effect,run:run)
                return
            }
            if eligible, !NameAgreement.disputes(words,local:alignedSpeech), acceptsQuickTool?() == true,
               let choice = conversation?.quickOpening(words, mode:.automatic, names:Applications.liveNames) {
                _ = stream?.takeOpening(for:n,words:words)
                forward(.quick(choice),plan:false,timing:decisionDelay())
                return
            }
            if eligible, watching, acceptsQuickTool?() == true,
               let frame = latestFrame, (-0.8...0).contains(frame.taken.timeIntervalSinceNow),
               LiveCommand.reversibleOpening(words,on:frame),
               let effect = stream?.takeOpening(for:n,words:words), case .admit = effect {
                handle(effect,run:run)
                return
            }
            // Don't let a short, unfinished verb consume the entire preview
            // interval. A newly grounded command can race its normal verdict.
            guard allowsForecast, !SpokenContinuation.previewMissingQualifier(words) else { return }
            if eligible, watching, acceptsQuickTool?() == true {
                screenQuestion = conversation?.screenQuestion(words, mode: .automatic)
                if let question = screenQuestion, lastQuick != words,
                   LiveOperator.enoughForQuick(words,withMarks:hasQuickMarks?() == true) {
                    lastQuick = words
                    localEffect?(.preflight(question.words,visual:false))
                }
            }
            if screenQuestion == nil, let lastPreview, lastPreview.duration(to:.now) < .seconds(1) { return }
            lastPreview = .now
            if watching { lastLook = words }
            localEffect?(.preflight(words, visual: watching))
        case .declined(let n):
            if stream?.heldConnector == true, n == speechTurn {
                localInputStatus?(.collecting,n)
                return
            }
            localInputStatus?(.declined,n)
            if let scores = stream?.scores { localScores?(scores) }
            if n == speechTurn {
                meanwhileJob?.cancel()
                meanwhileJob = nil
                switch stream?.refusal {
                case .interrupted:
                    if lastTask?.2.active == true { localEffect?(.hold) }
                case .repeated:
                    conversation?.dismissReview(turn:n)
                    if let task = lastTask?.0 { repeatedRequest?(task,n) }
                case .unverified:
                    if lastTask?.2.active == true { localInputStatus?(.collecting,n) }
                case .background,nil:
                    conversation?.dismissReview(turn:n)
                    // A background verdict can dismiss an unrelated turn.
                    // It cannot clear a new, unaccepted suffix of an active
                    // admission. In particular a veto has no resume right.
                    if stream?.usesModelStream == true, awaitingDecision {
                        if lastTask?.2.active == true { localEffect?(.hold) }
                    } else {
                        localDeclined?()
                    }
                }
                clearVisualDraft()
            }
            if n == speechTurn, conversation?.hasAdmission == false { feedback.resolve() }
        case .caption(let text):
            // This is Live's interpretation, not an acknowledgement from
            // the driver. Only an already linked task can use it as a hint.
            if operating, let (id, count, phase) = lastTask, phase.active {
                localInsight?(id, count, phase, text)
            }
            if operating, quietOperation?() == true { return }
            if !feedback.hasReply { localFeedback?(true) }
            feedback.hasReply = true
            feedback.resolve()
            caption = text
        case .awaitHandoff(let id):
            handoffJob?.cancel()
            let automatic = quietOperation?() == true && conversation?.acceptsUpdates == true
            if let prior = stream?.displacedHandoff(allowSpeech:automatic), prior != .none {
                handle(prior,run:run)
                guard generation == run, state == .sharing else { return }
            }
            // Resolving the previous handoff may have claimed this spelling.
            // Never restart the wait from the end of that work.
            guard let deadline = stream?.handoffDeadline else { return }
            handoffJob = Task { [weak self] in
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                guard let self, !Task.isCancelled, generation == run, state == .sharing,
                      stream?.handoffDeadline == deadline else { return }
                handoffJob = nil
                let automatic = quietOperation?() == true && conversation?.acceptsUpdates == true
                guard let result = stream?.expire(id, allowSpeech:automatic) else { return }
                handle(result, run: run)
            }
        case .observe(let planFirst):
            guard state == .sharing, !hearing, seesScreen, let (task, count, phase) = lastTask,
                [.planning, .waiting, .guiding].contains(phase), let scene = latestFrame
            else { return }
            localObservation?(task, count, phase, scene, planFirst)
        case .delegation(let id):
            if !hearing, seesScreen, let (task, count, phase) = lastTask, let scene = latestFrame {
                localObservation?(task, count, phase, scene, needsPlanning)
            }
            sendProgress(Self.delegationProgress(lastProgress,receipt:lastReceipt), delegation:id)
        }
        onChange?()
    }

    nonisolated static func delegationProgress(_ latest:String, receipt:String) -> String {
        if latest.isEmpty && receipt.isEmpty { return "尚无执行回执。" }
        if latest.isEmpty || latest == receipt { return receipt }
        if receipt.isEmpty { return latest }
        // Keep a later pause, withdrawal or failure ahead of the older fact.
        return String((latest + " · 最近记录 " + receipt).prefix(150))
    }

    private func sendProgress(_ fact: String, delegation: String? = nil) {
        guard operating, !fact.isEmpty else { return }
        if routeWait != nil {
            if delegation == nil { pendingProgress = fact }
            return
        }
        guard state == .sharing, let peer else {
            if restoring != nil && delegation == nil { lastProgress = fact }
            return
        }
        if delegation == nil && fact == lastProgress { return }
        let body: [String: Any] = [
            "type": "session.thinking.append", "delegation_id": delegation as Any? ?? NSNull(),
            "content": String(fact.prefix(150)),
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return }
        let message = (try? omni?.update(progress: fact)) ?? String(decoding: data, as: UTF8.self)
        if delegation == nil { lastProgress = fact }
        let previous = progressJob
        let run = generation
        progressJob = Task { [weak self] in
            await previous?.value
            guard let self, generation == run, self.peer === peer, routeWait == nil, !Task.isCancelled else { return }
            do { try await peer.write(message) } catch {
                if !Task.isCancelled { lostMedia(peer,run:run,reason:"实时通道无法同步任务进度。") }
            }
        }
    }

    public func stageVisual(_ opening: VisualOpening, for question: DuplexConversation.ScreenQuestion) {
        guard operating, linkedTasks, state == .sharing, hearing, watching,
              screenQuestion != nil, localReview == nil, acceptsQuickTool?() == true,
              stream?.claimVisual(opening, for: question, turn: speechTurn, conversation: &conversation) == true
        else { return }
        handoffJob?.cancel()
        handoffJob = nil
        needsPlanning = false
        admittedOpening = opening
        draft = opening.words
        delegated = opening.words
        feedback.resolve()
        caption = ""
        localEffect?(.reconsider(opening.words))
        clearVisualDraft()
        onChange?()
    }

    public func publish(_ entry: ConversationHistory.Entry, selecting:Bool? = nil) {
        // A pending executor can finish while the media channel reconnects.
        // Keep the newest receipt for this generation even without a peer.
        guard operating, state == .sharing || (state == .connecting && channel != nil), linkedTasks else { return }
        let updated = entry.liveTask
        if lastTask?.0 != updated?.0 || lastTask?.1 != updated?.1 || lastTask?.2 != updated?.2 {
            stream?.cancelObservation()
        }
        // Finalization retires the old worker. A still-open microphone
        // source must be rebound to the completed receipt even at the same step.
        let advanced = lastTask?.0 != updated?.0 || lastTask?.1 != updated?.1 ||
            (updated?.2 == .finished && lastTask?.2 != .finished)
        let answeredOpening = hearing && state == .sharing && entry.answeredOpening &&
            lastTask?.0 == updated?.0 && lastTask?.2.active == true
        lastTask = updated
        selectionOwner = (selecting ?? entry.selectingTarget) ? updated?.0 : nil
        syncSpeechContext(answeredOpening:answeredOpening)
        if advanced { publishOpenSpeech() }
        lastReceipt = entry.progressSummary
        sendProgress(lastReceipt)
    }
    package func detachParkedTask(_ id:UUID) {
        guard operating, linkedTasks, lastTask?.0 == id, lastTask?.2 == .paused else { return }
        // Keep the old receipts for an explicit return. Do not close an
        // utterance that may already belong to the next instruction.
        lastTask = nil
        selectionOwner = nil
        stream?.cancelObservation()
        syncSpeechContext()
        lastReceipt = "上个任务已暂存，当前没有执行中的任务。已发出的操作不重放。"
        sendProgress(lastReceipt)
    }

    package var pendingSpeechReview: Bool { localReview != nil || awaitingDecision }
    @discardableResult public func retireIdleTurn(for task:UUID? = nil) -> Bool {
        guard operating, state == .sharing, linkedTasks, !hearing, !pendingSpeechReview,
              lastTask?.2.active == false, task == nil || task == lastTask?.0 else { return false }
        // Keep actual task receipts and history separate from the transcript
        // currently being extended. This is not a user stop or a takeover.
        conversation?.closeTurn()
        stream?.invalidate()
        omni?.invalidate()
        feedback.resolve()
        lastTask = nil
        selectionOwner = nil
        lastInspection = nil
        lastQuick = nil
        lastLook = nil
        draft = ""
        heard = ""
        delegated = ""
        clearVisualDraft()
        return true
    }

    public func describeDevice(_ words: String) {
        guard operating, state == .sharing, linkedTasks,
            let json = try? JSONSerialization.data(withJSONObject: ["device": String(words.prefix(200))])
        else { return }
        sessionPlanner?.rememberStatus(words)
        lastReceipt = String(decoding: json, as: UTF8.self)
        sendProgress(lastReceipt)
    }

    nonisolated private static func previewForOperator(_ image:CGImage,refresh:Bool) async throws -> Data {
        try Task.checkCancellation()
        return try image.jpeg(maxSide: LiveFilm.maximumSide, quality: refresh ? 0.86 : 0.73)
    }

    /// Only the approved display is sampled. Never retry a protected target.
    /// Window transitions can invalidate a single sample without ending a call.
    private func sendOperatorImages(_ screen: Monitor, run: UUID) {
        read.frameRate = LiveFilm.peakFPS
        read.adaptiveFrameRate = true
        pictures = Task { [weak self] in
            let began = ContinuousClock.now
            var next = began
            var film = LiveFilm()
            var voiceUntil = ContinuousClock.now
            var last: LiveFilm.Reference?
            var misses = 0
            while !Task.isCancelled {
                do { try await Task.sleep(until: next, clock: .continuous) } catch { return }
                guard let self, generation == run else { return }
                let tick = ContinuousClock.now
                // This also paces early exits after a window change or
                // queue refusal. A late read never creates catch-up work.
                defer {
                    let rate = read.activeBurstRate(for: screen.id)
                    next = tick.advanced(by: film.interval(captureFPS: rate))
                }
                // Clear both the local view and the sender's prediction
                // history together. The next visible frame must stand alone.
                @MainActor func clearPicture() {
                    self.latestFrame = nil
                    self.lastVisualInput = nil
                    last = nil
                    film = LiveFilm()
                    self.sessionPlanner?.clearPrivateView()
                }
                do {
                    if SystemView.external == nil && (SystemView.foreground == nil || SystemView.dashboardIsVisible) {
                        if !waitingForWindow || watching {
                            waitingForWindow = true
                            notice = "已连接。收起声帆主窗口后继续看屏。"
                            watching = false
                            clearPicture()
                            onChange?()
                        }
                        try await Task.sleep(for: .milliseconds(180))
                        continue
                    }
                    if waitingForWindow {
                        waitingForWindow = false
                        notice = "实时通道 已连接，正在取得画面。"
                        onChange?()
                    }
                    // ScreenReader already samples focus before and after capture.
                    // Do not traverse accessibility a third time on every video tick.
                    guard VoiceInput.micStatus == .authorized else { throw SailError("麦克风权限已变更。") }
                    guard SystemView.monitors().contains(screen) else { throw SailError("所选显示器已改变。") }
                    await Task.yield()
                    try check(run)
                    let frame: Snapshot
                    do { frame = try await read.read(.image, displayID: screen.id, adaptive: true, allowDesktop: true) } catch {
                        try check(run)
                        let current = SystemView.current(desktopOn: screen.id).0
                        if current.process != SystemView.thisPID { try validateTarget(screen, sampled: current) }
                        misses += 1
                        guard misses < 15 else { throw error }
                        clearPicture()
                        watching = false
                        try await Task.sleep(for: .milliseconds(110))
                        continue
                    }
                    try check(run)
                    misses = 0
                    guard frame.monitor == screen, let image = frame.image else { throw SailError("取不到所选画面。") }
                    var preview: Data?
                    guard let peer else { throw CancellationError() }
                    var proposal = film
                    if inputLevel >= 0.055 {
                        if ContinuousClock.now >= voiceUntil { sessionPlanner?.prepareSpeechTransport() }
                        voiceUntil = .now.advanced(by:.milliseconds(320))
                    }
                    let speaking = ContinuousClock.now < voiceUntil
                    let still = !speaking && !hearing && lastTask?.2.active != true &&
                        last?.samePresentation(as: frame) == true
                    let change = still ? false : (last?.changed(in: frame) ?? true)
                    let sample = proposal.sample(at: began.duration(to: .now), change: change, demand: peer.videoDemand,
                                                 prioritizeVoice: speaking, idleUnchanged: still)
                    if sample != .wait {
                        let refresh = sample == .refresh
                        // The private history preview is independent of H.264.
                        // Work on both in parallel, then fence the pair by
                        // display, foreground window and connection identity.
                        async let thumbnail = Self.previewForOperator(image,refresh:refresh || !change)
                        #if VOX_RTC && canImport(VoxRTC)
                        let native = peer.native
                        let video:Data?
                        do {
                            video = try await native?.prepareScreen(image,refresh:refresh)
                        } catch {
                            if generation == run, !Task.isCancelled, self.peer === peer {
                                lostMedia(peer,run:run,reason:"实时画面编码中断。")
                            }
                            return
                        }
                        #endif
                        let jpeg = try await thumbnail
                        try check(run)
                        guard self.peer === peer, SystemView.monitors().contains(screen) else { throw MediaDrop.peer }
                        let (after, _) = SystemView.current(desktopOn: screen.id)
                        guard after.sameWindow(as: frame.focus) else {
                            film.discarded(at: began.duration(to: .now), congested: false)
                            continue
                        }
                        try validateTarget(screen, sampled: after)
                        do {
                            #if VOX_RTC && canImport(VoxRTC)
                            if let native, let video {
                                guard peer.native === native else { return }
                                guard try native.enqueueVideo(video) else {
                                    film.discarded(at: began.duration(to: .now), congested: true)
                                    continue
                                }
                            } else {
                                try await peer.frame(jpeg,refresh:refresh)
                            }
                            #else
                            try await peer.frame(jpeg,refresh:refresh)
                            #endif
                        } catch {
                            if !Task.isCancelled { lostMedia(peer,run:run,reason:"实时画面传输中断。") }
                            return
                        }
                        try check(run)
                        guard self.peer === peer else { return }
                        lastVisualInput = .now
                        proposal.delivered(work: tick.duration(to: .now), constrained: peer.videoLimited)
                        last = LiveFilm.Reference(frame)
                        preview = jpeg
                        if !watching {
                            watching = true
                            notice = "实时通道 正在接收所选显示器和麦克风。"
                            onChange?()
                        }
                    }
                    film = proposal
                    latestFrame = frame
                    sessionPlanner?.receivePrivateFrame(frame, preview: preview)
                } catch {
                    if generation == run, !Task.isCancelled { end((error as? SailError)?.message ?? "实时通道画面中断。",failed:true) }
                    return
                }
            }
        }
    }

    private func forward(
        _ signal: DuplexConversation.Signal, plan: Bool? = nil,
        timing: Double? = nil, queued: Double? = nil, notify: Bool = true, openingHandled: Bool = false
    ) {
        let activeOperation = lastTask.map { _,_,phase in
            phase.active && ![.paused,.approval,.guiding,.question].contains(phase)
        } == true && linkedTasks && quietOperation?() == true
        guard operating, active,
              let effect = conversation?.ingest(signal, answeringQuestion: lastTask?.2 == .question, scope:admittedScope,
                                                modelStream:stream?.usesModelStream == true,evidence:speechRequest,
                                                activeOperation:activeOperation) else { return }
        let fromHandoff = stream?.activeDecisionAt != nil
        if let plan, case .reconsider = effect { needsPlanning = plan }
        localTurn?(signal)
        if hearing != conversation?.talking { hearing = conversation?.talking ?? false }
        if heard != conversation?.heard { heard = conversation?.heard ?? "" }
        if delegated != conversation?.delegated { delegated = conversation?.delegated ?? "" }
        if draft != conversation?.instruction { draft = conversation?.instruction ?? "" }
        switch effect {
        case .reconsider, .ignored, .hold, .pause:
            feedback.resolve()
            // Task feedback must come from the navigator rather than a spoken
            // promise while its intent is still being checked.
            if linkedTasks {
                caption = ""
            }
        default: break
        }
        if effect == .stop, case .heard(_,let words,_) = signal, linkedTasks, let localTaskStop,
           ConversationCue.stopsTask(words) || ConversationCue.stopsTask(conversation?.heard ?? "") {
            localTaskStop()
        } else if case .reconsider = effect, openingHandled {
            // focusSearch already started this exact opening. Record its
            // spelling above without sending it to the task router again.
        } else if case .reconsider(let words,let correcting) = effect,
                  let speechRequest, speechRequest.amendment, speechRequest.explicitContinuation {
            localEffect?(.amend(words,correcting:correcting))
        } else if effect != .none { localEffect?(effect) }
        if case .reconsider = effect, let timing, (0...300_000).contains(timing) {
            let info: (revision: Int, transcript: Bool, scores: VoiceLog.Scores?)?
            switch signal {
            case .admitted(_,let revision,_,let transcript,_,_): info = (revision, transcript, stream?.scores)
            case .quick(let ticket): info = (ticket.judgedRevision ?? 1, true, nil)
            default: info = nil
            }
            if let info {
                localDecision?(.init(milliseconds:Int(timing.rounded()), viaTranscript:info.transcript && !fromHandoff,
                    revision:info.revision, planning:plan == true,
                    queueMilliseconds:queued.map { Int($0.rounded()) }, scores:info.scores))
            }
        }
        if notify { onChange?() }
    }

    private func cancelReview() {
        reviewDelay?.cancel()
        reviewDelay = nil
        localReview = nil
    }

    private func handBack(stopping: Bool) {
        sessionPlanner?.invalidatePreparation()
        openTaskInput?(nil)
        handoffJob?.cancel()
        handoffJob = nil
        meanwhileJob?.cancel()
        meanwhileJob = nil
        quietJob?.cancel()
        quietJob = nil
        cancelReview()
        clearVisualDraft()
        let now = ProcessInfo.processInfo.systemUptime
        conversation?.handBack(now: now, stopping: stopping)
        stream?.handBack(stopping: stopping, uptime: now)
        omni?.invalidate()
        speechOnset = nil
        captionBoundary = nil
        lastCaptionUptime = nil
        hearing = false
    }

    public func haltTask() {
        guard operating, active, linkedTasks else { return }
        handBack(stopping: true)
        caption = ""
        feedback.resolve()
        lastTask = nil
        lastReceipt = "用户已停止任务，在新的指令到达前不要发起操作。"
        settle(.withdrawn)
        sendProgress(lastReceipt)
    }

    public func returnControl() {
        guard operating, active, linkedTasks else { return }
        handBack(stopping: false)
        settle(.paused)
    }

    public func appliedMark(_ words: String) {
        guard operating, active, linkedTasks else { return }
        conversation?.appliedMark(words)
    }

    public func report(_ status: DuplexStatus) {
        guard operating, active else { return }
        sendProgress("当前任务状态 " + String(describing: status))
    }

    public func settle(_ status: DuplexStatus, for turn: Int? = nil) {
        guard operating, active else { return }
        // An older routing result still belongs in the executor history.
        // It cannot seal the next utterance or erase its transcript.
        if let turn, turn != speechTurn {
            report(status)
            return
        }
        if status == .accepted, conversation?.hasAdmission == true {
            // Keep the revision stream open for corrections and continuations.
            report(status)
            return
        }
        stream?.invalidate()
        openTaskInput?(nil)
        conversation?.closeTurn()
        draft = ""
        heard = ""
        delegated = ""
        report(status)
        onChange?()
    }

    public func stop() { if active { end(operating ? "实时对话已结束。" : "共享已停止。") } }
    public func stopIfProtected(_ bundle: String) {
        if active && Boundary.restricted(bundle) { end("检测到受保护应用，已停止共享。", failed: true) }
    }
    public func clearNotice() {
        notice = ""
        error = false
    }
    private func validateTarget(_ screen: Monitor?, sampled: Focus? = nil) throws {
        guard let screen else {
            guard VoiceInput.micStatus == .authorized else { throw SailError("麦克风权限已变更。") }
            return
        }
        guard SystemView.monitors().contains(screen) else { throw SailError("显示器已断开或布局发生变化，已结束共享。") }
        let focus = sampled ?? SystemView.current().0
        guard focus.process != SystemView.thisPID || (operating && focus.isDesktop), focus.process > 0, !focus.secure, !Boundary.restricted(focus.bundle),
            SystemView.canReadScreen(), VoiceInput.micStatus == .authorized
        else {
            throw SailError("前台窗口受保护，或共享权限已变更。请先选择普通应用。")
        }
    }
    private func beginClock(_ length: Int, run: UUID, meter: UsageLog) {
        let started = ContinuousClock.now
        let clock = LocalCallClock(seconds: length, local: true)
        untimed = clock.unlimited
        seconds = Task { [weak self] in
            var accounted = 0
            while !Task.isCancelled {
                guard let self, generation == run else { return }
                guard let value = clock.display(elapsed: started.duration(to: .now)) else {
                    end("已到设定时长，本次通话已结束。")
                    return
                }
                let elapsed = Int(started.duration(to: .now).components.seconds) + 1
                if elapsed > accounted {
                    meter.recordLive(seconds: elapsed - accounted)
                    accounted = elapsed
                }
                if remaining != value {
                    remaining = value
                    onChange?()
                }
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            }
        }
    }
    private func check(_ run: UUID) throws {
        try Task.checkCancellation()
        guard generation == run, active else { throw CancellationError() }
    }
    private func receive(_ packet: Data, run: UUID) {
        guard generation == run, active else { return }
        do {
            if let events = try omni?.consume(packet) {
                for event in events {
                    guard generation == run else { return }
                    switch event {
                    case .write(let update):
                        Task { [weak self] in
                            guard let self, generation == run else { return }
                            do { try await peer?.write(update) } catch {
                                if generation == run { end("无法配置 Omni 会话。", failed: true) }
                            }
                        }
                    case .ready: break
                    case .operate(let effect): handle(effect, run: run)
                    case .heard(let text):
                        if operating { heard = text } else { draft = text }
                        onChange?()
                    case .reply(let text):
                        caption = text
                        onChange?()
                    }
                }
                return
            }
            if operating {
                try receiveOperator(packet, run: run)
                return
            }
            let effect = try captions?.consume(packet)
            switch effect {
            case .ready: break
            case .updated:
                intent = captions?.intent
                draft = captions?.request ?? ""
                caption = captions?.response ?? ""
                onChange?()
            case .stop: end("本次通话已结束。")
            case .unavailable:
                caption = "画面通话只能提供指引。要代为操作，请转为指令并核对文字。"
                onChange?()
            default: break
            }
        } catch { end((error as? SailError)?.message ?? "通话事件未通过校验，已结束共享。", failed: true) }
    }
    private func prepareSpeechView(_ hint:LocalPreparationClock.Pulse? = nil) {
        guard state == .sharing, sessionReady, capture != nil, operating, watching,
              linkedTasks, stream?.canPrepareInput == true, quietOperation?() == true,
              prepareFrames, conversation?.permitsPreparation == true,
              hint == nil || prepareFromAudio
        else { return }
        if let hint {
            LatencyTrace.record(.localSpeechHint,Int(max(0,(ProcessInfo.processInfo.systemUptime-hint.start)*1000)),
                                revision:hint.revision)
        }
        sessionPlanner?.prepareSpeechView()
    }
    private func closeMicrophone() {
        sessionPlanner?.invalidatePreparation()
        nameWitness?.close()
        nameWitness = nil
        nameCheckTurn = nil
        #if VOX_RTC && canImport(VoxRTC)
        nativePump?.stop()
        nativePump = nil
        #endif
        micEpoch = UUID()
        reopening?.cancel()
        reopening = nil
        audio?.cancel()
        audio = nil
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        routeObserver = nil
        if let capture {
            capture.stop()
            capture.inputNode.removeTap(onBus:0)
        }
        capture = nil
        inputLevel = 0
        inputTiming = LiveInputTiming()
        speechOnset = nil
        captionBoundary = nil
        lastCaptionUptime = nil
    }

    private func reopenMicrophone(_ link:MediaPeer, id:String?, run:UUID, epoch:UUID) {
        guard generation == run, micEpoch == epoch, peer === link else { return }
        callTiming?.begin(.deviceRecovery)
        guard channel != nil, VoiceInput.micStatus == .authorized else {
            end("录音设备不可用，已停止共享。",failed:true); return
        }
        closeMicrophone()
        link.microphone(active:false)
        let marker = micEpoch
        microphoneHint = "正在重新连接麦克风…"
        reopening = Task { [weak self] in
            guard let self else { return }
            while let delay = recovery.deviceDelay() {
                do {
                    try await Task.sleep(for:delay)
                    try check(run)
                    guard peer === link, micEpoch == marker, capture == nil else { return }
                    try beginMicrophone(link,id:id,run:run)
                    callTiming?.complete(.deviceRecovery)
                    reopening = nil
                    microphoneHint = nil
                    microphoneCheck = DuplexInputCheck()
                    onChange?()
                    return
                } catch {
                    guard generation == run, !Task.isCancelled, peer === link, micEpoch == marker else { return }
                    if VoiceInput.micStatus != .authorized { break }
                }
            }
            if generation == run, peer === link, micEpoch == marker {
                end("未能重新连接原麦克风，请检查设备后重新开始。",failed:true)
            }
        }
        onChange?()
    }

    private func beginMicrophone(_ link: MediaPeer, id: String?, run: UUID) throws {
        let starting = ContinuousClock.now
        var outcome = LatencyOutcome.failed
        defer {
            LatencyTrace.record(.microphoneStart,LatencyTrace.ms(since:starting),outcome:outcome,request:run)
        }
        try check(run)
        guard capture == nil, peer === link, !failedPeer, link.transport.permitsCapture(session:sessionReady),
              link.captureState == .ready(run) else { throw MediaDrop.peer }
        #if VOX_RTC && canImport(VoxRTC)
        let codec = try link.native.map { _ in try SpeechOpus() }
        #endif
        let route = try MicrophoneRoute(id)
        let engine = route.engine
        let input = engine.inputNode
        let source = try VoiceSampleQueue(input:input.outputFormat(forBus:0))
        let epoch = UUID()
        if let channel, operating, linkedTasks, stream != nil, quietOperation?() == true {
            let witness = NameWitness()
            witness.start(source,policy:channel.policy, latestOnset:{ [weak self] in self?.latestOnset }) {
                [weak self,weak witness] hint in
                guard let self, self.generation == run, self.micEpoch == epoch,
                      self.nameWitness === witness, self.peer === link else { return }
                if let hint { self.prepareSpeechView(hint) }
                else { self.sessionPlanner?.invalidatePreparation() }
            }
            nameWitness = witness
        }
        defer { if outcome != .ok { nameWitness?.close(); nameWitness = nil } }
        let (pulses,wake) = AsyncStream<Void>.makeStream(bufferingPolicy:.bufferingNewest(1))
        inputTiming = LiveInputTiming()
        input.installTap(onBus:0,bufferSize:1024,format:nil) { buffer,stamp in
            source.push(buffer,at:stamp)
            wake.yield(())
        }
        #if VOX_RTC && canImport(VoxRTC)
        let lease: UInt64?
        do { lease = try link.native?.beginAudio() } catch {
            input.removeTap(onBus:0)
            throw error
        }
        #endif
        do { try route.start() } catch {
            #if VOX_RTC && canImport(VoxRTC)
            if let lease { link.native?.mute(lease) }
            #endif
            engine.stop()
            input.removeTap(onBus:0)
            throw error
        }
        capture = engine
        outcome = .ok
        link.microphone(active:true)
        micEpoch = epoch
        routeObserver = NotificationCenter.default.addObserver(
            forName:.AVAudioEngineConfigurationChange,object:engine,queue:.main
        ) { [weak self,weak link] _ in
            Task { @MainActor in
                guard let self, let link else { return }
                self.reopenMicrophone(link,id:id,run:run,epoch:epoch)
            }
        }
        #if VOX_RTC && canImport(VoxRTC)
        if let channel = link.native, let lease, let codec {
            let pump = NativeVoicePump(source:source, pulses:pulses, wake:wake, link:channel,
                                       epoch:lease, codec:codec)
            nativePump = pump
            // The audio queue does not wait on view rendering, OCR, model
            // callbacks or AppKit. Only small, coalesced level reports do.
            audio = Task { [weak self, updates=pump.updates] in
                for await status in updates {
                    guard let self, !Task.isCancelled, generation == run,
                          micEpoch == epoch, peer === link else { return }
                    switch status {
                    case .level(let peak, let frames, let stable):
                        guard sessionReady, state == .sharing, link.captureState == .recording(run) else {
                            closeMicrophone()
                            return
                        }
                        if stable { recovery.deviceStable() }
                        microphoneCheck.record(peak:peak,frames:frames)
                        let hint = microphoneCheck.hint?.rawValue
                        if microphoneHint != hint { microphoneHint = hint }
                        let level = min(1,Double(peak)/10000)
                        if level != inputLevel { inputLevel = level }
                    case .failure(let error):
                        switch error {
                        case .noSamples: reopenMicrophone(link,id:id,run:run,epoch:epoch)
                        case .permission: end("麦克风权限已变更，已停止共享。",failed:true)
                        case .interrupted: lostMedia(link,run:run,reason:"麦克风通道已断开。")
                        case .invalid, .backlog:
                            lostMedia(link,run:run,reason:"麦克风音频不完整，已停止共享。",interruptedAudio:true)
                        }
                        return
                    }
                }
            }
            return
        }
        #endif
        audio = Task(priority:.userInitiated) { [weak self] in
            // The tap wakes the sender immediately. The watchdog covers
            // devices that stop delivering callbacks without a route change.
            let watchdog = Task {
                while !Task.isCancelled {
                    do { try await Task.sleep(for:.milliseconds(250)) } catch { return }
                    wake.yield(())
                }
            }
            defer { watchdog.cancel(); wake.finish() }
            let began = ContinuousClock.now
            var last = began
            var queue = LivePCMQueue()
            var pace = LiveMediaPace()
            var nextMeter = 0.0
            for await _ in pulses {
                guard let self, !Task.isCancelled, generation == run, micEpoch == epoch, peer === link,
                      state == .sharing, sessionReady, link.captureState == .recording(run) else { return }
                do {
                    try check(run)
                    guard VoiceInput.micStatus == .authorized else {
                        end("麦克风权限已变更，已停止共享。",failed:true); return
                    }
                    let blocks = try source.take()
                    if !blocks.isEmpty {
                        last = .now
                        if began.duration(to:last) > .seconds(5) { recovery.deviceStable() }
                        if operating {
                            inputTiming.captured(blocks,now:ProcessInfo.processInfo.systemUptime)
                        }
                    } else if last.duration(to:.now) > .seconds(3) {
                        reopenMicrophone(link,id:id,run:run,epoch:epoch)
                        return
                    }
                    try queue.add(blocks,connected:true)
                    if queue.dropped {
                        // Never let a fragment after an overrun become an
                        // independent command in the old decoder's context.
                        lostMedia(link,run:run,reason:"语音积压过长，已停止共享。",interruptedAudio:true)
                        return
                    }
                    while state == .sharing, sessionReady, queue.count > 0 {
                        let delay = pace.delay(at:ProcessInfo.processInfo.systemUptime)
                        if delay > .zero { try await Task.sleep(for:delay) }
                        try check(run)
                        guard state == .sharing, sessionReady, micEpoch == epoch, peer === link,
                              link.captureState == .recording(run) else { return }
                        guard VoiceInput.micStatus == .authorized else {
                            end("麦克风权限已变更，已停止共享。",failed:true); return
                        }
                        let now = ProcessInfo.processInfo.systemUptime
                        guard let packet = pace.nextPacket(from:&queue,operating:operating,at:now) else { break }
                        let oldest = queue.oldestSample(at:now) - Double(packet.count)/Double(2*VoiceWire.rate)
                        if operating {
                            let peak = DuplexInputCheck.peak(packet)
                            microphoneCheck.record(peak:peak,frames:packet.count / MemoryLayout<Int16>.size)
                            let hint = microphoneCheck.hint?.rawValue
                            if microphoneHint != hint { microphoneHint = hint }
                            if now >= nextMeter {
                                nextMeter = now + 0.06
                                let level = min(1,Double(peak)/10000)
                                if level != inputLevel { inputLevel = level }
                            }
                        }
                        do {
                            let lag = operating ? pace.recoveryAge(oldest:oldest,at:now) : 0
                            let depth = try await link.audio(packet,backlog:lag)
                            guard !Task.isCancelled, generation == run, micEpoch == epoch, peer === link else { return }
                            let finished = ProcessInfo.processInfo.systemUptime
                            pace.queued(milliseconds:depth,now:finished,
                                        liveBridgeMS:operating ? Int((finished-now)*1000) : nil, gapMS:link.lastAudioGapMS)
                            if operating {
                                inputTiming.sent(oldest:oldest,began:now,finished:finished,depth:depth)
                            }
                            // Pull new microphone callbacks between bursts. An old
                            // queue must not block freshly captured audio from
                            // entering the same bounded timeline for seconds.
                            if queue.count > 0 { wake.yield(()); break }
                        } catch {
                            guard !Task.isCancelled, micEpoch == epoch else { return }
                            lostMedia(link,run:run,reason:"麦克风通道已断开。")
                            return
                        }
                    }
                } catch {
                    guard generation == run, !Task.isCancelled, micEpoch == epoch else { return }
                    // A tap overflow or malformed block means there is a
                    // hole in the PCM. A device retry alone would splice
                    // the next words onto an incomplete previous command.
                    lostMedia(link,run:run,reason:"麦克风音频不完整，已停止共享。",interruptedAudio:true)
                    return
                }
            }
        }
    }
    private func sendImages(_ link: MediaPeer, screen: Monitor, run: UUID) {
        pictures = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, generation == run else { return }
                do {
                    try validateTarget(screen)
                    let snapshot = try await read.read(.image, displayID: screen.id)
                    try check(run)
                    guard snapshot.monitor == screen, let image = snapshot.image else { throw SailError("无法取得所选画面。") }
                    let jpeg = try await Task.detached(priority: .userInitiated) {
                        try image.jpeg(maxSide: LiveFilm.maximumSide, quality: 0.79)
                    }.value
                    try check(run)
                    try validateTarget(screen)
                    try await link.frame(jpeg)
                    try await Task.sleep(for: .milliseconds(860))
                } catch {
                    if generation == run { end((error as? SailError)?.message ?? "画面不可用，已停止共享。", failed: true) }
                    return
                }
            }
        }
    }
    private func end(_ message: String, failed: Bool = false) {
        callTiming?.finish(failed ? .failed : .ok)
        callTiming = nil
        cancelReview()
        generation = UUID()
        restoring?.cancel()
        restoring = nil
        routeWait?.cancel()
        routeWait = nil
        pendingProgress = nil
        channel = nil
        let wasOperating = operating
        sessionPlanner?.disconnect()
        sessionPlanner = nil
        meanwhileJob?.cancel()
        meanwhileJob = nil
        quietJob?.cancel()
        progressJob?.cancel()
        progressJob = nil
        lastProgress = ""
        lastReceipt = ""
        handoffJob?.cancel()
        handoffJob = nil
        lastTask = nil
        clearVisualDraft()
        lastPreview = nil
        omni = nil
        stream = nil
        needsPlanning = false
        conversation = nil
        prepareFromAudio = false
        prepareFrames = false
        operating = false
        hearing = false
        separateAudio = false
        inputLevel = 0
        longAnswer = false
        linkedTasks = false
        feedback = DuplexFeedback()
        captionsOnly = false
        microphoneCheck = DuplexInputCheck()
        microphoneHint = nil
        serviceHint = nil
        waitingForWindow = false
        watching = false
        latestFrame = nil
        processingMilliseconds = nil
        lastVisualInput = nil
        queueDepth = 0
        processedViews = 0
        routeName = ""
        read.frameRate = 0
        read.adaptiveFrameRate = false
        heard = ""
        delegated = ""
        intent = nil
        for work in [connecting, deadline, seconds, audio, pictures] { work?.cancel() }
        connecting = nil
        deadline = nil
        seconds = nil
        audio = nil
        pictures = nil
        closeMicrophone()
        peer?.close()
        peer = nil
        captions = nil
        read.clear()
        monitor = nil
        remaining = 0
        untimed = false
        draft = ""
        caption = ""
        error = failed
        notice = message
        state = .idle
        if wasOperating { localEnded?() }
        onChange?()
    }
}
