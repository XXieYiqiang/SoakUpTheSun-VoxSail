import Foundation

/// Carry only timing evidence across consecutive waits on the same surface.
/// A slow planner, an old capture, or another window cannot earn quiet time.
struct ScreenWait: Sendable {
    private struct Owner: Equatable, Sendable {
        let display: UInt32
        let process: Int32
        let launched: Date?
        let window: UInt32
        let page: Int?
    }
    private var owner: Owner?
    private var observations = 0
    private var bounded = false

    private static func identity(_ scene: Snapshot) -> Owner {
        Owner(display:scene.monitor.id,process:scene.focus.process,launched:scene.focus.launched,
              window:scene.focus.window,page:scene.browserTitleID)
    }

    // Screen motion can come from an unrelated animation. Only a new page,
    // window, input or goal grants another full observation interval.
    func redirect(on scene:Snapshot) -> Bool {
        bounded && owner == Self.identity(scene) && (expedited || unchanged > 0 || observations >= 2)
    }

    static func implicit(goal:String) -> Bool {
        let request = RequestContinuity.latest(goal).normalized
        return request.range(of:#"(?:等(?:待|到|它|他|她|一下|一会|几秒|[0-9一二三四五六七八九十]+[秒分])|稍等|监控|留意|盯着|观察|持续|定时|提醒|加载完|出现时|完成后|wait|monitor|until|watch)"#,
                             options:.regularExpression) == nil
    }
    private(set) var since: ContinuousClock.Instant?
    private(set) var expedited = false
    mutating func expedite() { expedited = true }
    private(set) var unchanged = 0
    private(set) var quiet: TimeInterval = 0

    mutating func begin(in scene: Snapshot, implicit: Bool = false) {
        let current = Self.identity(scene)
        if owner != current || bounded != implicit {
            self = Self()
            owner = current
            bounded = implicit
        }
        if since == nil { since = .now }
    }

    // A live stream can save polls, but cannot extend an explicit timeout.
    func seconds(requested: Int, limit: Int, sees _: Bool) -> Int {
        max(1, min(600, requested, limit))
    }

    mutating func finish(changed: Bool, observedQuiet: TimeInterval = 0) {
        observations += 1
        if changed {
            if !bounded { self = Self() }
            quiet = 0
            unchanged = 0
            return
        }
        unchanged += 1
        quiet = observedQuiet.isFinite ? min(600, max(0, observedQuiet)) : 0
    }
}

/// Local to one observation loop. Measure capture plus delivery on the worker's
/// monotonic clock. A slow capture consumes part of the next sampling period.
/// Leave idle time even if capturing alone is slower than the selected rate.
struct FramePacing: Sendable {
    let period: TimeInterval
    private var load: TimeInterval = 0
    private(set) var cost: TimeInterval = 0

    init(_ cadence: Cadence) {
        period = cadence.fps > 0 ? 1 / Double(cadence.fps) : Double(cadence.tickMS) / 1_000
    }

    mutating func captured(in seconds: TimeInterval) {
        guard seconds.isFinite, seconds >= 0 else { return }
        cost = min(seconds, 0.4)
        load = max(cost, (load * 3 + cost) / 4)
    }

    var minimumRest: TimeInterval {
        max(period - cost, period / 3, load / 2)
    }

    func rest(for cycle: TimeInterval) -> TimeInterval {
        max(minimumRest, cycle - cost)
    }
}

/// Detect fresh candidates on every observation. Backoff changes the time of
/// the next capture only. It never vetoes a change that has already arrived.
struct WaitReview: Sendable {
    private let baseline: Snapshot?
    private var prior: Snapshot?
    private var motion = MotionTiles()
    private var pacing: FramePacing
    private let confirmation: TimeInterval
    private let ordinary: TimeInterval
    private let idleLimit: TimeInterval
    private let response: TimeInterval
    private var lastElapsed: TimeInterval = 0
    private var repeatedFor: TimeInterval = 0
    private(set) var quiet: TimeInterval
    private(set) var fresh = false

    init(waits: Int, sees: Bool, cadence: Cadence = Cadence(), pace: Pace = .regular,
         baseline scene: Snapshot? = nil, observedQuiet: TimeInterval = 0) {
        let timing = cadence.normalized
        let detector = timing.detector
        let sampling = FramePacing(timing)
        pacing = sampling
        let frame = sampling.period
        let factor: Double = switch pace {
        case .brisk: 0.8
        case .regular: 1
        case .gentle: 1.5
        }
        confirmation = max(frame, min(0.2, detector.quiet / 2))
        ordinary = max(2 * frame, min(0.45, detector.quiet * factor))
        // The video channel can wake us between polls. Without it, cap the
        // detection gap more tightly, even during a long, stationary page.
        idleLimit = max(ordinary, min(1.2, detector.minimum * (sees ? 3 : 2)))
        response = max(detector.minimum, detector.deadline / 2)
        quiet = waits > 0 && observedQuiet.isFinite ? min(600, max(0, observedQuiet)) : 0
        baseline = scene.map { $0.motionReference(keepingWords: $0.sample == nil) }
        prior = baseline
    }

    var minimumRest: TimeInterval { pacing.minimumRest }

    mutating func allows(_ current: Snapshot, elapsed: TimeInterval, notified: Bool,
                         capture: TimeInterval = 0) -> Bool {
        fresh = false
        guard elapsed.isFinite, elapsed >= lastElapsed else { return false }
        pacing.captured(in: capture)
        let gap = elapsed - lastElapsed
        lastElapsed = elapsed
        if notified { quiet = 0 }
        if let prior, current.taken <= prior.taken {
            repeatedFor = min(idleLimit, repeatedFor + gap)
            return false
        }
        fresh = true
        repeatedFor = 0
        if let prior {
            if motion.changed(current, since: prior) || notified {
                quiet = 0
            } else {
                // Long pauses and suspension are not proof of an idle page.
                quiet = min(600, quiet + min(gap, idleLimit + pacing.cost))
            }
        }
        prior = current.motionReference(keepingWords: current.sample == nil)
        return baseline.map { current.maybeChanged(since: $0) } ?? true
    }

    func interval(elapsed: TimeInterval, pending: Bool, allowed: Bool, activation: TimeInterval?) -> TimeInterval {
        if pending && allowed { return pacing.rest(for: confirmation) }
        let exposure = quiet + repeatedFor
        var cycle = ordinary + (idleLimit - ordinary) * exposure / (response + exposure)
        if let activation, activation.isFinite, activation > 0, elapsed < max(response, activation) {
            cycle = min(cycle, max(confirmation, activation / 2))
        }
        return pacing.rest(for: cycle)
    }
}
