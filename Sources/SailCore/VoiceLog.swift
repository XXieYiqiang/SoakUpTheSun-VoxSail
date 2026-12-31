import Foundation

/// Kept only in memory. This type deliberately cannot receive arbitrary text,
/// audio, screenshots or a model payload as a log field.
public struct VoiceLog: Sendable {
    public enum InputStatus: Sendable {
        case received, collecting, assessed, declined

        fileprivate var outcome: LatencyOutcome {
            switch self {
            case .received: .noSpeechDecision
            case .collecting: .incompleteSpeech
            case .assessed: .notRouted
            case .declined: .ignored
            }
        }
    }
    public enum State: String, Sendable {
        case heard = "听到声音，未收到电脑任务", routing = "正在关联任务", ready = "已识别任务"
        case reviewing = "等你核对任务", planning = "正在规划", waiting = "等你确认动作"
        case revised = "听写变化，已撤回旧步骤", listening = "已执行第一步，正在听后半句"
        case performing = "正在执行", done = "已完成", stopped = "已停止", failed = "未完成"
        case uncertain = "需要说明目标", paused = "已暂停", interrupted = "被新话打断"
        case ignored = "未交接，听到转述、否定或附和"
        case repeated = "已关联到原指令，未重复执行"
        case handedOn = "后续语音已接手"
        case invalidRoute = "关联回复格式无效"
        case answered = "已收到对话回复"
        case missed = "本轮未收到回复"
        case changed = "任务已变更", withdrawn = "已撤回", ended = "已结束对话"
    }

    public struct InputTiming: Sendable, Equatable {
        public let onsetToText:Int?
        public let captureQueue:Int
        public let bridge:Int
        public let mediaQueue:Int
        package let hasQueueSample:Bool
        public init(onsetToText:Int?, captureQueue:Int, bridge:Int, mediaQueue:Int, hasQueueSample:Bool = true) {
            self.onsetToText = onsetToText
            self.captureQueue = captureQueue
            self.bridge = bridge
            self.mediaQueue = mediaQueue
            self.hasQueueSample = hasQueueSample
        }

        /// Only the first service fragment can establish an onset. Later
        /// queue samples still contribute peaks, never an unrelated onset.
        package static func fragment(first:Bool, onset:TimeInterval?, at now:TimeInterval,
                                     sample:Self?) -> Self? {
            let elapsed = onset.flatMap { time -> Int? in
                guard first, (0...12).contains(now-time) else { return nil }
                return Int(((now-time)*1000).rounded())
            }
            guard elapsed != nil || sample?.hasQueueSample == true else { return nil }
            return Self(onsetToText:elapsed,captureQueue:sample?.captureQueue ?? 0,
                        bridge:sample?.bridge ?? 0,mediaQueue:sample?.mediaQueue ?? 0,
                        hasQueueSample:sample?.hasQueueSample == true)
        }
    }
    public struct Scores: Sendable {
        let addressed: Double, actionable: Double
    }
    public struct Decision: Sendable {
        public let scores: Scores?
        public let milliseconds: Int
        public let queueMilliseconds: Int?
        public let viaTranscript: Bool
        package static func routeLabel(viaTranscript: Bool) -> String {
            viaTranscript ? "分段判定" : "主动交接"
        }
        public let revision: Int
        public let planning: Bool
        public init(milliseconds:Int, viaTranscript:Bool, revision:Int, planning:Bool, queueMilliseconds:Int? = nil,
                    scores:Scores? = nil) {
            self.scores = scores
            self.milliseconds = milliseconds
            self.queueMilliseconds = queueMilliseconds.flatMap { $0 >= 0 && $0 <= milliseconds ? $0 : nil }
            self.viaTranscript = viaTranscript
            self.revision = revision
            self.planning = planning
        }
    }
    public struct Entry: Identifiable, Sendable {
        public let id = UUID()
        public let time = Date()
        public fileprivate(set) var state: State = .heard
        public fileprivate(set) var intent: LiveIntent?
        public fileprivate(set) var input: InputTiming?
        public fileprivate(set) var inputStatus: InputStatus?
        public fileprivate(set) var decision: Decision?
        public fileprivate(set) var latestDecision: Decision?
        public fileprivate(set) var handoffIndex: Int?
        public fileprivate(set) var lastScores: Scores?
        public fileprivate(set) var firstPlanMS: Int?
        public fileprivate(set) var firstCheckMS: Int?
        public fileprivate(set) var handoffMS: Int?
        public fileprivate(set) var advanceMS: Int?
        public fileprivate(set) var routingMS: Int?
        public fileprivate(set) var firstActionMS: Int?
        public fileprivate(set) var effectMS: Int?
        public fileprivate(set) var waitingMS = 0
        public fileprivate(set) var direct = false
        fileprivate let began: Double
        fileprivate let speech: Int?
        fileprivate var task: UUID?
        fileprivate var decisionCount = 0
        fileprivate var endOfSpeech: Double?
        fileprivate var received: Double?
        fileprivate var wait: Double?
        fileprivate var waitKind: LatencyKind?
        fileprivate var settled = false
        fileprivate var linked = false
        fileprivate var firstTextGap: Int? {
            guard speech != nil, handoffIndex == 1, let received, received >= began else { return nil }
            return VoiceLog.ms(received - began)
        }
        fileprivate var onsetToAction: Int? {
            guard let onset = input?.onsetToText, let gap = firstTextGap, let firstActionMS else { return nil }
            return onset + gap + firstActionMS
        }

        public var statusLabel: String {
            if state == .waiting {
                if waitKind == .clarification { return "等待补充说明" }
                if waitKind == .guidance { return "等待手动操作" }
            }
            guard state == .heard || state == .missed, let inputStatus else { return state.rawValue }
            switch inputStatus {
            case .received: return "已收到听写，未收到对应判定"
            case .collecting: return "首步尚不明确，未交接"
            case .assessed: return "已收到判定，未交接"
            case .declined: return "本段未通过任务判定"
            }
        }
        fileprivate var unassigned: LatencyOutcome { inputStatus?.outcome ?? .unrecognized }

        public var summary: String {
            var labels = [String]()
            if let intent { labels.append(intent.label) }
            if let input {
                if let t = input.onsetToText { labels.append("声音到首字约 \(t) ms") }
                if input.hasQueueSample {
                    labels.append("本机音频排队峰值 \(input.captureQueue) ms，提交 \(input.bridge) ms，媒体缓冲 \(input.mediaQueue) ms")
                }
            }
            if let gap = firstTextGap { labels.append("首段文字到交接 \(gap) ms") }
            if let total = onsetToAction { labels.append("声音到首次派发约 \(total) ms") }
            if let handoffIndex { labels.append("本轮第 \(handoffIndex) 次任务交接") }
            if let decision {
                let route = Decision.routeLabel(viaTranscript:decision.viaTranscript)
                labels.append(route + (decision.planning ? " · 需要规划" : " · 简单请求") + " · 双工判断 \(decision.milliseconds) ms")
                if let scores = decision.scores {
                    labels.append(String(format:"对助手说 %.2f · 可执行 %.2f", scores.addressed, scores.actionable))
                }
                if let waiting = decision.queueMilliseconds {
                    labels.append("其中排队 \(waiting) ms，实际判断 \(decision.milliseconds - waiting) ms")
                }
                if decision.revision > 1 { labels.append("听写版本 \(decision.revision)") }
            }
            if decision == nil, let scores = lastScores {
                labels.append(String(format:"最近判断 · 对助手说 %.2f · 可执行 %.2f",scores.addressed,scores.actionable))
            }
            if let latestDecision {
                labels.append("最新补充 · 听写版本 \(latestDecision.revision) · 双工判断 \(latestDecision.milliseconds) ms")
            }
            if let handoffMS { labels.append("静音判定后 \(handoffMS) ms 交接") }
            if let advanceMS { labels.append("静音判定前 \(advanceMS) ms 交接") }
            if let routingMS { labels.append(direct ? "无需关联推理" : "关联 \(routingMS) ms") }
            if let firstPlanMS { labels.append("交接到规划 \(firstPlanMS) ms") }
            if let firstCheckMS { labels.append("交接到动作核对 \(firstCheckMS) ms") }
            if let firstActionMS {
                labels.append("交接到首次派发 \(firstActionMS) ms")
                if let advanceMS, advanceMS > firstActionMS {
                    labels.append("静音判定前 \(advanceMS - firstActionMS) ms 开始执行")
                }
            }
            if let effectMS { labels.append("原指令到可核实效果约 \(effectMS) ms") }
            if waitingMS > 0 { labels.append("等你操作 \(waitingMS) ms") }
            return labels.joined(separator: " · ")
        }
        fileprivate mutating func endWait(_ now: Double) {
            if let wait { waitingMS += VoiceLog.ms(now - wait) }
            wait = nil
        }
    }

    public private(set) var rows = [Entry]()
    package func traceID(for number:Int) -> UUID? {
        rows.first { $0.speech == number }?.id
    }
    private var pending: UUID?
    private var current: UUID?
    private var speech: Int?
    private var turnHandoffs = 0
    private let clock: @Sendable () -> Double
    public init(clock: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime }) {
        self.clock = clock
    }
    private static func ms(_ seconds: Double) -> Int { max(0, Int((seconds * 1000).rounded())) }
    private var openIndex: Int? { rows.firstIndex { $0.id == current && !$0.settled } }
    private mutating func newRow() {
        let row = Entry(began: clock(), speech: speech)
        pending = row.id
        rows.insert(row, at: 0)
        if rows.count > 24 { rows.removeLast() }
    }
    public mutating func hear(_ signal: DuplexConversation.Signal) {
        switch signal {
        case .speech(let number):
            guard number > 0, speech.map({ number > $0 }) ?? true else { return }
            speech = number
            turnHandoffs = 0
            newRow()
        case .heard(let number, let words, _):
            guard !words.trimmed.isEmpty else { return }
            heard(.received,turn:number)
        case .quiet(let number):
            guard number == speech, rows.first?.speech == number else { return }
            if let pending, rows.first?.id == pending { rows[0].endOfSpeech = clock() }
            else if !rows.isEmpty, rows[0].endOfSpeech == nil, let began = rows[0].received {
                let now = clock()
                rows[0].advanceMS = Self.ms(now - began)
                rows[0].endOfSpeech = now
            }
        default: break
        }
    }
    public mutating func input(_ sample:InputTiming) {
        guard !rows.isEmpty else { return }
        let old = rows[0].input
        rows[0].input = InputTiming(onsetToText:old == nil ? sample.onsetToText : old?.onsetToText,
            captureQueue:max(old?.captureQueue ?? 0,sample.captureQueue),
            bridge:max(old?.bridge ?? 0,sample.bridge), mediaQueue:max(old?.mediaQueue ?? 0,sample.mediaQueue),
            hasQueueSample:old?.hasQueueSample == true || sample.hasQueueSample)
    }
    public mutating func heard(_ status: InputStatus, turn: Int) {
        guard let pending, rows.first?.id == pending, rows.first?.speech == turn else { return }
        rows[0].inputStatus = status
    }
    private mutating func finishPending(_ state: State) {
        guard let pending, rows.first?.id == pending else { return }
        rows[0].state = state
        rows[0].settled = true
        self.pending = nil
    }
    public mutating func feedback(answered: Bool) {
        guard rows.first?.state == .heard else { return }
        finishPending(answered ? .answered : .missed)
    }
    public mutating func repeated() { finishPending(.repeated) }
    /// The gap is between two local clock readings, never the time
    /// between a remote transcription callback and the current clock.
    @MainActor package func recordOrder(_ stage: LatencyStage, for task: UUID?, speech number: Int,
                                        onset: TimeInterval?, dispatched: TimeInterval?) {
        guard let row = rows.first, row.id == pending, row.speech == number,
              stage == .speechJoined || stage == .speechRenewed || stage == .lateSpeech else { return }
        var gap: Int?
        if let onset, let dispatched, onset >= 0, dispatched >= 0,
           abs(dispatched - onset) < 86400 {
            gap = Self.ms(abs(dispatched - onset))
        }
        LatencyTrace.record(stage, gap, task: task, turn: row.id)
    }
    public mutating func ignore() { finishPending(.ignored) }
    public mutating func observe(_ scores:Scores) {
        guard let pending, rows.first?.id == pending else { return }
        rows[0].lastScores = scores
    }
    public mutating func note(_ decision:Decision) {
        guard !rows.isEmpty else { return }
        rows[0].decisionCount += 1
        if rows[0].decision == nil { rows[0].decision = decision }
        else { rows[0].latestDecision = decision }
    }
    public mutating func handoff() {
        conclude(.handedOn)
        if pending == nil || pending != rows.first?.id { newRow() }
        turnHandoffs += 1
        rows[0].handoffIndex = turnHandoffs
        current = pending
        pending = nil
        let now = clock()
        rows[0].received = now
        if let end = rows[0].endOfSpeech { rows[0].handoffMS = Self.ms(now - end) }
        rows[0].state = .routing
    }
    public mutating func routed(_ intent: LiveIntent, immediate: Bool) {
        guard let i = openIndex, let received = rows[i].received else { return }
        // An appended clause shares this handoff. Do not count listening
        // time for the next words as routing latency for the first action.
        guard rows[i].routingMS == nil else { return }
        rows[i].intent = intent
        rows[i].routingMS = Self.ms(clock() - received)
        rows[i].direct = immediate
        rows[i].state = .ready
    }
    public mutating func review() {
        guard let i = openIndex else { return }
        rows[i].state = .reviewing
        rows[i].wait = clock()
    }
    /// Fast openings can bypass the normal offer path. A continuation of
    /// the same handoff must keep its original first-action measurements.
    package mutating func accepted(_ intent: LiveIntent, task: UUID, turn: Int, phase: TravelPhase,
                                   immediate: Bool = true) {
        if turn == speech, pending != nil || openIndex == nil { handoff() }
        guard let i = openIndex, rows[i].speech == turn,
              rows[i].task == nil || rows[i].task == task else { return }
        routed(intent, immediate: immediate)
        started(phase, task: task, turn: turn)
    }
    // Phase changes happen before hit testing. Only a driver receipt can
    // start the input clock. Keep the earliest unfulfilled turn of this task.
    @MainActor package mutating func receipt(task: UUID, turn: Int?, at time: Double, effect: Bool) {
        guard let i = rows.firstIndex(where: {
            $0.task == task && $0.linked && (turn == nil || $0.speech == turn)
        }), let start = rows[i].received, time >= start else { return }
        if !effect {
            guard rows[i].firstActionMS == nil else { return }
            rows[i].firstActionMS = Self.ms(time - start)
            if rows[i].id != current && rows[i].id != pending && i != 0 {
                LatencyTrace.record(.handoffToAction,rows[i].firstActionMS,task:task,turn:rows[i].id)
                if let total = rows[i].onsetToAction {
                    LatencyTrace.record(.onsetToAction,total,task:task,turn:rows[i].id)
                }
            }
            return
        }
        guard rows[i].effectMS == nil else { return }
        var origin = i
        for j in rows.indices where j > i {
            let r = rows[j]
            guard r.task == task, r.linked, r.effectMS == nil, r.firstActionMS == nil,
                  r.state != .withdrawn, r.state != .stopped, r.state != .failed else { break }
            origin = j
        }
        guard let onset = rows[origin].input?.onsetToText else { return }
        let ms = Self.ms(time - rows[origin].began) + onset
        rows[i].effectMS = ms
        LatencyTrace.record(.firstVisibleEffect,ms,task:task,turn:rows[origin].id)
    }

    public mutating func started(_ phase: TravelPhase, task: UUID? = nil, turn: Int? = nil) {
        guard let i = openIndex else { return }
        if let turn, rows[i].speech != turn { return }
        if let task {
            guard rows[i].task == nil || rows[i].task == task else { return }
            rows[i].task = task
        }
        rows[i].linked = true
        progress(phase, task: task)
    }
    public mutating func progress(_ phase: TravelPhase, revising: Bool = false, listening: Bool = false, task: UUID? = nil) {
        guard let i = openIndex, rows[i].linked else { return }
        if let task, rows[i].task != task { return }
        let now = clock()
        if let received = rows[i].received {
            if phase == .planning && rows[i].firstPlanMS == nil { rows[i].firstPlanMS = Self.ms(now - received) }
            if phase == .verifying && rows[i].firstCheckMS == nil { rows[i].firstCheckMS = Self.ms(now - received) }
        }
        if phase != .approval && phase != .guiding && phase != .question { rows[i].endWait(now) }
        switch phase {
        case .approval, .guiding, .question:
            rows[i].state = phase == .question ? .uncertain : .waiting
            if rows[i].wait == nil {
                rows[i].wait = now
                rows[i].waitKind = phase == .question ? .clarification : phase == .approval ? .approval : .guidance
            }
        case .waiting where listening: rows[i].state = .listening
        case .performing:
            rows[i].state = .performing
        case .failed: conclude(.failed)
        case .stopped: conclude(.stopped)
        case .finished: conclude(.done)
        case .paused: conclude(revising ? .revised : .paused)
        default: rows[i].state = .planning
        }
    }
    public mutating func conclude(_ state: State) {
        guard let i = openIndex else { return }
        rows[i].state = state
        rows[i].endWait(clock())
        rows[i].settled = true
        current = nil
    }
    public mutating func interrupt() { conclude(.interrupted) }
    public mutating func close() { conclude(.ended); pending = nil; speech = nil }
}

extension VoiceLog {
    /// Studio observes value changes synchronously. Only the active handoff,
    /// the pending speech and the newest row can change in a single update.
    /// In particular, a new burst can coexist with an older running task.
    @MainActor package func recordChanges(from old: VoiceLog) {
        if let id = old.current, let prior = old.rows.first(where: { $0.id == id }) {
            if let row = rows.first(where: { $0.id == id }) {
                record(row, after: prior)
            } else {
                // A long task can outlive the bounded voice journal.
                var expired = prior
                expired.endWait(clock())
                record(expired, after: prior, abandoned: .superseded)
            }
        }
        if let id = old.pending, let prior = old.rows.first, prior.id == id {
            let row = rows.first(where: { $0.id == id }) ?? prior
            let lost = pending != id && current != id && !row.settled
            record(row, after: prior, abandoned: lost ? row.unassigned : nil)
        }
        guard let row = rows.first, row.id != old.current, row.id != old.pending else { return }
        // The decision callback and the quiet tick can arrive after completion.
        record(row, after: old.rows.first?.id == row.id ? old.rows.first : nil)
    }

    @MainActor private func record(_ row: Entry, after prior: Entry?, abandoned: LatencyOutcome? = nil) {
        @MainActor func emit(_ stage: LatencyStage, _ ms: Int? = nil,
                             outcome: LatencyOutcome = .ok, kind: LatencyKind? = nil) {
            LatencyTrace.record(stage, ms, outcome: outcome, task: row.task, turn: row.id, kind: kind)
        }
        if prior == nil {
            emit(.turnStart, outcome: .started)
        }
        if prior?.task == nil, row.task != nil { emit(.turnLinked) }
        if prior?.input == nil, let onset = row.input?.onsetToText { emit(.onsetToText, onset) }
        // Publish one set of peaks at the first boundary, never one per caption.
        if let input = row.input, input.hasQueueSample, row.endOfSpeech != nil || row.settled || abandoned != nil,
           prior?.input?.hasQueueSample != true || (prior?.endOfSpeech == nil && prior?.settled != true) {
            emit(.captureQueue, input.captureQueue)
            emit(.audioBridge, input.bridge)
            emit(.mediaQueue, input.mediaQueue)
        }
        if row.decisionCount != (prior?.decisionCount ?? 0), let decision = row.latestDecision ?? row.decision {
            let kind: LatencyKind = decision.viaTranscript ? .assisted : .native
            if let ms = decision.queueMilliseconds { emit(.decisionQueue, ms, kind: kind) }
            LatencyTrace.record(.decision,decision.milliseconds,task:row.task,turn:row.id,kind:kind,revision:decision.revision)
        }
        if prior?.handoffMS == nil, let ms = row.handoffMS { emit(.handoff, ms) }
        if prior?.firstTextGap == nil, let ms = row.firstTextGap { emit(.textToHandoff, ms) }
        if prior?.onsetToAction == nil, let ms = row.onsetToAction { emit(.onsetToAction, ms) }
        if prior?.advanceMS == nil, let ms = row.advanceMS { emit(.earlyHandoff, ms) }
        if prior?.routingMS == nil, let ms = row.routingMS {
            emit(.routing, ms, kind: row.direct ? .direct : .assisted)
        }
        if prior?.firstPlanMS == nil, let ms = row.firstPlanMS { emit(.handoffToPlan, ms) }
        if prior?.firstCheckMS == nil, let ms = row.firstCheckMS { emit(.handoffToCheck, ms) }
        if let prior, prior.wait != nil, row.wait == nil {
            emit(.userWait, row.waitingMS - prior.waitingMS, kind: prior.waitKind)
        }
        if prior?.firstActionMS == nil, let ms = row.firstActionMS { emit(.handoffToAction, ms) }
        guard let result = abandoned ?? (row.settled && prior?.settled != true ? row.state.outcome : nil) else { return }
        emit(.turnEnd, Self.ms(clock() - row.began), outcome: result == .unrecognized ? row.unassigned : result)
    }
}

private extension VoiceLog.State {
    var outcome: LatencyOutcome {
        switch self {
        case .done, .answered: return .ok
        case .stopped, .ended, .withdrawn: return .cancelled
        case .interrupted, .changed, .handedOn, .revised: return .superseded
        case .failed: return .failed
        case .invalidRoute: return .invalid
        case .uncertain: return .uncertain
        case .ignored: return .ignored
        case .repeated: return .repeated
        case .paused: return .paused
        case .heard, .missed: return .unrecognized
        case .routing, .ready, .reviewing, .planning, .waiting, .listening, .performing: return .cancelled
        }
    }
}
