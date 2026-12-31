import Foundation

/// Both ends of one scroll must come from the same vertical AX range.
package struct ScrollRange: Sendable {
    package let low: Double
    package let high: Double
    package let start: Double
    package init?(low:Double, high:Double, start:Double) {
        guard low.isFinite, high.isFinite, high > low, (high-low).isFinite,
              (low...high).contains(start) else { return nil }
        self.low = low
        self.high = high
        self.start = start
    }
}

package struct ScrollBoundary: LocalizedError {
    package let bottom: Bool
    package init(bottom:Bool) { self.bottom = bottom }
    package var errorDescription:String? {
        bottom ? "当前区域已到底部，未继续向下滚动。" : "当前区域已到顶部，未继续向上滚动。"
    }
}

/// Endpoint readings alone cannot prove that a scroll did not skip rows.
/// Every move needs a following observation overlapping the preceding one.
struct ListTraversal: Sendable {
    private var last: (low:Double, high:Double, end:Double)?
    private var top = false, bottom = false, continuous = true
    private(set) var awaitingRead = false
    private(set) var moves = 0
    var connected: Bool { top && bottom && continuous && !awaitingRead && moves > 0 }

    mutating func moved(_ range: ScrollRange?, by offset:Double?) {
        moves += 1
        if awaitingRead { continuous = false }
        awaitingRead = true
        guard let range, let offset, offset.isFinite, offset != 0,
              (range.low-range.start...range.high-range.start).contains(offset) else {
            continuous = false
            return
        }
        if let last, last.low != range.low || last.high != range.high || last.end != range.start {
            continuous = false
        }
        top = top || range.start == range.low || offset == range.low - range.start
        bottom = bottom || range.start == range.high || offset == range.high - range.start
        last = (range.low,range.high,range.start+offset)
    }

    mutating func observed(overlap:Bool) {
        if awaitingRead && !overlap { continuous = false }
        awaitingRead = false
    }
}

/// Scoped to one comparison and one window. Identifiers stay in memory.
/// Never return old coordinates or use OCR strings as instructions.
struct ListEvidence: Sendable {
    private struct Row: Hashable, Sendable {
        let title:String
        let author:String?
        let currency:String?
    }
    private var task:UUID?
    private var place:AttemptMemory.Place?
    private var bounds:CGRect?
    private var pane:Patch?
    private var intent:ViewRequirement?
    private var values = [Row:Double]()
    private var ambiguous = Set<Row>()
    private var visible = Set<Row>()
    private var incomplete = false
    private var traversal = ListTraversal()
    private(set) var terminal = false
    var count:Int { values.count }
    var connected:Bool { traversal.connected && !incomplete && !visible.isEmpty }

    func owns(_ intent:ViewRequirement, task:UUID, in scene:Snapshot) -> Bool {
        intent == self.intent && task == self.task && bounds == scene.windowBounds &&
            place == AttemptMemory.Place(scene)
    }

    mutating func begin(_ intent:ViewRequirement, task:UUID, in scene:Snapshot) {
        if owns(intent,task:task,in:scene) { return }
        self = Self()
        self.intent = intent
        self.task = task
        bounds = scene.windowBounds
        place = AttemptMemory.Place(scene)
    }

    mutating func moved(in pane:Patch?, range:ScrollRange?, offset:Double?) {
        if self.pane != nil && self.pane != pane {
            values.removeAll()
            ambiguous.removeAll()
            visible.removeAll()
            traversal = ListTraversal()
            incomplete = true
        }
        self.pane = pane
        traversal.moved(pane == nil ? nil : range,by:offset)
    }

    mutating func reachedBoundary() { terminal = true }

    func previous(for intent:ViewRequirement,task:UUID,in scene:Snapshot) -> String? {
        guard intent.scope == .list, owns(intent,task:task,in:scene) else { return nil }
        return summary(MetricOrder(intent.words),added:nil)
    }

    mutating func observe(_ frame:ComparisonFrame) -> String? {
        guard frame.intent.scope == .list else { self = Self(); return nil }
        begin(frame.intent,task:frame.task,in:frame.scene)
        let order = MetricOrder(frame.intent.words)
        let prior = visible
        let priorCount = count
        visible.removeAll(keepingCapacity:true)
        for row in frame.comparison.candidates {
            guard !row.requiresReview, !row.title.normalized.isEmpty, row.value.isFinite else {
                incomplete = true
                continue
            }
            if let pane, !pane.contains(row.valueArea.center) { continue }
            let id = Row(title:row.title.normalized,author:row.author,currency:row.currency)
            guard !ambiguous.contains(id) else { continue }
            guard values.count < 4096 || values[id] != nil else { incomplete = true; continue }
            if !visible.insert(id).inserted || values[id].map({ $0 != row.value }) == true {
                values[id] = nil
                if ambiguous.count < 1024 { ambiguous.insert(id) }
                incomplete = true
                continue
            }
            values[id] = row.value
        }
        visible.subtract(ambiguous)
        if !frame.comparison.reviewAreas.isEmpty || visible.isEmpty { incomplete = true }
        traversal.observed(overlap:!prior.isDisjoint(with:visible))
        var note = summary(order,added:visible.count)
        if priorCount > 0 && count <= priorCount { note += "未扩大已核对范围。不要重复滚动同一段。" }
        return note
    }

    private func summary(_ order:MetricOrder?, added:Int?) -> String {
        var note = "当前列表累计辨认约\(count)个不同项目，确认滚动\(traversal.moves)次。"
        if let added { note += "本屏\(added)个。" }
        else { note += "本屏尚未计入。" }
        note += connected ? "已见首尾及相邻屏的重叠项目，仍需核对漏读和并列。" : "仅能报告已见范围，不能断言全列表排名。"
        if terminal { note += "已触及滚动边界，仅回答已核对的结果，不再发送输入。" }
        if incomplete { note += "有无法合并或待复核项。" }
        if let order, order.rank == 1 && order.field != .price && order.field != .date,
           let edge = order.ascending ? values.values.min() : values.values.max() {
            note += "已辨认项中\(order.label)的数值为\(edge)（时长按秒），仍需核对原图及并列。"
        }
        return note
    }
}
