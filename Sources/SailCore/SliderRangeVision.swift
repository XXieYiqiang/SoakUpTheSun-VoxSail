import Foundation

/// Use a paired elapsed / total display, never the unpaired time in a hover preview.
package struct SliderRangeClock: Equatable, Sendable {
    package let elapsed, duration: Double
    package let box: CGRect
    package var ratio: Double { elapsed / duration }

    package static func read(in frame: Snapshot, around hint: CGPoint) throws -> Self? {
        guard let window = frame.windowBounds else { throw SailError("无法核对播放器窗口。") }
        var matches: [Self] = []
        let words = frame.words.filter { $0.area.valid && window.contains($0.area.center.inRect(frame.monitor.bounds)) }
        for word in words {
            let label = word.text.normalized
            let rect = word.area.rect(in:frame.monitor.bounds)
            if SliderRangeRequest.obstruction(label) || label == "ad" ||
               (rect.insetBy(dx:-15,dy:-15).contains(hint) && Boundary.sensitive(label)) {
                throw SailError("播放器存在广告、预览或受保护内容，未调节滑杆。")
            }
            guard !word.requiresReview, label.count <= 32, label.contains(":") else { continue }
            let pair = label.components(separatedBy:"/")
            guard pair.count == 2, let a = SliderRangeRequest.time(pair[0]),
                  let b = SliderRangeRequest.time(pair[1]), b > 0, a <= b else { continue }
            matches.append(.init(elapsed:a, duration:b, box:rect))
        }
        guard matches.count <= 1 else { throw SailError("检测到多个播放时间，无法唯一定位播放器。") }
        return matches.first
    }
}

/// Global Quartz points. The start and end are reachable knob centres.
package struct SliderRangeTrack: Equatable, Sendable {
    package let start, end, thumb: CGPoint
    package func point(at fraction: Double) -> CGPoint {
        CGPoint(x:start.x + (end.x-start.x)*fraction,y:start.y + (end.y-start.y)*fraction)
    }

    package func sameRail(as previous: Self) -> Bool {
        hypot(start.x-previous.start.x,start.y-previous.start.y) <= 2 &&
        hypot(end.x-previous.end.x,end.y-previous.end.y) <= 2
    }

    /// Non-writable AX sliders need a real value indicator and an independently
    /// readable value. Reject ambiguous direction and a mismatched travel range.
    package static func indicator(_ knob: CGRect, in rail: CGRect, vertical: Bool, fraction: Double) -> Self? {
        guard rail.contains(knob), knob.width >= 4, knob.height >= 4,
              (vertical ? rail.height / knob.height : rail.width / knob.width) >= 4 else { return nil }
        let center = CGPoint(x:knob.midX,y:knob.midY)
        let a = vertical ? CGPoint(x:center.x,y:rail.minY + knob.height/2) : CGPoint(x:rail.minX + knob.width/2,y:center.y)
        let b = vertical ? CGPoint(x:center.x,y:rail.maxY - knob.height/2) : CGPoint(x:rail.maxX - knob.width/2,y:center.y)
        return oriented(a,b,thumb:center,fraction:fraction)
    }

    private static func oriented(_ a: CGPoint, _ b: CGPoint, thumb: CGPoint, fraction: Double) -> Self? {
        let length = hypot(a.x-b.x,a.y-b.y)
        guard length >= 50, (0...1).contains(fraction) else { return nil }
        let actual = hypot(thumb.x-a.x,thumb.y-a.y) / length
        let tolerance = max(0.01, 1.5 / length)
        let increasing = abs(actual - fraction) <= tolerance
        let decreasing = abs(1 - actual - fraction) <= tolerance
        guard increasing != decreasing else { return nil }
        return Self(start:increasing ? a : b,end:increasing ? b : a,thumb:thumb)
    }

    /// A continuous thin rail must protrude on *both* sides of its centre
    /// exactly once. A buffering line, flat decoration or second rail fails.
    /// Work in the capture's native scale, not the 448px change thumbnail.
    package static func visual(in map: Luma, monitor: Monitor, window: CGRect, hint: CGPoint,
                               clock: SliderRangeClock, previous: Self? = nil,
                               revealedByHover: Bool = false) -> Self? {
        let bounds = monitor.bounds
        guard bounds.width > 0, bounds.height > 0, window.contains(hint), window.contains(clock.box),
              map.width >= 180, map.height >= 40 else { return nil }
        let sx = Double(map.width) / bounds.width, sy = Double(map.height) / bounds.height
        guard (0.5...4).contains(sx), (0.5...4).contains(sy) else { return nil }
        let x0 = max(1, Int((window.minX-bounds.minX)*sx))
        let x1 = min(map.width-1, Int((window.maxX-bounds.minX)*sx))
        let near = Int(((revealedByHover ? clock.box.midY : hint.y)-bounds.minY)*sy)
        let d = max(2, Int((4*sy).rounded())), pad = 3*d
        let distance = revealedByHover ? Int(84*sy) : 3*d
        let y0 = max(pad, near-distance), y1 = min(map.height-pad-1, near+distance)
        let minimum = Int(180*sx)
        guard x1-x0 > minimum, y0 <= y1 else { return nil }
        let pixels = map.pixels, w = map.width
        func value(_ x:Int, _ y:Int) -> Int { Int(pixels[y*w+x]) }
        func edge(_ x:Int, _ y:Int) -> Bool {
            let center = value(x,y)
            let above = center-value(x,y-d), below = center-value(x,y+d)
            return (above >= 21 && below >= 21) || (above <= -21 && below <= -21)
        }
        var candidates: [Self] = []
        for y in y0...y1 {
            var left = x0, right = x0-1, count = 0
            for x in x0...x1 {
                if x < x1 && edge(x,y) {
                    if count == 0 { left = x }
                    count += 1
                    right = x
                    continue
                }
                guard count > 0, x == x1 || x-right > 6*d else { continue }
                defer { count = 0 }
                let length = right-left+1
                guard length >= minimum, count*100 >= length*86, left > x0, right < x1-1 else { continue }
                let a = CGPoint(x:bounds.minX+Double(left)/sx,y:bounds.minY+(Double(y)+0.5)/sy)
                let b = CGPoint(x:bounds.minX+Double(right+1)/sx,y:a.y)
                guard hint.x >= a.x-2, hint.x <= b.x+2,
                      (a.x-12...b.x+12).contains(clock.box.midX),
                      abs(clock.box.midY-a.y) <= 84, window.contains(a), window.contains(b) else { continue }
                var protrusions = [Int]()
                for j in left...right {
                    let center = value(j,y)
                    guard abs(value(j,y-d)-center) < 20, abs(value(j,y+d)-center) < 20,
                          abs(value(j,y-pad)-center) >= 32, abs(value(j,y+pad)-center) >= 32 else { continue }
                    protrusions.append(j)
                }
                guard let lo = protrusions.first, let hi = protrusions.last,
                      hi-lo >= d/2, hi-lo <= 6*d, (hi-lo+1)*4 <= protrusions.count*5 else { continue }
                let knob = CGPoint(x:bounds.minX+Double(lo+hi+1)/(2*sx),y:a.y)
                if let previous {
                    let rightward = previous.end.x > previous.start.x
                    let rail = Self(start:rightward ? a : b,end:rightward ? b : a,thumb:knob)
                    guard rail.sameRail(as:previous), abs(rail.point(at:clock.ratio).x-knob.x) <=
                        max(2,(b.x-a.x)*min(0.01,1/clock.duration)) else { continue }
                    candidates.append(rail)
                } else if let rail = oriented(a,b,thumb:knob,fraction:clock.ratio) {
                    candidates.append(rail)
                } else if abs(clock.ratio-0.5) < 0.000001, abs(knob.x-(a.x+b.x)/2) <= 2 {
                    // Direction is ambiguous. This observation is useful only
                    // for a no-op at the midpoint, never to move elsewhere.
                    candidates.append(Self(start:a,end:b,thumb:knob))
                }
            }
        }
        guard let median = candidates.dropFirst(candidates.count/2).first,
              candidates.allSatisfy({ abs($0.thumb.x-median.thumb.x) <= 2 &&
                  abs($0.start.x-median.start.x) <= 2 && abs($0.end.x-median.end.x) <= 2 &&
                  abs($0.start.y-median.start.y) <= 4 }) else { return nil }
        return median
    }
}
