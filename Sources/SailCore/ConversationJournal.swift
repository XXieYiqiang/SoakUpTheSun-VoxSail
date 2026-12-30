import Foundation

/// Per-call state. The journal takes only events that have already passed
/// admission. It never stores media, tool arguments, or approval tokens.
struct ConversationJournal: Sendable {
    typealias Entry = ConversationHistory.Entry
    typealias Line = ConversationHistory.Line
    enum Event: Sendable { case progress(Entry), line(Line), deviceUpdate }

    enum Purpose { case planning, routing, shortcut }
    private struct Progress: Sendable {
        let stamp: TimeInterval
        let entry: Entry
        let digest: Entry
        let fullCost: Int
        let compactCost: Int
        let receiptStamp: TimeInterval
        let observed: Date
        let evidenceLifetime: TimeInterval

        init(_ entry: Entry, at now: TimeInterval, replacing prior: Progress?) {
            self.entry = entry
            stamp = now
            let window = entry.unresolved || entry.ending == "unfinished"
                ? ConversationEvidence.pendingLifetime : ConversationEvidence.closedLifetime
            // A new status, title or note cannot renew old input evidence.
            if let prior, prior.entry.count == entry.count,
               prior.entry.steps.last?.observed == entry.steps.last?.observed {
                receiptStamp = prior.receiptStamp
                observed = prior.observed
                evidenceLifetime = min(window, prior.evidenceLifetime)
            } else {
                receiptStamp = now
                observed = Date()
                evidenceLifetime = window
            }
            let tail = ConversationEvidence.select(entry.steps, units: ConversationEvidence.compact)
            digest = Entry(task:entry.task, name:entry.name,
                request:ConversationExcerpt.request(entry.request, limit:120), phase:entry.phase, count:entry.count,
                result:ConversationHistory.clip(entry.result,120), notes:entry.notes,
                steps:tail, execution:entry.unresolved ? entry.execution : nil, ending:entry.ending)
            fullCost = entry.steps.reduce(0) { $0 + $1.cost }
            compactCost = tail.reduce(0) { $0 + $1.cost }
        }

        // The two-hour task horizon is also used by the shelf. A past
        // screen action has a shorter useful life than the user's subject.
        func current(_ row: Entry, at now: TimeInterval) -> Entry {
            var result = row
            result.ageSeconds = Int(now - stamp)
            let age = now - receiptStamp
            let cutoff = observed.addingTimeInterval(age - evidenceLifetime)
            if age >= evidenceLifetime || row.steps.last?.observed.map({ $0 <= cutoff }) == true {
                result = result.projected(steps: [], execution: nil)
            } else if row.steps.first?.observed.map({ $0 <= cutoff }) == true {
                result = result.projected(steps:row.steps.filter { ($0.observed ?? observed) > cutoff },
                                          execution:row.execution)
            }
            return result
        }
    }
    private struct Utterance: Sendable {
        let stamp: TimeInterval
        let line: Line
        let length: Int
        var identity: Turn? { Turn(line) }
        init(_ line: Line, at now: TimeInterval) {
            stamp = now
            self.line = line
            length = line.text.count
        }
    }
    private struct Turn: Hashable, Sendable {
        let task: UUID
        let turn: Int
        let fragment: Bool
        init?(_ line: Line) {
            guard line.role == .user, let task = line.task, let turn = line.turn else { return nil }
            self.task = task
            self.turn = turn
            fragment = line.kind == "fragment"
        }
    }
    private var progress: [Progress] = []
    private var timeline: [Utterance] = []
    private var positions: [Turn:Int] = [:]
    private var nextExpiry: TimeInterval = .infinity
    private(set) var version: UInt64 = 0

    func contains(_ id: UUID, turn: Int, at now: TimeInterval) -> Bool {
        timeline.contains { $0.line.task == id && $0.line.turn == turn && now - $0.stamp < ConversationHistory.lifetime }
    }

    func expired(_ trip: Trip, at now: TimeInterval) -> Bool {
        guard let item = progress.last(where: { $0.entry.task == trip.id }) else { return false }
        return item.entry.count == trip.steps.count && now - item.stamp >= ConversationHistory.lifetime
    }

    @discardableResult
    mutating func submit(_ event: Event, at now: TimeInterval) -> Bool {
        switch event {
        case .progress(let update):
            progress.removeAll { now - $0.stamp >= ConversationHistory.lifetime }
            guard progress.last?.entry != update else { return false }
            let previous = progress.firstIndex { $0.entry.task == update.task }.map { progress.remove(at:$0) }
            // The active trip may coexist with every occupied shelf slot.
            // A newly closed trip must not evict a paused question.
            let slots = ParkedTask.numbers.count
            while progress.count >= slots {
                if let closed = progress.firstIndex(where: { !$0.entry.unresolved && $0.entry.ending != "unfinished" }) {
                    progress.remove(at:closed)
                } else if progress.count == slots { break }
                else { progress.remove(at:progress.firstIndex { !$0.entry.unresolved } ?? 0) }
            }
            progress.append(Progress(update, at:now, replacing:previous))
        case .line(let line):
            guard !line.text.isEmpty else { return false }
            if now >= nextExpiry {
                timeline.removeAll { now - $0.stamp >= ConversationHistory.lifetime }
                rebuildIndex()
            }
            let update = Utterance(line,at:now)
            if let key = update.identity, let position = positions[key] {
                // A correction owns its original position, even if an answer
                // arrived in between. Never make a second task from the edit.
                guard timeline[position].line != line else { return false }
                timeline[position] = update
            } else {
                if timeline.count == 128 {
                    timeline.removeFirst()
                    rebuildIndex()
                }
                if let key = update.identity { positions[key] = timeline.count }
                timeline.append(update)
            }
            nextExpiry = min(nextExpiry, now + ConversationHistory.lifetime)
        case .deviceUpdate: break
        }
        version &+= 1
        return true
    }

    private mutating func rebuildIndex() {
        positions.removeAll(keepingCapacity:true)
        nextExpiry = .infinity
        for (i,event) in timeline.enumerated() {
            if let key = event.identity { positions[key] = i }
            nextExpiry = min(nextExpiry, event.stamp + ConversationHistory.lifetime)
        }
    }

    func entries(excluding owner: UUID?, goal: String?, at now: TimeInterval,
                 purpose: Purpose = .planning) -> [Entry] {
        let valid = progress.indices.filter {
            let item = progress[$0]
            return item.entry.task != owner && (0..<ConversationHistory.lifetime).contains(now - item.stamp)
        }
        guard !valid.isEmpty else { return [] }
        if purpose == .shortcut {
            return valid.map { progress[$0].current(progress[$0].entry,at:now) }
        }
        if purpose == .routing {
            let focus = ConversationFocus(goal)
            let matches = valid.filter { focus.mentions(progress[$0].entry) }
            // A follow-up such as “打开第一个” can refer to the result
            // on the last screen without repeating the previous task name.
            let recent = matches.isEmpty ? valid.last : nil
            return valid.map { i in
                let item = progress[i]
                let row = item.current(item.digest, at:now)
                let named = matches.contains(i)
                return Entry(task:row.task, name:row.name, request:named ? item.entry.request : row.request,
                             phase:row.phase, count:row.count, result:row.result,
                             notes:row.notes.suffix(1).map { ConversationHistory.clip($0,96) },
                             steps:named || i == recent || row.unresolved ? row.steps : [], execution:row.execution,
                             ageSeconds:row.ageSeconds, ending:row.ending)
            }
        }
        // Give each task a summary, then buy additional detail in relevance
        // order. Several short tasks can fit where one long receipt would.
        let eligible = valid.filter { now - progress[$0].receiptStamp < progress[$0].evidenceLifetime }
        if eligible.reduce(0, { $0 + progress[$1].fullCost }) <= ConversationEvidence.planner {
            return valid.map { progress[$0].current(progress[$0].entry, at:now) }
        }
        let focus = ConversationFocus(goal)
        var room = ConversationEvidence.planner - eligible.reduce(0) { $0 + progress[$1].compactCost }
        var granted = [Int](repeating:0, count:progress.count)
        let referenced = focus.refersBack ? valid.last : nil
        var ranked = [(Int, Int)]()
        for i in eligible {
            let item = progress[i]
            let value = ConversationBudget.priority(item.entry, matching:focus, age:now - item.stamp)
            ranked.append((i, value + (referenced == i ? 16 : 0)))
        }
        ranked.sort { $0.1 == $1.1 ? $0.0 > $1.0 : $0.1 > $1.1 }
        for (i,_) in ranked {
            guard room > 0 else { break }
            let item = progress[i]
            granted[i] = min(item.fullCost, item.compactCost + room)
            room -= granted[i] - item.compactCost
        }
        return valid.map { i in
            let p = progress[i]
            guard granted[i] > 0 else { return p.current(p.digest, at:now) }
            let detail = p.current(p.entry, at:now)
            guard granted[i] < p.fullCost else { return detail }
            let steps = ConversationEvidence.select(detail.steps, units:granted[i])
            return detail.projected(steps:steps, execution:detail.execution)
        }
    }

    func recentLines(at now: TimeInterval, referringTo subject: UUID? = nil, shortcut: Bool = false) -> [Line] {
        var lines = [Line]()
        var needRequest = subject != nil, needQuestion = needRequest
        let count = shortcut ? 4 : 8
        for event in timeline.reversed() where (0..<ConversationHistory.lifetime).contains(now - event.stamp) {
            let line = event.line
            let request = needRequest && line.task == subject && line.kind == "request"
            let question = needQuestion && line.task == subject && line.kind == "question"
            if lines.count < count || request || question {
                lines.append(shortcut || event.length <= 240 ? line : line.clipped(240))
            }
            if request { needRequest = false }
            if question { needQuestion = false }
            if lines.count >= count, !needRequest, !needQuestion { break }
        }
        return lines.reversed()
    }

    func lines(for owner: UUID?, at now: TimeInterval) -> [Line] {
        let total = LiveOperator.speechLimit
        var room = total
        let cutoff = now - ConversationHistory.lifetime
        // Fast path for typical conversations, including all complete turns.
        var cost = 0
        for event in timeline where event.stamp > cutoff {
            cost += event.length
            if cost > total { break }
        }
        if cost <= total { return timeline.compactMap { $0.stamp > cutoff ? $0.line : nil } }
        var result = [Line?](repeating:nil,count:timeline.count)
        var anchor: Int?
        if let owner {
            anchor = timeline.firstIndex {
                $0.stamp > cutoff && $0.line.task == owner && $0.line.role == .user && $0.line.kind == "request"
            }
        }
        for pass in 0..<(owner == nil ? 1 : 2) where room > 0 {
            for i in timeline.indices.reversed() {
                let event = timeline[i]
                guard event.stamp > cutoff, owner == nil || (event.line.task == owner) == (pass == 0) else { continue }
                if room < event.length {
                    if room >= 120 { result[i] = event.line.clipped(room, kind: "earlier") }
                    room = 0
                    break
                }
                room -= event.length
                result[i] = event.line
            }
        }
        // Reserve a small reference outside the verbatim-turn budget.
        // An anchor cannot participate in continuous speech reconstruction.
        if let i = anchor, result[i] == nil { result[i] = timeline[i].line.clipped(160, kind:"earlier") }
        return result.compactMap { $0 }
    }
}

private extension ConversationHistory.Line {
    func clipped(_ limit:Int, kind:String? = nil) -> Self {
        Self(role:role,task:task,turn:turn,text:ConversationExcerpt.request(text,limit:limit),
             kind:kind ?? self.kind,revisesTargetOf:revisesTargetOf)
    }
}

private extension ConversationHistory.Entry {
    func projected(steps: [ConversationHistory.Step], execution: ExecutionReport?) -> Self {
        Self(task:task,name:name,request:request,phase:phase,count:count,result:result,notes:notes,
             steps:steps,execution:execution,ageSeconds:ageSeconds,ending:ending)
    }
    var unresolved: Bool {
        guard let execution else { return false }
        return execution.states.contains { $0 == .uncertain || $0 == .queued || $0 == .skipped }
    }
}

enum ConversationBudget {
    typealias Entry = ConversationHistory.Entry
    typealias View = ConversationHistory.Snapshot

    static func priority(_ entry:Entry, matching focus:ConversationFocus, age:TimeInterval) -> Int {
        let named = focus.mentions(entry)
        let status = entry.unresolved ? 12 : (entry.ending == "unfinished" ? 7 : 0)
        let recency = age < 90 ? 3 : age < 600 ? 2 : age < 1800 ? 1 : 0
        return (named ? 24 : 0) + status + recency + 1
    }

    static func shortcut(_ view: View, active: Trip?, goal: String?, journal: ConversationJournal? = nil,
                         now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> View {
        let focus = ConversationFocus(goal)
        let owner = active?.id ?? view.currentTask
        var entries = view.tasks
        if let active, !active.steps.isEmpty, journal?.expired(active,at:now) != true {
            let previous = entries.firstIndex { $0.task == active.id }.map { entries.remove(at:$0) }
            var row = ConversationHistory.entry(active, status:"执行中", active:true)
            if row.steps.isEmpty || (previous?.count == row.count && previous?.steps.isEmpty == true) {
                row = row.projected(steps:[], execution:nil)
            }
            entries.append(row)
        }

        // Pin the active task and an explicit referent. Without a name,
        // the latest task is the natural referent for "刚才那一项".
        let named = entries.lastIndex { $0.task != owner && focus.mentions($0) }
            ?? (focus.refersBack ? entries.lastIndex { $0.task != owner } : nil)
        let current = entries.lastIndex { $0.task == owner }
        var selected = Set([current, named].compactMap { $0 })
        for i in entries.indices.reversed() where selected.count < 2 { selected.insert(i) }
        let compact = selected.sorted().map { i -> Entry in
            let row = entries[i]
            let live = active?.id == row.task
            let focused = i == named || live || selected.count == 1
            let steps = live ? row.steps : ConversationEvidence.select(row.steps, units:ConversationEvidence.shortcut,
                                                                       anchors:focused ? ConversationEvidence.anchors : 4)
            return Entry(task:row.task, name:row.name,
                         request:ConversationExcerpt.request(row.request, limit:focused ? 192 : 96),
                         phase:row.phase, count:row.count, result:ConversationHistory.clip(row.result,112),
                         notes:row.notes.suffix(1).map { ConversationHistory.clip($0,112) },
                         steps:steps, execution:live ? row.execution : nil,
                         ageSeconds:row.ageSeconds, ending:row.ending)
        }

        let subject = named.map { entries[$0].task } ?? owner
        let lines = journal?.recentLines(at:now, referringTo:subject, shortcut:true) ?? view.dialogue
        var chosen = Set(lines.indices.suffix(2))
        if let owner, let latest = lines.lastIndex(where: { $0.task == owner && $0.kind == "request" }) {
            chosen.insert(latest)
        }
        if let subject {
            if let i = lines.lastIndex(where: { $0.task == subject && $0.role == .user }) { chosen.insert(i) }
            if let i = lines.lastIndex(where: { $0.task == subject && $0.kind == "question" }) { chosen.insert(i) }
        }
        for i in lines.indices.reversed() where chosen.count < 4 { chosen.insert(i) }
        let dialogue = chosen.sorted().map { lines[$0].clipped(160) }
        return View(tasks:compact, device:view.device, dialogue:dialogue,
                    currentTask:owner, silenceMilliseconds:view.silenceMilliseconds)
    }

    /// Compress only dialogue for closed tasks which already have a summary.
    /// Keep the current conversation, corrections and immediate neighbours verbatim.
    private static func focused(_ source:View, goal:String) -> View {
        guard source.dialogue.count > 8, !source.tasks.isEmpty else { return source }
        let focus = ConversationFocus(goal)
        let compact = Set(source.tasks.compactMap { row -> UUID? in
            guard row.task != source.currentTask, row.ending == "finished", !row.unresolved,
                  !focus.mentions(row), !row.result.isEmpty else { return nil }
            return row.task
        })
        guard !compact.isEmpty else { return source }
        var pinned = Set(source.dialogue.compactMap { $0.revisesTargetOf })
        if let recent = source.tasks.last { pinned.insert(recent.task) }
        let lines = source.dialogue.enumerated().compactMap { index, line -> ConversationHistory.Line? in
            guard index < source.dialogue.count - 6, let id = line.task,
                  compact.contains(id), !pinned.contains(id), line.revisesTargetOf == nil else { return line }
            return nil
        }
        return View(tasks:source.tasks,device:source.device,dialogue:lines,
                    currentTask:source.currentTask,silenceMilliseconds:source.silenceMilliseconds)
    }

    static func allocate(_ source:View, goal:String) -> View {
        let view = focused(source,goal:goal)
        let entries = view.tasks
        let capacity = ConversationHistory.factLimit
        guard entries.reduce(0,{ $0 + $1.notes.count }) > capacity else { return view }
        let focus = ConversationFocus(goal)
        let weights = entries.map {
            priority($0,matching:focus,age:Double($0.ageSeconds ?? 0)) +
                (focus.refersBack && $0.task == entries.last?.task ? 16 : 0)
        }
        var counts = entries.map { min(1,$0.notes.count) }
        let remaining = capacity - counts.reduce(0,+)
        // Weighted fair share with deterministic recency tie breaking.
        for _ in 0..<max(0,remaining) {
            var best: Int?
            for i in entries.indices where counts[i] < entries[i].notes.count {
                if let b = best, weights[b] * (counts[i]+1) > weights[i] * (counts[b]+1) { continue }
                best = i
            }
            guard let best else { break }
            counts[best] += 1
        }
        let rows = entries.indices.map { i -> Entry in
            let row = entries[i], amount = counts[i]
            guard amount < row.notes.count else { return row }
            let pinned = amount / 3
            let notes = Array(row.notes.prefix(pinned) + row.notes.suffix(amount - pinned))
            return Entry(task:row.task,name:row.name,request:row.request,phase:row.phase,count:row.count,result:row.result,
                         notes:notes,steps:row.steps,execution:row.execution,ageSeconds:row.ageSeconds,ending:row.ending)
        }
        return View(tasks:rows,device:view.device,dialogue:view.dialogue,currentTask:view.currentTask,
                    silenceMilliseconds:view.silenceMilliseconds)
    }
}

/// Build a planner dictionary directly. Keep this projection in lockstep
/// with Encodable; internal sampling flags and cache keys stay local.
extension ConversationHistory.Snapshot {
    var wire: [String:Any] {
        let rows = tasks.map { task -> [String:Any] in
            var row: [String:Any] = [
                "task":task.task.uuidString, "name":task.name, "request":task.request, "phase":task.phase,
                "count":task.count, "result":task.result, "notes":task.notes,
                "steps":task.steps.map { ["action":$0.action,"outcome":$0.outcome] }
            ]
            if let report = task.execution {
                row["execution"] = ["reply":report.reply.uuidString,"states":report.states.map(\.rawValue)] as [String:Any]
            }
            row["ageSeconds"] = task.ageSeconds
            row["ending"] = task.ending
            return row
        }
        let lines = dialogue.map { line -> [String:Any] in
            var row: [String:Any] = ["role":line.role.rawValue,"text":line.text,"kind":line.kind]
            row["task"] = line.task?.uuidString
            row["turn"] = line.turn
            if let prior = line.revisesTargetOf, prior == currentTask || tasks.contains(where:{ $0.task == prior }) {
                row["revisesTargetOf"] = prior.uuidString
            }
            return row
        }
        var value: [String:Any] = ["tasks":rows,"dialogue":lines]
        value["device"] = device
        value["currentTask"] = currentTask?.uuidString
        value["silenceMilliseconds"] = silenceMilliseconds
        return value
    }
}
