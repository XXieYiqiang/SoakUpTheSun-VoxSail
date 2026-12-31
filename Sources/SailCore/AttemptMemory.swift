import Foundation

@MainActor package protocol ScrollTargeting: AnyObject {
    func scrollTarget(in scene:Snapshot) -> Spot?
}

extension Snapshot {
    // Anchor in the visible part of the foreground window. Pointer position
    // is not a selection — it may still be over the previous text field.
    var visibleWindowPatch: Patch? {
        let box = (windowBounds ?? monitor.bounds).intersection(monitor.bounds)
        guard !box.isEmpty, !box.isNull else { return nil }
        let corner = monitor.normalized(box.origin)
        let area = Patch(corner.x,corner.y,box.width/monitor.bounds.width,box.height/monitor.bounds.height)
        return area.valid ? area : nil
    }

    package var scrollAnchor: Spot? { scrollCandidates.first }

    package var scrollCandidates: [Spot] {
        let box = (windowBounds ?? monitor.bounds).intersection(monitor.bounds)
        guard !box.isNull, box.width >= 36, box.height >= 48 else { return [] }
        return [(0.50,0.58),(0.64,0.70),(0.37,0.43)].compactMap { fraction in
            let point = CGPoint(x:box.minX + box.width * fraction.0,y:box.minY + box.height * fraction.1)
            if case .bounds(let field) = focus.editorArea, field.height < box.height/4,
               field.insetBy(dx:-4,dy:-4).contains(point) { return nil }
            return monitor.normalized(point)
        }
    }
}

/// Keep local, transient evidence of unsuccessful methods across replanning.
struct AttemptMemory: Sendable {
    struct Place: Equatable, Sendable {
        let display, window: UInt32
        let process: Int32
        let launched: Date?
        let page: Int?
        init(_ scene:Snapshot) {
            display = scene.monitor.id; window = scene.focus.window
            process = scene.focus.process; launched = scene.focus.launched; page = scene.browserTitleID
        }
    }
    private struct Attempt: Sendable {
        let context: Place
        let method: String
        let point: Spot
        let area: Patch
        let signature: [UInt8]
    }
    private var attempts = [Attempt]()
    private var scrollPlace: Place?
    private var trail = [[UInt8]]()
    private var scrollPane:Patch?
    private var exhausted: (at: Spot, direction:Int, image:[UInt8])?

    /// Coarse block means are compared by coverage. No screenshot or
    /// recognized text is written to the history or to the timing log.
    static func cells(_ scene: Snapshot, area:Patch = .full) -> [UInt8] {
        guard let sample = scene.sample, area.valid else { return [] }
        let rect = area.rect(in:CGRect(x:0,y:0,width:sample.width,height:sample.height))
        let w = sample.width
        var result = [UInt8]()
        result.reserveCapacity(120)
        for row in 0..<10 {
            for column in 0..<12 {
                var sum = 0
                for i in 0..<3 {
                    let y = min(sample.height-1,Int(rect.minY + (Double(row*3+i)+0.5)*rect.height/30))
                    for j in 0..<3 {
                        let x = min(w-1,Int(rect.minX + (Double(column*3+j)+0.5)*rect.width/36))
                        sum += Int(sample.pixels[y*w+x])
                    }
                }
                result.append(UInt8(sum/9))
            }
        }
        return result
    }
    private static func same(_ a:[UInt8], _ b:[UInt8]) -> Bool {
        guard a.count == b.count else { return false }
        return zip(a,b).lazy.filter { abs(Int($0)-Int($1)) > 15 }.prefix(17).count < 17
    }
    mutating func tried(_ method:String, around area:Patch, scene:Snapshot) -> Bool {
        let place = Place(scene)
        for old in attempts where old.method == method && old.context == place &&
            old.point.distance(to:area.center) < max(0.025,min(old.area.w,old.area.h)*0.25) &&
            abs(old.area.w-area.w)<0.045 && abs(old.area.h-area.h)<0.045 {
            if Self.same(old.signature,Self.cells(scene,area:old.area)) { return true }
        }
        if attempts.count >= 12 { attempts.removeFirst() }
        attempts.append(Attempt(context:place,method:method,point:area.center,area:area,
                                signature:Self.cells(scene,area:area)))
        return false
    }

    static func explicitScroll(_ goal:String) -> Bool {
        let latest = RequestContinuity.latest(goal).normalized
        return latest.hasAny(["滚","翻","滑","往下","往上","下拉","上拉","scroll"]) &&
            latest.hasAny(["继续","再来","再往","一直","多次","连续","再滚","再滑","两次","三次","再翻","again"])
    }
    func stalls(_ action:SailAction, in scene:Snapshot, goal:String) -> Bool {
        guard case .scroll(let lines,let p) = action, let exhausted, scrollPlace == Place(scene),
              !Self.explicitScroll(goal), lines.signum() == exhausted.direction else { return false }
        let point = p ?? scene.scrollAnchor ?? Spot(0.5,0.5)
        return point.distance(to:exhausted.at) < 0.28 && Self.same(exhausted.image,Self.cells(scene,area:scrollPane ?? .full))
    }
    /// Confirm vertical displacement in independent bands of the same pane.
    /// An animated card, focus flash or changing spinner is insufficient.
    static func moved(_ a:Luma, _ b:Luma, at point:Spot, lines:Int, pane:Patch = .full) -> Bool {
        let w = a.width, h = a.height
        guard w == b.width, h == b.height, w>=24, h>=32 else { return false }
        guard lines != 0, point.valid, pane.valid, pane.contains(point) else { return false }
        let left = max(0,Int(pane.x*Double(w)))
        let span = min(w-left,Int(pane.w*Double(w)))
        let top = max(0,Int(pane.y*Double(h)))
        let height = min(h-top,Int(pane.h*Double(h)))
        guard span >= 12, height >= 22 else { return false }
        let band = min(span,w/2)
        let x0 = max(left,min(left+span-band,Int(point.x*Double(w))-band/2))
        var best = [Int:Int]()
        for col in 0..<6 {
            let x = x0 + (col*2+1)*band/12
            let y0 = top+height/8, y1 = top+height-height/12
            func score(_ shift:Int) -> Double {
                var error = 0, n = 0
                for y in stride(from:max(y0,y0-shift),to:min(y1,y1-shift),by:max(1,h/80)) {
                    error += min(64,abs(Int(a.pixels[y*w+x])-Int(b.pixels[(y+shift)*w+x])))
                    n += 1
                }
                return Double(error)/Double(max(n,1))
            }
            let stationary = score(0)
            guard stationary > 5 else { continue }
            var winner = 0, loss = stationary * 0.58
            for dy in -(height/2)...(height/2) where abs(dy)>1 {
                let d = score(dy)
                if d < loss { winner = dy; loss = d }
            }
            guard winner.signum() == lines.signum() else { continue }
            for v in (winner-1)...(winner+1) {
                best[v,default:0] += 1
                if best[v,default:0] >= 3 { return true }
            }
        }
        return false
    }
    mutating func scroll(_ lines:Int, at spot:Spot?, from before:Snapshot, to after:Snapshot, pane:Patch = .full, offset:Double? = nil) -> Bool {
        let point = spot ?? before.scrollAnchor ?? Spot(0.5,0.5)
        guard lines != 0, point.valid, pane.valid, pane.contains(point),
              before.windowBounds == after.windowBounds, after.canKeepCue(from:before),
              after.browserTitleID == before.browserTitleID else { return false }
        let old = Self.cells(before,area:pane), new = Self.cells(after,area:pane)
        if scrollPlace != Place(before) || scrollPane != pane || (trail.last.map { !Self.same($0,old) } ?? true) {
            scrollPlace = Place(before); scrollPane = pane; trail = [old]
        }
        let repeated = trail.contains { !$0.isEmpty && Self.same($0,new) }
        let moved = before.sample.flatMap { a in after.sample.map { Self.moved(a,$0,at:point,lines:lines,pane:pane) } } ?? false
        var displacements = [Int:Int]()
        let labels = Dictionary(grouping:after.words.filter { !$0.requiresReview },by:\.text)
        let original = Dictionary(grouping:before.words.filter { !$0.requiresReview },by:\.text)
        let body = CGRect(x:pane.x,y:pane.y+pane.h*0.12,width:pane.w,height:pane.h*0.84)
        func inside(_ box:WordBox) -> Bool {
            let p = box.area.center
            return body.contains(CGPoint(x:p.x,y:p.y))
        }
        for group in original.values where group.count == 1 {
            guard let box = group.first, box.text.count >= 3, inside(box),
                  let matches=labels[box.text], matches.count==1, inside(matches[0]),
                  abs(matches[0].area.x-box.area.x)<0.02 else { continue }
            let delta = Int(((matches[0].area.y-box.area.y)*50).rounded())
            if delta != 0 { displacements[delta,default:0] += 1 }
        }
        let anchors = displacements.contains { $0.key.signum() == lines.signum() && $0.value >= 2 }
        let contrary = displacements.contains { $0.key.signum() == -lines.signum() && $0.value >= 2 }
        // A sparse page can move while most coarse cells stay white. A
        // repeated multi-screen cycle still needs an independent offset.
        let visual = !contrary && (anchors || moved) && (!repeated || trail.count == 1)
        // AX offsets grow downward while content moves upward.
        let advanced = !contrary && (offset.map { $0.isFinite && $0 * Double(lines.signum()) < 0 } ?? visual)
        if trail.count >= 6 { trail.removeFirst() }
        if !new.isEmpty { trail.append(new) }
        exhausted = advanced ? nil : (point,lines.signum(),new)
        return advanced
    }
}
