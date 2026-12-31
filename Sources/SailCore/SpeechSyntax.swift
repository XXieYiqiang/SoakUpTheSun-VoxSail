import Foundation

/// One pass over a transcription. Keep the source spans, not a rewritten
/// command: a button caption, quoted phrase and dictated value can each
/// contain the same tokens as a stop or a change of mind.
struct SpeechSyntax {
    private(set) var clauses: [String] = []
    private(set) var brake: Range<String.Index>?
    private(set) var replacement = false
    private(set) var revisedRequest: String?
    private(set) var changedQuantity = false
    private(set) var hasFollowup = false
    // Offset in the original spelling. An explicit sequence marker closes
    // the preceding step even when the following object has not arrived.
    private(set) var firstLink: String.Index?
    private(set) var incompleteQuote = false
    private(set) var reported = false
    private(set) var negative = false
    private(set) var literal = false

    private static let edges = "，,。；;、：:！!"
    private static let openers = ["麻烦你", "请你帮我", "请帮我", "帮我", "请你", "请", "please "]

    private static func content(_ s: Substring) -> Substring {
        s.drop(while: { $0.isWhitespace || edges.contains($0) })
    }

    /// Distinguish a predicate inside a request from a direction to the
    /// operator. Punctuation and a following imperative start a new clause.
    private static func describesState(_ before: Substring, _ after: Substring) -> Bool {
        let prefix = before.suffix(12)
        let context = prefix.split(whereSeparator: { edges.contains($0) }).last ?? ""
        guard !context.isEmpty else { return false }
        if ["是否","是不是","有没有","哪里","哪儿","哪一项","为什么","怎么会","会不会","能否","有无","哪个","哪些"]
            .contains(where: context.hasSuffix) { return true }
        if let next = after.first, "的吗呢么？?".contains(next),
           !openers.contains(where: context.hasSuffix) { return true }
        return false
    }

    private static func payload(_ text: String) -> String? {
        guard let rest = text.droppingOne(SpeechLexicon.dictation) else { return nil }
        return String(rest.drop(while: { $0.isWhitespace || "：:".contains($0) }))
    }

    private static func tidy(_ part: Substring) -> String {
        var text = String(content(part)).trimmed
        if let rest = text.droppingOne(openers) { text = rest }
        if let rest = text.droppingOne(["先", "再"]) { text = rest }
        if let payload = payload(text), payload.first.flatMap({ QuoteScanner.pairs[$0] }) == nil {
            return text
        }
        while let c = text.last, "，。！？,!?".contains(c) { text.removeLast() }
        text = text.trimmed
        // “输入「停止」两个字” describes the length of the value. Consume
        // only a matching count after a single, explicitly quoted value.
        if let payload = payload(text), let first = payload.first, let close = QuoteScanner.pairs[first],
           let end = payload.dropFirst().firstIndex(of: close) {
            let suffix = payload[payload.index(after: end)...].trimmingCharacters(in: .whitespaces)
            if suffix.hasSuffix("个字"), let count = Commands.count(String(suffix.dropLast(2))),
               count == payload[payload.index(after: payload.startIndex)..<end].count {
                return String(text.dropLast(suffix.count)).trimmed
            }
        }
        return text
    }

    // Full, bounded navigation clauses only. A bare direction can be
    // the beginning of an object name or an answer to a question.
    private static let motion = #"(滚动?|滑动?|翻)(?:一下|一点|一[页屏]|几行)?(?:吧|试试|看看)?"#
    private static func viewportMotion(_ text:String) -> (verb:String, direction:Int)? {
        let body = SpokenContinuation.afterLead(text)
        let key = body.droppingOne(["继续"]) ?? body
        let prefix = #"(?:(?:把|将)?(?:这个|当前|这块|这里)?(?:页面|列表|窗口|区域|内容)?)?(?:往|向)?([上下])"#
        guard let parts = key.captures(prefix + motion) else { return nil }
        return (parts[2], parts[1] == "上" ? 1 : -1)
    }

    static func viewportClause(_ text:String) -> Bool { viewportMotion(text) != nil }

    // A complete, unquantified request owns its direction. An observation
    // may locate a pane, but it cannot reverse the user's requested move.
    // Reuse the same contract at dispatch and at receipt verification.
    struct ViewportStep {
        private let direction: Int
        let hasContext: Bool
        let canFinish: Bool
        let repeated: Bool

        init?(_ text:String) {
            guard (2..<64).contains(text.count), !text.contains(where:\.isNewline),
                  !text.hasAny(["一页","一屏","几行","一直","连续","多次","如果","是否","能不能","？","?","我说"]),
                  !LiveRevision.literal(text), !Boundary.sensitive(text), !LocalIntent.isAsideOrRefusal(text)
            else { return nil }
            if let request = viewportMotion(text) {
                direction = request.direction
                hasContext = false
                canFinish = true
                repeated = false
                return
            }
            // A transcript boundary can leave a descriptive clause in
            // front of the gesture. Read direction from the final command
            // only. Never use the prefix as permission to start an action.
            let echo = reiteratedMotion(text)
            let tail: String
            if let echo {
                tail = echo
                direction = echo.contains("上") ? 1 : -1
            } else {
                guard let last = text.split(whereSeparator:{ edges.contains($0) }).last,
                      last.startIndex > text.startIndex, let move = viewportMotion(String(last)),
                      String(last).normalized.captures(#"(?:你|请你?|帮我|麻烦你)(?:再|先)?(?:向|往)[上下]"# + motion) != nil
                else { return nil }
                tail = String(text[last.startIndex...])
                direction = move.direction
            }
            repeated = echo != nil
            let prefix = String(text.dropLast(tail.count)).normalized.trimmingCharacters(in:SpeechLexicon.edge)
            hasContext = !prefix.isEmpty
            guard hasContext else { canFinish = true; return }
            guard SpeechAct(text) == .request, !prefix.hasAny(SpeechLexicon.commands),
                  !prefix.hasAny(SpeechLexicon.links + SpeechLexicon.brakes),
                  !prefix.hasAny(["不","别","滑","翻","往","向","假设","比如","例如","说","让","或","改","换","找","选","删","支付","提交","发给","发送"])
            else { return nil }
            // Direction may be known even when there is more work left.
            // Only an inert fragment can be closed by a movement receipt.
            canFinish = prefix.captures(#"[\p{Han}]{0,16}(?:呢|啊|呀|吧|嘛|了|的)"#) != nil &&
                !prefix.hasAny(["谁","哪","怎么","多少","什么","看","要","请","帮","把","到","能否","吗"]) &&
                ViewRequirement(prefix) == nil && MetricOrder(prefix) == nil
        }
        var defaultLines: Int { direction * 6 }
        func bounded(_ lines:Int) -> Int {
            // A small relative move should retain enough overlapping content
            // to verify displacement. Explicit distances use the normal parser.
            lines == 0 ? defaultLines : direction * Int(min(lines.magnitude,8))
        }
        func matches(_ lines:Int) -> Bool { direction == lines.signum() }
    }

    static func satisfiedByScroll(_ text:String, lines:Int) -> Bool {
        if let step = ViewportStep(text) { return step.canFinish && step.matches(lines) }
        return LiveCommand.parsedScrollLines(text) == lines
    }

    // Repeated predicates are often split after the direction or even
    // within the final particle. Require an explicit addressee, direction
    // and a matching verb. Never guess the missing half of a command.
    static func reiteratedMotion(_ input:String) -> String? {
        guard (5...96).contains(input.count),
              !input.hasAny(SpeechLexicon.brakes + ["别","不许","不想","不必","如果","假如","假设","比如","例如","举例","示范","这句话","这句","开玩笑","是否","能不能","？","?","说你","他说","她说","让你","输入","写入","复制","搜索","删除","打开","发给","提交","发送","点击","或者","还是","改成","换成","引号"]),
              !LiveRevision.literal(input), !Boundary.sensitive(input),
              !LocalIntent.isAsideOrRefusal(input) else { return nil }
        let parts = input.split(whereSeparator:{ edges.contains($0) })
        guard let last = parts.last else { return nil }
        let start = last.startIndex
        let prior = parts.dropLast().last?.startIndex ?? start
        for index in [start,prior] {
            // Return the original suffix. Media offsets are byte positions
            // and must never refer to the normalized command.
            let tail = String(input[index...])
            let key = SpeechLexicon.controlSpelling(tail).normalized.trimmingCharacters(in:SpeechLexicon.edge)
            guard let pair = key.captures(#"((?:你|请你?|帮我|麻烦你)(?:再|先)?(?:向|往)[上下]"# + motion + #")[,，]?"# + motion),
                  pair[2].first == pair[3].first else { continue }
            return tail
        }
        return nil
    }

    // When all deltas were directed, fold a repeated move only if the
    // earlier request is the same single move. Explanations in the middle
    // may not contain another direction, a sequence or an additional task.
    static func repeatsOpeningMotion(_ input:String, suffix:String) -> Bool {
        guard input.hasSuffix(suffix), input.count > suffix.count,
              !input.hasAny(["一页","一屏","几行","一直","连续","多次","两次","两遍"]) else { return false }
        let head = input.dropLast(suffix.count).split(whereSeparator:{ edges.contains($0) })
            .map { SpokenContinuation.afterLead(String($0)) }.filter { !$0.isEmpty }
        guard let first = head.first, let move = viewportMotion(first),
              move.direction == (suffix.contains("上") ? 1 : -1), head.count <= 2 else { return false }
        guard head.count == 2 else { return true }
        let explanation = head[1]
        return explanation.captures(#"(?:因为|可能|也许|估计|说不定|好像|感觉|我觉得)[\p{Han}a-z0-9]{1,24}"#) != nil &&
            !explanation.hasAny(SpeechLexicon.links + ["往","向","帮","请","滑","滚","翻","找","选","圈","再","然后","改","换","打开","关","按","点"])
    }

    static func viewportTail(_ text:String) -> Bool {
        guard !text.hasAny(SpeechLexicon.brakes + ["别","不许","如果","假如","举例","比如","例如","是否","能不能","？","?"]),
              !LiveRevision.literal(text), let part = text.split(whereSeparator:{ edges.contains($0) }).last else { return false }
        if viewportClause(String(part)) { return true }
        // An echoed verb can finish a directional clause. It cannot supply
        // a direction by itself or reach back across another object.
        guard let echo = SpokenContinuation.afterLead(String(part)).captures(motion)?[1],
              let prior = text[..<part.startIndex].split(whereSeparator:{ edges.contains($0) }).last,
              let priorMotion = viewportMotion(String(prior)) else { return false }
        return echo.first == priorMotion.verb.first
    }

    private static func completeReplacement(_ rest: Substring) -> Bool {
        var tail = content(rest)
        while let first = tail.first, "嗯哦诶哎".contains(first) {
            tail = content(tail.dropFirst())
        }
        guard !tail.isEmpty, !tail.hasPrefix("按钮"), tail.count <= LiveOperator.speechLimit else { return false }
        let value = String(tail).trimmingCharacters(in: SpeechLexicon.edge)
        guard ConversationCue.recognize(value) == nil, SpokenStepReview.answer(value) == nil,
              !SpeechLexicon.corrections.begins(value) || SpeechLexicon.changes.contains(where: value.hasPrefix),
              let action = SpeechLexicon.replacement.match(value[...]) else { return false }
        if ["换一个", "换一个吧", "重来", "读屏", "撤销", "重做", "回车", "全选", "复制", "粘贴", "保存"].contains(action.word) {
            return true
        }
        let object = content(value[action.word.endIndex...])
        guard !object.isEmpty else { return false }
        let name = String(object)
        return ConversationCue.recognize(name) != .approve && SpokenStepReview.answer(name) != .confirm
            && !SpeechLexicon.corrections.begins(name)
    }

    // A contrast inside a noun phrase must not revoke an operation. In a
    // separate clause after a command it can instead be a spoken restart.
    // A restart may hold the old operation, but grants no new operation.
    private static func restartsClause(_ before: Substring, _ after: Substring) -> Bool {
        guard after.first.map({ edges.contains($0) }) ?? true,
              let split = before.lastIndex(where: { edges.contains($0) }),
              SpokenContinuation.afterLead(String(before[before.index(after:split)...])).isEmpty else { return false }
        let previous = SpokenContinuation.afterLead(String(before[..<split]))
        guard SpeechLexicon.command.begins(previous) || previous.hasPrefix("把"),
              !previous.hasAny(["假如","假设","如果","比如","举例","为什么","是不是","是否","？","?"]) else { return false }
        return true
    }

    init(_ raw: String, collectClauses: Bool = false) {
        var start = raw.startIndex
        var index = start
        var quotes: [Character] = []
        var object: String.Index?
        var query = false
        var pendingLink = false
        var revisionEnd: String.Index?
        var waitingForClause = false
        var contrast = false
        var restartEnd: String.Index?
        var atBoundary = true

        func add(_ end: String.Index) {
            guard collectClauses, start < end else { return }
            let part = Self.tidy(raw[start..<end])
            guard !part.isEmpty else { return }
            if pendingLink { hasFollowup = true }
            clauses.append(part)
        }

        while index < raw.endIndex {
            let c = raw[index]
            let next = raw.index(after: index)
            if let close = quotes.last, c == close {
                quotes.removeLast()
                index = next
                continue
            }
            let apostrophe = c == "'" && index > raw.startIndex && raw[raw.index(before: index)].isASCII
                && raw[raw.index(before: index)].isLetter
            // Some live transcribers emit a closing smart quote first.
            // Match its partner only inside this span. Do not rewrite user text.
            if quotes.isEmpty, c == "”" || c == "’" && !apostrophe,
               index == raw.startIndex || c == "”" || raw[raw.index(before:index)].isWhitespace {
                quotes.append(c == "”" ? "“" : "‘")
                literal = true
                atBoundary = false
                index = next
                continue
            }
            if !apostrophe, let close = QuoteScanner.pairs[c] {
                quotes.append(close)
                literal = true
                atBoundary = false
                index = next
                continue
            }
            if !quotes.isEmpty {
                index = next
                continue
            }
            let tail = raw[index...]
            guard let token = SpeechLexicon.token.match(tail) else {
                if Self.edges.contains(c) {
                    atBoundary = true
                    object = nil
                    query = false
                    let following = Self.content(raw[next...])
                    if waitingForClause, SpeechLexicon.replacement.match(following) != nil {
                        revisionEnd = following.startIndex
                        waitingForClause = false
                    }
                    if index > start, "；;".contains(c) || SpeechLexicon.command.match(following) != nil {
                        add(index)
                        start = next
                        if following.hasPrefix("再") { pendingLink = !clauses.isEmpty }
                    }
                    index = following.startIndex
                    continue
                } else if !c.isWhitespace { atBoundary = false }
                index = next
                continue
            }
            let end = token.word.endIndex
            let following = Self.content(raw[end...])
            let before = raw[start..<index]
            let clauseStart = atBoundary || before.last.map({ "嗯哎诶哦".contains($0) }) == true
            let isObject: Bool
            if let object, object <= index {
                let modifier = raw[object..<index]
                isObject = modifier.isEmpty || modifier.allSatisfy(\.isWhitespace) ||
                    ["一下", "这个", "那个", "右边的", "左边的", "名为", "叫"].contains(modifier)
            } else { isObject = false }

            switch token.kind {
            case .dictate, .mention:
                // Unquoted dictation owns the entire suffix, including
                // commas, correction words and possible action verbs.
                if !isObject {
                    let quoted = following.first.flatMap { QuoteScanner.pairs[$0] } != nil
                    let standalone = ["粘贴", "复制"].contains(token.word) &&
                        (following.isEmpty || SpeechLexicon.link.match(following) != nil ||
                         (end < raw.endIndex && Self.edges.contains(raw[end])))
                    if !standalone {
                        literal = literal || token.kind == .dictate
                        reported = reported || token.kind == .mention
                        if !quoted {
                            index = raw.endIndex
                            continue
                        }
                    }
                }
            case .query, .target:
                // A word inside a query can itself look like a pointer verb.
                // Only an actual clause boundary releases the search term.
                if !query {
                    object = end
                    query = token.kind == .query
                }
            case .link:
                let actionFollows = SpeechLexicon.command.match(following) != nil
                // A bare 再 often belongs to a word or title (再见).
                if !isObject, !before.isEmpty, (!query || actionFollows),
                   (token.word != "再" || clauseStart || actionFollows) {
                    if firstLink == nil, token.word.count > 1 { firstLink = index }
                    if waitingForClause, actionFollows {
                        revisionEnd = following.startIndex
                        waitingForClause = false
                    }
                    add(index)
                    pendingLink = !clauses.isEmpty
                    start = end
                    object = nil
                    query = false
                    atBoundary = true
                    index = end
                    continue
                }
            case .negative, .contrast, .brake, .revise, .change:
                if token.kind == .revise, SpeechLexicon.isolatedCorrections.contains(String(token.word)),
                   !atBoundary || raw[end...].drop(while: \.isWhitespace).first.map({ !Self.edges.contains($0) }) == true {
                    atBoundary = false
                    index = next
                    continue
                }
                let question = (token.word == "不对" && before.last == "对") ||
                    (token.word == "不是" && before.last == "是") ||
                    (!clauseStart && (token.kind == .revise || token.kind == .brake) &&
                        Self.describesState(before, raw[end...]))
                let change = token.kind == .change
                let restart = token.kind == .contrast && !literal && !reported && !query &&
                    Self.restartsClause(raw[..<index],raw[end...])
                let qualifies = clauseStart || restart || token.kind == .revise || token.kind == .brake ||
                    (change && (contrast || revisionEnd != nil))
                // A query beginning with 不对 names that search term. A later
                // self-correction can explicitly retract a completed query.
                let revisingQuery = token.kind == .revise
                let label = end < raw.endIndex && !Self.edges.contains(raw[end]) &&
                    ["按钮", "控件", "链接", "选项", "菜单", "图标", "标签"].contains(where: following.hasPrefix)
                let timedWait = token.word == "暂停" && following.first?.isNumber == true
                if qualifies, !question, !isObject, !label, !timedWait, !query || revisingQuery {
                    if restart {
                        brake = index..<end
                        restartEnd = end
                        revisionEnd = end
                        negative = false
                        waitingForClause = false
                        clauses.removeAll(keepingCapacity:true)
                        pendingLink = false
                        hasFollowup = false
                        start = end
                        object = nil
                    } else if token.kind == .contrast {
                        contrast = true
                    } else if !change || !before.isEmpty || revisionEnd != nil {
                        let isBreak = !change || revisionEnd == nil
                        if isBreak {
                            brake = index..<end
                            revisionEnd = change ? index : end
                            negative = token.kind == .negative || token.kind == .brake
                            // A negator owns its following verb. Only a new
                            // clause or explicit change can lift that scope.
                            waitingForClause = negative
                        } else if change && negative {
                            revisionEnd = index
                            waitingForClause = false
                        }
                        // A correction withdraws every unissued old clause.
                        // Explicit replacement words keep their original spelling.
                        if token.kind == .revise || change {
                            clauses.removeAll(keepingCapacity: true)
                            pendingLink = false
                            hasFollowup = false
                            start = end
                            object = nil
                            query = false
                        }
                    }
                }
            }
            atBoundary = false
            index = end
        }

        incompleteQuote = !quotes.isEmpty
        if incompleteQuote {
            clauses.removeAll()
            return
        }
        add(raw.endIndex)
        if let revisionEnd, !waitingForClause {
            if revisionEnd == restartEnd {
                // A filler, a bare verb and an unfinished ordinal all leave
                // the previous action suspended. Only a complete new directive
                // can replace it, with its own Live decision for this spelling.
                let text = String(Self.content(raw[revisionEnd...])).trimmed
                let body = SpokenContinuation.afterLead(text)
                guard !literal, !reported, !negative, !body.isEmpty,
                      !text.hasAny(["不是","不许","别","不要","禁止","不能","不想","如果","假如","假设","比如","举例","是否","吗","？","?"]),
                      !text.hasAny(SpeechLexicon.brakes),
                      SpeechLexicon.command.begins(body) || SpokenContinuation.objectPredicate(text) != nil,
                      Self.completeReplacement(body[...]) || SpokenContinuation.objectPredicate(text) != nil,
                      !SpokenContinuation.needsObject(body), !SpokenContinuation.objectInProgress(body)
                else { return }
                replacement = true
                revisedRequest = text
                return
            }
            replacement = Self.completeReplacement(raw[revisionEnd...])
            // Only an explicit self-correction can retire an earlier goal.
            // Keep the original payload. Removing conversational lead-ins is
            // exclusively for deciding whether the new clause stands alone.
            if let brake, brake.upperBound == revisionEnd, !negative, !reported, !literal,
               SpeechLexicon.revisions.contains(String(raw[brake])) {
                let tail = String(Self.content(raw[revisionEnd...])).trimmed
                let head = SpokenContinuation.afterLead(tail)
                let clause = String(tail.prefix { !Self.edges.contains($0) })
                let action = SpokenContinuation.afterLead(clause)
                // Treat an isolated hesitation separately from the object.
                // Keep subsequent explanation/constraints for the planner.
                if brake.lowerBound == raw.startIndex,
                   !tail.hasAny(SpeechLexicon.brakes + ["别","不想","不能","如果","假设","假如","比如","例如","举例","吗","？","?","是否","能不能"]),
                   !LiveRevision.literal(tail), !action.hasAny(["不是","不许"]),
                   Self.viewportClause(clause) || (!tail.contains("不是") && Self.completeReplacement(action[...])) {
                    revisedRequest = tail
                    replacement = true
                } else if !tail.isEmpty, !LiveRevision.literal(tail),
                   !tail.hasAny(["如果","假如","假设","举例","比如","例如","不是","不要","别","不想","不用","不能","取消","停止","暂停","吗","？","?","是否","能不能"]),
                   !SpeechLexicon.corrections.begins(head), head != "再",
                   SpokenContinuation.objectPredicate(tail) != nil ||
                       (SpeechLexicon.command.begins(head) && Self.completeReplacement(head[...])) {
                    revisedRequest = tail
                    replacement = true
                }
            }
            // Preserve the correction and the scope together. A range by
            // itself is not a replacement task. Its owner must be checked
            // by the decision layer against a live selection.
            if !replacement, !negative, !literal, !reported,
               let brake, brake.lowerBound == raw.startIndex,
               SpeechLexicon.revisions.contains(String(raw[brake])),
               RequestContinuity.selectionModifier(raw) {
                replacement = true
            }
            // A correction may replace only a query argument. Keep the
            // ordered prefix and the next clause, but never turn a negation,
            // quoted command, or a dictation into a new desktop instruction.
            if !replacement, let brake, !negative, !reported,
               revisionEnd == brake.upperBound, SpeechLexicon.revisions.contains(String(raw[brake])),
               let updated = QueryRepair.replacingArgument(before: raw[..<brake.lowerBound],
                                                            after: raw[revisionEnd...]) {
                changedQuantity = true
                revisedRequest = updated
                replacement = true
            }
            if replacement { negative = false }
        }
    }
}

/// Keep this facade shared by local command parsing and the safety checks.
enum QuoteScanner {
    static let pairs: [Character: Character] = [
        "“": "”", "‘": "’", "「": "」", "『": "』", "\"": "\"", "《": "》", "'": "'",
        "«": "»", "‹": "›"
    ]

    static func clauses(_ phrase: String) -> [String] {
        var raw = phrase
        // A courtesy closing only ends a turn on its own.
        if let comma = raw.firstIndex(where: { "，,。".contains($0) }),
           SpeechLexicon.isClosing(String(raw[..<comma]).trimmed) {
            let tail = String(raw[raw.index(after: comma)...]).trimmed
            if !tail.isEmpty { raw = tail }
        }
        return SpeechSyntax(raw, collectClauses: true).clauses
    }
}
