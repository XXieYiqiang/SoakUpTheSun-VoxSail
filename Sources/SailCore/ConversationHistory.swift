import Foundation

/// Text facts for one conversation. Only the driver can report progress.
/// There are no screen positions, executable actions or approval tokens here.
public struct ConversationHistory: Sendable {
    public struct Step: Encodable, Sendable, Equatable {
        let action: String
        let outcome: String
        let quick: Bool
        let observed: Date?
        let cost: Int
        init(action: String, outcome: String, quick: Bool = false, observed: Date? = nil) {
            self.action = action
            self.outcome = outcome
            self.quick = quick
            self.observed = observed
            cost = 1 + (action.utf8.count + outcome.utf8.count) / 128
        }
        enum CodingKeys: String, CodingKey { case action, outcome }
    }
    public struct Entry: Encodable, Sendable, Equatable {
        let task: UUID
        let name: String
        let request: String
        let phase: String
        let count: Int
        let result: String
        let notes: [String]
        let steps: [Step]
        var execution: ExecutionReport?
        var ageSeconds: Int?
        var ending: String?
        // Local routing fact only. This can never be reconstructed from a
        // textual reply or sent as part of the planner's conversation.
        package var answeredOpening = false
        enum CodingKeys: String, CodingKey {
            case task, name, request, phase, count, result, notes, steps, execution, ageSeconds, ending
        }
    }
    /// Only admitted speech and actually presented planner replies. Never
    /// insert transcript candidates, Live guesses or speculative tool calls.
    struct Line: Encodable, Sendable, Equatable {
        enum Role: String, Encodable, Sendable { case user, assistant }
        let role: Role
        let task: UUID?
        let turn: Int?
        let text: String
        let kind: String
        var revisesTargetOf: UUID?
    }
    struct LookupEvidence:Sendable, Equatable {
        let turn:Int
        let admitted:String
        let term:String
        let supportedSuffix:Int?
        let time:TimeInterval
    }
    public struct Snapshot: Encodable, Sendable, Equatable {
        let tasks: [Entry]
        let device: String?
        let dialogue: [Line]
        let currentTask: UUID?
        let silenceMilliseconds: Int?
        // Routing-only fields must never be serialized with unrelated history.
        enum CodingKeys:String,CodingKey { case tasks, device, dialogue, currentTask, silenceMilliseconds }
        var lookup:LookupEvidence?
        var disputedTarget:NameAgreement.Label?
        var disputedNameTurn: Int? = nil
        var earlierName: String? = nil
        var recentTurns: [String] { dialogue.filter { $0.role == .user }.map(\.text) }
        var empty: Bool { tasks.isEmpty && device == nil && dialogue.isEmpty && silenceMilliseconds == nil }
        /// The utterance timer can divide a name or number. Supply a
        /// continuous reading only when the task's admitted turns exactly
        /// account for the goal, including every inserted boundary.
        func continuousSpeech(for task: UUID, goal: String) -> String? {
            let marker = LiveRevision.additionSeparator
            guard currentTask == task, goal.contains(marker), !LiveRevision.literal(goal) else { return nil }
            let pieces = goal.components(separatedBy:marker)
            guard pieces.allSatisfy({ !$0.isEmpty }) else { return nil }
            let spoken = dialogue.filter {
                $0.role == .user && $0.kind == "request" && $0.turn != nil && $0.task == task
            }.suffix(pieces.count)
            guard spoken.count == pieces.count,
                  zip(spoken,pieces).allSatisfy({ $0.text.utf8.elementsEqual($1.utf8) }) else { return nil }
            return pieces.joined()
        }

        func object() throws -> Any { wire }
        func forPlanning(goal: String) -> Snapshot { ConversationBudget.allocate(self, goal:goal) }

        var forShortcut: Snapshot { shortcut(for:nil) }
        func shortcut(for active: Trip?, focusing words: String? = nil) -> Snapshot {
            ConversationBudget.shortcut(self, active: active, goal: words ?? active?.goal)
        }
        func userData(_ words: String) throws -> String {
            if empty { return words }
            return String(decoding: try JSONSerialization.data(withJSONObject: [
                "conversation":try object(), "request":words
            ], options:[.sortedKeys]), as:UTF8.self)
        }
    }

    private var journal = ConversationJournal()
    private var lastInput: TimeInterval?
    private var staged: (turn:Int, text:String, at:TimeInterval)?
    var lookup:LookupEvidence?
    var nameCheck: (turn:Int, target:NameAgreement.Label, earlier:String?, time:TimeInterval)?
    private var repair: (turn:Int, previous:UUID, at:TimeInterval)?
    private var device: (String, TimeInterval)?
    public var revision: UInt64 { journal.version }
    public init() {}

    mutating func stageRepair(of previous:UUID,for turn:Int,now:TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard turn > 0, turn >= (repair?.turn ?? 0) else { return }
        repair = (turn,previous,now)
    }

    mutating func stage(_ text:String,for turn:Int, now:TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard turn > 0, turn >= (staged?.turn ?? 0) else { return }
        staged = nil
        guard !text.trimmed.isEmpty, !Self.privateContent(text), !Boundary.sensitive(text) else { return }
        staged = (turn, Self.clip(text, LiveOperator.speechLimit), now)
    }

    /// A clock tick does not invalidate an in-flight prediction.
    mutating func inputArrived(now: TimeInterval = ProcessInfo.processInfo.systemUptime) { lastInput = now }
    // Conversation text, parked contextual tasks and planner ancestry
    // share a horizon. Live thumbnails have a shorter, separate limit.
    static let lifetime: TimeInterval = 2 * 60 * 60

    static let redacted = "（敏感内容已省略）"
    static func isSensitive(_ clean:String) -> Bool {
        clean.hasAny(["验证码","登录口令","密码","私钥","密钥","信用卡号","安全码"])
            || clean.lowercased().hasAny(["password","passcode","bearer ","secret_key","api_key","-----begin "])
    }

    // Keep the history filter independent of live tool and voice decisions.
    static func privateContent(_ value:String) -> Bool {
        isSensitive(value) || value.lowercased().hasAny(["api-key","api key","authorization:","access_token","refresh_token"])
    }

    static func clip(_ text: String, _ size: Int) -> String {
        let clean = text.trimmed
        if privateContent(clean) { return redacted }
        guard clean.count > size else { return clean }
        return String(clean.prefix(size / 2)) + "…" + String(clean.suffix(size / 2 - 1))
    }

    // Preserve the earliest facts as well as the latest changes. Notes
    // are context, never a source of actions or proof of delivery.
    static let factLimit = 24
    static func facts(_ notes: [String]) -> [String] {
        var seen = Set<String>()
        var kept = [String]()
        for note in notes {
            let value = clip(note,300)
            guard !value.isEmpty, seen.insert(value).inserted else { continue }
            if kept.count == factLimit { seen.remove(kept.remove(at:factLimit / 3)) }
            kept.append(value)
        }
        return kept
    }

    public mutating func heard(_ words: String, task: UUID? = nil, turn: Int? = nil,
                               now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let clean = Self.clip(words,LiveOperator.speechLimit)
        if let fragment = staged, let turn, turn >= fragment.turn {
            staged = nil
            if turn == fragment.turn, (0..<Self.lifetime).contains(now - fragment.at),
               let task, !clean.isEmpty, !Self.privateContent(words),
               !words.hasPrefix(fragment.text), !journal.contains(task,turn:turn,at:now) {
                journal.submit(.line(Line(role:.user,task:task,turn:turn,text:fragment.text,kind:"fragment")),at:now)
            }
        }
        var request = Line(role:.user, task:task, turn:turn, text:clean, kind:"request")
        if let link = repair, let turn, turn >= link.turn {
            if turn > link.turn { repair = nil }
            else if task != nil, (0..<12).contains(now - link.at), !clean.isEmpty,
                    !Self.privateContent(words), !LiveRevision.literal(words) {
                request.revisesTargetOf = link.previous
            }
        }
        journal.submit(.line(request),at:now)
    }

    mutating func presented(_ text: String, task: UUID, question: Bool,
                            now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        journal.submit(.line(Line(role:.assistant, task:task, turn:nil, text:Self.clip(text,500),
                                  kind:question ? "question" : "answer")),at:now)
    }

    public mutating func status(_ fact: String, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        device = (Self.clip(fact,190),now)
        journal.submit(.deviceUpdate,at:now)
    }

    static func entry(_ trip: Trip, status: String, active: Bool = false) -> Entry {
        let sensitive = privateContent(trip.goal)
        let request = active ? 192 : 360
        let focus = trip.openGoal
        return Entry(task: trip.id, name: sensitive ? redacted : clip(trip.title, 64),
                     request: sensitive ? redacted : ConversationExcerpt.request(focus, limit: request),
                     phase: trip.phase.rawValue, count: trip.steps.count,
                     result: sensitive ? redacted : clip(trip.result.isEmpty ? status : trip.result, active ? 112 : 224),
                     notes: sensitive ? [] : facts(active ? Array(trip.notes.suffix(1)) : trip.notes),
                     steps: sensitive ? [] : ConversationEvidence.summarize(trip, active: active),
                     execution: trip.execution,
                     ending: trip.phase == .finished ? "finished" : trip.phase == .stopped ? "stopped" : "unfinished",
                     answeredOpening: !sensitive && trip.mode == .automatic && !trip.rehearsal &&
                         trip.phase == .finished && !trip.inspectionOnly &&
                         trip.steps.count == 2 && trip.steps[0].beforeQuiet &&
                         trip.steps[0].delivery == .desktop && trip.steps[1].delivery == .reply &&
                         trip.execution?.states.contains(.uncertain) != true)
    }

    /// Idempotent when called on every observable UI update. A resumed task
    /// moves to the end and replaces its own previous state.
    @discardableResult
    public mutating func record(_ trip: Trip, status: String, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Entry? {
        let entry = Self.entry(trip, status: status)
        return journal.submit(.progress(entry),at:now) ? entry : nil
    }

    private func view(_ entries: [Entry], owner: UUID?, dialogue: [Line], now: TimeInterval) -> Snapshot {
        let gap = lastInput.flatMap { (0..<Self.lifetime).contains(now - $0) ? Int((now - $0) * 1000) : nil }
        let currentDevice = device.flatMap { (0..<75).contains(now - $0.1) ? $0.0 : nil }
        var result = Snapshot(tasks: entries, device: currentDevice, dialogue: dialogue,
                              currentTask: owner, silenceMilliseconds: gap)
        if let lookup, (0...15).contains(now-lookup.time), let owner,
           let latest = dialogue.last(where:{ $0.role == .user && $0.kind == "request" }),
           latest.task == owner, latest.turn == lookup.turn, latest.text.trimmed == lookup.admitted {
            result.lookup = lookup
        }
        if let check = nameCheck, (0...15).contains(now-check.time) {
            result.disputedNameTurn = check.turn
            result.disputedTarget = check.target
            if let name = check.earlier, dialogue.contains(where:{ $0.role == .user && $0.text.contains(name) }) {
                result.earlierName = name
            }
        }
        return result
    }

    public func snapshot(excluding current: UUID? = nil, focusing goal: String? = nil,
                         now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Snapshot {
        view(journal.entries(excluding: current, goal: goal, at: now), owner: current,
             dialogue: journal.lines(for: current, at: now), now: now)
    }

    // Quick decisions only need a referent and a short dialogue. Do not
    // copy the entire journal or construct a full planner view to discard it.
    func shortcut(for active: Trip?, focusing words: String,
                  now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Snapshot {
        let entries = journal.entries(excluding: nil, goal: words, at: now, purpose: .shortcut)
        let context = view(entries, owner: active?.id, dialogue: [], now: now)
        return ConversationBudget.shortcut(context,active:active,goal:words,journal:journal,now:now)
    }

    func routing(for words: String, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Snapshot {
        let entries = journal.entries(excluding: nil, goal: words, at: now, purpose: .routing)
        return view(entries, owner: nil, dialogue: journal.recentLines(at: now), now: now)
    }

}

extension TravelStep {
    var isBrowserReceipt: Bool { symbol == "magnifyingglass" || symbol == "globe" }
    var relevantToQuickPlan: Bool {
        symbol == SailAction.launch("").icon || symbol == SailAction.erase(nil).icon ||
            (symbol == SailAction.recall.icon && label.hasPrefix("重看"))
    }
}

extension Trip {
    /// This is a linguistic referent only. A following verb still requires
    /// its own decision and a new observation; never re-use an old point.
    package var selectionForSpeech: Bool {
        guard SpokenContinuation.suppliesSelection(goal) else { return false }
        if phase.active { return true }
        guard phase == .finished,
              execution?.states.contains(where: { [.uncertain,.skipped,.queued].contains($0) }) != true,
              let step = steps.last(where: { $0.delivery != .observation && $0.delivery != .reply })
        else { return false }
        return step.delivery == .annotation || step.delivery == .desktop
    }
}

extension ConversationHistory.Entry {
    package var selectingTarget:Bool {
        liveTask?.2.active == true && SpokenContinuation.suppliesSelection(request)
    }
    public var liveTask: (UUID,Int,TravelPhase)? {
        guard let state = TravelPhase(rawValue:phase) else { return nil }
        return (task,count,state)
    }
    public var progressSummary: String {
        var parts = ["执行回执（仅为事实） \(phase) · \(count) 步"]
        let latest = RequestContinuity.latest(request)
        if !latest.isEmpty, latest != ConversationHistory.redacted {
            parts.append("本轮 " + ConversationExcerpt.request(latest,limit:42))
        } else if !name.isEmpty { parts.append(String(name.prefix(32))) }
        if let execution {
            let unknown = execution.states.enumerated().compactMap { $0.element == .uncertain ? String($0.offset + 1) : nil }
            if !unknown.isEmpty { parts.append("第\(unknown.joined(separator:"、"))项结果未知") }
            else if execution.states.contains(.skipped) { parts.append("部分步骤未发出") }
        }
        if !result.isEmpty { parts.append(String(result.prefix(45))) }
        for item in steps.suffix(2) where !item.action.isEmpty && !parts.contains(item.action) {
            parts.append("\(item.action.prefix(15)) \(item.outcome.prefix(16))")
        }
        return String(parts.joined(separator:" · ").prefix(150))
    }
}
