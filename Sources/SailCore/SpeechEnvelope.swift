import Foundation

/// One timeline per microphone turn. A background verdict retires a decision,
/// never the media cursor. Raw speech stays local and is not a command.
struct SpeechEnvelope {
    private(set) var turn = 0
    private(set) var revision = 0
    private(set) var raw = ""
    private(set) var mediaEnd:Int?
    private(set) var accepted = ""
    private var owner:UUID?
    private var valid = false
    private var admittedAt:ContinuousClock.Instant?
    private var latestAt:ContinuousClock.Instant?
    private var mayRefine = false

    mutating func append(turn:Int, revision:Int, delta:String, end:Int?, at now:ContinuousClock.Instant) {
        if self.turn != turn { self = SpeechEnvelope(); self.turn = turn }
        guard revision > self.revision else { return }
        self.revision = revision
        raw = String((raw + delta).suffix(LiveOperator.speechLimit))
        mediaEnd = end ?? mediaEnd
        latestAt = now
    }

    mutating func admit(_ spelling:String, owner:UUID?) {
        self.owner = owner
        accepted = spelling
        valid = true
        admittedAt = latestAt
        mayRefine = !spelling.isEmpty && !LiveRevision.literal(spelling) &&
            !Boundary.sensitive(spelling) && !LocalIntent.isAsideOrRefusal(spelling)
    }

    mutating func synchronize(task:UUID?, phase:TravelPhase, enabled:Bool) {
        guard valid else { return }
        if !enabled || [.paused,.stopped,.failed,.approval,.guiding].contains(phase) {
            retire()
        } else if owner == nil && phase.active {
            owner = task
        } else if owner != task { retire() }
    }
    mutating func retire() {
        owner = nil
        valid = false
        mayRefine = false
        accepted = ""
        admittedAt = nil
    }

    /// Only a scored modifier of an already directed object may borrow its
    /// predicate. Separate verbs, conditions, negation and literal input do not.
    func supplement(_ words:String, signal:LiveDecision.Speech, progress:SpeechDecision.Progress,
                    now:ContinuousClock.Instant) -> Bool {
        guard valid, mayRefine, let owner, owner == progress.task, let admittedAt,
              admittedAt.duration(to:now) < LiveOperator.chatterLifetime,
              signal.vocabulary == .current, signal.stage == .ready || signal.stage == .needsPlan,
              signal.scores.addressed >= SpeechDecision.audienceFloor, signal.scores.actionable > 0,
              words.hasPrefix(accepted), words != accepted, raw.hasSuffix(words),
              !Boundary.sensitive(words), !LiveRevision.literal(words), SpeechAct(words) == .request,
              LiveRevision.continues(words,after:accepted), !SpokenContinuation.needsObject(words) else { return false }
        let tail = String(words.dropFirst(accepted.count)).normalized.trimmingCharacters(in:SpeechLexicon.edge)
        if Self.courtesy(tail,head:accepted) { return true }
        guard (1...64).contains(tail.count), !tail.hasAny(["如果","除非","或者","还是","除了","先别","不要","取消","等等"]),
              !tail.hasAny(SpeechLexicon.links), !tail.hasAny(SpeechLexicon.commands),
              !tail.hasAny(["，",",","。","；",";","?","？"]), !ConversationCue.cutsLiveInput(tail),
              !SpokenContinuation.preamble(tail), !tail.hasSuffix("的") else { return false }
        return Self.qualifies(tail,head:accepted)
    }

    // A closing question can repeat the same predicate without adding an
    // object. Do not swallow a new verb or a constraint inside that question.
    static func courtesy(_ tail:String, head:String) -> Bool {
        guard !LiveRevision.literal(head), !Boundary.sensitive(head), tail.count <= 32,
              let parts = tail.normalized.trimmingCharacters(in:SpeechLexicon.edge).captures(
                #"(?:请问)?(?:你)?(?:可以|能不能|能|可不可以|方便)(?:给我|帮我)?(搜|搜索|找|查|查找|看|看看|圈|标|比较|对比|检查)?(?:一下)?(?:吗|么|吧|嘛)"#) else { return false }
        if parts[1].isEmpty { return true }
        let lookup = ["搜","搜索","找","查","查找"]
        return lookup.contains(parts[1]) ? head.hasAny(lookup) : head.contains(parts[1])
    }

    static func qualifies(_ tail:String, head:String) -> Bool {
        let information = head.hasAny(["搜","查找","查一下","找出","筛选","比较","对比","选出","圈出","标出","定位","看看","查看"])
        guard information, !head.hasAny(["删除","关闭","付款","发送","提交","转账","下单","下载","输入","填写","粘贴"]) else { return false }
        return (tail.hasPrefix("的") && tail.count > 1) || head.hasSuffix("的")
            || (tail.first?.isNumber == true && head.last?.isNumber == true)
    }

    // Tolerate arbitrary splitting of conjunctions and filler syllables. Every
    // character must be accounted for. This cannot capture a noun or action.
    static func linking(_ raw:String) -> Bool {
        guard (1...64).contains(raw.count) else { return false }
        var rest = raw.normalized.trimmingCharacters(in:SpeechLexicon.edge)[...]
        var linked = false
        while !rest.isEmpty {
            if let match = transitions.match(rest) {
                rest = rest[match.word.endIndex...]
                linked = true
            } else if let filler = padding.match(rest) {
                rest = rest[filler.word.endIndex...]
            } else {
                return bridges.contains { $0.hasPrefix(rest) }
            }
        }
        return linked
    }
    private static let bridges = SpeechLexicon.links + ["下一步","下一件事","还有","接下来要","紧接下来"]
    private static let transitions = SpeechIndex([(true,bridges)])
    private static let padding = SpeechIndex([(true,["对","好","好的","ok","就是","是","我想要","我想","我","要","先","去","请","请你","帮我","那","你","现在","呢","嗯","呃","那个","，",",","。"])])
}
