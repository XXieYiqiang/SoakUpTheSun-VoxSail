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
                let qualifies = clauseStart || token.kind == .revise || token.kind == .brake ||
                    (change && (contrast || revisionEnd != nil))
                // A query beginning with 不对 names that search term. A later
                // self-correction can explicitly retract a completed query.
                let revisingQuery = token.kind == .revise
                let label = end < raw.endIndex && !Self.edges.contains(raw[end]) &&
                    ["按钮", "控件", "链接", "选项", "菜单", "图标", "标签"].contains(where: following.hasPrefix)
                let timedWait = token.word == "暂停" && following.first?.isNumber == true
                if qualifies, !question, !isObject, !label, !timedWait, !query || revisingQuery {
                    if token.kind == .contrast {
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
            replacement = Self.completeReplacement(raw[revisionEnd...])
            // Only an explicit self-correction can retire an earlier goal.
            // Keep the original payload. Removing conversational lead-ins is
            // exclusively for deciding whether the new clause stands alone.
            if let brake, brake.upperBound == revisionEnd, !negative, !reported, !literal,
               SpeechLexicon.revisions.contains(String(raw[brake])) {
                let tail = String(Self.content(raw[revisionEnd...])).trimmed
                let head = SpokenContinuation.afterLead(tail)
                if !tail.isEmpty, !LiveRevision.literal(tail),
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
        "“": "”", "‘": "’", "「": "」", "『": "』", "\"": "\"", "《": "》", "'": "'"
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
