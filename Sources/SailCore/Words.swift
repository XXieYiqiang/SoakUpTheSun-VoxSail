import Foundation

public enum ConversationCue: Equatable, Sendable {
    case stop, pause, resume, approve, decline, next, dismiss, recall
    public static func recognize(_ input: String) -> Self? { SpeechLexicon.cue(input) }

    static func requestsPause(_ input: String) -> Bool {
        switch recognize(input) {
        case .pause, .decline: return true
        case nil: return SpeechLexicon.pauseClause(input)
        default: return false
        }
    }

    /// The user can stop only the current job without ending the call.
    package static func stopsTask(_ input: String) -> Bool {
        SpeechLexicon.ending(input) == .task
    }

    /// The ASR may split a word, revise its spelling, or append punctuation
    /// after an interruption that has already reached the executor.
    static func cutsLiveInput(_ raw: String, since previous: String = "") -> Bool {
        guard !raw.isEmpty, raw != previous else { return false }
        if let cue = recognize(raw), cue == .pause || cue == .decline || cue == .stop {
            return previous.isEmpty || recognize(previous) != cue
        }
        if let last = raw.last, last == "?" || last == "？",
           SpeechLexicon.ending(String(raw.dropLast())) != nil { return false }
        let value = SpeechLexicon.controlSpelling(raw)
        let old = SpeechLexicon.controlSpelling(previous)
        guard value != old else { return false }
        // Appending is the normal case. Only a real rewrite needs to walk
        // paired bytes to locate the first disagreement in the two spellings.
        let common = value.utf8.starts(with: old.utf8) ? old.utf8.count
            : zip(value.utf8, old.utf8).prefix(while: { $0 == $1 }).count
        // Only rescan the full sentence if a cue could straddle or follow
        // the first changed byte. Range offsets are internal to each string.
        // Eight previous characters also cover "actually" before its comma.
        let window = value.suffix(value.utf8.count - common + 8)
        guard SpeechLexicon.mayInterrupt(window), let cut = SpeechSyntax(value).brake,
              value.utf8.distance(from: value.startIndex, to: cut.upperBound) > common else { return false }
        if common == old.utf8.count,
           value.utf8.distance(from: value.startIndex, to: cut.lowerBound) < common,
           let last = SpeechSyntax(old).brake,
           old.utf8.distance(from: old.startIndex, to: last.lowerBound) ==
               value.utf8.distance(from: value.startIndex, to: cut.lowerBound) { return false }
        return true
    }

    public static func hasReplacement(_ raw: String) -> Bool {
        guard SpeechLexicon.mayInterrupt(raw[...]), recognize(raw) == nil,
              SpeechSyntax(SpeechLexicon.controlSpelling(raw)).replacement else { return false }
        return !LocalIntent.isAsideOrRefusal(raw)
    }
}

/// Handles the boundaries of the utterance before parsing actions. Recognition callbacks
/// contain hypotheses, so only a final utterance is allowed to approve an action.
public struct Utterance: Sendable, Equatable {
    public var words: String
    public var began: Date
    public var final: Bool
    public init(_ words: String, began: Date = Date(), final: Bool = true) {
        self.words = words
        self.began = began
        self.final = final
    }
    public func accepts(questionStart: Date) -> Bool {
        final && began > questionStart && ConversationCue.recognize(words) == .approve
    }
    public func addressed(to wakeWord: String) -> String? {
        let word = wakeWord.trimmed
        guard !word.isEmpty else { return words.trimmed.nilIfEmpty }
        let content = words.trimmed
        for prefix in [word, "你好" + word, "嗨" + word, "嘿" + word, "Hey " + word] {
            guard let span = content.range(of: prefix, options: [.anchored, .caseInsensitive, .widthInsensitive]) else {
                continue
            }
            let remainder = String(content[span.upperBound...])
            return String(remainder.drop(while: { $0.isWhitespace || "，,。.:：！!".contains($0) })).nilIfEmpty
        }
        return nil
    }
}

// The recognizer revisits the same grammar for each partial utterance. Only
// compiled rules are shared. A match and its input never leave the caller.
private enum CommandGrammar {
    private static let rules: NSCache<NSString, NSRegularExpression> = {
        let cache = NSCache<NSString, NSRegularExpression>()
        cache.countLimit = 128
        return cache
    }()

    static func rule(_ pattern: String) -> NSRegularExpression? {
        let key = pattern as NSString
        if let existing = rules.object(forKey: key) { return existing }
        guard let compiled = try? NSRegularExpression(
            pattern: "\\A(?:" + pattern + ")\\z", options: [.caseInsensitive, .dotMatchesLineSeparators]
        ) else { return nil }
        rules.setObject(compiled, forKey: key)
        return compiled
    }
}

extension String {
    func captures(_ pattern: String) -> [String]? {
        let span = NSRange(startIndex..., in: self)
        guard let re = CommandGrammar.rule(pattern),
              let match = re.firstMatch(in: self, range: span), match.range == span else { return nil }
        return (0..<match.numberOfRanges).map { index in
            Range(match.range(at: index), in: self).map { String(self[$0]) } ?? ""
        }
    }

    func droppingOne(_ alternatives: [String]) -> String? {
        for word in alternatives {
            if let span = range(of: word, options: [.anchored, .caseInsensitive]) {
                return String(self[span.upperBound...]).trimmed
            }
        }
        return nil
    }
    public var unquoted: String {
        let input = trimmed
        guard input.count > 1, let first = input.first, QuoteScanner.pairs[first] == input.last else { return input }
        return String(input.dropFirst().dropLast())
    }
}

public enum WordLocator {
    static func direction(in description: String) -> [String]? {
        description.captures(#"(?:最)?(左|右|上|下)(?:侧|面|边|方)?的\s*(.+)"#)
    }
    public static func targetName(_ description: String) -> String {
        direction(in: description)?[2].unquoted ?? description
    }

    /// A spoken button description can include a role the screen doesn't
    /// print. This fallback is only for passive ink, never clicks or drags.
    static func locateMark(_ description: String, in words: [WordBox]) throws -> WordBox {
        guard description.hasSuffix("按钮"),
              let parts = description.captures(#"(?:(?:最)?(左|右|上|下)(?:侧|边|方|面)(?:一行)?的?\s*)?(.{1,80}?)\s*按钮"#)
        else { return try locate(description, in: words) }
        let labels = Set(words.lazy.filter { $0.area.valid }.map { $0.text.normalized })
        if labels.contains(description.normalized) { return try locate(description, in: words, partial: false) }
        var label = parts[2].unquoted
        if label == parts[2], labels.contains((label + "按钮").normalized) { label += "按钮" }
        guard !label.isEmpty, labels.contains(label.normalized) else { return try locate(description, in: words) }
        if parts[1].isEmpty { return try locate(label, in: words, partial: false) }
        // Require two independent readings and the ordinary separation margin.
        return try locate(parts[1] + "边的" + label, in: words)
    }

    private static let negations = [
        "不", "别", "取消", "不要", "拒绝", "勿", "禁用", "停止", "禁止", "dont", "don't", "not", "cancel", "disable",
        "never", "don’t", "撤销", "撤回", "撤消", "终止", "关闭", "移除", "屏蔽", "阻止", "拒絕", "撤銷",
        "關閉", "停用", "未", "退出", "stop", "block", "deny", "denied", "reject", "revoke", "forbid",
        "remove", "prevent", "withdraw", "turnoff", "undo", "unshare", "unsubscribe", "disallow",
        "別", "無法", "无法", "严禁", "嚴禁", "暂缓", "暫緩", "解除", "谢绝", "謝絕", "終止",
        "disagree", "disapprove", "uninstall", "disconnect", "deselect", "deactivate", "unlock", "unmute",
    ]

    // Compare the whole caption even when a smaller crop is an exact hit.
    // A crop of "Revoke access" can look like an affirmative "Access" button.
    private static func contradicts(_ term: String, in caption: String) -> Bool {
        guard caption != term, let span = caption.range(of: term) else { return false }
        // Normalization removes spaces but keeps punctuation. OCR may read
        // the same negative prefix as "Unshare", "Un share" or "Un-share".
        if span.lowerBound != caption.startIndex, let first = term.first, first.isASCII, first.isLetter {
            let prefix = caption[..<span.lowerBound].trimmingCharacters(in: .punctuationCharacters)
            if ["un", "dis", "de", "non", "no"].contains(prefix) { return true }
        }
        return negations.contains { caption.contains($0) && !term.contains($0) }
    }

    /// Exact matches take priority. Substring matches only locate a control when the
    /// matched label occupies most of the text. Never select the first of duplicates.
    public static func locate(_ description: String, in words: [WordBox], partial: Bool = true) throws -> WordBox {
        let direction = partial ? direction(in: description) : nil
        let term = direction?[2].unquoted.normalized ?? description.normalized
        guard !term.isEmpty else { throw SailError("请给出要找的屏幕文字。") }
        let usable = words.compactMap { word -> (box: WordBox, key: String)? in
            guard word.area.valid, !word.text.trimmed.isEmpty else { return nil }
            return (word, word.text.normalized)
        }
        let length = term.count
        let exact = usable.filter { $0.key == term }
        let hits =
            !exact.isEmpty || !partial
            ? exact
            : usable.filter {
                let content = $0.key
                guard length >= 2, !content.hasSuffix("|"), !content.hasSuffix("丨"),
                      content.contains(term) else { return false }
                // Some controls display their keyboard mnemonic as part of the caption.
                if content.hasPrefix(term),
                    String(content.dropFirst(length)).captures(#"\(&?[a-z0-9]\)"#) != nil
                {
                    return true
                }
                return content.count <= max(4, length * 2) && !contradicts(term, in: content)
            }
        // A crop can remove a prefix that reverses the meaning. Suppress the
        // entire match if a conflicting full reading covers the same location.
        for candidate in hits {
            guard
                !usable.contains(where: { other in
                    other.box.area.contains(candidate.box.area.center) && other.key != candidate.key
                        && contradicts(term, in: other.key)
                })
            else { throw SailError("同一位置的文字含义有冲突，请亲自核对。") }
        }
        var unique = [WordBox]()
        for hit in hits {
            if let index = unique.firstIndex(where: { $0.area.center.distance(to: hit.box.area.center) < 0.004 }) {
                // A second OCR pass must never silently clear a review flag.
                if hit.box.requiresReview { unique[index].requiresReview = true }
            } else {
                unique.append(hit.box)
            }
        }
        guard let match = unique.first else { throw SailError("当前画面找不到「\(description)」。请确认窗口和文字，或改用视觉模型。") }
        if let side = direction?[1] {
            guard unique.count > 1 else { throw SailError("只读到一处同名目标，无法核对相对位置。") }
            func byDirection(_ word: WordBox) -> Double {
                switch side {
                case "左": return word.area.center.x
                case "右": return -word.area.center.x
                case "上": return word.area.center.y
                default: return -word.area.center.y
                }
            }
            let order = unique.sorted { byDirection($0) < byDirection($1) }
            guard byDirection(order[1]) - byDirection(order[0]) >= 0.012 else {
                throw SailError("同名目标太接近，请换个方向描述。")
            }
            return order[0]
        }
        guard unique.count == 1 else { throw SailError("画面中有 \(unique.count) 处「\(description)」。请给出更具体的目标。") }
        return match
    }
}

/// A review belongs to the prompt already visible at the start of a fresh
/// microphone turn. No server event is an input to the approval matcher.
public struct SpokenStepReview: Sendable {
    public enum Answer: Equatable, Sendable { case confirm, refuse }
    public let turn: Int
    public let step: UUID
    private let since: Date
    private var final: Answer?
    private var finished = false
    private var quiet = false
    public init?(turn: Int, step: UUID, since: Date, now: Date = Date()) {
        // The local decoder keeps six 80 ms packets before detected speech.
        // Don't accept any of that pre-roll from before the prompt.
        guard turn > 0, (0.5..<60).contains(now.timeIntervalSince(since)) else { return nil }
        self.turn = turn
        self.step = step
        self.since = since
    }
    public static func answer(_ text:String) -> Answer? {
        let raw = text.trimmingCharacters(in:.whitespacesAndNewlines)
        guard raw.count <= 18, !raw.contains(where: \.isNewline) else { return nil }
        let key = raw.trimmingCharacters(in: CharacterSet(charactersIn: "。.!！")).normalized
        return SpeechLexicon.review[key]
    }
    public mutating func dictation(_ text:String, isFinal:Bool) {
        if finished { final = nil; return }
        if isFinal {
            finished = true
            final = Self.answer(text)
        }
    }
    public mutating func stoppedSpeaking() { quiet = true }
    public func result(step id:UUID, turn number:Int, now:Date = Date()) -> Answer? {
        guard step == id, turn == number, quiet, (0.5..<60).contains(now.timeIntervalSince(since)) else { return nil }
        return final
    }
}
