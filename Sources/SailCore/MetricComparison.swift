import Foundation

public struct MetricCandidate: Sendable {
    public let area: Patch
    public let valueArea: Patch
    public let title: String
    public let display: String
    public let value: Double
    public let requiresReview: Bool
    let rounding: Double
    let currency: String?
    let author: String?

    init(reading: MetricValue, box: WordBox, name: WordBox?, author: WordBox? = nil, uncertain: Bool = false) {
        title = name?.text.trimmed ?? ""
        self.author = author?.text.normalized
        display = reading.display
        value = reading.value
        currency = reading.currency
        rounding = reading.rounding
        valueArea = box.area
        requiresReview = uncertain || box.requiresReview || name?.requiresReview == true || author?.requiresReview == true
            || box.area.h < 0.007 || box.area.h > 0.15
        // A long row can span several other metrics. Circle only the requested
        // cell in that case. Never extrapolate a thumbnail from a text baseline.
        let bounds = name.map { box.area.metricUnion($0.area) } ?? box.area
        let target = bounds.w <= 0.32 && bounds.h <= 0.15 ? bounds : box.area
        area = Patch(around: target.center, width: target.w + 0.012, height: target.h + 0.012)
    }
}

public struct MetricComparison: Sendable {
    public let candidates: [MetricCandidate]
    /// All members of the requested display rank, or none if an unresolved
    /// observation could change it. Comparison is confined to this one view.
    public let winners: [MetricCandidate]
    public let reviewAreas: [Patch]
    private let order: MetricOrder
    let unresolved: LatencyStage?

    static func benefitsFromVision(_ words: String) -> Bool {
        guard let field = MetricOrder(words)?.field else { return false }
        // Glyph-only counters require a visual pass even when Vision reads
        // every digit. Keep tables and ordinary amounts local by default.
        return [.plays, .likes, .comments].contains(field)
    }

    public static func supports(goal: String) -> Bool { MetricOrder(goal) != nil }

    public static func evaluate(goal: String, words: [WordBox]) -> Self? {
        guard let order = MetricOrder(goal) else { return nil }
        return Self(order: order, words: words)
    }

    private init(order: MetricOrder, words: [WordBox]) {
        self.order = order
        let layout = MetricLayout(field: order.field, words: words)
        candidates = layout.candidates
        var doubts = layout.uncertain
        let sorted = candidates.sorted { order.ascending ? $0.value < $1.value : $0.value > $1.value }
        let mixedUnits = Set(candidates.compactMap(\.currency)).count > 1
        let clipped = candidates.filter {
            let r = $0.valueArea
            return r.y < 0.002 || r.y+r.h > 0.998 || r.x < 0.001 || r.x+r.w > 0.999
        }
        if mixedUnits || !clipped.isEmpty {
            unresolved = mixedUnits ? .metricUnit : .metricClipped
            doubts.append(contentsOf:(mixedUnits ? candidates : clipped).map(\.valueArea))
            winners = []
        } else if sorted.count < max(2, order.rank) {
            unresolved = .metricIncomplete
            winners = []
        } else {
            // Use competition ranking. A tie for first occupies positions 1
            // and 2; a request for number 2 must not silently select number 3.
            let beforeRanking = doubts.count
            let pivot = sorted[order.rank - 1]
            if order.rank > 1, sorted[order.rank - 2].value == pivot.value {
                doubts.append(pivot.valueArea)
            }
            let tied = sorted.filter { $0.value == pivot.value }
            let radius = tied.map(\.rounding).max() ?? 0
            for other in sorted where other.value != pivot.value {
                if abs(other.value - pivot.value) < radius + other.rounding {
                    doubts += tied.map(\.valueArea) + [other.valueArea]
                }
            }
            unresolved = doubts.isEmpty ? nil : doubts.count > beforeRanking ? .metricPrecision : .metricAmbiguous
            winners = doubts.isEmpty ? tied : []
        }
        reviewAreas = Self.merged(doubts)
    }

    /// The caller must separately verify the display, window, document and
    /// scope. Reordering or lazy loading must never select a different winner.
    public func relocated(in words: [WordBox]) -> [MetricCandidate]? {
        guard !winners.isEmpty else { return nil }
        // Finding yesterday's winner in the new layout is not sufficient:
        // another card may now outrank it or share its rank.
        return relocated(in:Self(order:order,words:words))
    }

    func relocated(in fresh:Self) -> [MetricCandidate]? {
        guard !winners.isEmpty, fresh.winners.count == winners.count else { return nil }
        var result = [MetricCandidate]()
        for original in winners {
            let key = original.title.normalized
            guard !key.isEmpty, !key.hasSuffix("…"), !key.hasSuffix("...") else { return nil }
            func sameIdentity(_ item: MetricCandidate) -> Bool {
                item.title.normalized == key && (original.author == nil || original.author == item.author)
            }
            let matches = fresh.winners.filter(sameIdentity)
            guard candidates.filter(sameIdentity).count == 1, matches.count == 1,
                  let match = matches.first, !match.requiresReview, match.value == original.value,
                  match.currency == original.currency, fresh.candidates.filter(sameIdentity).count == 1
            else { return nil }
            result.append(match)
        }
        return result
    }

    enum Population { case retained, replaced, unknown }

    /// A frontmost window can keep its title while switching documents.
    /// Require multiple independent, unique names for a local re-ranking.
    func population(comparedTo other: Self) -> Population {
        struct Identity: Hashable {
            let title: String
            let author: String?
        }
        func identities(_ values:[MetricCandidate]) -> Set<Identity> {
            let items = values.compactMap { candidate -> Identity? in
                let title = candidate.title.normalized
                guard !title.isEmpty, !title.hasSuffix("..."), !title.hasSuffix("…") else { return nil }
                return Identity(title:title, author:candidate.author)
            }
            return Set(Dictionary(grouping:items,by:{ $0 }).compactMap { $0.value.count == 1 ? $0.key : nil })
        }
        let old = identities(candidates), new = identities(other.candidates)
        guard min(old.count,new.count) >= 2 else { return .unknown }
        let common = old.intersection(new).count
        if common == 0 && !winners.isEmpty && !other.winners.isEmpty { return .replaced }
        return common >= 2 && common * 2 >= max(old.count,new.count) ? .retained : .unknown
    }

    func sameReadings(as other:Self) -> Bool {
        guard candidates.count == other.candidates.count, reviewAreas == other.reviewAreas else { return false }
        return zip(candidates,other.candidates).allSatisfy { a,b in
            a.title == b.title && a.author == b.author && a.display == b.display &&
                a.value == b.value && a.currency == b.currency && a.valueArea == b.valueArea &&
                a.requiresReview == b.requiresReview
        }
    }

    public var answer: String? {
        guard !winners.isEmpty else { return nil }
        let descriptions = winners.map { item in
            item.title.isEmpty ? item.display : "「\(item.title.prefix(60))」（\(item.display)）"
        }
        let tie = winners.count > 1 ? "并列" : ""
        return "按当前画面可辨认的\(candidates.count)项的显示值，\(tie)\(order.label)的是" + descriptions.joined(separator: "、") + "。"
    }

    /// Never interpolate arbitrary screen text into planner instructions.
    public var hint: String {
        let prefix = "仅当前可见画面，按\(order.label)比较。读到\(candidates.count)个候选。"
        if !winners.isEmpty {
            let points = winners.prefix(10).map { "\($0.display) @ \($0.valueArea.center.label)" }
            return prefix + (winners.count > 1 ? "显示值并列 " : "显示值 ") + points.joined(separator: "、") + "。须对应同一项。"
        }
        let sorted = candidates.sorted { order.ascending ? $0.value < $1.value : $0.value > $1.value }
        let offset = max(0, min(sorted.count, order.rank) - 3)
        let points = sorted.dropFirst(offset).prefix(5).map { "\($0.display) @ \($0.valueArea.center.label)" }
        let unread = reviewAreas.filter { region in !candidates.contains { region.contains($0.valueArea.center) } }
        let areas = unread.prefix(5).map { $0.center.label }.joined(separator: "、")
        return prefix + "仅供复核，先核对每项标题、指标图标、单位和读数，勿将相邻列或其他指标混入。"
            + (points.isEmpty ? "" : "待核候选 " + points.joined(separator: "、") + "。")
            + (areas.isEmpty ? "" : "另有未读清区域 " + areas + "。")
    }

    private static func merged(_ patches: [Patch]) -> [Patch] {
        var result = [Patch]()
        for patch in patches {
            let region = Patch(around: patch.center, width: patch.w + 0.036, height: patch.h + 0.03)
            if let i = result.firstIndex(where: { $0.contains(region.center) || region.contains($0.center) }) {
                result[i] = result[i].metricUnion(region)
            } else {
                result.append(region)
            }
        }
        return result
    }
}

extension Patch {
    func metricUnion(_ other: Patch) -> Patch {
        let left = min(x, other.x), top = min(y, other.y)
        return Patch(left, top, max(x + w, other.x + other.w) - left, max(y + h, other.y + other.h) - top)
    }
}
