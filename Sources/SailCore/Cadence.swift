import Foundation

@MainActor package protocol AdaptiveCaptureSurface: WorkSurface {
    func activeBurstRate(for display: UInt32) -> Int?
}

/// Applied at task boundaries; a later preference change cannot relax a pending verification.
public struct Cadence: Sendable, Codable, Equatable {
    // Reference rate for the settling controls and upper bound for local
    // automatic bursts. The reader selects a rate when a stream opens.
    private static let streamHz = 30
    private static let quietMS = Int(ceil(4_000.0 / Double(streamHz) / 25)) * 25
    private static let initialMS = quietMS * 2
    private static let maximumMS = initialMS * 4
    public var pipeline = true
    // An old file cannot tell us whether 30 was picked by hand. All rates
    // without the opt-in bit, including single screenshots, remain fixed.
    private var automaticCapture: Bool? = true
    public var fps = Cadence.streamHz {
        didSet { automaticCapture = false }
    }
    public var adaptiveCapture: Bool {
        get { automaticCapture == true && fps == Self.streamHz }
        set {
            if newValue { fps = Self.streamHz }
            automaticCapture = newValue
        }
    }
    public var calmMS = Cadence.quietMS
    public var firstMS = Cadence.initialMS
    public var deadlineMS = Cadence.maximumMS
    // Older settings had only the three intervals. Keep a hand-tuned
    // profile manual even if it coincides with a newer set of defaults.
    private var intervalVersion: Int? = 1
    private var automaticWait: Bool? = true
    public var adaptiveSettling: Bool {
        get {
            if let automaticWait { return automaticWait }
            let values = (calmMS, firstMS, deadlineMS)
            if intervalVersion == nil { return values == (150, 350, 1500) }
            return values == (Self.quietMS, Self.initialMS, Self.maximumMS)
        }
        set { automaticWait = newValue }
    }
    public var pointerRestMS = 50
    public var pointerLimitMS = 1600
    public var pointerDiameter = 20
    public var trackingSeconds = 180
    public var idleSeconds = 1800
    // The local "wait for loading" command requests half a minute. A progress
    // check midway through the standard 40-step allowance can still be useful.
    public var watchSeconds = 30
    public var reminderSteps = 20
    public init() {}
    public var normalized: Cadence {
        var result = self
        result.automaticWait = adaptiveSettling
        result.fps = fps == 0 ? 0 : min(60, max(5, fps))
        result.automaticCapture = adaptiveCapture
        result.calmMS = min(900, max(100, calmMS))
        result.firstMS = min(1800, max(result.calmMS, firstMS))
        result.deadlineMS = min(5000, max(result.firstMS, deadlineMS))
        result.pointerRestMS = min(500, max(25, pointerRestMS))
        result.pointerLimitMS = min(5000, max(result.pointerRestMS, pointerLimitMS))
        result.pointerDiameter = min(60, max(14, pointerDiameter))
        result.trackingSeconds = min(600, max(10, trackingSeconds))
        result.idleSeconds = idleSeconds == 0 ? 0 : min(7200, max(60, idleSeconds))
        result.watchSeconds = min(600, max(1, watchSeconds))
        result.reminderSteps = reminderSteps == 0 ? 0 : min(100, max(5, reminderSteps))
        return result
    }
    public var tickMS: Int { fps == 0 ? 65 : max(17, Int(1000.0 / Double(max(1, fps)))) }
    /// Keep the task settings intact. Only the current observation loop
    /// needs the actual interval of the stream feeding it.
    func sampling(at rate: Int?) -> Cadence {
        guard adaptiveCapture, let rate, rate >= 5, rate < fps else { return self }
        var sampled = self
        sampled.fps = rate
        return sampled
    }
    var detector: Stillness {
        Stillness(minimum: Double(firstMS) / 1000, quiet: Double(calmMS) / 1000, deadline: Double(deadlineMS) / 1000)
    }
    /// Repeated targets and guide mode always retain the regular preview.
    func actionPreview(elapsedSeconds: Double?, pace: Pace, grouped: Bool, direct: Bool) -> Int {
        let usual = pointerWait(elapsedSeconds: elapsedSeconds, pace: pace)
        guard pipeline, direct, pace != .gentle else { return usual }
        let duration = pace == .brisk ? (grouped ? 27 : 48) : (grouped ? 43 : 82)
        let shown = elapsedSeconds.map { $0.isFinite ? max(0, min(1, $0)) : 0 } ?? 0
        return min(usual, max(0, duration - Int(shown * 1000)))
    }
    func pointerWait(elapsedSeconds: Double?, pace: Pace) -> Int {
        let normal = pace.travelMilliseconds
        guard pipeline, let elapsedSeconds, elapsedSeconds.isFinite, elapsedSeconds >= 0 else { return normal }
        return max(0, normal - Int(min(1, elapsedSeconds) * 1000))
    }
}

public struct PointerQuietTime: Sendable {
    /// A position sampled while preparing the current live plan. Credit
    /// elapsed time only if Quartz confirms *no* input in the interval.
    /// This is never a screenshot or permission to skip final validation.
    package struct Witness: Sendable {
        let point: CGPoint
        let at: TimeInterval
        package init(point: CGPoint, at:TimeInterval) {
            self.point = point
            self.at = at
        }
    }

    package func covered(by earlier: Witness, point:CGPoint, time:TimeInterval,
                         hardwareIdle:Bool, eventAge:TimeInterval, hardwareEventAge:TimeInterval) -> Bool {
        let gap = time - earlier.at
        return began == nil && hardwareIdle && point.x.isFinite && point.y.isFinite &&
            point == earlier.point && gap >= rest && gap <= 8 &&
            eventAge > gap && eventAge < 86400 &&
            hardwareEventAge > gap && hardwareEventAge < 86400
    }

    public enum Decision: Equatable, Sendable { case allow, wait, giveUp }
    private let rest: Double
    private let limit: Double
    private var began: Double?
    private var since: Double?
    private var origin: CGPoint?
    public private(set) var nextCheck: Duration = .zero
    public init(_ options: Cadence) {
        let normalized = options.normalized
        rest = Double(normalized.pointerRestMS) / 1000
        limit = Double(normalized.pointerLimitMS) / 1000
    }
    public mutating func check(point: CGPoint, hardwareIdle: Bool, time: Double) -> Decision {
        nextCheck = .zero
        guard point.x.isFinite, point.y.isFinite, time.isFinite else { return .giveUp }
        if began == nil { began = time }
        let elapsed = time - (began ?? time)
        guard elapsed >= 0 else { return .giveUp }
        if !hardwareIdle {
            since = nil
            origin = nil
        } else if let origin, let since, hypot(point.x - origin.x, point.y - origin.y) < 2 {
            if time - since >= rest { return .allow }
        } else {
            origin = point
            since = time
        }
        guard elapsed < limit else { return .giveUp }
        // Check halfway through a short rest and at least once per 1/30 s
        // for longer ones. A held key always requires a new quiet interval.
        let remaining = since.map { rest - (time - $0) } ?? rest
        let sample = min(rest / 2, 1.0 / 30)
        let delay = hardwareIdle ? min(sample, remaining) : min(rest, sample + elapsed / 4)
        nextCheck = .seconds(max(0.001, min(limit - elapsed, delay, 1.0 / 15)))
        return .wait
    }
}

/// No speech, key contents or pointer coordinates are retained by the idle timer.
public struct ActivityFence: Sendable {
    private var last: TimeInterval?
    public init() {}
    public mutating func touch(at time: TimeInterval) { if time.isFinite { last = time } }
    public mutating func shouldEnd(now: TimeInterval, seconds: Int, taskActive: Bool) -> Bool {
        guard now.isFinite else { return false }
        guard seconds > 0, !taskActive, let last, now >= last else {
            touch(at: now)
            return false
        }
        return now - last >= Double(seconds)
    }
}

/// A bit per 16 × 10 cell, for the last frame and its overlap with the
/// preceding frame. Only a third consecutive hit is recurring background.
/// Neither clicks nor the action verifier consult these masks.
struct ReactionMotion {
    private typealias Mask = SIMD4<UInt64>
    private var previous = Mask.zero
    private var repeated = Mask.zero

    mutating func changed(_ now: Snapshot, from last: Snapshot, moved: Bool) -> Bool {
        guard now.canKeepCue(from: last) else { self = Self(); return true }
        guard moved else { self = Self(); return false }
        guard let a = now.sample, let b = last.sample, a.width == b.width, a.height == b.height,
              a.width >= 64, a.height >= 48 else { self = Self(); return true }
        var mask = Mask.zero
        var occupied = 0
        let page = a.scanMotion(from: b, step: 3, threshold: 20, columns: 16, rows: 10) { _, _, i in
            let lane = i >> 6, bit = UInt64(1) << (i & 63)
            guard mask[lane] & bit == 0 else { return false }
            mask[lane] |= bit
            occupied += 1
            return occupied > 40
        }
        guard !page, occupied > 0 else {
            self = Self()
            return true
        }
        let novel = (mask & ~repeated) != .zero
        repeated = previous & mask
        previous = mask
        return novel
    }
}

