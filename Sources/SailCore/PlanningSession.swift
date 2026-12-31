import Foundation

/// A speech burst owns one replaceable, unsent revision. Deadlines belong
/// to the burst (or the original locator), never to an individual packet.
@MainActor final class RevisionBuffer<Value> {
    typealias Instant = ContinuousClock.Instant
    enum Phase { case collecting, joining }
    private var wake: Task<Void, Never>?
    private var serial: UInt64 = 0
    private(set) var phase: Phase?
    private(set) var since: Instant?
    private(set) var deadline: Instant?
    private(set) var value: Value?

    func update(_ body: (inout Value) -> Void) {
        if var current = value { body(&current); value = current }
    }

    func collect(_ next: Value, from start: Instant, now: Instant, quiet: Duration,
                 maximum: Duration, deliver: @escaping @MainActor (Value) -> Void) {
        let due = SpeechRevision.deadline(from:start,now:now,quiet:quiet,maximum:maximum)
        arm(next, phase:.collecting, since:start, due:due, deliver:deliver)
    }

    func join(_ next: Value, until due: Instant, deliver: @escaping @MainActor (Value) -> Void) {
        arm(next, phase:.joining, since:nil, due:due, deliver:deliver)
    }

    private func arm(_ next: Value, phase: Phase, since: Instant?, due: Instant,
                     deliver: @escaping @MainActor (Value) -> Void) {
        cancel()
        self.value = next
        self.phase = phase
        self.since = since
        deadline = due
        let ticket = serial
        wake = Task { [weak self] in
            do { try await Task.sleep(until:due,clock:.continuous) } catch { return }
            guard let self, serial == ticket, let next = take() else { return }
            deliver(next)
        }
    }

    func take() -> Value? {
        defer { cancel() }
        return value
    }

    func cancel() {
        serial &+= 1
        wake?.cancel()
        wake = nil
        value = nil
        phase = nil
        since = nil
        deadline = nil
    }
}

/// Applies even to non-streaming branches and children whose transport
/// ignores cancellation. Prefixes may still offer one validated opening
/// through SpeechFlights, but cannot advertise or multiply obsolete work.
@MainActor final class PlanningLease {
    @TaskLocal static var current: PlanningLease?
    enum State { case current, prefix, closed }
    private(set) var state = State.current
    var active: Bool { state == .current }
    func retainOpening() { if active { state = .prefix } }
    func close() { state = .closed }
}
