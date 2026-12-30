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
        return await Self.changedBand(current,scene) == nil
    }

    struct Change: Sendable {
        let band: Patch
        let evidenceChanged: Bool
        // Only a sparse motion footprint is useful. A page-wide update
        // must never qualify as incidental animation.
        let motion: Set<Int>
        func repeatsMotion(of prior:Change) -> Bool {
            !evidenceChanged && !motion.isEmpty && motion.isSubset(of:prior.motion)
        }
    }

    // The enclosing band is for OCR only. Test the actual two-dimensional
    // footprint of each uncertain cell and pin against full-resolution
    // bytes, including a single changed decimal point.
    static func change(_ current:Snapshot, _ scene:Snapshot, watching:[Patch] = []) async -> Change? {
        if current.taken == scene.taken, let image = current.image, image === scene.image { return nil }
        guard let image = current.image, let old = scene.image,
              image.width == old.width, image.height == old.height,
              image.bitsPerPixel == 32, old.bitsPerPixel == 32,
              image.bitmapInfo == old.bitmapInfo, image.colorSpace == old.colorSpace,
              let a=image.dataProvider?.data, let b=old.dataProvider?.data,
              let x=CFDataGetBytePtr(a), let y=CFDataGetBytePtr(b),
              image.bytesPerRow >= image.width*4, old.bytesPerRow >= old.width*4,
              CFDataGetLength(a)/image.bytesPerRow >= image.height,
              CFDataGetLength(b)/old.bytesPerRow >= old.height else {
            return Change(band:.full,evidenceChanged:true,motion:[])
        }
        defer { withExtendedLifetime((a,b)) {} }
        func differs(_ row:Int) -> Bool {
            memcmp(x + row*image.bytesPerRow,y + row*old.bytesPerRow,image.width*4) != 0
        }
        let rows = 0..<image.height
        guard let first = rows.first(where:differs), let last = rows.last(where:differs) else { return nil }
        let h = Double(image.height)
        let band = Patch(0,Double(first)/h,1,Double(last-first+1)/h)
        let bounds = CGRect(x:0,y:0,width:image.width,height:image.height)
        let touched = watching.contains { area in
            guard area.valid else { return true }
            let rect = area.rect(in:bounds).integral.intersection(bounds)
            guard !rect.isEmpty else { return true }
            let top = max(first,Int(rect.minY)), end = min(last+1,Int(rect.maxY))
            guard top < end else { return false }
            let offset = Int(rect.minX)*4, bytes = Int(rect.width)*4
            return (top..<end).contains { row in
                memcmp(x + (row*image.bytesPerRow + offset), y + (row*old.bytesPerRow + offset), bytes) != 0
            }
        }
        func sparseMotion() -> Set<Int> {
            guard !watching.isEmpty else { return [] }
            let side = 16
            let columns = (image.width + side - 1) / side
            let limit = image.width * image.height / (side * side * 50)
            var tiles = Set<Int>()
            for row in first...last where differs(row) {
                let left = x + row*image.bytesPerRow, right = y + row*old.bytesPerRow
                let base = (row/side)*columns
                for column in 0..<columns {
                    let start = column * side
                    let length = min(side,image.width-start)*4
                    if memcmp(left + start*4,right + start*4,length) != 0 {
                        tiles.insert(base + column)
                        if tiles.count > limit { return [] }
                    }
                }
            }
            return tiles
        }
        return Change(band:band,evidenceChanged:touched,motion:sparseMotion())
    }

    static func changedBand(_ current:Snapshot, _ scene:Snapshot) async -> Patch? {
        await change(current,scene)?.band
    }

    @MainActor func refreshed(_ current:Snapshot, band:Patch, using reader:any ScreenTextReading) async throws -> [WordBox] {
        guard let image=current.image, !scene.words.isEmpty, band.h < 0.35 else {
            return try await reader.readLabels(in:current)
        }
        // Leave two lines of context. If the crop would cut an old word,
        // read the entire frame instead of keeping half a stale label.
        let padding = max(0.044,2 * (scene.words.map(\.area.h).sorted()[scene.words.count/2]))
        let h = Double(image.height)
        let top = max(0,floor((band.y-padding)*h))
        let bottom = min(h,ceil((band.y+band.h+padding)*h))
        let region = Patch(0,top/h,1,(bottom-top)/h)
        func crosses(_ box:WordBox, _ y:Double) -> Bool { box.area.y < y && box.area.y+box.area.h > y }
        guard ExecutionFeatures.regionReview, region.h < 0.52,
              !scene.words.contains(where:{crosses($0,top/h) || crosses($0,bottom/h)}),
              let part=image.cropping(to:CGRect(x:0,y:top,width:Double(image.width),height:bottom-top)) else {
            return try await reader.readLabels(in:current)
        }
        let slice = Snapshot(monitor:current.monitor,focus:current.focus,image:part)
        let updated = try await reader.readLabels(in:slice)
        if updated.contains(where:{ ($0.area.y < 0.008 && top > 0) ||
            ($0.area.y+$0.area.h > 0.992 && bottom < h) }) {
            return try await reader.readLabels(in:current)
        }
        let kept = scene.words.filter { !region.contains($0.area.center) }
        LatencyTrace.record(.metricRegion,task:task,kind:.observe,count:updated.count)
        return kept + updated.map { WordBox($0.text,region.projecting($0.area),requiresReview:$0.requiresReview) }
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

extension Luma {
    // Texture spread over several rows distinguishes image collections
    // from a single hero image or a mostly blank table. This is only a
    // scheduling hint. It cannot establish that two frames are identical.
    var hasDenseImageRows: Bool {
        guard width >= 96, height >= 72 else { return false }
        let w = width / 8, h = height / 6
        var rows = 0
        for row in 0..<6 {
            var busy = 0
            for col in 0..<8 {
                var detail = 0
                for y in row*h+1..<(row+1)*h {
                    for x in col*w+1..<(col+1)*w {
                        let i = y*width+x
                        let p = Int(pixels[i])
                        if abs(p-Int(pixels[i-1])) + abs(p-Int(pixels[i-width])) > 36 { detail += 1 }
                    }
                }
                if detail * 5 > (h-1)*(w-1) { busy += 1 }
            }
            if busy >= 4 { rows += 1 }
            if rows >= 2 { return true }
        }
        return false
    }

    // Repeated, empty panels are a reason to sample once more, never
    // evidence for ranking or a reason to delay a static document.
    var hasPlaceholders:Bool {
        guard width >= 100, height >= 80 else { return false }
        let span = width / 10, depth = height / 16
        for y in stride(from:0,to:height-depth,by:max(2,depth/2)) {
            var x = 0, shades = [Int]()
            while x + span < width {
                let start = x
                let value = Int(pixels[y*width+x])
                repeat { x += 1 } while x < width && abs(Int(pixels[y*width+x]) - value) <= 2
                guard x-start >= span, x-start < width/2, (10...249).contains(value) else { continue }
                let empty = stride(from:start+2,to:x-1,by:4).allSatisfy { column in
                    stride(from:y+2,through:y+depth,by:3).allSatisfy {
                        abs(Int(pixels[$0*width+column])-value) <= 3
                    }
                }
                if empty {
                    if shades.contains(where:{ abs($0-value) <= 3 }) { return true }
                    shades.append(value)
                }
            }
        }
        return false
    }
}

/// Only planners that can start from pixels alone opt into deferred OCR.
@MainActor protocol PixelComparisonPlanner: ScreenPlanner {
    var canDeferComparisonLabels: Bool { get }
}

extension ModelPlanner: PixelComparisonPlanner {
    var canDeferComparisonLabels: Bool { isPrivateSession }
}

extension Proposal {
    /// An already-decoded, standalone annotation does not consume a
    /// label. Every other proposal still follows its normal OCR checks.
    var onlyMarks: Bool {
        guard !sequence, instructions.count == 1, case .direct(let step) = instructions.first else { return false }
        switch step.action {
        case .paint(let pins,_,_): return !pins.isEmpty && pins.allSatisfy { $0.style == .ring }
        case .answer: return step.replyPin?.style == .ring
        default: return false
        }
    }
}

/// The OCR job has a single owner. Its completion races only a local timer.
/// Once the planner starts, the job provides evidence and cannot issue a mark.
@MainActor final class ComparisonRead {
    private final class Output { var labels:[WordBox]?; var ms = 0 }
    private let output = Output()
    var result:[WordBox]? { output.labels }
    var elapsedMS: Int { output.ms }
    private let wake = AsyncStream<Void>.makeStream(bufferingPolicy:.bufferingNewest(1))
    let job:Task<[WordBox],Error>
    init(reader:any ScreenTextReading, scene:Snapshot) {
        let began = ContinuousClock.now
        job = Task(priority:.userInitiated) { [output, wake] in
            defer { wake.continuation.finish() }
            let labels = (try? await reader.readLabels(in:scene)) ?? []
            try Task.checkCancellation()
            output.ms = LatencyTrace.ms(since:began)
            output.labels = labels
            return labels
        }
    }
    func within(_ limit:Duration) async -> [WordBox]? {
        if let result { return result }
        let timer = Task { [wake] in
            do { try await Task.sleep(for:limit) } catch { return }
            // Expire only this observation. The OCR job owns completion
            // so a later layout check may still await the same result.
            wake.continuation.yield(())
        }
        defer { timer.cancel() }
        var iterator = wake.stream.makeAsyncIterator()
        _ = await iterator.next()
        return result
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
