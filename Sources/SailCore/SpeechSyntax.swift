import Foundation

/// One pass over a transcription. Keep the source spans, not a rewritten
/// command: a button caption, quoted phrase and dictated value can each
/// contain the same tokens as a stop or a change of mind.
struct SpeechSyntax {
    private(set) var clauses: [String] = []
    private(set) var brake: Range<String.Index>?
    private(set) var replacement = false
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
        // A verb lookup is only needed if trimming might change dictated punctuation.
        let punctuation = "，。！？,!?"
        if let last = text.last, punctuation.contains(last) {
            if let payload = payload(text), payload.first.flatMap({ QuoteScanner.pairs[$0] }) == nil {
                return text
            }
            while let c = text.last, punctuation.contains(c) { text.removeLast() }
            text = text.trimmed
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
            if pendingLink {
                hasFollowup = true
                pendingLink = false
            }
            clauses.append(part)
        }

        while index < raw.endIndex {
            let c = raw[index]
            let next = raw.index(after: index)
            if QuoteScanner.pairs[c] != nil, !QuoteScanner.apostrophe(in: raw, at: index) {
                literal = true
                atBoundary = false
                guard let end = QuoteScanner.closing(in: raw, at: index) else {
                    incompleteQuote = true
                    clauses.removeAll()
                    return
                }
                index = raw.index(after: end)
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
                // 最后 only starts a step after punctuation or a quoted value,
                // never in a label like 最后保存 or a position like 最后一行.
                let final = token.word.hasPrefix("最后")
                if final && !atBoundary {
                    guard let last = before.last(where: { !$0.isWhitespace }),
                          QuoteScanner.pairs.values.contains(last) else { break }
                }
                // A bare 再 often belongs to a word or title (再见).
                if !isObject, !before.isEmpty || (final && !clauses.isEmpty), (!query || actionFollows),
                   (token.word != "再" || clauseStart || actionFollows) {
                    if !final, firstLink == nil, token.word.count > 1 { firstLink = index }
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

        add(raw.endIndex)
        // A discrete plan must parse in full. Keep firstLink for the separate
        // streaming path, which can still receive the rest of an utterance.
        if pendingLink { clauses.removeAll() }
        if let revisionEnd, !waitingForClause {
            replacement = Self.completeReplacement(raw[revisionEnd...])
            if replacement { negative = false }
        }
    }
}

/// Keep this facade shared by local command parsing and the safety checks.
enum QuoteScanner {
    static let pairs: [Character: Character] = [
        "“": "”", "‘": "’", "「": "」", "『": "』", "\"": "\"", "《": "》", "'": "'"
    ]

    static func apostrophe(in text: String, at i: String.Index) -> Bool {
        guard text[i] == "'", i > text.startIndex else { return false }
        let previous = text[text.index(before: i)]
        return previous.isASCII && previous.isLetter
    }

    /// Find the end of one entire value, including nested quotes. A single
    /// quote between English letters belongs to the word (e.g. don't).
    static func closing(in text: String, at open: String.Index) -> String.Index? {
        guard let close = pairs[text[open]] else { return nil }
        var stack = [close]
        var index = text.index(after: open)
        while index < text.endIndex {
            let c = text[index]
            let next = text.index(after: index)
            if c == stack.last {
                if (c == "'" || c == "’"), next < text.endIndex, text[next].isASCII, text[next].isLetter,
                   text[text.index(before: index)].isASCII, text[text.index(before: index)].isLetter {
                    index = next
                    continue
                }
                stack.removeLast()
                if stack.isEmpty { return index }
            } else if let end = pairs[c], !apostrophe(in: text, at: index) {
                stack.append(end)
            }
            index = next
        }
        return nil
    }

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
