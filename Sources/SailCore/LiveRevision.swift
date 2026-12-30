import Foundation

/// Only compare revisions within a single live speech turn. Repeating a
/// request in a new turn is intentional and starts with a fresh identity.
public struct LiveRevision: Sendable {
    public let trip: UUID
    public let spoken: String
    // When the new utterance is itself an addition to a previous one,
    // replacing its provisional spelling must not replace the old goal.
    private let base: String?
    public init(trip: UUID, spoken: String, extending goal: String? = nil) {
        self.trip = trip
        self.spoken = spoken
        self.base = goal
    }

    public func revised(_ words:String) -> LiveRevision {
        LiveRevision(trip:trip,spoken:words,extending:base)
    }

    static let additionSeparator = "\n用户补充 "
    public func goal(for words:String) -> String {
        base.map { $0 + Self.additionSeparator + words } ?? words
    }

    public enum Change: Equatable, Sendable {
        case unchanged, added(String), replaced
    }

    /// A transcript can grow after the command has already started. A
    /// punctuation mark or a particle can be part of the requested value.
    static func literal(_ value: String) -> Bool {
        SpeechLexicon.containsLiteral(value)
    }

    static func trailingOnly(_ value: String, after prefix: String) -> Bool {
        guard !prefix.isEmpty, value.hasPrefix(prefix), !literal(prefix) else { return false }
        return SpeechLexicon.trailingSpeech(value.dropFirst(prefix.count), after: prefix)
            || SpokenContinuation.finishesPredicate(value, after:prefix)
    }

    /// An expanding utterance can keep its running task. Explicit reversals,
    /// ASR rewrites and changes to dictated literals still withdraw the draft.
    public static func continues(_ words: String, after prefix: String) -> Bool {
        guard !prefix.isEmpty, words.hasPrefix(prefix), words != prefix, !literal(prefix),
              !ConversationCue.cutsLiveInput(words, since:prefix),
              !ConversationCue.hasReplacement(words) else { return false }
        let suffix = String(words.dropFirst(prefix.count)).trimmingCharacters(in: separators)
        let extra = removingLink(suffix) ?? suffix
        return !isCorrection(extra) && !isNewDirective(extra)
    }

    private static let separators = CharacterSet.whitespacesAndNewlines.union(SpeechLexicon.edge)

    /// Keep the byte offset of the microphone spelling. Removing both
    /// ends here makes the first clause cease to be a prefix whenever the
    /// provider emits whitespace or punctuation with its first token.
    static func rawHead(_ text:Substring) -> String {
        var head = text
        while let last = head.last, last.isWhitespace || SpeechLexicon.separators.contains(last) {
            head = head.dropLast()
        }
        return String(head)
    }

    // A packet may end inside a conjunction. This alone establishes no
    // boundary and never permits dispatch.
    static func waitingForLink(after head: String, in words: String) -> Bool {
        guard words.utf8.starts(with:head.utf8) else { return false }
        let rest = String(words.dropFirst(head.count)).trimmingCharacters(in:separators)
        return !rest.isEmpty && !SpeechLexicon.links.contains(rest) &&
            SpeechLexicon.links.contains { $0.hasPrefix(rest) }
    }

    /// A sequence marker can close the first clause *before* the second
    /// clause is actionable. Keep compare() strict for appending real work.
    static func separatedStep(in words: String) -> String? {
        guard words.rangeOfCharacter(from: .newlines) == nil,
              SpeechLexicon.links.contains(where: { $0.count > 1 && words.contains($0) })
        else { return nil }
        let syntax = SpeechSyntax(words)
        guard let end = syntax.firstLink, !syntax.negative, !syntax.replacement,
              !syntax.reported, !syntax.incompleteQuote, syntax.brake == nil else { return nil }
        let head = rawHead(words[..<end])
        guard !head.isEmpty, !LiveOpening.unfinished(head), !SpokenContinuation.needsObject(head),
              !SpokenContinuation.preamble(head), !literal(head), !Boundary.sensitive(words),
              !LocalIntent.isAsideOrRefusal(words), !words.hasAny(["？", "?", "假设", "如果", "比如", "例如"]),
              continues(words, after:head), ConversationCue.recognize(head) == nil else { return nil }
        return head
    }

    /// A pause can precede an explanation or a correction. When the tail
    /// hasn't been assessed, require a real connector or a second command
    /// head. A comma by itself is not evidence for early dispatch.
    static func permitsLateOpening(_ prefix:String, in words:String) -> Bool {
        guard continues(words,after:prefix), !words.hasAny(["?","？"]),
              !LocalIntent.isAsideOrRefusal(words), !Boundary.sensitive(words) else { return false }
        if let head = separatedStep(in:words) {
            return head.utf8.elementsEqual(rawHead(prefix[...]).utf8)
        }
        guard case .added(let tail) = compare(words,after:prefix),
              SpeechAct(tail) == .request,
              SpeechLexicon.command.begins(SpokenContinuation.afterLead(tail)) else { return false }
        return true
    }

    static func ownsStep(_ prefix: String, in words: String) -> Bool {
        guard continues(words,after:prefix) else { return false }
        switch compare(words,after:prefix) {
        case .added: return true
        case .replaced: return false
        case .unchanged:
            guard let head = separatedStep(in:words) else { return false }
            return rawHead(prefix[...]).utf8.elementsEqual(head.utf8)
        }
    }

    static func firstBeforeFragment(_ words: String) -> String? {
        guard let first = separatedStep(in:words) else { return nil }
        switch compare(words, after:first) {
        case .unchanged: return first
        case .added(let more):
            if SpokenContinuation.needsObject(more) || SpokenContinuation.preamble(more) { return first }
            // A named location plus an unfinished search verb cannot
            // supply a query. Keep this rule identical on both routes.
            let site = SpokenContinuation.afterLead(more)
            guard !site.hasAny(["或者","还是","如果","取消","不要","先别","例如","比如"]),
                  site.captures(#"(?:在|从)(?:[^,，。；;!?！？]{0,36}?)(?:网站|页面|网页|这里|站内|搜索框|搜索栏)(?:里|中|上)?(?:帮我)?(?:查|找|搜|搜索|搜索一|查找|搜索一下)"#) != nil else { return nil }
            return first
        case .replaced: return nil
        }
    }

    private static func removingLink(_ value: String) -> String? {
        guard let match = SpeechLexicon.link.match(value[...]),
              match.word != "再" || !value.hasPrefix("再见") else { return nil }
        return value[match.word.endIndex...].trimmingCharacters(in: separators)
    }

    /// A turn extension cannot supply consent, resume a paused task or
    /// silently select a different task. Those have their own admission.
    private static func isNewDirective(_ words: String) -> Bool {
        guard !words.isEmpty else { return false }
        if let cue = ConversationCue.recognize(words) { return cue != .dismiss && cue != .recall }
        return TaskChange.parse(words, spoken: true) != nil ||
            (words.hasAny(["任务", "切回", "接着做", "返回", "回到"]) && TaskReference.parse(words) != nil)
    }

    public func compare(_ words: String) -> Change {
        Self.compare(words, after:spoken)
    }

    static func compare(_ words: String, after spoken: String) -> Change {
        if words == spoken || Self.trailingOnly(words,after:spoken) { return .unchanged }
        // Unquoted dictation owns the rest of its clause, including a
        // spoken connector. A closed quotation can precede a second step.
        if Self.literal(spoken) {
            guard words.hasPrefix(spoken), SpeechSyntax(words, collectClauses: true).hasFollowup,
                  let tail = removingLink(String(words.dropFirst(spoken.count)).trimmingCharacters(in: separators)),
                  !isCorrection(tail), !isNewDirective(tail) else { return .replaced }
            return LiveOpening.unfinished(tail) ? .unchanged : .added(tail)
        }
        func spokenClause(_ value: String) -> String {
            let trimmed = value.trimmingCharacters(in:separators)
            // Apple Dictation can insert a space or swap comma styles at
            // a clause boundary. Leave quoted text, numbers and queries alone.
            guard !Self.literal(trimmed) else { return trimmed }
            return trimmed.replacingOccurrences(of: #"\s*[,，]\s*(?=然后|之后|接着|并且|并|再帮我|顺便|同时)"#,
                                                with:"", options:.regularExpression)
        }
        let prior = spokenClause(spoken)
        let latest = spokenClause(words)
        guard !prior.isEmpty, latest.hasPrefix(prior) else { return .replaced }
        let leftover = String(latest.dropFirst(prior.count))
        let extra = leftover.trimmingCharacters(in:separators)
        if extra.isEmpty || !Self.literal(prior) && ["好吗","可以吗","一下"].contains(extra) {
            return .unchanged
        }
        if Self.isCorrection(extra) || isNewDirective(extra) { return .replaced }
        if SpeechEnvelope.courtesy(extra,head:prior) { return .unchanged }
        // A last spoken particle can have its own scoring event. It does
        // not replace an operation in flight. Keep literal payloads exact.
        if ["吧","呀","啊","嘛"].contains(extra), !Self.literal(prior),
           !prior.hasAny(["搜","查询","查找","输入","填写","写","发送","命名","叫做","名为","「","“","‘","《","【","\"","'"]),
           !Boundary.sensitive(prior), !SpokenContinuation.needsObject(prior),
           SpokenContinuation.afterLead(prior).hasPrefix("把") || SpeechLexicon.command.begins(SpokenContinuation.afterLead(prior)) {
            return .unchanged
        }
        if ScreenReference.repeatsDrawingVerb(words,after:spoken) { return .unchanged }
        if spokenSelectionEcho(extra,after:prior) { return .unchanged }
        if leftover.first.map({ "，,".contains($0) }) == true,
           !extra.hasAny(["，",","]), SpokenContinuation.describesPriorNoun(words) {
            return .unchanged
        }
        if ["并", "并且", "然", "然后", "接着", "再帮", "再帮我"].contains(extra) { return .unchanged }
        // Only remove a prefix when there is an actual clause boundary.
        // e.g. 搜索苹果 -> 搜索苹果手机 changes the search terms.
        if let rest = removingLink(extra) {
            if Self.isCorrection(rest) || isNewDirective(rest) { return .replaced }
            guard !LiveOpening.unfinished(rest) else { return .unchanged }
            return .added(rest)
        }
        // Speech recognition often omits punctuation between an application
        // launch and a second verb. A bare search term can still be revised.
        let launch = prior.normalized.captures(#"(?:好|ok|请|你|给我|麻烦|帮我|先|再|现在){0,8}(?:打开|启动|切到|切换到).{1,60}"#) != nil
        let anotherVerb = extra.normalized.captures(#"(?:去|帮我|给我|请|顺手){0,3}(?:查|搜|找|看看|点击|点开|输入|选择|查看|打开).{0,240}"#) != nil
        if (launch && anotherVerb) || leftover.first.map({ "，,。；;".contains($0) }) == true {
            return LiveOpening.unfinished(extra) ? .unchanged : .added(extra)
        }
        return .replaced
    }

    // A sentence may reach the selector before the comparative's nominal
    // ending, then gain one or more spoken affirmations. A subsequent noun
    // or verb still changes the goal. Never normalise dictated text here.
    private static func spokenSelectionEcho(_ extra:String, after prior:String) -> Bool {
        guard extra.count <= 10, prior.count <= 160,
              extra.first == "的" || extra.first == "对",
              !prior.hasAny(["搜","查询","写","输入","发送","叫做","名为","「","“","如果","或者","?","？"]),
              !Self.literal(prior), !Boundary.sensitive(prior),
              SpokenContinuation.suppliesSelection(prior),
              let ending = prior.normalized.captures(#".*(?:最|更|比较)([^，,。;；]{1,12})"#)?[1],
              !ending.hasAny(["然后","并且","改成","重选","另外","别","不","再"]) else { return false }
        var tail = extra.normalized
        if tail.first == "的", !ending.hasSuffix("的") {
            tail = String(tail.dropFirst()).trimmingCharacters(in:separators)
        }
        return tail.isEmpty || tail.allSatisfy { $0 == "对" }
    }

    /// An explicit sequence marker can link a *newly admitted* utterance
    /// back to the recently completed task. A task switch always takes priority.
    public static func linkedClause(_ words:String) -> String? {
        let text = words.trimmingCharacters(in: separators)
        guard let clause = removingLink(text),
              !ConversationCue.hasReplacement(text), !Boundary.sensitive(text),
              !LocalIntent.isAsideOrRefusal(text), TaskChange.parse(clause, spoken: true) == nil else { return nil }
        guard !LiveOpening.unfinished(clause), !isCorrection(clause), !SpokenContinuation.needsObject(clause),
              ConversationCue.recognize(clause) == nil, TaskReference.parse(clause) == nil,
              !LocalIntent.isAsideOrRefusal(clause) else { return nil }
        return clause
    }

    static func hasFollowup(_ words: String) -> Bool {
        SpeechSyntax(words, collectClauses: true).hasFollowup
    }

    static func isCorrection(_ text: String) -> Bool {
        SpeechLexicon.corrections.begins(text.normalized)
    }
}

/// Full goals, not suffix commands. A useful early response and a receipt for
/// real input have different positions in the same conversation. Keep these
/// cursors on the Trip so a competing request or a parked task cannot move them.
struct SpeechCoverage: Sendable {
    private var read = ""
    private(set) var acted = ""
    var observedNavigation: String?
    private(set) var launched:String?
    private var atStep = 0

    // Tentative spelling is owned by DuplexConversation. A Trip only
    // remembers how far it has grown, never unadmitted words in its journal.
    private var draft: (turn:Int, length:Int)?
    private var adoptedStep = 0

    mutating func hearing(_ value:String, turn:Int, admitted:String) {
        guard turn > 0, turn >= (draft?.turn ?? 0), !value.isEmpty,
              value.count <= LiveOperator.speechLimit, !Boundary.sensitive(value) else { return }
        draft = (turn,value.hasPrefix(admitted) ? value.count : admitted.count + value.count)
    }
    mutating func settle() { draft = nil }

    mutating func accepted(_ goal:String, steps:Int = 0) {
        // An older, shorter prefix cannot advance the adopted reply past a
        // newer one. A genuine correction starts from its own spelling.
        if read.hasPrefix(goal), read != goal, steps <= adoptedStep { return }
        read = goal
        adoptedStep = steps
    }

    mutating func delivered(_ goal:String, step:Int, launching app:String? = nil) {
        acted = goal
        launched = step == 1 ? app : nil
        atStep = step
    }

    func change(for goal:String, excluding prefix:String = "") -> [String:Any]? {
        guard goal.utf8.starts(with:prefix.utf8) else { return nil }
        let offset = prefix.count
        let previous = read.isEmpty ? acted : read
        guard !previous.isEmpty || draft != nil else { return nil }
        var result:[String:Any] = ["lastInputStep":atStep, "adoptedAtStep":adoptedStep,
            "heardThrough":max(goal.count,draft?.length ?? 0) - offset, "admittedThrough":goal.count - offset]
        func note(_ old:String, _ name:String) {
            guard !old.isEmpty else { return }
            if goal.hasPrefix(old), old.count >= offset {
                result[name] = old.count - offset
            } else {
                result["revised"] = true
            }
        }
        note(read,"readThrough")
        note(acted,"inputThrough")
        // Distinguish what a model has seen from what has actually been
        // sent. The observed effect of the latter is reported separately.
        if !acted.isEmpty, goal.hasPrefix(acted), acted.count >= offset {
            result["afterInput"] = String(goal.dropFirst(acted.count).prefix(480))
        }
        if let draft, draft.length > goal.count {
            result["awaitingSpeech"] = true
            result["turn"] = draft.turn
        }
        if previous.count >= offset, previous != goal, goal.hasPrefix(previous) {
            let tail = goal.dropFirst(previous.count)
            if tail.count <= 640 { result["added"] = String(tail) }
        }
        return result
    }
}
