import Foundation

/// These excerpts are background for a planner. They never replace an
/// admitted request, an utterance used for joining turns, or the task title.
enum ConversationExcerpt {
    private static let corrections = ["改成", "改为", "改用", "换成", "不是", "而是", "不要", "不再", "别再",
                                      "只要", "只看", "只保留", "排除", "必须", "禁止", "不得", "仅限", "不能"]

    static func request(_ source: String, limit: Int) -> String {
        guard limit > 0 else { return "" }
        let text = source.trimmed
        if ConversationHistory.privateContent(text) { return ConversationHistory.redacted }
        guard text.count > limit else { return text }

        // Split only outside quoted literals and keep the punctuation with
        // its clause. A correction inside a quoted title is not a revision.
        var parts = [Substring]()
        var start = text.startIndex
        var closers = [Character]()
        for i in text.indices {
            let c = text[i]
            if closers.last == c { closers.removeLast(); continue }
            if let close = QuoteScanner.pairs[c] {
                if c == "'", i > text.startIndex, text[text.index(before: i)].isLetter { continue }
                closers.append(close)
                continue
            }
            guard closers.isEmpty, c.isNewline || "。！？；;，!?".contains(c) else { continue }
            let end = text.index(after:i)
            parts.append(text[start..<end])
            start = end
        }
        if start < text.endIndex { parts.append(text[start...]) }
        func shorten(_ span: Substring, to amount: Int) -> String {
            guard span.count > amount else { return String(span) }
            guard amount > 2 else { return String(span.prefix(amount)) }
            let opening = (amount - 1) / 3
            return String(span.prefix(opening)) + "…" + String(span.suffix(amount - 1 - opening))
        }
        guard parts.count > 1, limit >= 24 else { return shorten(text[...], to: limit) }

        // Reserve room for the subject, the newest instruction and a
        // correction between them. Give unused space back to adjacent clauses.
        let last = parts.count - 1
        var remaining = limit
        var selected = [Int: String]()
        func take(_ index: Int, upTo amount: Int, partial: Bool = false) {
            guard selected[index] == nil else { return }
            let gap = selected.isEmpty ? 0 : 1
            let available = min(amount, remaining - gap)
            guard available > 0, parts[index].count <= available || (partial && available >= 8) else { return }
            let fragment = shorten(parts[index], to: available)
            selected[index] = fragment
            remaining -= fragment.count + gap
        }
        take(0, upTo: limit / 4, partial: true)
        var revision: Int?, addition: Int?
        for i in (1..<last).reversed() {
            let clause = parts[i].drop { $0.isWhitespace || $0 == "…" }
            if addition == nil, clause.hasPrefix("用户补充 ") { addition = i }
            if revision == nil, corrections.contains(where: clause.hasPrefix) { revision = i }
            if addition != nil, revision != nil { break }
        }
        if let revision { take(revision, upTo: remaining / 2, partial: true) }
        if let addition { take(addition, upTo: remaining / 2, partial: true) }
        take(last, upTo: remaining, partial: true)
        for i in (1..<last).reversed() where remaining > 1 { take(i, upTo: remaining) }
        var result = ""
        var previous = -1
        for i in selected.keys.sorted() {
            if i != previous + 1 { result += "…" }
            result += selected[i] ?? ""
            previous = i
        }
        return result.trimmed
    }
}

/// An exact name or a quoted/explicit subject can displace a newer,
/// unrelated task. Matching changes the amount of detail, never permissions.
struct ConversationFocus {
    private let query: String
    private let subject: String?
    let refersBack: Bool

    init(_ goal: String?) {
        let latest = RequestContinuity.latest(goal ?? "")
        refersBack = RequestContinuity.referencesResult(latest) || SpokenContinuation.usesSelection(latest)
        let text = String((goal ?? "").suffix(256)).trimmed
        query = text
        if let start = text.firstIndex(where: { QuoteScanner.pairs[$0] != nil }),
           let close = QuoteScanner.pairs[text[start]] {
            let rest = text[text.index(after:start)...]
            if let end = rest.firstIndex(of:close), rest[..<end].count >= 2 {
                subject = String(rest[..<end])
                return
            }
        }
        let prefixes = ["回到刚才的","回到之前的","继续处理","接着处理","之前的","刚才的","切回","回到","返回"]
        if let prefix = prefixes.first(where:text.hasPrefix) {
            let topic = text.dropFirst(prefix.count).prefix { !"，。！？,;；\n".contains($0) }
            subject = topic.count >= 2 ? String(topic).trimmed : nil
        } else { subject = nil }
    }

    func mentions(_ entry: ConversationHistory.Entry) -> Bool {
        guard !query.isEmpty else { return false }
        if !entry.name.isEmpty, query.range(of: entry.name, options: .caseInsensitive) != nil { return true }
        guard let subject else { return false }
        return entry.name.range(of:subject,options:.caseInsensitive) != nil ||
            entry.request.range(of:subject,options:.caseInsensitive) != nil ||
            entry.notes.last?.range(of:subject,options:.caseInsensitive) != nil
    }
}

enum ConversationEvidence {
    typealias Step = ConversationHistory.Step
    // A short action and its outcome cost at least one unit, including
    // framing. Long descriptions consume multiple units. The anchor reserve
    // keeps a run of scrolling from erasing the app or search it refers to.
    static let detail = 8
    static let compact = 2
    static let shortcut = 3
    static let anchors = 24
    static let planner = 34

    static func summarize(_ trip: Trip, active: Bool) -> [Step] {
        let closed = trip.phase == .finished || trip.phase == .stopped
        let cutoff = Date().addingTimeInterval(closed ? -closedLifetime : -pendingLifetime)
        var remaining = active ? shortcut : detail
        var reserve = anchors
        var foundText = false, foundPage = false, foundAnswer = false
        var selected = [Step]()
        for step in trip.steps.reversed() {
            guard !active || step.time > cutoff else { continue }
            let text = active && !foundText && step.symbol == "text.cursor"
            let page = active && !foundPage && step.isBrowserReceipt
            let answer = !foundAnswer && (step.symbol == "questionmark.bubble" || step.symbol == "checkmark")
            foundText = foundText || text
            foundPage = foundPage || page
            foundAnswer = foundAnswer || answer
            let anchor = answer || text || page || (reserve > 0 && step.relevantToQuickPlan)
            guard remaining > 0 || anchor else { continue }
            // Coordinates from an earlier view are not reusable targets.
            var label = !text && step.symbol == "text.cursor" ? "输入文字" : step.label
            if label.contains("%"), ["cursorarrow.click", "cursorarrow", "arrow.up.left.and.down.right", "hand.point.up.left"].contains(step.symbol) {
                label = label.replacingOccurrences(of: #"\(\d+%, \d+%\)"#, with: "（当时位置）", options: .regularExpression)
            }
            let row = Step(action: ConversationHistory.clip(label, 86), outcome: ConversationHistory.clip(step.detail, 94),
                           quick: anchor, observed: step.time)
            if remaining > 0 {
                remaining -= row.cost
            } else if reserve >= row.cost {
                reserve -= row.cost
            } else {
                reserve = 0
                if !text && !page && !answer { continue }
            }
            selected.append(row)
        }
        return selected.reversed()
    }

    static let closedLifetime: TimeInterval = 10 * 60
    static let pendingLifetime: TimeInterval = 30 * 60

    static func select(_ steps: [Step], units: Int, anchors allowance: Int = 0) -> [Step] {
        var room = units, reserve = allowance
        var selected = [Step]()
        for row in steps.reversed() {
            if room > 0 && (row.cost <= room || selected.isEmpty) { room -= row.cost }
            else if row.quick && row.cost <= reserve { reserve -= row.cost }
            else { continue }
            selected.append(row)
        }
        return selected.reversed()
    }
}
