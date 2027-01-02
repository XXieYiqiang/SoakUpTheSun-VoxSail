import Foundation

/// One planner instance is permanently bound to one model, endpoint,
/// account and priority. Timing samples have exactly that lifetime.
struct ResponsePace {
    static let minimum = 2_500
    static let maximum = 5_000
    // Maintain two views without allocating or sorting per observation.
    // 'arrival' is a ring; 'rank' contains the populated prefix in order.
    private var arrival = SIMD8<Int32>.zero
    private var rank = SIMD8<Int32>.zero
    private var cursor = 0
    private var used = 0

    mutating func record(_ delay: Duration) {
        guard delay > .zero else { return }
        let t = min(delay,.milliseconds(Self.maximum)).components
        let value = Int32(t.seconds * 1_000 + t.attoseconds / 1_000_000_000_000_000)
        let replaced = arrival[cursor]
        arrival[cursor] = value
        cursor = (cursor + 1) & 7
        var hole = used
        if used < 8 { used += 1 }
        else {
            if replaced == value { return }
            hole = 0
            while rank[hole] < replaced { hole += 1 }
            while hole < 7 && rank[hole+1] < value {
                rank[hole] = rank[hole+1]
                hole += 1
            }
        }
        while hole > 0 && rank[hole-1] > value {
            rank[hole] = rank[hole-1]
            hole -= 1
        }
        rank[hole] = value
    }

    var interval: Duration {
        guard used >= 4 else { return .milliseconds(Self.minimum) }
        let typical = Int(rank[(used - 1) / 2])
        let spread = Int(rank[(used * 3 - 1) / 4] - rank[(used - 1) / 4])
        // Ordinary variation gets a full interquartile range of headroom.
        // One isolated tail sample cannot set the deadline. Confirm a new
        // slow regime sooner than a fast one because a premature twin costs
        // another request. A recovered link needn't age out an entire ring.
        let pair = min(Int(arrival[(cursor + 7) & 7]), Int(arrival[(cursor + 6) & 7]))
        let trio = max(Int(arrival[(cursor + 7) & 7]), Int(arrival[(cursor + 6) & 7]),
                       Int(arrival[(cursor + 5) & 7]))
        var window = typical + max(typical / 4, spread)
        if pair > typical { window = max(window, pair + pair / 4) }
        window = min(window, trio + trio / 4)
        return .milliseconds(min(Self.maximum,max(Self.minimum,window)))
    }

    /// Ignore a single stall, invalid samples, and cold starts.
    var constrained: Bool { used >= 4 && rank[(used-1)/2] >= 3000 }
}

/// Count an outage once, irrespective of how many lanes it interrupts.
/// The first retry is cheap; only a sustained failure takes the circuit out
/// of rotation. A successful round trip returns it to ordinary use.
struct SocketHealth {
    typealias Instant = ContinuousClock.Instant
    private var strikes = 0
    private var latest:Instant?
    private var retryAt:Instant?
    private var lastDisconnect:Instant?
    private var roundTrip: Duration?

    // Use existing heartbeat results only. Two round trips cover TCP and
    // TLS on a healthy route. A missing or stale sample stays conservative.
    mutating func pong(after elapsed: Duration) {
        guard elapsed > .zero, elapsed <= .seconds(2) else { return }
        roundTrip = roundTrip.map { ($0 * 3 + elapsed) / 4 } ?? elapsed
    }

    mutating func failed(at time:Instant = .now) {
        if let latest, max(latest, retryAt ?? latest).duration(to: time) > .seconds(180) {
            strikes = 0
            retryAt = nil
            roundTrip = nil
        }
        latest = time
        strikes = min(5,strikes + 1)
        if strikes >= 3 { retryAt = time.advanced(by:.seconds(60 << (strikes - 3))) }
    }
    mutating func disconnected(at time:Instant) {
        if let lastDisconnect, time <= lastDisconnect { return }
        lastDisconnect = time
        failed(at:time)
    }
    mutating func succeeded() {
        strikes = 0
        latest = nil
        retryAt = nil
    }
    func usable(at time:Instant = .now) -> Bool { retryAt.map { time >= $0 } ?? true }
    func shouldOpen(lastFailure:Instant?, at time:Instant = .now) -> Bool {
        reopeningDelay(lastFailure:lastFailure,at:time) == .zero
    }
    /// Both an idle reconnect and an arriving request observe the same
    /// deadline. A circuit breaker never schedules another idle attempt.
    func reopeningDelay(lastFailure:Instant?, at time:Instant = .now) -> Duration? {
        guard usable(at:time) else { return nil }
        guard let failure = lastFailure else { return .zero }
        // Only the socket is suspended. An authorized new request can
        // proceed over standalone HTTP without waiting for the next probe.
        let initial = min(.seconds(1), max(.milliseconds(200), (roundTrip ?? .milliseconds(500)) * 2))
        let wait = strikes > 1 ? .seconds(1) + initial * 4 : initial
        return max(.zero,time.duration(to:failure + wait))
    }
}
