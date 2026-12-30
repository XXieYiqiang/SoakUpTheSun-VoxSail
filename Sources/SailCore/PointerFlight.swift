import Foundation

/// Accessed only for an on-screen cue. This capability never moves the physical
/// pointer, and the coordinates are not part of the planner's request.
@MainActor package protocol PointerPresenting: WorkSurface {
    var suppressPointerMotion: Bool { get }
    var usesSystemCursor: Bool { get }
    func pointerAnchor(on screen: Monitor) -> Spot?
}

extension PointerPresenting {
    package var usesSystemCursor: Bool { false }
}

/// Playback and dispatch consult the same clock. A new target may arrive
/// partway through a preview, before any input is eligible to be sent.
public struct PointerFlight: Equatable, Sendable {
    let from: Spot
    let target: Spot
    let start: TimeInterval
    let duration: Double
    private let tangent: Spot

    init(from previous: Spot?, to point: Spot, on monitor: Monitor, pace: Pace,
         following: Bool, start: TimeInterval, diameter: Int = Cadence().pointerDiameter,
         resuming flight: PointerFlight? = nil, reduceMotion: Bool = false,
         arrivingFrom earlier: Spot? = nil) {
        self.start = start
        target = point
        let width = max(1, Double(monitor.bounds.width))
        let height = max(1, Double(monitor.bounds.height))
        let size = Double(max(1, diameter))
        // With no cursor on this display, reveal a short approach on the
        // side that has room for the cue. Never sweep across a second screen.
        let inset = min(size * 3, min(width, height) / 8)
        let fallback = Spot(point.x + (point.x > 0.5 ? -inset : inset) / width,
                            point.y + (point.y > 0.5 ? -inset : inset) / height)
        let anchor = flight?.position(at: start) ?? previous
        let origin = anchor.flatMap { $0.valid ? $0 : nil } ?? fallback.clamped()
        let delta = Spot(point.x - origin.x, point.y - origin.y)
        let distance = hypot(delta.x * width, delta.y * height)
        guard !reduceMotion, distance >= 1 else {
            from = point
            duration = 0
            tangent = Spot(0, 0)
            return
        }
        from = origin
        // Measure changes of direction in display points, not in normalized
        // coordinates. A right angle on an ultrawide screen is still 90°.
        let velocity = flight?.velocity(at: start) ?? Spot(0, 0)
        let heading = velocity != Spot(0, 0) ? velocity : earlier.map {
            Spot(origin.x - $0.x, origin.y - $0.y)
        } ?? Spot(0, 0)
        let vx = heading.x * width, vy = heading.y * height
        let dot = vx * delta.x * width + vy * delta.y * height
        let along = hypot(vx, vy) > 0 ? max(-1, min(1, dot / (hypot(vx, vy) * distance))) : 0
        let diagonal = hypot(width, height)
        let difficulty = min(1, log1p(distance / size) / log1p(diagonal / size))
        // Keep the selected pace. Only the orienting part of the movement
        // can be saved by a nearby, already visible continuation. At a
        // reversal or a full-display crossing there is no such saving.
        let beat = Double(pace.travelMilliseconds) / 1000
        // Keep at least two nominal frames. A pace slower than regular
        // reserves its extra viewing time even for a very short hop.
        let floor = max(2.0 / 60, beat - Double(Pace.regular.travelMilliseconds) / 1000)
        let orient = min(2.0 / 60, (beat - floor) / 3)
        let continuity = following ? (1 + along) * 0.5 * (1 - distance / diagonal) : 0
        let seconds = floor + orient * (1 - continuity) + (beat - floor - orient) * difficulty * difficulty
        duration = seconds

        // A quintic segment comes to rest with zero velocity and zero
        // acceleration. A slope bounded by twice the span keeps each axis
        // monotone, even if the next target changes during the approach.
        func component(_ v: Double, _ span: Double) -> Double {
            guard span != 0 else { return 0 }
            return span * min(2, max(0, v * seconds / span)) * max(0, along)
        }
        tangent = Spot(component(velocity.x, delta.x), component(velocity.y, delta.y))
    }

    public func remaining(at now: TimeInterval) -> Int {
        let left = duration - max(0, now - start)
        guard now < start + duration, left > 0 else { return 0 }
        return Int(ceil(left * 1000))
    }

    private func velocity(at now: TimeInterval) -> Spot {
        guard duration > 0, now > start, now < start + duration else { return Spot(0, 0) }
        let t = (now - start) / duration
        let travel = 30 * t * t * (1 - t) * (1 - t)
        let carry = (1 - t) * (1 - t) * (1 + 2 * t - 15 * t * t)
        return Spot(((target.x - from.x) * travel + tangent.x * carry) / duration,
                    ((target.y - from.y) * travel + tangent.y * carry) / duration)
    }

    public func position(at now: TimeInterval) -> Spot {
        guard duration > 0, now < start + duration else { return target }
        guard now > start else { return from }
        let t = (now - start) / duration
        let travel = t * t * t * (10 + t * (6 * t - 15))
        let carry = t * (1 - t) * (1 - t) * (1 - t) * (1 + 3 * t)
        func axis(_ a: Double, _ b: Double, _ v: Double) -> Double {
            min(max(a, b), max(min(a, b), a + (b - a) * travel + v * carry))
        }
        return Spot(axis(from.x, target.x, tangent.x), axis(from.y, target.y, tangent.y))
    }
}
