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

    // Compare full-resolution scan lines. A thumbnail can miss the decimal
    // point of a counter. Nil means unchanged, full means no safe crop.
    static func changedBand(_ current:Snapshot, _ scene:Snapshot) async -> Patch? {
        if current.taken == scene.taken, let image = current.image, image === scene.image { return nil }
        guard let image = current.image, let old = scene.image,
              image.width == old.width, image.height == old.height,
              image.bitsPerPixel == 32, old.bitsPerPixel == 32,
              image.bitmapInfo == old.bitmapInfo, image.colorSpace == old.colorSpace,
              let a=image.dataProvider?.data, let b=old.dataProvider?.data,
              let x=CFDataGetBytePtr(a), let y=CFDataGetBytePtr(b),
              image.bytesPerRow >= image.width*4, old.bytesPerRow >= old.width*4,
              CFDataGetLength(a)/image.bytesPerRow >= image.height,
              CFDataGetLength(b)/old.bytesPerRow >= old.height else { return .full }
        defer { withExtendedLifetime((a,b)) {} }
        func differs(_ row:Int) -> Bool {
            memcmp(x + row*image.bytesPerRow,y + row*old.bytesPerRow,image.width*4) != 0
        }
        let rows = 0..<image.height
        guard let first = rows.first(where:differs), let last = rows.last(where:differs) else { return nil }
        let h = Double(image.height)
        return Patch(0,Double(first)/h,1,Double(last-first+1)/h)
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
            wake.continuation.finish()
        }
        defer { timer.cancel() }
        for await _ in wake.stream { break }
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
