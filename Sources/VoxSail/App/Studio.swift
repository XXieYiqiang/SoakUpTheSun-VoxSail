import AVFoundation
import AppKit
import MacBridge
import SailCore

@MainActor final class Studio: ObservableObject {
    let preview: Bool
    let desk: MacSurface?
    let nav: Navigator
    let notebook: PracticeSurface
    let training: Navigator
    let relay = RelayPractice()
    @Published private(set) var relayVisible = false
    private var practiceTasks: TaskChoices?
    @Published var checksShortRanges = false {
        didSet { desk?.checksShortRanges = checksShortRanges }
    }
    @Published var returnPhrase = "" {
        didSet {
            if returnPhrase.trimmed.isEmpty { practiceTasks = nil }
            else if oldValue.trimmed.isEmpty || practiceTasks == nil { practiceTasks = relay.nav.taskChoices }
        }
    }
    let access: PermissionBook
    let hub: Connections
    let reports: ReportArchive
    let diagnostics: LatencyArchive
    let voice = VoiceInput()
    let micCheck = MicrophoneCheck()
    let lab: DeviceLab
    let call = ScreenCall()
    @Published private(set) var interpretation: SpokenOffer?
    @Published private(set) var understanding = false
    @Published private(set) var assistsLocally = false
    @Published private(set) var voiceHint = ""
    @Published private(set) var voiceLog = VoiceLog() {
        didSet { voiceLog.recordChanges(from: oldValue) }
    }
    private let handoffs = VoiceHandoffs()
    private var continuation = SpokenContinuation()
    private var deviceTopic = DeviceDialogue()
    @Published private(set) var showVoiceResult = false
    @Published private(set) var requestedRight: LocalPermission?
    private var reportedSteps = -1
    private var lastPhase: TravelPhase?
    private var relating: Task<Void, Never>?
    private var linkedTask: UUID? {
        didSet {
            if linkedTask != oldValue { linkedSpeech = nil }
            if linkedTask != nil { handoffs.forgetClosed(keepingSpeech:true) }
        }
    }
    private var linkedSpeech: (turn:Int, words:String)?
    private var voiceContext: SpokenContext?
    private var voiceMarks: VoiceMarks?
    private var liveRevision: LiveRevision?
    private var possibleReminder: (run:UUID, task:UUID, turn:Int, words:String)?
    private var admittedWords = ""
    let hotkeys = ShortcutManager()
    let human = HumanInput()
    private var reader: AVSpeechSynthesizer?
    private var lastRead: UUID?
    @Published var preferences: Preferences {
        didSet {
            guard !preview else { return }
            if oldValue.microphoneID != preferences.microphoneID {
                micCheck.cancel()
                if voice.live { voice.cancel() }
                if call.active { call.stop() }
            }
            preferences.save()
            if oldValue.reporting != preferences.reporting { reports.apply(preferences.reporting) }
            if oldValue.diagnosticRetention != preferences.diagnosticRetention {
                diagnostics.apply(preferences.diagnosticRetention)
            }
            if oldValue.enabledKeys != preferences.enabledKeys || oldValue.shortcuts != preferences.shortcuts {
                registerKeys()
            }
            if oldValue.keepPictures != preferences.keepPictures { nav.retainPictures(preferences.keepPictures) }
            if oldValue.followMarks && !preferences.followMarks { nav.stopFollowing() }
            if oldValue.model != preferences.model {
                if call.operating { call.stop() }
                invalidateLaunch()
                if nav.phase.active { nav.stop() }
                nav.forgetSession()
                hub.clear()
            }
            if oldValue.selectedDisplay != preferences.selectedDisplay || !preferences.previewWords {
                nav.clearSpeechTarget()
            }
            desk?.speed = preferences.pace
            if oldValue.flow != preferences.flow { desk?.cadence = preferences.flow }
            if oldValue.showIndicators != preferences.showIndicators ||
               oldValue.flow.pointerDiameter != preferences.flow.pointerDiameter {
                uiRefresh?()
            }
        }
    }
    @Published var destination: Destination = .live {
        didSet {
            guard !preview, destination != oldValue else { return }
            destination.remember()
        }
    }
    private var hideWhenPrivateCallStarts = false
    private var typingTasks: TaskChoices?
    @Published var draft = "" {
        didSet {
            if draft.trimmed.isEmpty {
                typingTasks = nil
            } else if oldValue.trimmed.isEmpty || typingTasks == nil {
                typingTasks = nav.taskChoices
            }
        }
    }
    var typedReturn: ParkedTask? {
        guard !draft.isEmpty else { return nil }
        return nav.previewReturn(draft, since: typingTasks)
    }
    var outdatedDraft: Bool {
        guard let typingTasks else { return false }
        return nav.taskChoices.changed(draft, since: typingTasks)
    }
    func chooseTask(_ entry: ParkedTask) {
        guard !preparing, !voice.live, !call.active, lab.running == nil else { return }
        guard nav.previewReturn(entry.command) == entry else {
            notice = Self.changedTask
            refresh()
            return
        }
        submit(entry.command)
    }
    @Published var lesson = 1
    @Published var exerciseText = PracticeLesson.all[0].instruction
    @Published var exerciseMode = PracticeLesson.all[0].mode
    @Published var notice = ""
    @Published var composer = false
    @Published private(set) var voiceReview: SpeechReview?
    @Published var hiddenFeedback = false
    @Published var editingMarks = false
    @Published var preparing = false
    @Published var dashboardVisible = false
    @Published var conflicts = [ShortcutPurpose]()
    @Published var monitors = [Monitor]()
    @Published var selectedTrip: UUID?
    @Published var focusTicket = 0
    private var idleWatch: Task<Void, Never>?
    private var activity = ActivityFence()
    private var sending: Task<Void, Never>?
    private var launch = UUID()
    private var voiceTraining = false
    private var listeningTasks: TaskChoices?
    static let changedTask = "暂存任务已变，未切换窗口。请重新选择要找回的任务。"

    var suggestedReturn: ParkedTask? {
        guard preferences.previewWords, voice.live, voice.style != .dictation,
            isPractice == voiceTraining, let listeningTasks
        else { return nil }
        return activeNav.previewReturn(voice.draft, since: listeningTasks, partial: true)
    }

    private func allowReturn(_ words: Utterance, style: ListenStyle) -> Bool {
        guard style != .dictation, let listeningTasks, voiceTraining == isPractice,
            activeNav.taskChoices.changed(words.words, since: listeningTasks)
        else { return true }
        notice = Self.changedTask
        refresh()
        return false
    }
    var uiRefresh: (() -> Void)?
    var bringWindow: (() -> Void)?
    var dismissWindow: (() -> Void)?
    var endEditing: (() -> Void)?
    var isPractice: Bool { dashboardVisible && destination == .practice }
    var activeNav: Navigator { isPractice ? (relayVisible ? relay.nav : training) : nav }
    var working: Bool {
        preparing || nav.phase.active || training.phase.active || relay.nav.phase.active || call.active
            || lab.running != nil
    }
    var trips: [Trip] { (nav.history + training.history).sorted { $0.started > $1.started } }
    var lessonInfo: PracticeLesson { PracticeLesson.all.first(where: { $0.id == lesson }) ?? PracticeLesson.all[0] }

    init(preview: Bool = false, previewSurface:(any WorkSurface)? = nil) {
        self.preview = preview
        self.lab = DeviceLab(preview: preview)
        let desk = preview ? nil : MacSurface()
        self.desk = desk
        if let desk { self.nav = Navigator(surface: desk) } else { self.nav = Navigator(surface: previewSurface ?? PracticeSurface()) }
        let note = PracticeSurface()
        self.notebook = note
        self.training = Navigator(surface: note)
        self.access = PermissionBook(preview: preview)
        self.hub = Connections(preview: preview)
        let initial = preview ? Preferences() : Preferences.load()
        self.preferences = initial
        if !preview { self.destination = Destination.restored() }
        self.reports = ReportArchive(
            directory: preview
                ? nil
                : URL.applicationSupportDirectory.appending(path: "VoxSail/Statistics", directoryHint: .isDirectory),
            settings: initial.reporting)
        self.diagnostics = LatencyArchive(
            directory: preview ? nil : URL.applicationSupportDirectory
                .appending(path: "VoxSail/Diagnostics", directoryHint: .isDirectory),
            retention: preview ? .session : initial.diagnosticRetention)
        if !preview { LatencyTrace.connect(diagnostics) }
        nav.onReceipt = { [weak self] task, turn, time, effect in
            self?.voiceLog.receipt(task:task, turn:turn, at:time, effect:effect)
        }
        nav.onCompletion = { [weak self] trip in self?.reports.append(trip) }
        training.onCompletion = { [weak self] trip in self?.reports.append(trip) }
        nav.onReviewRequest = { [weak self] id, ended, count in
            self?.reports.updateRequests(for:id, ended:ended, count:count)
        }
        lab.onState = { [weak self] in
            self?.access.refresh()
            self?.refresh()
        }
        desk?.speed = preferences.pace
        desk?.cadence = preferences.flow
        hub.accounts.onChange = { [weak self] in
            guard let self else { return }
            self.invalidateLaunch()
            self.hub.clear()
            if self.nav.phase.active { self.nav.stop() }
            self.nav.forgetSession()
            if let id = self.preferences.model.account,
                !self.hub.accounts.rows.contains(where: { $0.id == id && $0.entitled })
            {
                self.preferences.model.enabled = false
            }
        }
        nav.speakingForTask = { [weak self] id in
            guard let self, assistsLocally, call.operating, call.state == .sharing, call.hearing,
                  linkedTask == id, liveRevision?.trip == id, linkedSpeech?.turn == call.speechTurn else { return false }
            return nav.ownsSpeakingTurn(call.speechTurn,task:id)
        }
        nav.checksOverlay = true
        nav.onChange = { [weak self] in
            self?.feedbackForConversation()
            self?.refresh()
        }
        call.localEffect = { [weak self] event in self?.localEvent(event) }
        call.focusSearch = { [weak self] words in
            guard let self, assistsLocally else { return false }
            return startSearchField(words)
        }
        call.hasQuickMarks = { [weak self] in
            guard let self else { return false }
            return voiceMarks != nil && (!nav.ink.visible.isEmpty || !nav.ink.archived.isEmpty)
        }
        call.acceptsQuickTool = { [weak self] in
            guard let self, assistsLocally, call.hearing, call.state == .sharing,
                  !understanding, interpretation == nil, relating == nil, !nav.running,
                  !nav.awaitingSpeechRevision, nav.checkpoint == nil, !nav.spokenContext.hasTargets,
                  voiceContext?.sameTasks(as:nav.spokenContext) == true else { return false }
            let policy = privatePolicy
            return policy.runsDirectly && policy.localIntents && !policy.preferPlanner && policy.cadence.pipeline
        }
        call.markHint = { [weak self] words in
            guard let self, let planner = call.sessionPlanner, let monitor = call.monitor else { return nil }
            return nav.voiceMarkHint(words,matching:voiceMarks,on:monitor,planner:planner)
        }
        call.reviewPrompt = { [weak self] in
            guard let self, assistsLocally, preferences.privateOptions?.allowSpokenReview == true,
                  preferences.privateOptions?.spell == true, preferences.mode == .review,
                  nav.trip?.mode == .review, linkedTask != nil, linkedTask == nav.trip?.id,
                  nav.phase == .approval, !understanding, interpretation == nil else { return nil }
            return nav.checkpoint
        }
        call.reviewAnswer = { [weak self] step, choice in
            guard let self, call.reviewPrompt?()?.id == step, !call.hearing else { return }
            if choice == .confirm { acceptLocalStep(step) }
            else { nav.stop(clearMarks:false); refresh() }
        }
        call.localTaskStop = { [weak self] in self?.stopLiveTask(clearMarks:false) }
        call.localEnded = { [weak self] in self?.endLocalSession() }
        call.localObservation = { [weak self] id, steps, phase, frame, planFirst in
            guard let self, self.linkedTask == id, !self.understanding, self.interpretation == nil else { return }
            self.nav.receivedObservation(task:id,count:steps,phase:phase,scene:frame,planFirst:planFirst)
        }
        call.localInsight = { [weak self] id, steps, phase, note in
            guard let self, linkedTask == id, nav.trip?.id == id, nav.trip?.steps.count == steps,
                  nav.phase == phase, interpretation == nil else { return }
            call.sessionPlanner?.rememberObservation(note,for:id)
        }
        call.speechTraceID = { [weak self] in self?.voiceLog.traceID(for:$0) }
        call.localInputTiming = { [weak self] timing in self?.voiceLog.input(timing) }
        call.localInputStatus = { [weak self] status, turn in self?.voiceLog.heard(status,turn:turn) }
        call.localDecision = { [weak self] timing in self?.voiceLog.note(timing) }
        call.localScores = { [weak self] scores in self?.voiceLog.observe(scores) }
        call.quietOperation = { [weak self] in self?.preferences.mode == .automatic }
        call.localFeedback = { [weak self] answered in
            guard let self, self.assistsLocally else { return }
            self.voiceLog.feedback(answered:answered)
            if answered && !self.understanding && self.interpretation == nil { self.voiceHint = "" }
        }
        nav.requestContinuation = { [weak self] in self?.call.offerContinuation() }
        call.inputBoundaryChanged = { [weak self] task, turn in
            guard let self, assistsLocally, linkedTask == task, call.speechTurn == turn else { return }
            nav.recheckInputBoundary(for:task, turn:turn)
        }
        call.waitingForContinuation = { [weak self] task, turn in
            guard let self, linkedTask == task, assistsLocally else { return false }
            return nav.waitingForContinuation(task:task,turn:turn,preservingFirst:call.preservingFirst,
                                              next:call.pendingFirst,refresh:call.mayRefreshLocation)
        }
        call.repeatedRequest = { [weak self] task, turn in
            guard let self, self.assistsLocally, self.call.speechTurn == turn,
                  let status = self.nav.repeatStatus(for:task,turn:turn) else { return }
            self.progressHint(status)
        }
        call.localDeclined = { [weak self] in
            self?.nav.resolveSpeech()
            self?.continuation = SpokenContinuation()
            self?.call.sessionPlanner?.discardPreviews()
        }
        call.openTaskInput = { [weak self] speech in
            guard let self else { return }
            guard self.assistsLocally, self.privatePolicy.continuousLive, self.call.seesScreen,
                  let model = self.call.sessionPlanner, let speech, self.call.monitor != nil,
                  self.linkedTask == speech.task || (self.linkedTask == nil && self.nav.phase == .finished) else {
                self.nav.withdrawOpenSpeech()
                return
            }
            let session = self.call.sessionID
            self.nav.receiveOpenSpeech(speech,model:model) { [weak self] current, reading in
                guard let self, self.assistsLocally, self.privatePolicy.continuousLive,
                      self.call.seesScreen, self.call.sessionPlanner === model else { return }
                self.call.receiveOpenReading(reading,for:current,session:session)
            }
        }
        call.localSpeechReviewed = { [weak self] turn in
            guard let self, self.assistsLocally, self.call.speechTurn == turn,
                  let id = self.linkedTask, self.liveRevision?.trip == id else { return }
            if !self.nav.openTaskOwns(turn:turn) { self.nav.reviewedSpeechBoundary(for:id, turn:turn) }
        }
        call.localInspection = { [weak self] words in
            guard let self, self.assistsLocally, let prior = self.liveRevision,
                  self.linkedTask == prior.trip, !self.nav.openTaskOwns(turn:self.call.speechTurn) else { return }
            self.nav.inspectAfterCompletion(prior.goal(for:words),for:prior.trip)
        }
        call.localTurn = { [weak self] signal in
            guard let self, self.assistsLocally else { return }
            if case .heard = signal {
                self.activity.touch(at:ProcessInfo.processInfo.systemUptime)
                self.nav.deferMarkReview()
            }
            if case .heard(let turn, let words, _) = signal, turn == self.call.speechTurn, let id = self.linkedTask,
               self.call.awaitingDecision || self.liveRevision == nil {
                let revision = self.liveRevision
                let upcoming = revision?.trip == id ? revision?.goal(for:words) : words
                self.nav.heardMore(for:id, candidate:upcoming, turn:turn)
            }
            if case .admitted(let turn,let revision,let words,_,_,_) = signal {
                self.nav.claimOpenSpeech(turn:turn,revision:revision,words:words)
                if !self.call.awaitingDecision { self.nav.resolveSpeech() }
            }
            if case .quiet(let turn) = signal, !self.call.awaitingDecision, !self.nav.openTaskOwns(turn:turn) {
                // A shorter query may be deliberate. On silence route the
                // exact admitted words again, after ScreenCall updates its draft.
                if let held = self.possibleReminder, held.turn == turn {
                    Task { @MainActor [weak self] in
                        guard let self, let latest = possibleReminder, latest.run == held.run,
                              latest.turn == turn, latest.task == held.task, latest.words == held.words,
                              call.sessionID == held.run, call.speechTurn == turn, !call.hearing,
                              !call.awaitingDecision, call.draft.trimmed == held.words.trimmed,
                              linkedTask == held.task, nav.trip?.id == held.task, nav.running,
                              nav.checkpoint == nil, nav.phase != .paused else { return }
                        possibleReminder = nil
                        localEvent(.reconsider(held.words))
                        nav.finishSpeaking()
                    }
                } else { self.nav.finishSpeaking() }
            }
            if case .speech(let turn) = signal {
                self.possibleReminder = nil
                self.nav.beganSpeaking(turn:turn,onset:self.call.speechOnset)
                self.desk?.newSpeechTurn(onset:self.call.speechOnset)
                self.nav.finishSpeaking()
                self.showVoiceResult = false
                self.voiceHint = ""
            }
            self.voiceLog.hear(signal)
        }
        training.onChange = { [weak self] in self?.objectWillChange.send() }
        call.onChange = { [weak self] in
            guard let self else { return }
            self.updateIdleWatch()
            if !self.call.active {
                self.hideWhenPrivateCallStarts = false
                self.notice = self.call.error ? self.call.notice : ""
                self.hiddenFeedback = self.notice.isEmpty
                self.nav.clearSpeechTarget()
            } else if self.call.state == .sharing {
                if self.hideWhenPrivateCallStarts && self.call.operating {
                    self.hideWhenPrivateCallStarts = false
                    let leavingDashboard = self.dashboardVisible && self.destination == .live
                    if leavingDashboard { self.dismissWindow?() }
                    if let screen = self.call.monitor {
                        self.desk?.beginSharing(screen, returningFocus: leavingDashboard)
                    }
                }
                if self.call.monitor != nil && self.preferences.previewWords {
                    self.nav.previewSpeech(self.call.draft, displayID: self.call.monitor?.id)
                }
            }
            self.refresh()
        }
        voice.onChange = { [weak self] in self?.speechChanged() }
        voice.willListen = { [weak self] in
            guard let self else { return }
            listeningTasks = activeNav.taskChoices
        }
        voice.allowDelivery = { [weak self] phrase, style in
            self?.allowReturn(phrase, style: style) ?? false
        }
        voice.deliver = { [weak self] words, style in self?.said(words, style: style) }
        voice.onVoiceExit = { [weak self] command in
            guard let self, voiceTraining == isPractice else { return }
            switch command {
            case .stop: stop()
            case .finish:
                if preparing { invalidateLaunch() }
                if activeNav.phase.active { activeNav.stop(clearMarks:false) }
                refresh()
            }
        }
        voice.uncertain = { [weak self] words in
            guard let self, voiceTraining == isPractice, !words.isEmpty else { return }
            if preparing { invalidateLaunch() }
            if activeNav.running && !(relayVisible && activeNav.phase == .approval) {
                activeNav.pause("识别内容待核对，已暂停。")
            }
            guard let listeningTasks else { return }
            voiceReview = SpeechReview(words, at: listeningTasks)
            if !isPractice {
                if dashboardVisible { open(.live) } else if !composer { toggleComposer() }
            }
            notice = "请重新说一句，或选一条填入指令框，编辑后再提交。"
            refresh()
        }
        voice.interruption = { [weak self] in
            guard let self, voiceTraining == isPractice else { return }
            let target = activeNav
            if preparing { invalidateLaunch() }
            if !relayVisible { target.interruptForSpeech() }
        }
        desk?.beforePrepare = { [weak self] in
            self?.composer = false
            self?.dismissWindow?()
            self?.refresh()
        }
        hotkeys.action = { [weak self] key, down in self?.shortcut(key, down: down) }
        human.touch = { [weak self] touch in
            guard let self else { return }
            activity.touch(at: ProcessInfo.processInfo.systemUptime)
            nav.deferMarkReview()
            if lab.running == .window {
                lab.cancel("你已接手，试验窗口已关闭。")
                return
            }
            if nav.speechTarget != nil {
                nav.clearSpeechTarget()
                refresh()
            }
            if preparing {
                invalidateLaunch()
                notice = "检测到你正在操作，已取消这次连接。"
                refresh()
            }
            if call.operating && assistsLocally && nav.phase != .guiding {
                takeBackLiveControl()
            }
            nav.userInput(touch)
        }
        human.stop = { [weak self] in self?.stopLiveTask(clearMarks:true) }
        desk?.automaticOperation = { [weak self] in self?.nav.automaticOperation == true }
        desk?.readyForInput = { [weak self] in self?.human.watching == true }
        desk?.mediaSource = call
        refreshMonitors()
    }
    func registerKeys() {
        guard !preview else { return }
        human.family = preferences.shortcuts
        if preferences.enabledKeys { hotkeys.install(preferences.shortcuts) } else { hotkeys.uninstall() }
        conflicts = hotkeys.conflicts
        desk?.reserved = preferences.navigation.boundary.reserved
    }
    func key(_ purpose: ShortcutPurpose) -> String {
        if !preferences.enabledKeys || conflicts.contains(purpose) { return "未启用" }
        return preferences.shortcuts.chord(purpose).display
    }
    func refreshMonitors() {
        monitors =
            preview
            ? [Monitor(id: 1, label: "内建视网膜显示器", bounds: CGRect(x: 0, y: 0, width: 1512, height: 982))]
            : SystemView.monitors()
        if let selected = call.monitor, !monitors.contains(selected) { call.stop() }
        if let id = preferences.selectedDisplay, !monitors.contains(where: { $0.id == id }) {
            if nav.running { nav.pause("目标显示器已断开。") }
            preferences.selectedDisplay = nil
            notice = "显示器已断开，已恢复跟随前台窗口。"
        }
    }
    func refresh() {
        guard !preview else { return }
        if !nav.phase.active, nav.phase == .finished, let trip = nav.trip, trip.id != lastRead {
            lastRead = trip.id
            if preferences.voiceReply && !voice.live && !call.active && !nav.status.isEmpty {
                if reader == nil { reader = AVSpeechSynthesizer() }
                let statement = AVSpeechUtterance(string: String(nav.status.prefix(680)))
                statement.voice = AVSpeechSynthesisVoice(language: preferences.language)
                reader?.speak(statement)
            }
        }
        if nav.ink.visible.isEmpty || nav.phase.active { editingMarks = false }
        let watching =
            lab.running == .window || (call.active && (!call.operating || assistsLocally)) || nav.phase.active || !nav.ink.visible.isEmpty
            || (voice.live && !voiceTraining) || composer
            || preparing
        if watching { human.start() } else { human.end() }
        objectWillChange.send()
        uiRefresh?()
    }
    private func updateIdleWatch() {
        guard voice.continuous || call.state == .sharing && call.operating else {
            idleWatch?.cancel()
            idleWatch = nil
            return
        }
        if voice.continuous && !voice.draft.isEmpty || call.hearing {
            activity.touch(at:ProcessInfo.processInfo.systemUptime)
        }
        guard idleWatch == nil else { return }
        activity.touch(at: ProcessInfo.processInfo.systemUptime)
        idleWatch = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                let live = call.state == .sharing && call.operating
                guard voice.continuous || live else { idleWatch = nil; return }
                let speaking = call.hearing || call.pendingSpeechReview || handoffs.active != nil
                let busy = (live ? (nav.running || speaking || understanding || interpretation != nil || editingMarks) : working) ||
                    composer || voice.phase == .converting || !voice.draft.isEmpty
                if live, !busy, nav.retireIdleTurn(ifReady:{ self.call.retireIdleTurn(for:self.nav.trip?.id) }) {
                    liveRevision = nil
                    handoffs.discardPreview()
                    handoffs.forgetClosed()
                }
                if activity.shouldEnd(
                    now: ProcessInfo.processInfo.systemUptime, seconds: preferences.flow.idleSeconds, taskActive: busy)
                {
                    if live { call.stop() } else { voice.cancel() }
                    notice = "长时间没有操作或新指令，已关闭连续聆听。"
                    refresh()
                    return
                }
            }
        }
    }
    private func speechChanged() {
        updateIdleWatch()
        if voice.phase == .failed { notice = voice.message }
        if !relayVisible && voice.phase == .hearing && voice.style != .dictation && preferences.previewWords
            && voiceTraining == isPractice && (isPractice || !dashboardVisible) && !composer
        {
            activeNav.previewSpeech(voice.draft, displayID: isPractice ? nil : preferences.selectedDisplay)
        } else {
            nav.clearSpeechTarget()
            training.clearSpeechTarget()
        }
        if voice.phase == .quiet || voice.phase == .failed {
            // A final disagreement arrives just after the audio session
            // goes quiet. Keep only the opaque task IDs through that callback.
            access.refresh()
        }
        refresh()
    }
    func runLab(_ kind: TrialReceipt.Kind) {
        guard !preview, destination == .access, !working, !voice.live, !micCheck.active else { return }
        access.refresh()
        if kind == .window {
            human.start()
            guard human.watching else {
                notice = "请先打开输入监控，重新启动声帆后再试。"
                return
            }
        }
        notice = ""
        if kind != .relay && kind != .split { nav.stop() }
        reader?.stopSpeaking(at: .immediate)
        lab.start(kind, microphone: preferences.microphoneID, decoder: preferences.localVoice)
    }
    func recoverVoice(_ index: Int?, from generation: UUID) {
        guard let review = voiceReview, generation == review.id else { return }
        voiceReview = nil
        notice = ""
        if let index, voiceTraining == isPractice {
            guard let value = review.text(index, from: generation, current: activeNav.taskChoices) else {
                notice = Self.changedTask
                refresh()
                return
            }
            if isPractice && relayVisible {
                returnPhrase = value
                practiceTasks = review.origin
            } else if isPractice {
                exerciseText = value
            } else {
                draft = value
                typingTasks = review.origin
            }
            focusTicket += 1
        }
        refresh()
    }

    /// A retry is a new, explicit one-shot request. Do not turn a failed
    /// local comparison into a cloud upload or restart continuous capture.
    func repeatLocally(from generation: UUID) {
        guard let review = voiceReview, review.id == generation, !voice.live,
            voiceTraining == isPractice, !call.active, lab.running == nil, !preparing else { return }
        startVoice(.sentence, checkLocally: true)
    }
    func open(_ page: Destination = .live) {
        if page != .practice && relayVisible { setRelay(false) }
        if let review = voiceReview, (page == .practice) != voiceTraining {
            recoverVoice(nil, from: review.id)
        }
        if page != .access { lab.cancel() }
        micCheck.cancel()
        let inspectingLocalCall = call.active && call.operating && (page == .live || page == .journal)
        if !inspectingLocalCall { call.stop() }
        if page == .live && voice.live { voice.cancel() }
        if page != .practice && training.running { training.pause("已离开练习，可回来继续。") }
        if voice.live && ((page == .practice) != voiceTraining) { voice.cancel() }
        nav.clearSpeechTarget()
        if preparing { invalidateLaunch() }
        if nav.running && nav.phase != .question && !(inspectingLocalCall && [.approval, .guiding].contains(nav.phase)) {
            nav.pause("打开实时对话后已暂停。回到目标应用再继续。")
        }
        composer = false
        editingMarks = false
        destination = page
        bringWindow?()
        if page == .live { focusTicket += 1 }
        access.refresh()
        hub.meter.refresh()
        refresh()
    }
    func windowClosed() {
        if relayVisible { setRelay(false) }
        lab.cancel()
        micCheck.cancel()
        dashboardVisible = false
        if training.running { training.pause("练习区已隐藏。") }
        if voiceTraining {
            voice.cancel()
            voiceTraining = false
        }
        training.clearSpeechTarget()
        refresh()
    }
    func shortcut(_ purpose: ShortcutPurpose, down: Bool) {
        if lab.running != nil && purpose != .stop { return }
        if call.active && purpose != .stop {
            if purpose == .composer && down && (!call.operating || assistsLocally) { useCallDraft() }
            if purpose == .approve && down && call.operating {
                if let offer = interpretation { confirmLocalOffer(offer.id) }
                else { acceptLocalStep(nav.checkpoint?.id) }
            }
            return
        }
        if !down {
            if purpose == .talk && voice.style == .hold && voice.live { voice.finish() }
            return
        }
        if purpose == .talk || purpose == .continuous && !voice.continuous,
            dashboardVisible, !isPractice, SystemView.external != nil
        {
            dismissWindow?()
        }
        switch purpose {
        case .talk: startVoice(.hold)
        case .continuous:
            if voice.continuous { voice.cancel() } else { startVoice(.continuous) }
        case .composer: toggleComposer()
        case .approve:
            let current = activeNav
            if current.phase == .guiding || current.phase == .approval {
                current.accept(id: current.checkpoint?.id)
            }
        case .stop: stop()
        }
    }
    func toggleComposer() {
        guard !preview, lab.running == nil else { return }
        if call.active {
            useCallDraft()
            return
        }
        if isPractice {
            focusTicket += 1
            return
        }
        if composer {
            composer = false
            refresh()
            return
        }
        if voice.live { voice.cancel() }
        if nav.running && nav.phase != .question && nav.phase != .approval && nav.phase != .guiding {
            nav.pause("输入新指令前，已暂停当前任务。")
        }
        if dashboardVisible { dismissWindow?() }
        voiceTraining = false
        notice = ""
        hiddenFeedback = false
        composer = true
        editingMarks = false
        focusTicket += 1
        refresh()
    }
    func startVoice(_ style: ListenStyle = .sentence, checkLocally: Bool = false) {
        guard !preview, !call.active, lab.running == nil else { return }
        micCheck.cancel()
        reader?.stopSpeaking(at: .immediate)
        let queued = style == .hold && voice.canPressAgain && voiceTraining == isPractice
        if voice.live && !queued { voice.cancel() }
        voiceTraining = isPractice
        if !queued { listeningTasks = nil }
        voiceReview = nil
        let target = activeNav
        if style == .hold { target.beginPress() }
        else { target.interruptForSpeech(explicit: true) }
        if preparing { invalidateLaunch() }
        hiddenFeedback = false
        notice = ""
        let online = preferences.online
        let remote =
            online.enabled && !voiceTraining && !checkLocally
            ? hub.voiceOption(service: online.service, minutes: online.minutes) : nil
        var listening = preferences.listening
        if checkLocally {
            if #available(macOS 26.0, *) { listening.decoder = .paired }
            else { listening.decoder = .system }
        }
        if voiceTraining || checkLocally { listening.appleNetwork = false }
        if remote == nil, !target.parked.isEmpty, style != .dictation, listening.decoder != .system {
            listening.addReturnPhrases()
        }
        voice.start(style, policy: listening, cloud: remote, microphoneID: preferences.microphoneID,
                    aliases: preferences.voiceAliases)
    }
    func toggleVoice() {
        if voice.live {
            if voice.continuous || voice.phase == .converting { voice.cancel() } else { voice.finish() }
        } else {
            startVoice()
        }
    }
    private func said(_ words: Utterance, style: ListenStyle) {
        guard voiceTraining == isPractice else { return }
        let current = activeNav
        if style == .dictation {
            if voiceTraining && relayVisible {
                returnPhrase = words.words
            } else if voiceTraining {
                exerciseText += words.words
            } else {
                draft += words.words
            }
            focusTicket += 1
            return
        }
        if ConversationCue.recognize(words.words) == .stop {
            stop()
            return
        }
        if voiceTraining && relayVisible {
            returnPhrase = words.words
            if !relay.nav.parked.isEmpty && TaskReference.parse(words.words) != nil {
                recallCard()
            } else {
                notice = "接力练习只用语音找回暂存的卡片，保存请点按钮。"
            }
            refresh()
            return
        }
        if style == .hold, HeldUtterances.isDone(words.words),
           ![.guiding,.approval,.question].contains(current.phase) {
            if current.phase.active { current.stop(clearMarks:false) }
            refresh()
            return
        }
        if !voiceTraining { desk?.newSpeechTurn() }
        if current.control(words) {
            refresh()
            return
        }
        if let asked = current.questionSince, words.began <= asked {
            draft = words.words
            notice = "这段话早于当前问题，已保留在输入框。请直接回答新问题。"
            refresh()
            return
        }
        if voiceTraining {
            exerciseText = words.words
            runExercise(reset: false)
        } else {
            submit(words.words, spoken: words.final)
        }
    }
    private func invalidateLaunch() {
        launch = UUID()
        sending?.cancel()
        sending = nil
        preparing = false
    }
    func startCall(mon: Monitor?, duration: Int, classify: Bool = false) {
        guard !preview, let desk, !working, !voice.live, !hub.checking, !hub.accounts.busy else { return }
        reader?.stopSpeaking(at: .immediate)
        nav.stop(clearMarks: false)
        hiddenFeedback = false
        notice = ""
        micCheck.cancel()
        let live = preferences.realtime
        call.start(
            on: mon, duration: duration, policy: preferences.listening, microphoneID: preferences.microphoneID, classify: classify, meter:hub.meter, api:live,
            credential: { [hub] in
                try await hub.loadKey(live.scope())
            },
            prepare: { [weak self] in
                if mon != nil {
                    try await desk.prepare()
                } else {
                    self?.composer = false
                    self?.dismissWindow?()
                }
            })
    }
    func useCallDraft() {
        guard call.active, !call.operating || assistsLocally else { return }
        let words = interpretation?.words ?? call.draft
        call.stop()
        if !words.isEmpty { draft = words }
        toggleComposer()
    }
    func stop() {
        lab.cancel()
        micCheck.cancel()
        invalidateLaunch()
        call.stop()
        composer = false
        editingMarks = false
        voiceReview = nil
        listeningTasks = nil
        notice = ""
        voice.cancel()
        reader?.stopSpeaking(at: .immediate)
        nav.stop()
        training.stop()
        if relayVisible { relay.stop() }
        hiddenFeedback = true
        refresh()
    }
    func clearRecords() {
        stop()
        setRelay(false)
        training.clearHistory()
        nav.clearHistory()
        notebook.reset()
        draft = ""
        selectedTrip = nil
        voiceLog = VoiceLog()
        exerciseText = lessonInfo.instruction
        hub.clear()
        refresh()
    }
    func submit(_ input: String? = nil, spoken: Bool = false) {
        activity.touch(at: ProcessInfo.processInfo.systemUptime)
        guard !preview, !call.active, lab.running == nil, !relayVisible else { return }
        micCheck.cancel()
        var request = (input ?? draft).trimmed
        guard !request.isEmpty else { return }
        if input == nil && outdatedDraft {
            notice = Self.changedTask
            draft = ""
            refresh()
            return
        }
        let voiceEntry = spoken ? SpokenForm(request) : nil
        let change =
            voiceEntry.flatMap { $0.replacement ? TaskChange.begin($0.request) : nil }
            ?? TaskChange.parse(request, spoken: spoken)
        switch change {
        case .begin(let next): request = next
        case .incomplete:
            notice = TaskChange.hint
            draft = request
            if nav.phase.active && nav.phase != .question { nav.pause() }
            refresh()
            return
        case .stop:
            stop()
            return
        case nil: break
        }
        if TaskReference.unfinishedRevision(request) {
            invalidateLaunch()
            if nav.phase.active && nav.phase != .question { nav.pause() }
            notice = TaskReference.clarification
            draft = request
            refresh()
            return
        }
        if spoken && voiceEntry == nil && SpokenForm.needsReview(request) {
            if nav.phase.active && nav.phase != .question { nav.pause() }
            notice = SpokenForm.guidance
            voiceReview = SpeechReview([request], at: listeningTasks ?? activeNav.taskChoices)
            refresh()
            return
        }
        if voice.live && !voice.continuous { voice.cancel() }
        reader?.stopSpeaking(at: .immediate)
        if input == nil { draft = "" }
        voiceReview = nil
        notice = ""
        composer = false
        hiddenFeedback = false
        endEditing?()
        if ConversationCue.recognize(request) == .stop {
            stop()
            return
        }
        if handleDevice(request, duringCall:false) {
            refresh()
            return
        }
        if nav.control(Utterance(request)) {
            refresh()
            return
        }
        let returning = TaskReference.parse(request)
        let submittedTasks = nav.taskChoices
        if nav.phase == .question, returning == nil, change == nil, !nav.beginsNewRequest(request) {
            nav.supplement(request)
            refresh()
            return
        }
        invalidateLaunch()
        if nav.phase.active {
            if returning != nil {
                nav.pause("正在切回暂存的任务。")
            } else if !nav.parkForReplacement() {
                draft = request
                notice = nav.status
                refresh()
                return
            }
        }
        if training.running { training.pause() }
        let prefs = preferences
        var plan = prefs.navigation
        if input == nil, !spoken, returning == nil, !plan.preferPlanner, plan.mode != .coach {
            plan.typedSite = WebsiteVisit(request)
        }
        let needsService: Bool
        do {
            if voiceEntry != nil || plan.typedSite != nil {
                needsService = false
            } else if let returning {
                needsService = nav.needsServiceForReturn(returning) && prefs.model.enabled
            } else {
                needsService = try prefs.model.requiresPlanner(for: request, preferPlanner: prefs.preferPlanner)
            }
        } catch {
            notice = error.localizedDescription
            draft = request
            refresh()
            return
        }
        if !needsService {
            nav.start(request, policy: plan, spoken: spoken)
            refresh()
            return
        }
        let token = launch
        preparing = true
        refresh()
        sending = Task { [weak self] in
            guard let self else { return }
            do {
                let planner = try await hub.planner(prefs.model)
                guard launch == token, preferences.model == prefs.model else { return }
                preparing = false
                if returning != nil && nav.taskChoices.changed(request, since: submittedTasks) {
                    notice = Self.changedTask
                } else {
                    nav.start(request, policy: plan, planner: planner, spoken:spoken)
                }
            } catch {
                guard launch == token else { return }
                preparing = false
                draft = request
                notice = error.localizedDescription
            }
            refresh()
        }
    }

    func setRelay(_ active: Bool) {
        guard !active || (isPractice && !preparing && !call.active && lab.running == nil) else { return }
        if active {
            if nav.running { nav.pause("进入练习，已暂停桌面指令。") }
            training.reset()
        }
        if voice.live { voice.cancel() }
        voiceTraining = active
        voiceReview = nil
        relay.reset()
        relayVisible = active
        returnPhrase = ""
        notice = ""
        refresh()
    }
    func recallCard() {
        let words = returnPhrase.trimmed
        guard !words.isEmpty, relayVisible, isPractice else { return }
        guard relay.stable, !relay.nav.parked.isEmpty else {
            notice = "请先暂存一张卡片，等当前步骤结束后再找回。"
            return
        }
        if let practiceTasks, relay.nav.taskChoices.changed(words, since: practiceTasks) {
            returnPhrase = ""
            notice = Self.changedTask
            refresh()
            return
        }
        notice = ""
        relay.resume(words)
        if TaskReference.parse(words) != nil { returnPhrase = "" }
    }

    func chooseLesson(_ info: PracticeLesson) {
        training.reset()
        notebook.reset()
        lesson = info.id
        exerciseText = info.instruction
        exerciseMode = info.mode
        notice = ""
    }
    func runExercise(reset: Bool) {
        guard !exerciseText.trimmed.isEmpty else { return }
        if reset {
            training.reset()
            notebook.reset()
        }
        if nav.phase.active { nav.stop() }
        endEditing?()
        notice = ""
        voiceReview = nil
        var policy = NavigationPolicy(mode: exerciseMode, pace: .gentle)
        policy.stepReview = .selectedMode
        training.start(exerciseText, policy: policy)
    }
    func practiceAction(_ label: String) {
        let whereAt = PracticeSurface.display.position(notebook.box(label).center)
        do {
            try notebook.activate(label)
            training.userInput(.tap(whereAt))
        } catch { notice = error.localizedDescription }
    }
    func terminate() {
        idleWatch?.cancel()
        stop()
        hub.clear()
        hub.accounts.cancel()
        hotkeys.uninstall()
        human.end()
        nav.clearHistory()
        training.clearHistory()
        if !preview {
            LatencyTrace.connect(nil)
            diagnostics.finish()
        }
    }
}

extension Studio {
    var canStartOperator: Bool {
        !preview && !preparing && !call.active && !voice.live && !hub.checking && !hub.accounts.busy
            && !relayVisible && !training.running && lab.running == nil
    }

    #if DEBUG
    func startReplay(on display:Monitor, planner:ModelPlanner) throws {
        precondition(preview && desk == nil && !call.active && !(nav.surface is MacSurface))
        assistsLocally = true
        handoffs.forgetClosed()
        nav.beginPrivateConversation()
        try call.replaySession(on:display,planner:planner,policy:preferences.listening)
    }
    #endif

    func startOperator(screen:Monitor, duration:Int) {
        guard preferences.model.enabled, preferences.model.isOperatorAPI else { open(.model); return }
        guard canStartOperator, desk != nil else { return }
        reader?.stopSpeaking(at: .immediate)
        micCheck.cancel()
        if nav.running { nav.pause("开始对话前已暂停，可以说「继续」。") }
        nav.clearSpeechTarget()
        clearOffer()
        assistsLocally = true
        voiceHint = ""
        notice = ""
        hiddenFeedback = false
        composer = false
        handoffs.forgetClosed()
        nav.beginPrivateConversation()
        continuation = SpokenContinuation()
        deviceTopic.endTopic()
        showVoiceResult = false
        requestedRight = nil
        hideWhenPrivateCallStarts = true
        access.refresh()
        let live = preferences.realtime, planner = preferences.model
        call.start(on:screen,duration:duration,policy:preferences.listening,microphoneID:preferences.microphoneID,
                   meter:hub.meter,limits:planner,api:live,transport:preferences.callTransport,
                   plannerKey:{ [hub] in try await hub.loadKey(planner.plannerScope()) },
                   credential:{ [hub] in try await hub.loadKey(live.scope()) },prepare:{})
    }

    private var privatePolicy: NavigationPolicy {
        var policy = preferences.navigation
        policy.preferPlanner = false
        policy.displayID = call.monitor?.id
        policy.speechTurn = call.speechTurn
        policy.visualIntent = call.needsPlanning
        policy.planningRoute = call.planningRoute
        policy.modelReady = call.modelReady
        policy.continuousLive = policy.runsDirectly && preferences.realtime.wire == .live
        if policy.continuousLive {
            let turn = call.speechTurn
            let session = call.sessionID
            policy.liveCommand = { [weak call] words in
                guard let call, call.sessionID == session else { return .unavailable }
                return call.commandState(for: words, turn: turn)
            }
            policy.disputesSpelling = { [weak call] evidence, words, value in
                guard let call, call.sessionID == session else { return false }
                return call.disputesSpelling(evidence,words:words,value:value)
            }
        }
        policy.canReviewMarks = { [weak self] in
            guard let self else { return false }
            return call.state == .sharing && call.operating && call.seesScreen && !call.hearing &&
                !understanding && !editingMarks && !composer && !preparing
        }
        policy.liveSeesScreen = { [weak call] in call?.seesScreen == true }
        if call.hearing || policy.continuousLive { policy.liveApplicationNames = Applications.liveNames }
        return policy
    }

    private func clearOffer() {
        handoffs.cancel()
        relating?.cancel()
        relating = nil
        understanding = false
        interpretation = nil
    }

    private func takeBackLiveControl() {
        guard call.state == .sharing, call.hearing || relating != nil || voiceContext != nil ||
              liveRevision != nil || nav.running else { return }
        handoffs.discardPreview()
        continuation = SpokenContinuation()
        call.sessionPlanner?.abandonDrafts()
        if interpretation == nil {
            if relating != nil { voiceLog.conclude(.withdrawn) }
            clearOffer()
        }
        voiceContext = nil
        voiceMarks = nil
        liveRevision = nil
        admittedWords = ""
        handoffs.forgetClosed()
        call.returnControl()
        voiceHint = "你已接手。新指令可以继续，刚才那句的尾音不会重启任务。"
    }

    func stopLiveTask(clearMarks:Bool) {
        guard call.state == .sharing, call.operating, assistsLocally else { stop(); return }
        invalidateLaunch()
        handoffs.discardPreview()
        voiceLog.conclude(.stopped)
        clearOffer()
        call.sessionPlanner?.abandonDrafts()
        continuation = SpokenContinuation()
        liveRevision = nil
        admittedWords = ""
        voiceContext = nil
        voiceMarks = nil
        linkedTask = nil
        nav.stop(clearMarks:false)
        nav.clearSpeechTarget()
        if clearMarks { nav.clearInk() }
        handoffs.forgetClosed()
        call.haltTask()
        voiceHint = "任务已停止，仍在共享。"
        refresh()
    }

    func pauseLiveTask() {
        guard call.active, call.operating, assistsLocally else { return }
        takeBackLiveControl()
        nav.endSpeechRevision("你已暂停当前任务，可以说「继续」。")
        nav.pause("你已暂停当前任务，可以说「继续」。")
        voiceHint = ""
        refresh()
    }

    private func endLocalSession() {
        desk?.endSharing()
        liveRevision = nil
        admittedWords = ""
        deviceTopic.endTopic()
        continuation = SpokenContinuation()
        showVoiceResult = false
        requestedRight = nil
        handoffs.discardPreview()
        voiceLog.close()
        clearOffer()
        voiceContext = nil
        voiceMarks = nil
        assistsLocally = false
        voiceHint = ""
        linkedTask = nil
        handoffs.forgetClosed()
        nav.finishPrivateConversation()
        nav.clearSpeechTarget()
    }

    private var continuingTask: UUID? {
        guard preferences.mode == .automatic, call.operating, assistsLocally, nav.running,
              nav.checkpoint == nil, !nav.awaitingSpeechRevision,
              linkedTask == nav.trip?.id else { return nil }
        return linkedTask
    }

    private func prepareSpeech(_ words:String, route:SpeechPreparation = .automatic) {
        guard !nav.openTaskOwns(turn:call.speechTurn), !call.collectingArgument || call.modelReady,
              !privatePolicy.continuousLive || call.allowsForecast,
              !words.isEmpty, !SpokenContinuation.preamble(words), !SpokenContinuation.scopeOnly(words),
              let planner = call.sessionPlanner, let context = voiceContext,
              context.canFinishTurn(in:nav.spokenContext, lastTrip:nav.trip?.id) else { return }
        if !privatePolicy.continuousLive, context.hasTargets, route != .screen,
           context.immediateRequest(words, continuing:continuingTask, continuous:privatePolicy.continuousLive) == nil {
            handoffs.preview.prepare(words, context:nav.spokenContext, planner:planner)
        }
        guard !nav.running, !nav.awaitingSpeechRevision, nav.checkpoint == nil,
              route == .words || !call.hearing || call.watching else { return }
        var preview = privatePolicy
        if preview.continuousLive { preview.visualIntent = call.draftNeedsPlanning }
        if nav.canSkipLivePreview(words,policy:preview,model:planner) {
            planner.discardPreviews()
            return
        }
        if preview.continuousLive, ScreenReference.needsScreen(words) {
            preview.previewPositionHint = nav.positionHint(for:planner,display:preview.displayID)
        }
        if route == .screen, let question = call.screenQuestion, !context.hasTargets,
           nav.ink.visible.isEmpty, !preview.visualIntent {
            planner.prepareDraft(words,scene:call.latestFrame,policy:preview,route:route) { [weak self] opening in
                guard let self, context == nav.spokenContext, nav.ink.visible.isEmpty,
                      context.immediateRequest(opening.words)?.intent == .begin else { return }
                call.stageVisual(opening,for:question)
            }
        } else {
            planner.prepareDraft(words,scene:call.latestFrame,policy:preview,route:route)
        }
    }

    func requestDeviceAccess(_ right: LocalPermission) {
        guard call.active, call.operating, requestedRight == right else { return }
        requestedRight = nil
        access.refresh()
        if !access.allowed.contains(right) { access.ask(right) }
    }

    private func handleDevice(_ words:String, duringCall: Bool) -> Bool {
        guard let intent = deviceTopic.interpret(words) else {
            deviceTopic.endTopic()
            return false
        }
        let rights: [LocalPermission]
        let request: Bool
        switch intent {
        case .look: return false
        case .request(let items): (rights,request) = (items,true)
        case .status(let items): (rights,request) = (items,false)
        }
        deviceTopic.remember(rights)
        access.refresh()
        var statement = DeviceDialogue.summary(for:rights,allowed:access.allowed,
                                               watching:call.seesScreen,hearing:call.state == .sharing)
        if duringCall, rights == [.capture], access.allowed.contains(.capture), !call.seesScreen {
            statement = call.watching ? "录屏权限已允许，已发送画面，实时通道已开启。" : "录屏权限已允许，正在获取所选屏幕的画面。"
        }
        if request, let missing = rights.first(where:{ !access.allowed.contains($0) }) {
            if preferences.mode == .automatic {
                access.ask(missing)
                statement = "已请求「\(missing.title)」，请在 macOS 中允许。"
            } else if duringCall {
                requestedRight = missing
            } else {
                open(.access)
            }
        }
        if duringCall {
            call.sessionPlanner?.abandonDrafts()
            call.sessionPlanner?.remember(words)
            call.describeDevice(statement)
            voiceHint = statement
            voiceLog.handoff()
            voiceLog.conclude(.done)
            call.settle(.done)
        } else {
            hiddenFeedback = false
            notice = statement
        }
        return true
    }

    private func handleVoiceMark(_ words:String) -> Bool {
        guard let request = VoiceMarkRequest(words), preferences.mode == .automatic else { return false }
        // Never send a failed overlay choice to the general input planner.
        guard !understanding, interpretation == nil, relating == nil, !nav.running,
              !nav.awaitingSpeechRevision, nav.checkpoint == nil,
              voiceContext?.sameTasks(as:nav.spokenContext) == true, call.watching,
              let monitor = call.monitor, let planner = call.sessionPlanner else {
            voiceHint = "当前标注不可用，已保留任务进度。"
            call.report(.withdrawn)
            return true
        }
        handoffs.discardPreview()
        planner.abandonDrafts()
        planner.remember(words)
        voiceLog.handoff()
        do {
            voiceHint = try nav.applyVoiceMark(request,matching:voiceMarks,on:monitor,planner:planner)
            call.appliedMark(words)
            voiceLog.conclude(.done)
            call.report(.done)
        } catch {
            voiceHint = error.localizedDescription
            voiceLog.conclude(.failed)
            call.report(.failed)
        }
        voiceMarks = nil
        call.describeDevice(voiceHint)
        return true
    }

    private func progressHint(_ text: String) {
        voiceHint = preferences.mode == .automatic ? "" : text
    }

    private func startSearchField(_ words: String) -> Bool {
        let hasWindow = call.latestFrame.map { !$0.focus.isDesktop && $0.focus.window != 0 } ?? false
        guard call.hearing, call.state == .sharing, !understanding, interpretation == nil,
              let planner = call.sessionPlanner, privatePolicy.continuousLive,
              !continuation.hasPendingScope(turn:call.speechTurn),
              voiceContext?.canFinishTurn(in:nav.spokenContext,lastTrip:nav.trip?.id) == true,
              nav.focusLiveSearch(words,policy:privatePolicy,planner:planner,continuing:liveRevision?.trip,
                                  hasWindow:hasWindow, existingBrowserOnly:call.searchFocusNeedsWindow),
              let id = nav.trip?.id else { return false }
        linkedTask = id
        linkedSpeech = (call.speechTurn, words)
        voiceLog.accepted(.begin, task:id, turn:call.speechTurn, phase:nav.phase)
        planner.remember(words,for:id,turn:call.speechTurn)
        liveRevision = LiveRevision(trip:id,spoken:words)
        voiceContext = nav.spokenContext
        admittedWords = words
        voiceHint = ""
        feedbackForConversation()
        return true
    }

    private func pendingWords(_ raw:String, commit:Bool = false, correcting:Bool = false) -> String {
        guard privatePolicy.continuousLive, preferences.mode == .automatic, nav.phase != .question,
              nav.phase != .paused, nav.checkpoint == nil, !nav.awaitingSpeechRevision,
              !continuation.hasPendingScope(turn:call.speechTurn) else { return raw }
        let owns = linkedTask == nav.trip?.id || (linkedTask == nil && nav.phase == .finished)
        if commit, owns, !correcting, let prior = call.admittedReplacementOwner,
           let revised = nav.replacementLaunch(raw,after:prior,turn:call.speechTurn,names:Applications.liveNames) {
            return revised
        }
        return handoffs.uncovered(raw,turn:call.speechTurn,onset:call.speechOnset,
                                  observed:owns ? nav.spokenClick : nil,committing:commit,correcting:correcting)
    }

    private func localEvent(_ signal: DuplexConversation.Effect) {
        guard call.operating, call.active else { return }
        if case .stop = signal { stop(); return }
        guard assistsLocally else { return }
        switch signal {
        case .finishOpening:
            nav.finishSpeaking()
        case .revisionExpired:
            let expired = nav.expireSpeechRevision(turn:call.speechTurn)
            nav.finishSpeaking()
            if expired {
                liveRevision = nil
                voiceContext = nav.spokenContext
                voiceHint = preferences.mode == .automatic ? "未收到完整的更正，已保留进度。" : "没确认完整指令，请再说一次。"
            }
        case .superseded(let heard):
            if call.usesModelStream, privatePolicy.continuousLive {
                // New words invalidate dependent output. The keyed decision
                // below updates the existing task without tearing down its run.
                nav.clearSpeechTarget()
                return
            }
            let revision = pendingWords(heard)
            // Growing speech is not a cancellation. Keep the flight and
            // its receipts until the updated goal reaches the executor.
            let prefix = liveRevision?.spoken ?? admittedWords
            if privatePolicy.continuousLive, LiveRevision.continues(revision, after:prefix) {
                nav.clearSpeechTarget()
                return
            }
            handoffs.discardPreview()
            call.sessionPlanner?.abandonDrafts()
            if relating != nil || interpretation != nil {
                voiceLog.conclude(.revised)
                clearOffer()
            }
            if let prior = liveRevision, prior.trip == nav.trip?.id, nav.running,
               prior.compare(revision) == .replaced {
                if !nav.holdForLiveChange(of: prior.trip, turn: call.speechTurn) {
                    nav.holdForRevision(of: prior.trip)
                }
                voiceContext = nav.spokenContext
            }
            nav.clearSpeechTarget()
            progressHint("听到了补充，正在更新。")
        case .invalidate:
            nav.expireSpeechRevision()
            liveRevision = nil
            admittedWords = ""
            handoffs.discardPreview()
            call.sessionPlanner?.discardPreviews()
            requestedRight = nil
            // Activity alone is not a new instruction. The accepted
            // association owns its own transcript, policy and generation.
            nav.clearSpeechTarget()
            voiceContext = nav.spokenContext
            voiceMarks = nil
            if let planner = call.sessionPlanner, let monitor = call.monitor, preferences.mode == .automatic {
                voiceMarks = nav.voiceMarks(on:monitor,planner:planner)
            }
        case .preview(let heard):
            let words = pendingWords(heard)
            // Silence and other people's speech cannot cancel a pending task.
            // This path requires the on-device wake phrase or emergency stop.
            if LiveOperator.canPreview(words) { prepareSpeech(words) }
            if preferences.previewWords {
                nav.previewSpeech(words, displayID: call.monitor?.id)
            }
        case .ignored:
            handoffs.discardPreview()
            call.sessionPlanner?.discardPreviews()
            voiceLog.ignore()
            if !understanding && !nav.running { progressHint("没有接到新的操作请求。") }
            call.settle(.withdrawn)
        case .preflight(let heard,let visual):
            guard interpretation == nil, !understanding, call.hearing,
                  visual || call.planningRoute.text || !privatePolicy.continuousLive else { return }
            let words = pendingWords(heard)
            prepareSpeech(words,route:visual ? .screen : .words)
            if !nav.running { progressHint(visual ? "正在听，同时查看画面。" : "正在听，准备下一步。") }
        case .prepare(let heard):
            let words = pendingWords(heard)
            // A text preview cannot invoke an input driver or change tasks.
            guard interpretation == nil, !understanding, LiveOperator.canPreview(words) else { return }
            prepareSpeech(words)
            if let action = try? Commands.parse(words)?.first, case .direct(let item) = action,
               case .launch(let name) = item.action {
                progressHint("正在听 · " + name)
            } else {
                progressHint("正在听，准备下一步。")
            }
        case .reconsider(let heard, let correcting), .amend(let heard,let correcting):
            possibleReminder = nil
            if let intent = call.speechRequest, privatePolicy.continuousLive,
               nav.phase != .question || nav.awaitingSpelling, nav.checkpoint == nil {
                receiveSpeech(intent,words:heard)
                return
            }
            if let speech = call.openAdmission {
                guard let model = call.sessionPlanner, privatePolicy.continuousLive,
                      voiceContext?.canFinishTurn(in:nav.spokenContext,lastTrip:nav.trip?.id) == true else {
                    call.report(.withdrawn)
                    return
                }
                if correcting, let revised = ConversationCue.revisedRequest(heard),
                   continuingTask == speech.task, nav.awaitingReplacement(turn:speech.turn) {
                    do {
                        try nav.updatePrivate(revised,for:speech.task,policy:privatePolicy,planner:model,
                                              turn:speech.turn,replacingRequest:true)
                        acceptLiveAddition(revised,model:model,revision:LiveRevision(trip:speech.task,spoken:revised))
                    } catch {
                        voiceHint = error.localizedDescription
                        call.report(.paused)
                    }
                } else if !correcting, let updated = nav.continueOpen(speech,words:heard,prior:liveRevision,
                                                                     policy:privatePolicy,planner:model) {
                    acceptLiveAddition(heard,model:model,revision:updated,turn:speech.turn)
                } else {
                    call.report(.withdrawn)
                }
                return
            }
            if !correcting, let task = linkedTask, linkedSpeech?.turn != call.speechTurn,
               !continuation.hasPendingScope(turn:call.speechTurn), !understanding, interpretation == nil {
                let turn = call.speechTurn
                switch nav.reminder(heard,task:task,turn:turn,matchesTurn:{ [weak call] in
                    call?.commandState(for:heard,turn:turn) == .ready
                }) {
                case .sameRequest:
                    nav.resolveSpeech()
                    voiceLog.repeated()
                    LatencyTrace.record(.revisionBatch,outcome:.unchanged,task:task,kind:.visual)
                    call.report(.accepted)
                    return
                case .matchingPrefix where call.hearing:
                    // Preserve the live request without permitting an old
                    // action to run while the new object is still ambiguous.
                    possibleReminder = (call.sessionID,task,call.speechTurn,heard)
                    nav.heardMore(for:task,candidate:heard,turn:call.speechTurn)
                    return
                default: break
                }
            }
            // Keep the full spelling for event correlation. Only the admitted
            // replacement, never its withdrawn prefix, becomes planner input.
            let replacement:String?
            if let scope = call.admittedScope {
                guard correcting, privatePolicy.continuousLive, let model = call.sessionPlanner,
                      let revised = nav.correctedLookup(scope,turn:call.speechTurn,model:model,display:call.monitor?.id)
                else {
                    voiceHint = "请说完整的搜索位置和搜索词。"
                    call.report(.withdrawn)
                    return
                }
                replacement = revised
            } else {
                replacement = correcting && privatePolicy.continuousLive && nav.phase != .question
                    ? ConversationCue.revisedRequest(heard) : nil
            }
            let instruction = !correcting && privatePolicy.continuousLive && nav.phase != .question
                ? call.resolvingSelection(heard) : (replacement ?? heard)
            let raw = pendingWords(instruction,commit:true,correcting:correcting)
            if privatePolicy.continuousLive, nav.phase != .question, !correcting, SpokenContinuation.preamble(raw) {
                return
            }
            let scoped = continuation.hasPendingScope(turn:call.speechTurn)
            if !scoped, linkedTask == nil, !nav.phase.active,
               handoffs.coveredByClosed(raw,task:nav.trip?.id,correcting:correcting,
                                         turn:call.speechTurn,onset:call.speechOnset) {
                voiceLog.recordOrder(.lateSpeech,for:nav.trip?.id,speech:call.speechTurn,
                                     onset:call.speechOnset,dispatched:nil)
                voiceLog.repeated()
                progressHint("这句话已随上一项处理。")
                call.report(nav.phase == .finished ? .done : .failed)
                return
            }
            if !scoped && (handleVoiceMark(raw) || (!correcting && startSearchField(raw))) { return }
            let referencingSelection = SpokenContinuation.usesSelection(raw) &&
                call.selectionBelongs(to:nav.trip?.id) && nav.trip?.selectionForSpeech == true &&
                (linkedTask == nav.trip?.id || (linkedTask == nil && nav.phase == .finished))
            guard var words = continuation.consume(raw,turn:call.speechTurn,hasSelection:referencingSelection) else {
                progressHint("在听，请接着说。")
                call.sessionPlanner?.abandonDrafts()
                call.report(.withdrawn)
                return
            }
            let running = nav.running && linkedTask == nav.trip?.id && nav.checkpoint == nil &&
                nav.phase != .question && !nav.listeningForContinuation && !nav.awaitingSpeechRevision ? nav.trip?.goal : nil
            let sameTurn = linkedSpeech?.turn == call.speechTurn
            let extended = sameTurn && (liveRevision.map { LiveRevision.continues(words,after:$0.spoken) } ?? false)
            let issued = linkedTask.flatMap { nav.privateInputBegan(for:$0,turn:linkedSpeech?.turn) }
            let arrival = handoffs.arrival(words,correcting:correcting || extended, turn:call.speechTurn,
                onset:call.speechOnset, running:running == nil ? nil : linkedSpeech?.words ?? running,
                runningTurn:linkedSpeech?.turn, issued:issued)
            if arrival != .independent {
                let associated = handoffs.active == nil ? linkedTask : nil
                voiceLog.recordOrder(arrival == .waiting ? .speechJoined : .speechRenewed,
                                     for:associated,speech:call.speechTurn,onset:call.speechOnset,
                                     dispatched:associated == nil ? nil : issued)
            }
            if arrival == .waiting {
                voiceLog.repeated()
                progressHint("这条指令还在处理，进度已保留。")
                call.report(.accepted)
                return
            }
            clearOffer()
            admittedWords = words
            if handleDevice(words, duringCall:true) { return }
            if privatePolicy.continuousLive, !scoped, let id = continuingTask,
               nav.awaitingReplacement(turn:call.speechTurn),
               (replacement != nil || ConversationCue.independentCorrection(words)),
               voiceContext?.canFinishTurn(in:nav.spokenContext, lastTrip:id) == true,
               nav.spokenContext.explicit(words) == nil, let model = call.sessionPlanner {
                do {
                    try nav.updatePrivate(words,for:id,policy:privatePolicy,planner:model,
                                          turn:call.speechTurn,replacingRequest:true)
                    acceptLiveAddition(words,model:model,revision:LiveRevision(trip:id,spoken:words))
                } catch {
                    voiceHint = error.localizedDescription
                    voiceLog.conclude(.paused)
                    call.report(.paused)
                }
                return
            }
            if !correcting, nav.phase == .finished, let id = nav.trip?.id, let model = call.sessionPlanner,
               voiceContext?.canFinishTurn(in:nav.spokenContext,lastTrip:id) == true,
               let revision = nav.continueRecent(words,for:id,revision:liveRevision,policy:privatePolicy,planner:model,turn:call.speechTurn) {
                acceptLiveAddition(words,model:model,revision:revision)
                return
            }
            if let prior = liveRevision, prior.trip == nav.trip?.id, sameTurn || nav.awaitingSpeechRevision {
                let change = prior.compare(words)
                if change == .unchanged {
                    if sameTurn, !correcting, !nav.holdingForSpeech, !nav.awaitingSpeechRevision {
                        nav.resolveSpeech()
                    }
                    if !call.hearing { nav.finishSpeaking() }
                    // Do not resume an explicit pause on a repeated syllable.
                    // A renewed admission after an ASR rollback gets a new
                    // plan, never the discarded coordinates or search term.
                    guard (nav.holdingForSpeech || (nav.phase == .paused && nav.awaitingSpeechRevision)), linkedTask == prior.trip,
                          preferences.mode == .automatic else {
                        voiceHint = ""
                        return
                    }
                    words = prior.spoken
                }
                let appending: Bool
                if case .added = change { appending = true }
                else { appending = privatePolicy.continuousLive && LiveRevision.continues(words, after:prior.spoken) }
                if !correcting, appending, let model = call.sessionPlanner,
                   nav.addPrivate(prior.goal(for:words),for:prior.trip,replacement:true,planner:model,planFirst:call.needsPlanning,turn:call.speechTurn,admission:privatePolicy) {
                    acceptLiveAddition(words,model:model,revision:prior.revised(words))
                    return
                }
                if !correcting, case .added(let tail) = change, nav.phase == .finished {
                    // A completed prefix already has a receipt. Only the
                    // unissued clause may be treated as a new request.
                    words = tail
                    voiceContext = nav.spokenContext
                } else if nav.phase.active, let model = call.sessionPlanner,
                          nav.spokenContext.explicit(words) == nil {
                    do {
                        try nav.updatePrivate(prior.goal(for:words),for:prior.trip,policy:privatePolicy,planner:model,turn:call.speechTurn)
                        linkedSpeech = (call.speechTurn, words)
                        liveRevision = prior.revised(words)
                        voiceContext = nav.spokenContext
                        model.remember(words,for:prior.trip,turn:call.speechTurn)
                        voiceLog.handoff()
                        voiceLog.routed(correcting ? .change : .extend,immediate:true)
                        voiceLog.started(nav.phase, task:prior.trip, turn:call.speechTurn)
                        voiceHint = ""
                        call.report(.accepted)
                        feedbackForConversation()
                    } catch {
                        voiceHint = error.localizedDescription
                        call.report(.paused)
                    }
                    refresh()
                    return
                } else if !nav.phase.active && nav.trip?.steps.isEmpty == false {
                    // If the receipt expired, a growing spelling cannot
                    // safely be replayed as a fresh copy of the whole task.
                    if privatePolicy.continuousLive, !correcting,
                       appending || (change == .replaced && words.hasPrefix(prior.spoken)) {
                        voiceHint = preferences.mode == .automatic ? "已保留前面的操作。" : "已保留前面的操作，请单独说要补充的内容。"
                        call.report(.withdrawn)
                        return
                    }
                    voiceContext = nav.spokenContext
                }
            }
            voiceLog.handoff()
            if privatePolicy.continuousLive, preferences.mode == .automatic, !correcting,
               linkedTask == nil, linkedSpeech?.turn != call.speechTurn, nav.trip == nil,
               nav.checkpoint == nil, nav.phase == .stopped, call.admittedOpening == nil,
               voiceContext?.admitsFreshRequest(words,afterParkingIn:nav.spokenContext) == true {
                call.sessionPlanner?.discardPreviews()
                voiceContext = nav.spokenContext
            }
            guard voiceContext?.canFinishTurn(in:nav.spokenContext, lastTrip:nav.trip?.id) == true else {
                voiceHint = Self.changedTask
                voiceLog.conclude(.changed)
                call.settle(.withdrawn)
                return
            }
            if correcting, nav.running, !privatePolicy.continuousLive {
                nav.pause("收到更正，已撤回尚未执行的步骤。")
            }
            nav.clearSpeechTarget()
            let whenHeard = voiceContext
            let context = nav.spokenContext
            voiceContext = context
            let request = handoffs.begin(turn:call.speechTurn, words:words, policy:privatePolicy,
                                        renewed:arrival == .renewed && privatePolicy.continuousLive)
            let immediate = context.routedRequest(words,continuing:continuingTask,
                                                  policy:request.policy,correcting:correcting)
            // Attach before yielding. A completed plan must not turn an
            // already admitted supplement into a standalone task.
            if correcting, request.policy.continuousLive, let extra = immediate,
               extra.intent == .extend, extra.slot == 0,
               let id = continuingTask, nav.phase != .question,
               let model = call.sessionPlanner, let base = nav.pendingGoal(for:id) {
                let revised = LiveRevision(trip:id,spoken:extra.words,extending:base)
                do {
                    try nav.updatePrivate(revised.goal(for:extra.words),for:id,policy:request.policy,planner:model,turn:request.turn)
                    acceptLiveAddition(extra.words,model:model,revision:revised)
                } catch {
                    voiceHint = error.localizedDescription
                    voiceLog.conclude(.paused)
                    clearOffer()
                    call.report(.paused)
                }
                return
            }
            if let extra = immediate, extra.intent == .extend, extra.slot == 0,
               let id = continuingTask, let base = nav.pendingGoal(for:id),
               let model = call.sessionPlanner,
               nav.addPrivate(extra.words, for:id, replacement:false, planner:model,
                              planFirst:request.policy.visualIntent,turn:request.turn,renewed:request.renewed,admission:request.policy) {
                acceptLiveAddition(extra.words, model:model, revision:LiveRevision(trip:id, spoken:extra.words, extending:base))
                return
            }
            let opening = call.admittedOpening
            understanding = immediate == nil
            voiceHint = ""
            // Publish ownership in this event. With two speech bursts
            // already in the receive buffer, scheduling the first offer as
            // a Task lets the next begin() cancel it before it ever ran.
            if let immediate {
                request.association.reset()
                deliverVoiceOffer(.success(immediate),request:request,immediate:true,
                                  correcting:correcting,whenHeard:whenHeard,opening:opening)
                return
            }
            relating = Task { [weak self] in
                guard let self else { return }
                let result: Result<SpokenOffer,Error>
                do {
                    guard let planner = call.sessionPlanner else { throw SailError("实时对话未就绪。") }
                    let offer = try await request.association.finish(words,context:context,planner:planner,correcting:correcting)
                    try Task.checkCancellation()
                    result = .success(offer)
                } catch { result = .failure(error) }
                deliverVoiceOffer(result,request:request,immediate:false,
                                  correcting:correcting,whenHeard:whenHeard,opening:opening)
            }
        case .hold:
            handoffs.discardPreview()
            call.sessionPlanner?.abandonDrafts()
            clearOffer()
            nav.clearSpeechTarget()
            if let task = continuingTask, nav.holdForLiveChange(of: task, turn: call.speechTurn, interruption:true) {
                voiceContext = nav.spokenContext
                voiceHint = ""
            } else if nav.running, linkedTask == nav.trip?.id, nav.checkpoint == nil, nav.phase != .question {
                // Never auto-resume an interrupted keystroke, drag or delivery.
                nav.pause("操作已中断，请先核对进度。")
                liveRevision = nil
                voiceContext = nav.spokenContext
                call.report(.paused)
            }
        case .pause:
            if let task = linkedTask, let trip = nav.trip, task == trip.id {
                LatencyTrace.record(.speechPause, outcome: .paused, task: task, step: trip.steps.count)
            }
            nav.endSpeechRevision("已收到暂停请求，请核对进度。")
            handoffs.discardPreview()
            continuation = SpokenContinuation()
            call.sessionPlanner?.abandonDrafts()
            voiceLog.conclude(.paused)
            clearOffer()
            if nav.running { nav.pause("已收到暂停请求，请核对进度。") }
            nav.clearSpeechTarget()
            liveRevision = nil
            voiceContext = nav.spokenContext
            voiceHint = "已暂停。"
            call.report(.paused)
        case .stop, .none: break
        }
    }

    private func deliverVoiceOffer(_ result:Result<SpokenOffer,Error>, request:VoiceHandoffs.Request,
                                   immediate:Bool, correcting:Bool, whenHeard:SpokenContext?, opening:VisualOpening?) {
        do {
            let tentative = try result.get()
            guard handoffs.active?.id == request.id, call.operating else { return }
            guard request.policy.mode == preferences.mode, request.policy.displayID == call.monitor?.id,
                  let candidate = tentative.refreshed(in:nav.spokenContext,lastTrip:nav.trip?.id) else {
                throw SailError(Self.changedTask)
            }
            understanding = false
            if (!correcting || request.policy.continuousLive), candidate.intent == .extend, candidate.slot == 0,
               let current = nav.trip, let model = call.sessionPlanner {
                let continuation = LiveRevision(trip:current.id,spoken:candidate.words,
                    extending:nav.pendingGoal(for:current.id) ?? current.goal)
                if nav.phase == .question {
                    guard let whenHeard, nav.answerPrivate(candidate,askedIn:whenHeard,planner:model,turn:request.turn) else {
                        throw SailError("刚才的问题有变化，请按当前问题补充。")
                    }
                    acceptLiveAddition(candidate.words,model:model,revision:continuation,turn:request.turn,immediate:immediate)
                    return
                }
                if nav.addPrivate(candidate.words,for:current.id,replacement:false,planner:model,planFirst:request.policy.visualIntent,turn:request.turn,renewed:request.renewed,admission:request.policy) {
                    acceptLiveAddition(candidate.words,model:model,revision:continuation,turn:request.turn,immediate:immediate)
                    return
                }
            }
            var proposal = candidate
            if nav.running && (candidate.actionable || candidate.intent == .pause) {
                nav.pause("收到新的要求，已保留原任务的进度。")
                proposal = candidate.afterPause(in:nav.spokenContext) ?? candidate
            }
            voiceLog.routed(proposal.intent, immediate: immediate)
            if proposal.intent == .pause {
                voiceLog.conclude(.paused)
                call.settle(.paused,for:request.turn)
                voiceHint = "已暂停。说「继续」后可以核对原任务。"
            } else if !proposal.actionable {
                voiceLog.conclude(tentative.invalidRoute ? .invalidRoute : .uncertain)
                call.sessionPlanner?.abandonDrafts()
                // A short partial may be classified before the object arrives.
                // Leave the turn open for a fresh decision on the longer text.
                if request.turn == call.speechTurn {
                    if tentative.invalidRoute {
                        voiceHint = "任务关联回复无效，未执行。"
                    } else {
                        progressHint(nav.parked.isEmpty ? "要操作哪一项？" : "要继续哪一件？")
                    }
                }
                call.report(.withdrawn)
            } else {
                if preferences.mode == .automatic || proposal.intent == .begin {
                    let canUseDraft = request.turn == call.speechTurn && call.hearing &&
                        !proposal.context.hasTargets && proposal.words == opening?.words
                    try beginVoiceTask(proposal, opening:canUseDraft ? opening : nil)
                } else {
                    interpretation = proposal
                    voiceLog.review()
                    call.report(.review)
                }
            }
        } catch {
            guard handoffs.active?.id == request.id, call.operating else { return }
            voiceLog.conclude(.failed)
            call.settle(.failed,for:request.turn)
            voiceHint = error.localizedDescription
        }
        if handoffs.active?.id == request.id {
            if interpretation == nil { handoffs.cancel() }
            understanding = false
            relating = nil
            refresh()
        }
    }

    private func receiveSpeech(_ intent: SpeechRequest, words: String) {
        guard call.state == .sharing, intent.turn == call.speechTurn, let model = call.sessionPlanner,
              privatePolicy.runsDirectly, call.monitor != nil else {
            voiceHint = "这句要求的通话或屏幕已变化，未发出操作。"
            call.report(.withdrawn)
            return
        }
        let limits = privatePolicy
        voiceLog.handoff()
        admittedWords = words
        clearOffer()
        switch nav.receive(intent,words:words,policy:limits,model:model) {
        case .ignored: break
        case .blocked(let reason):
            voiceHint = reason
            voiceLog.conclude(.paused)
            call.report(.paused)
        case .updated(let revision):
            acceptLiveAddition(words,model:model,revision:revision,turn:intent.turn)
        case .started(let revision):
            liveRevision = revision
            linkedTask = revision.trip
            linkedSpeech = (intent.turn,words)
            voiceContext = nav.spokenContext
            showVoiceResult = true
            reportedSteps = -1
            lastPhase = nil
            model.remember(words,for:revision.trip,turn:intent.turn)
            voiceLog.started(nav.phase,task:revision.trip,turn:intent.turn)
            voiceHint = ""
            call.settle(.accepted,for:intent.turn)
            if !call.hearing { nav.finishSpeaking() }
            feedbackForConversation()
        }
        refresh()
    }

    private func acceptLiveAddition(_ words:String, model:ModelPlanner, revision:LiveRevision, turn:Int? = nil,
                                    immediate:Bool = true) {
        let trip = revision.trip
        if turn == nil || turn == call.speechTurn { liveRevision = revision }
        voiceContext = nav.spokenContext
        model.remember(words,for:trip,turn:turn ?? call.speechTurn)
        voiceLog.accepted(.extend, task:trip, turn:turn ?? call.speechTurn, phase:nav.phase, immediate:immediate)
        clearOffer()
        linkedTask = trip
        linkedSpeech = (turn ?? call.speechTurn, words)
        call.report(.accepted)
        progressHint("已记住补充，接着当前进度做。")
        refresh()
    }

    func declineLocalOffer() {
        guard call.operating else { return }
        clearOffer()
        voiceLog.conclude(.withdrawn)
        call.settle(.withdrawn)
        voiceHint = "已撤回这句。"
    }

    func confirmLocalOffer(_ id: UUID) {
        guard call.operating, call.state == .sharing, assistsLocally, !call.hearing, !understanding,
              let choice = interpretation, choice.id == id, choice.actionable else { return }
        do { try beginVoiceTask(choice) }
        catch {
            clearOffer()
            voiceLog.conclude(.failed)
            call.settle(.failed)
            voiceHint = error.localizedDescription
        }
        refresh()
    }

    private func beginVoiceTask(_ choice: SpokenOffer, opening: VisualOpening? = nil) throws {
        guard call.operating, call.state == .sharing, assistsLocally else {
            throw SailError("实时通话已结束，这一步已取消。")
        }
        guard let model = call.sessionPlanner, call.monitor != nil else { throw SailError("实时任务会话已结束。") }
        let origin = handoffs.active?.turn ?? call.speechTurn
        var policy = privatePolicy
        if let original = handoffs.active?.policy {
            guard original.mode == policy.mode, original.displayID == policy.displayID else {
                throw SailError(Self.changedTask)
            }
            policy.visualIntent = original.visualIntent
        }
        policy.speechTurn = origin
        if origin != call.speechTurn { policy.liveCommand = nil }
        if origin != call.speechTurn || (!call.hearing && !policy.continuousLive) { policy.liveApplicationNames = [] }
        if let old = liveRevision, old.trip == nav.trip?.id,
           old.compare(admittedWords) == .replaced, nav.trip?.steps.isEmpty == false {
            policy.visualIntent = true
        }
        try nav.confirmPrivate(choice, policy:policy, planner:model, opening:opening, turn:origin)
        if !call.hearing || origin != call.speechTurn { nav.finishSpeaking() }
        if let id = nav.trip?.id, choice.intent == .begin, origin == call.speechTurn {
            let accepted = admittedWords.isEmpty ? choice.words : admittedWords
            liveRevision = LiveRevision(trip:id,spoken:nav.openingPrefix ?? accepted)
        }
        voiceContext = nav.spokenContext
        model.remember(choice.words,for:nav.trip?.id,turn:origin)
        showVoiceResult = true
        reportedSteps = -1
        lastPhase = nil
        linkedTask = nav.trip?.id
        linkedSpeech = (origin, choice.words)
        if call.awaitingDecision, origin == call.speechTurn, let id = linkedTask { nav.heardMore(for:id) }
        voiceLog.started(nav.phase, task:linkedTask, turn:origin)
        clearOffer()
        voiceHint = ""
        call.settle(nav.phase == .failed ? .failed : .accepted, for:origin)
        feedbackForConversation()
        refresh()
    }

    func acceptLocalStep(_ id: UUID?) {
        guard call.operating, call.state == .sharing, assistsLocally, !call.hearing, !understanding,
            linkedTask != nil, linkedTask == nav.trip?.id, interpretation == nil,
            let id, nav.checkpoint?.id == id, nav.phase == .approval || nav.phase == .guiding else { return }
        nav.accept(id: id)
        refresh()
    }

    private func feedbackForConversation() {
        guard call.operating, let linkedTask else { return }
        guard linkedTask == nav.trip?.id else {
            // Parking publishes a paused receipt followed by a stopped
            // navigator with no trip. Only the parked task loses ownership.
            // A real pause, a takeover, or a full shelf still has a trip.
            if nav.trip == nil, nav.phase == .stopped,
               nav.parked.contains(where:{ $0.id == linkedTask }) {
                if liveRevision?.trip == linkedTask { liveRevision = nil }
                self.linkedTask = nil
                call.detachParkedTask(linkedTask)
            }
            return
        }
        voiceLog.progress(nav.phase, revising: nav.awaitingSpeechRevision,
                          listening: nav.listeningForContinuation, task:linkedTask)
        if let trip = nav.trip, let planner = call.sessionPlanner,
           reportedSteps != trip.steps.count || lastPhase != nav.phase {
            let meaningful = reportedSteps != trip.steps.count || [.planning,.waiting,.paused,.approval,.guiding,.question,.failed,.finished,.stopped].contains(nav.phase)
            reportedSteps = trip.steps.count
            lastPhase = nav.phase
            if meaningful, let entry = planner.remember(trip, status:nav.status) {
                call.publish(entry,selecting:trip.selectionForSpeech)
            }
        }
        guard !nav.phase.active else { return }
        if let speech = linkedSpeech, nav.phase == .finished || nav.phase == .failed {
            handoffs.finish(task:linkedTask,turn:speech.turn,words:speech.words,
                            issued:nav.privateInputBegan(for:linkedTask,turn:speech.turn))
        }
        self.linkedTask = nil
        guard interpretation == nil, !understanding else { return }
        if nav.phase == .finished || nav.phase == .failed { showVoiceResult = true }
        call.report(nav.phase == .finished ? .done : .failed)
    }
}
