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
    var admittedOwner:UUID? { valid ? owner : nil }
    private var valid = false
    private var admittedAt:ContinuousClock.Instant?
    private var latestAt:ContinuousClock.Instant?
    private var mayRefine = false

    // Byte ranges refer to the original microphone stream, never the
    // normalized or accepted spelling. Keep only the live association window.
    struct Fragment {
        let source:String?
        let revision:Int
        let previous:Int
        let startMS:Int?
        let endMS:Int?
        let bytes:Range<Int>
        let arrived:ContinuousClock.Instant
        let formatting:Bool
        var assessedThrough:Int?
        var stage:LiveDecision.Stage?
    }
    private(set) var fragments:[Fragment] = []
    private var totalBytes = 0
    private var continuous = true
    var intact: Bool { validIDs && !missingSource && continuous && raw.utf8.count == totalBytes }
    var contentEnd: Fragment? { fragments.last(where: { !$0.formatting }) }
    func fragment(_ source:String) -> Fragment? { fragments.last(where: { $0.source == source }) }
    static func separator(_ delta:String) -> Bool {
        !delta.isEmpty && delta.allSatisfy { ($0.isWhitespace && !$0.isNewline) || "，,。！？!?、；;".contains($0) }
    }

    static func displayTail(_ full:String, after prefix:String) -> Bool {
        guard !prefix.isEmpty, full.utf8.starts(with:prefix.utf8),
              let suffix = String(bytes:full.utf8.dropFirst(prefix.utf8.count),encoding:.utf8) else { return false }
        return separator(suffix)
    }

    // Absolute offsets into this turn. Never find a request by fuzzy suffix
    // matching. Only a rejected, non-executable salutation can advance start.
    private var startByte = 0
    private var addressJoin:Range<Int>?
    private var sourceIDs = Set<String>()
    private var validIDs = true

    var effectiveBytes:Range<Int> { startByte..<totalBytes }

    /// An alternative lookup for application names only. Keep the exact
    /// microphone spelling for ownership, prompts, searches and text entry.
    struct ApplicationSpelling: Equatable, Sendable {
        fileprivate let original: String
        fileprivate let joined: String

        func lookup(in words: String) -> String? {
            let source = words.trimmed
            guard source.utf8.starts(with: original.utf8),
                  let rest = String(bytes: source.utf8.dropFirst(original.utf8.count), encoding: .utf8)
            else { return nil }
            return joined + rest
        }
    }

    var applicationSpelling: ApplicationSpelling? {
        guard intact, gap == nil, fragments.count >= 3 else { return nil }
        // A salutation split across deltas can leave a zero-length join.
        // Use the same active prefix as the transcript, never retired bytes.
        var offset = addressJoin?.upperBound ?? startByte
        let limit = addressJoin?.lowerBound ?? startByte
        guard startByte <= limit, limit <= offset, offset <= totalBytes,
              let prefix = bytes(startByte..<limit) else { return nil }
        var joined = prefix
        var changed = false
        for part in fragments where part.formatting && part.source != nil &&
            part.bytes.lowerBound > offset && part.bytes.upperBound < totalBytes {
            guard let space = bytes(part.bytes), !space.isEmpty,
                  space.allSatisfy({ $0.isWhitespace && !$0.isNewline }),
                  let left = bytes(offset..<part.bytes.lowerBound), left.last?.isLetter == true,
                  let next = raw.utf8.index(raw.utf8.startIndex,offsetBy:part.bytes.upperBound).samePosition(in:raw),
                  raw[next].isLetter else { continue }
            joined += left
            offset = part.bytes.upperBound
            changed = true
        }
        guard changed, let rest = bytes(offset..<totalBytes) else { return nil }
        return ApplicationSpelling(original:activeSpelling.trimmed,joined:(joined + rest).trimmed)
    }

    func coversCurrentSpelling(_ evidence:SpeechRequest, spoken:String) -> Bool {
        guard intact, addressJoin == nil, gap == nil, turn == evidence.turn,
              evidence.coverage.lowerBound == startByte, let end = contentEnd,
              evidence.coverage.upperBound >= end.bytes.upperBound,
              let covered = bytes(evidence.coverage), !spoken.trimmed.isEmpty else { return false }
        return covered.trimmed.utf8.elementsEqual(spoken.trimmed.utf8)
    }

    // Local dictation may still include a prefix retired by Live. Prove
    // exactly that prefix, without adding rejected words to the request.
    func matchesDiscardedPrefix(_ prefix:String, for evidence:SpeechRequest, spoken:String) -> Bool {
        guard startByte > 0, coversCurrentSpelling(evidence,spoken:spoken),
              !prefix.isEmpty, let skipped = bytes(0..<startByte) else { return false }
        return skipped.filter { !$0.isWhitespace && !$0.isPunctuation }.lowercased() == prefix.lowercased()
    }

    private func bytes(_ part:Range<Int>) -> String? {
        let base = totalBytes - raw.utf8.count
        guard part.lowerBound >= base, part.upperBound <= totalBytes else { return nil }
        return String(bytes:raw.utf8.dropFirst(part.lowerBound-base).prefix(part.count),encoding:.utf8)
    }

    var activeSpelling: String {
        guard let cut = addressJoin, cut.lowerBound >= startByte, cut.upperBound <= totalBytes,
              let prefix = bytes(startByte..<cut.lowerBound), let suffix = bytes(cut.upperBound..<totalBytes)
        else { return bytes(effectiveBytes) ?? "" }
        return prefix + suffix
    }

    // The model supplied a role only. Resolve a single installed label
    // spanning entire keyed transcript fragments at the end of this turn.
    // No substring extraction inside a fragment or synthesized argument.
    func terminalApplication(in names:Set<String>) -> String? {
        guard intact, gap == nil, !names.isEmpty, !fragments.isEmpty,
              contentEnd?.source != nil, !activeSpelling.contains(where:\.isNewline) else { return nil }
        let source = activeSpelling.trimmed
        let lower = addressJoin?.upperBound ?? startByte
        var match:String?
        for fragment in fragments.reversed() {
            let start = fragment.bytes.lowerBound
            guard start >= lower, fragment.source != nil else { break }
            guard !fragment.formatting, let text = bytes(start..<totalBytes) else { continue }
            let label = text.trimmed
            guard names.contains(label.normalized), source.hasSuffix(label),
                  Boundary.permitsAppName(label) else { continue }
            let preceding = String(source.dropLast(label.count)).normalized
            guard match == nil, !preceding.isEmpty, !names.contains(where:{ !$0.isEmpty && preceding.contains($0) })
            else { return nil }
            match = label
        }
        return match
    }
    // Trim only a separately rejected address, never a parameter. A split
    // address can bridge formatting packets but not a change of speaker.
    mutating func joinSplitAddress(delta:String, start:Int?) {
        guard accepted.isEmpty, addressJoin == nil, !Self.separator(delta),
              let prior = contentEnd, prior.stage == .background, let end = prior.endMS, let start,
              let part = bytes(startByte..<prior.bytes.upperBound),
              let prefix = SpokenContinuation.requestPrefix(part) else { return }
        let rest = delta.drop(while:Self.isSpacing)
        guard SpokenContinuation.completesRequestPrefix(prefix,with:String(rest),gap:start-end) else {
            if !ConversationCue.cutsLiveInput(part), !SpeechSyntax(part).negative { startByte = totalBytes }
            return
        }
        let lower = prior.bytes.upperBound - prefix.utf8.count
        guard lower >= startByte, bytes(lower..<prior.bytes.upperBound) == prefix else { return }
        startByte = lower
        addressJoin = prior.bytes.upperBound..<(totalBytes + delta.utf8.count - rest.utf8.count)
    }
    mutating func excludeGreeting(_ draft:String, retaining prefix:String?) {
        guard accepted.isEmpty, gap == nil, addressJoin == nil,
              let span = bytes(effectiveBytes), span.utf8.elementsEqual(draft.utf8),
              !LiveRevision.literal(span), !ConversationCue.cutsLiveInput(span),
              !Boundary.sensitive(span) else { return }
        if let prefix, span.utf8.suffix(prefix.utf8.count).elementsEqual(prefix.utf8) {
            startByte = totalBytes - prefix.utf8.count
        } else if SpokenContinuation.preamble(span) {
            startByte = totalBytes
        }
    }

    // Rejoin only the split neutral form. The query, application alias,
    // punctuation after the address and original media cursor stay intact.
    mutating func joinAddress(_ prefix:String, delta:String, gap:Int?) -> String? {
        let rest = delta.drop(while:Self.isSpacing)
        guard let span = bytes(effectiveBytes), span.utf8.starts(with:prefix.utf8),
              span.dropFirst(prefix.count).allSatisfy(Self.isSpacing),
              SpokenContinuation.completesRequestPrefix(prefix,with:String(rest),gap:gap) else { return nil }
        let first = startByte + prefix.utf8.count
        addressJoin = first..<(totalBytes + delta.utf8.count - rest.utf8.count)
        return String(rest)
    }

    static func isSpacing(_ c:Character) -> Bool {
        (c.isWhitespace && !c.isNewline) || SpeechLexicon.separators.contains(c)
    }

    func coversActive(_ spelling:String) -> Bool {
        guard validIDs, !missingSource, gap == nil, !spelling.trimmed.isEmpty,
              let last = fragments.last, last.revision == revision, last.bytes.upperBound == totalBytes,
              let original = bytes(effectiveBytes) else { return false }
        if let join = addressJoin {
            guard startByte <= join.lowerBound, join.upperBound <= totalBytes,
                  let a = bytes(startByte..<join.lowerBound), let b = bytes(join.upperBound..<totalBytes)
            else { return false }
            return (a+b).trimmed.utf8.elementsEqual(spelling.trimmed.utf8)
        }
        return original.trimmed.utf8.elementsEqual(spelling.trimmed.utf8)
    }
    private(set) var missingSource = false

    mutating func append(turn:Int, revision:Int, delta:String, end:Int?, at now:ContinuousClock.Instant,
                         source:String? = nil, start:Int? = nil, sameCapture:Bool = false) {
        if self.turn != turn { self = SpeechEnvelope(); self.turn = turn }
        guard revision > self.revision else { return }
        let formatting = Self.separator(delta)
        if revision != self.revision + 1 { continuous = false }
        if !sameCapture, let start, let mediaEnd, start - mediaEnd > SpeechRechecks.quietMS { continuous = false }
        if source == nil && !formatting {
            missingSource = true
        }
        if let source, source.isEmpty || sourceIDs.count >= LiveOperator.speechLimit ||
            !sourceIDs.insert(source).inserted { validIDs = false }
        let endByte = totalBytes + delta.utf8.count
        if fragments.count == 256 { fragments.removeFirst() }
        fragments.append(Fragment(source:source,revision:revision,previous:self.revision,
                                  startMS:start,endMS:end,bytes:totalBytes..<endByte,
                                  arrived:now,formatting:formatting))
        totalBytes = endByte
        self.revision = revision
        raw = String((raw + delta).suffix(LiveOperator.speechLimit))
        mediaEnd = end ?? mediaEnd
        latestAt = now
    }

    /// A background verdict on an incomplete address may arrive after
    /// the complement. Only the next, timestamped delta can complete it.
    /// The resulting words still require their own current verdict.
    func completesAddress(head: String, revision: Int, spelling: String) -> Bool {
        guard let prefix = SpokenContinuation.requestPrefix(head),
              let index = fragments.lastIndex(where: { $0.revision == revision }),
              let end = fragments[index].endMS, end >= 0, spelling.hasPrefix(head) else { return false }
        var previous = revision
        for fragment in fragments.dropFirst(index + 1) {
            guard fragment.previous == previous, fragment.source != nil,
                  let start = fragment.startMS, start >= end, start - end <= 250,
                  let delta = bytes(fragment.bytes) else { return false }
            let rest = delta.drop(while:Self.isSpacing)
            if !rest.isEmpty {
                return SpokenContinuation.completesRequestPrefix(prefix,with:String(rest),gap:start-end)
            }
            previous = fragment.revision
        }
        return false
    }

    mutating func assessed(_ source:String, signal:LiveDecision.Speech?) {
        guard let i = fragments.lastIndex(where:{ $0.source == source }),
              fragments[i].assessedThrough == nil else { return }
        let through = fragments[i].bytes.upperBound
        fragments[i].assessedThrough = through
        fragments[i].stage = signal?.stage
    }

    // A negative stage in the middle of an object is a hole in the
    // authorization, not a deletion from the transcript. No handoff, pause
    // or preliminary look can cross it. Keep just the bounds and owner.
    private struct Gap {
        let head:String
        let first:Int
        var through:Int
        let owner:SpeechDecision.Progress
        let began:ContinuousClock.Instant
        var eligible:Bool
    }
    private var gap:Gap?
    var awaitingCoverage:Bool { gap != nil }

    mutating func withhold(after head:String, through revision:Int, progress:SpeechDecision.Progress,
                           signal:LiveDecision.Speech?, now:ContinuousClock.Instant) {
        let addressed = signal?.stage == .background && (signal?.scores.addressed ?? 0) >= 0.90
        if var open = gap {
            open.through = max(open.through,revision)
            open.eligible = open.eligible && addressed
            gap = open
        } else {
            gap = Gap(head:head,first:revision,through:revision,owner:progress,began:now,eligible:addressed)
        }
    }

    // The candidate can start after an already retired response. Map it
    // back to whole source events. No suffix search, normalization, holes,
    // or reuse of a verdict on a different byte range.
    private func covers(_ spelling:String, gap:Gap) -> Bool {
        let lower = totalBytes - spelling.utf8.count
        guard !missingSource, totalBytes == raw.utf8.count, lower >= 0,
              let first = fragments.firstIndex(where:{ $0.bytes.lowerBound == lower }),
              let held = fragments.first(where:{ $0.revision == gap.first }),
              held.bytes.lowerBound >= lower + gap.head.utf8.count,
              raw.utf8.dropFirst(lower).elementsEqual(spelling.utf8),
              lower == 0 || SpeechLexicon.acknowledgement(String(decoding:raw.utf8.prefix(lower),as:UTF8.self))
        else { return false }
        var ids = Set(fragments[..<first].compactMap(\.source))
        var previous:Fragment?
        for item in fragments[first...] {
            guard let source = item.source, !source.isEmpty, ids.insert(source).inserted,
                  let start = item.startMS, let end = item.endMS, start >= 0, end >= start,
                  item.revision == item.previous + 1 else { return false }
            if let previous {
                guard previous.revision == item.previous, previous.bytes.upperBound == item.bytes.lowerBound else { return false }
                guard let priorEnd = previous.endMS, start >= priorEnd,
                      start - priorEnd <= SpeechRechecks.quietMS else { return false }
            }
            previous = item
        }
        return true
    }

    mutating func confirm(_ spelling:String, source:String, signal:LiveDecision.Speech,
                          progress:SpeechDecision.Progress, now:ContinuousClock.Instant) -> Bool {
        guard let gap else { return true }
        guard ExecutionFeatures.reconnectSpeech, gap.eligible, gap.owner.task == progress.task, gap.owner.step <= progress.step,
              gap.began.duration(to:now) < LiveOperator.chatterLifetime, revision > gap.through,
              signal.vocabulary == .current, signal.stage == .ready || signal.stage == .needsPlan,
              signal.scores.addressed >= SpeechDecision.audienceFloor,
              signal.scores.actionable >= SpeechDecision.audienceFloor,
              let current = fragments.last, current.source == source, current.assessedThrough == totalBytes,
              current.stage == signal.stage, covers(spelling,gap:gap),
              spelling.utf8.starts(with:gap.head.utf8), !SpokenSubject.restrictedSpelling(spelling),
              !LiveRevision.literal(spelling), SpeechAct(spelling) == .request,
              !SpokenContinuation.needsObject(spelling),
              !LocalIntent.isAsideOrRefusal(spelling) else { return false }
        // The model can disambiguate an unfamiliar comparison field.
        // It cannot bridge an audio gap, grant input or change the scope.
        if signal.revision == .observation {
            guard accepted.isEmpty, signal.scores.addressed >= 0.90, signal.scores.actionable >= 0.90,
                  ViewRequirement.readOnlyComparison(spelling) else { return false }
            self.gap = nil
            return true
        }
        // The interrupted object may be the location *before* the verb.
        // Only an intact, directed query can close that span. Leave the
        // original spelling and the usual argument settling checks intact.
        if accepted.isEmpty, !gap.head.isEmpty, signal.scores.addressed >= 0.90,
           let held = fragments.first(where:{ $0.revision == gap.through }),
           let through = String(bytes:spelling.utf8.prefix(held.bytes.upperBound - (totalBytes - spelling.utf8.count)),encoding:.utf8),
           SpokenSubject.scopedLookup(spelling, covering:through) {
            self.gap = nil
            return true
        }
        // A delayed background result may arrive before any prefix was
        // admitted. The *new* verdict must independently cover a complete
        // single request. Keep other multi-clause gaps closed.
        if gap.head.isEmpty || SpeechSyntax.viewportClause(spelling) {
            guard accepted.isEmpty, signal.scores.addressed >= 0.90,
                  SpeechSyntax.viewportClause(spelling) || ViewRequirement.standaloneComparison(spelling) else { return false }
            self.gap = nil
            return true
        }
        let tail = String(spelling.dropFirst(gap.head.count)).normalized.trimmingCharacters(in:.punctuationCharacters.subtracting(CharacterSet(charactersIn:"%％")))
        let addition = String(decoding:raw.utf8.suffix(current.bytes.count),as:UTF8.self)
        guard (2...64).contains(tail.count), addition.contains(where:{ $0.isNumber || $0.isLetter }),
              !tail.hasAny(SpeechLexicon.links + SpeechLexicon.brakes),
              !tail.hasAny(["不","别","改","换","停","如果","假设","比如","或者","还是","说","删","发送","支付","购买","提交","授权","执行"]),
              tail.captures(#"[\p{Han}a-z0-9.％%]+"#) != nil else { return false }

        // A complete comparison must resolve both the missing noun and
        // its qualifier. Never promote an isolated verb such as 播放.
        let comparison = gap.head.hasAny(["哪","找出","圈","标出","比较","对比","选出","筛选","查看"]) &&
            tail.captures(#"(?:一?[个项条部张款家种]的?|的)?(?:播放量|观看量|浏览量|访问量|点击量|点赞数|点赞量|评论数|收藏量|转发量|弹幕数|价格|销量|评分|时长|数量|金额|收入|占比|增长率)(?:是|为)?(?:最|更)(?:高|低|多|少|长|短|大|小|贵|便宜)的?(?:那一?[个项条]|视频|产品|商品)?(?:呢|啊)?"#) != nil
        let quantity = gap.head.hasAny(["比较","圈","找出","标出","筛选","进度","音量","亮度"]) &&
            tail.captures(#"[0-9零一二三四五六七八九十百千两]+(?:[点.][0-9零一二三四五六七八九]+)?(?:万|亿|秒|分钟|小时|元|％|%)(?:以上|以下|的)?"#) != nil
        // An intermediate verdict cannot authorize the newer value. Recover
        // only with a newer keyed positive verdict, continuous audio, and
        // exactly one growing, previously directed retrieval argument.
        let lookup = SpokenSubject.unfinishedValue(spelling,in:raw,following:gap.head) &&
            !LiveRevision.hasFollowup(spelling) && !ConversationCue.hasReplacement(spelling)
        guard comparison || quantity || lookup else { return false }
        self.gap = nil
        return true
    }

    // Repair a rolled-back draft only inside one contiguous media span.
    // This supplies spelling, not a verdict. A later decision must still
    // own the complete new revision, including its final syllable.
    mutating func repeatedMotion(endingWith draft:String, progress:SpeechDecision.Progress) -> String? {
        guard !missingSource, accepted.isEmpty, let last = fragments.last,
              last.revision == revision, last.source != nil,
              let clause = SpeechSyntax.reiteratedMotion(raw) else { return nil }
        let start = totalBytes - clause.utf8.count
        let span = fragments.drop(while: { $0.bytes.upperBound <= start })
        guard let first = span.first, first.bytes.lowerBound <= start,
              span.allSatisfy({ $0.source != nil && $0.stage != .background }),
              zip(span,span.dropFirst()).allSatisfy({ a,b in
                  guard let end = a.endMS, let begin = b.startMS else { return false }
                  return b.revision == a.revision+1 && begin-end <= SpeechRechecks.quietMS
              }) else { return nil }
        if let gap {
            // A refusal in an explanation cannot be repaired by joining
            // text across it. A new, independent imperative may start
            // strictly *after* the refused span. Drop the entire head.
            guard gap.owner == progress, first.revision > gap.through,
                  last.revision > gap.through, first.startMS != nil, last.endMS != nil else { return nil }
            self.gap = nil
        } else {
            let rolledBack = clause.count > draft.trimmed.count && clause.hasSuffix(draft.trimmed)
            guard rolledBack || (coversActive(draft) &&
                SpeechSyntax.repeatsOpeningMotion(raw,suffix:clause)) else { return nil }
        }
        return clause.trimmed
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
        gap = nil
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
