import Foundation

/// Only the current task owns this frame. It is never placed in Trip's
/// persisted statistics, a request ledger, or a timing sample.
struct ComparisonFrame: Sendable {
    let task:UUID
    let scene:Snapshot
    let intent:ViewRequirement
    let comparison:MetricComparison
    func matches(_ current:Snapshot,task:UUID) -> Bool {
        self.task == task && current.canKeepCue(from:scene) &&
        current.browserTitleID == scene.browserTitleID &&
        current.image?.width == scene.image?.width && current.image?.height == scene.image?.height
    }
    nonisolated func unchanged(_ current:Snapshot,task:UUID) async -> Bool {
        guard matches(current,task:task) else { return false }
        // Identical luma thumbnails cannot prove two small numbers match.
        // Reuse text across a frame only when the source pixels match too.
        if current.taken == scene.taken && current.image === scene.image { return true }
        if let image=current.image,let old=scene.image, current.sample == scene.sample,
           image.bytesPerRow == old.bytesPerRow, image.bitsPerPixel == old.bitsPerPixel,
           image.bitmapInfo == old.bitmapInfo, let a=image.dataProvider?.data, let b=old.dataProvider?.data {
            return CFEqual(a,b)
        }
        return !current.words.isEmpty && current.words == scene.words
    }
    var regions:[Patch] {
        let areas = comparison.reviewAreas
        guard areas.count > 1 else { return areas }
        // Group uncertain cells on the same text band. Keep full-screen
        // coordinates and the icon to the left. Never crop away context
        // on the original image.
        var rows = [Patch]()
        for area in areas.sorted(by:{ $0.y < $1.y }) where area.valid {
            if let index = rows.firstIndex(where:{ abs($0.center.y-area.center.y) < 0.055 }) {
                let old = rows[index]
                let x = min(old.x,area.x), y = min(old.y,area.y)
                rows[index] = Patch(x,y,max(old.x+old.w,area.x+area.w)-x,max(old.y+old.h,area.y+area.h)-y)
            } else { rows.append(area) }
        }
        return rows.filter { $0.valid && $0.h < 0.32 }.prefix(2).map {
            Patch(around:$0.center,width:$0.w+0.08,height:$0.h+0.062)
        }
    }
    var localAnswer: String? {
        let words = intent.words.normalized
        guard intent.singleScreen, !comparison.winners.isEmpty, comparison.winners.count <= 6,
              comparison.winners.allSatisfy({ $0.area.valid && !$0.title.isEmpty }),
              !words.hasAny(["为什么","说明","解释","分析","并且","排除","除了","不要","第一个","前两","前三","只看","颜色","箭头","框出","按照","筛选","排序","然后打开","而且","作者是","今天","昨天","今年","本周","仅限","小于","大于","这些里面的","这几个","第几行","上面","下面","左边","右边","左侧","右侧","超过","之内","以内","之前","之后","指定","包含","限定","选一个","推荐"])
        else { return nil }
        return comparison.answer
    }
}

extension Trip {
    /// Only a verified task result allows the success label. A suggested
    /// action, a hover or a pointer preview is not a receipt.
    var unmetDelivery:String? {
        if missingGraphic { return "没有在目标画面上确认标注。" }
        if !rehearsal && !rangeVerified && SliderRangeRequest(goal) != nil { return "尚未核实滑杆的实际位置。" }
        if viewRule?.scope == .openMarked && markedTarget != nil { return "已标注，尚未确认打开同一对象。" }
        return nil
    }
}
