import Foundation

/// A ledger of observations, not an assertion that the entire list was
/// visited. Never reuse coordinates or feed captured text back as commands.
struct ListEvidence: Sendable {
    private var task:UUID?
    private var place:AttemptMemory.Place?
    private var orderLabel:String?
    private var values = [Int:Double]()
    private var ambiguous = Set<Int>()
    private var incomplete = false
    var count:Int { values.count }

    mutating func observe(_ frame:ComparisonFrame) -> String? {
        guard frame.intent.scope == .list, let order = MetricOrder(frame.intent.words) else {
            self = Self()
            return nil
        }
        let whereSeen = AttemptMemory.Place(frame.scene)
        if frame.task != task || whereSeen != place || orderLabel != order.label {
            self = Self()
            task = frame.task
            place = whereSeen
            orderLabel = order.label
        }
        var visible = Set<Int>()
        let priorCount = count
        for row in frame.comparison.candidates {
            let title = row.title.normalized
            guard !row.requiresReview, !title.isEmpty, row.value.isFinite else { incomplete = true; continue }
            var key = Hasher()
            key.combine(title)
            key.combine(row.author)
            key.combine(row.currency)
            let id = key.finalize()
            guard !ambiguous.contains(id) else { continue }
            if !visible.insert(id).inserted || values[id].map({ $0 != row.value }) == true {
                // A conflicting reading can be a changed value or a name
                // collision. Neither is reliable for a cross-screen rank.
                values[id] = nil
                if ambiguous.count < 1024 { ambiguous.insert(id) }
                incomplete = true
                continue
            }
            guard values.count < 4096 || values[id] != nil else { incomplete = true; continue }
            values[id] = row.value
        }
        if !frame.comparison.reviewAreas.isEmpty { incomplete = true }
        let added = visible.filter { values[$0] != nil }.count
        var note = "当前列表累计辨认约\(count)个不同项目，本屏\(added)个。只统计已经见到的，不代表到底。"
        if priorCount > 0 && count <= priorCount { note += "未扩大已核对范围。不要重复滚动同一段。" }
        if incomplete { note += "有无法合并或待复核项，不可据此断定全列表排名。" }
        if order.rank == 1 && order.field != .price && order.field != .date,
           let edge = order.ascending ? values.values.min() : values.values.max() {
            note += "已辨认项中\(order.label)的数值为\(edge)（时长按秒），仍需核对原图及并列。"
        }
        return note
    }
}
