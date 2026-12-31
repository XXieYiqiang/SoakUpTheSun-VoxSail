import Foundation

/// Ownership of a task, use of an earlier result, and visibility of the
/// drawing are separate decisions. A search can depend on an earlier result
/// even though its destination no longer needs the old on-screen circle.
struct RequestContinuity {
    enum Link { case usesResult, changesTarget, undecided }
    let link: Link
    let independent: Bool

    static func latest(_ goal: String) -> String {
        let last = goal.components(separatedBy: LiveRevision.additionSeparator).last ?? goal
        return (last.components(separatedBy: "\n补充意见 ").last ?? last).trimmed
    }

    // Whole clauses only. This matcher is also called while scanning a
    // correction, so it must not call the speech parser recursively.
    static func selectionModifier(_ words:String) -> Bool {
        guard (2...64).contains(words.count), !words.contains(where:\.isNewline) else { return false }
        let key = words.normalized.trimmingCharacters(in:SpeechLexicon.edge.union(CharacterSet(charactersIn:"？?")))
        let lead = #"(?:不对|不是这个|我说的是|我是说|说错了)?[,，]?(?:那|就|只|还是|请|你|再|帮我){0,3}"#
        let scope = #"(?:在|从|仅限|只看)?(?:当前的?|原来的?|刚才的?|这个|这|这一|本)?(?:综合排序|默认排序|原排序|排序|这一页|页面|网页|页|屏幕|屏|可见范围|可见结果|列表|搜索结果)(?:里面|里边|当中|里|上|中|内)?(?:找|看|比较|对比)?"#
        let query = #"(?:到底|究竟|具体|刚才)?(?:是|指的是)?哪一?[个项条张部行款家种](?:视频|结果|商品|产品|卡片|选项)?"#
        let rank = #"(?:改成|改为|换成|换为|要|找|选)?(?:最高|最低|最多|最少|最贵|最便宜|最早|最晚|最长|最短)的?(?:那一?[个项条])?"#
        return key.captures(lead + "(?:" + scope + "(?:[,，]?" + query + ")?|" + query + "|" + rank + ")(?:呢|吧|啊|呀)?") != nil
    }

    // A mark with its own noun starts a new selection. A bare drawing
    // request can attach to the immediately preceding comparison.
    static func refersToSelection(_ words:String) -> Bool {
        guard words.count <= 48, ScreenReference.requestsAnnotation(words) else { return false }
        return SpokenContinuation.afterLead(words).captures(
            #"(?:把|将)?(?:它|这个|那个|那一项|这一项)?(?:[圈框标](?:出来|出|起来|一下|上)|画圈|画框|高亮显示)(?:吧|啊|呀)?"#
        ) != nil
    }

    static func comparisonFollowUp(_ words:String, after previous:String) -> Bool {
        guard !previous.isEmpty, !Boundary.sensitive(previous), !LiveRevision.literal(words),
              selectionModifier(words) || PlanningFocus.urgency(words) || refersToSelection(words) else { return false }
        let clauses = previous.replacingOccurrences(of:"\n补充意见 ",with:LiveRevision.additionSeparator)
            .components(separatedBy:LiveRevision.additionSeparator)
        // Walk through refinements only. The first unrelated request ends
        // the association even if its words happen to repeat an old metric.
        for clause in clauses.reversed() {
            if selectionModifier(clause) || PlanningFocus.urgency(clause) { continue }
            guard !LiveRevision.literal(clause), !LocalIntent.isAsideOrRefusal(clause),
                  !clause.hasAny(["换个话题","换一个话题","另一个任务","另外一件事"]) else { return false }
            if ScreenReference.requestsAnnotation(clause) { return true }
            guard !clause.hasAny(["搜索一下","帮我搜","输入","发送","写入","下载","删除","关闭"]) else { return false }
            return clause.hasAny(["比较","对比","选出","找出","推荐","哪","排名","挑选"]) &&
                clause.hasAny(["最","更","排名","比较","对比","选出","挑选"])
        }
        return false
    }

    init(previous: String?, request: String) {
        let words = Self.latest(request)
        let key = words.normalized.trimmingCharacters(in: .punctuationCharacters)
        let prior = previous.map(Self.latest) ?? ""
        if SpokenSubject.locationOnly(words) != nil, let active = SpokenSubject.inRequest(prior),
           active.isLookup, !active.value.isEmpty, active.location == nil {
            link = .usesResult
            independent = false
            return
        }
        if key.isEmpty || SpokenContinuation.preamble(words) || ScreenReference.isIncomplete(words) {
            link = .undecided
            independent = false
            return
        }
        if LiveRevision.literal(words) && SpeechLexicon.dictation.contains(where: key.contains) {
            link = .undecided
            independent = false
            return
        }
        let cue = ConversationCue.recognize(words)
        let edit = VoiceMarkRequest(words) != nil || cue == .recall || cue == .dismiss ||
            key.hasAny(["刚才的圈","之前的圈","刚刚圈","圈里的","圈出的","圈出来的","上一个圈","原来的圈",
                        "保留标","留着","别清","不要清","不要去掉","别去掉","原来的标","刚才标","恢复标","画的箭头"]) ||
            (key.hasAny(["圈","框","标注","箭头","标记","文字","颜色","标签"]) &&
             key.hasAny(["移到","挪","改成","改为","改一下","变成","改红","改蓝","加粗","放大","缩小","换个颜色","删掉","擦掉","加字","加上","隐藏","移动","保留","去掉","清掉","调整"]))
        let switchTopic = key.hasAny(["换个话题","换一个话题","另一个任务","换个任务","换一个任务","另外一件事"])
        let changeSearch = key.hasAny(["重新搜索","换个关键词","改搜","改成搜","换成搜","换个搜索词"])
        let relative = key.hasAny(["它","前一个","这两个","这几个","刚才","之前那个","上一个","下一个","上面那个",
                                   "这里面","这其中","那几个","分别","相比","对比","也圈","再圈","也标","再标","还有呢","同样","继续","接着刚","这个呢","那个呢"]) ||
            ScreenReference.position(in: words) != nil ||
            key.range(of: #"(再|也|把|将|那|还有|看看|选|点|圈|标)(第[一二三四五六七八九十0-9]+|这个|那个|其中)"#, options: .regularExpression) != nil
        if switchTopic {
            link = edit ? .usesResult : .changesTarget
            independent = true
            return
        }
        if edit || (relative && !changeSearch) || Self.comparisonFollowUp(words,after:previous ?? "") {
            link = .usesResult
            independent = false
            return
        }
        // An explicit change of query replaces only the pending target.
        // The earlier receipts and the rest of this task still belong to it.
        if changeSearch {
            link = .changesTarget
            independent = false
            return
        }
        let before = Self.target(prior), after = Self.target(words)
        if !prior.isEmpty && (key == prior.normalized || key.hasPrefix(prior.normalized) ||
            (before != nil && before == after)) {
            link = .usesResult
            independent = false
            return
        }
        let linked = LiveRevision.linkedClause(words) != nil
        if let after {
            // Only two self-contained, non-overlapping requests can split an
            // active task automatically. "Then ..." remains in the same trip.
            let separate = before.map { !$0.sharesSubject(with: after) } ?? false
            // A launch followed by a search, or a search followed by a
            // comparison, is a pipeline. A different full search can be
            // parked separately even when both commands use the same verb.
            independent = separate && after.kind != .inspect && before?.kind == after.kind &&
                !linked && !LiveRevision.isCorrection(words)
            link = after.kind != .inspect || separate ? .changesTarget : before == nil ? .undecided : .usesResult
        } else {
            independent = false
            link = .undecided
        }
    }

    private struct Target: Equatable {
        enum Kind { case launch, search, inspect }
        let kind: Kind
        let subject: String
        func sharesSubject(with other: Target) -> Bool {
            if subject.contains(other.subject) || other.subject.contains(subject) { return true }
            func terms(_ text: String) -> Set<String> {
                let words = text.split { !$0.isASCII || (!$0.isLetter && !$0.isNumber) }
                var tokens = Set(words.filter { $0.count > 1 }.map(String.init))
                for (a, b) in zip(text, text.dropFirst()) where !a.isASCII && !b.isASCII && a.isLetter && b.isLetter {
                    tokens.insert(String([a, b]))
                }
                return tokens
            }
            return !terms(subject).isDisjoint(with: terms(other.subject))
        }
    }

    private static func target(_ words: String) -> Target? {
        guard (2...240).contains(words.count), !LiveRevision.literal(words), !Boundary.sensitive(words) else { return nil }
        if let single = clause(words) { return single }
        // Background and follow-up details can surround the main request.
        // Prefer the actual query over an app launch or a later inspection.
        let parts = words.components(separatedBy: CharacterSet(charactersIn: "，,。；;！？!?\n"))
        guard parts.count > 1 else { return nil }
        let requests = parts.compactMap { clause($0.trimmed) }
        return requests.last(where: { $0.kind == .search }) ?? requests.first
    }

    private static func clause(_ words: String) -> Target? {
        guard words.count >= 2 else { return nil }
        if let clause = BrowserClause(words) {
            return Target(kind: .search, subject: clause.query.normalized)
        }
        let key = words.normalized.trimmingCharacters(in: .punctuationCharacters)
        guard let m = key.captures(#"(?:ok|好的?|那|现在|然后|接着|再|请|麻烦|你|帮我|给我|可以|能不能|去|一下|[,，]){0,12}(打开|启动|切换到|进入|搜索|搜|查一下|查找|找出|找到|找|查看|圈出|指出|标出|定位)(?:一下)?([^,，。；;!?！？]{2,96})"#) else { return nil }
        let kind: Target.Kind
        switch m[1] {
        case "打开","启动","切换到","进入": kind = .launch
        case "搜索","搜","查一下": kind = .search
        default: kind = .inspect
        }
        return Target(kind: kind, subject: m[2])
    }
}

/// Applies before both streaming preview and final placement. The finding's
/// explanation stays in the task result even when no caption is displayed.
struct InkPresentation {
    let automatic: Bool
    let quiet: Bool
    let retain: Bool
    init(goal: String, automatic: Bool) {
        self.automatic = automatic
        guard automatic else { quiet = false; retain = true; return }
        // An answer to "write what?" belongs to the same instruction.
        // A distinct admitted speech turn gets a fresh presentation policy.
        let turn = goal.components(separatedBy: LiveRevision.additionSeparator).last ?? goal
        let last = RequestContinuity.latest(turn).normalized
        let text = last.hasAny(["圈","标","画","框","搜索","查找","找到","指出","定位","换个话题","打开"]) ? last : turn.normalized
        retain = text.hasAny(["固定","常驻","一直显示","别消失","不要消失","保留","不清掉","先留着","永久显示","keepthe","pinthis"])
        let noText = text.hasAny(["不用文字","不要文字","不加文字","不需要文字","不要写","只画圈","只圈","不要标签","不用标文字","nocaption","withouttext"])
        let requested = text.hasAny(["写上","写出","写下","注明","加上文字","加字","加文字","加个字","文字标注","文字说明",
                                     "添加标签","标上","标明","标注文字","加标签","贴标签","配字","贴文字","标上名字",
                                     "写在","加注释","加说明","标注上","画文字","加标题","labelthe","addtext","caption"]) ||
            (text.hasAny(["文字","标签","标题","说明","第几行"]) && text.hasAny(["画","标","改","换行","追加","插入","旁边","显示"]))
        quiet = noText || !requested
    }

    func visible(_ pins: [Pin]) -> [Pin] {
        guard !pins.isEmpty, quiet || !retain else { return pins }
        let shapes = quiet && pins.contains(where: { $0.attachedTo != nil })
            ? Set(pins.lazy.filter { $0.style != .label }.map(\.id)) : []
        return pins.compactMap { pin in
            var shape = pin
            if !retain && shape.lifetime == .pinned { shape.lifetime = .reading }
            guard quiet else { return shape }
            guard pin.style != .label else { return nil }
            shape.caption = ""
            shape.plate = nil
            if let parent = pin.attachedTo, !shapes.contains(parent) { shape.attachedTo = nil }
            return shape
        }
    }
}
