import Foundation

/// A call may rotate authenticated connections. Recycle local capacity,
/// never the on-wire identity of a completed or cancelled operation.
@MainActor protocol PlannerWire: AnyObject {
    func send(_ text: String) async throws
    func next() async throws -> String
    func ping() async throws
    func close()
}

@MainActor final class PlannerSocket: PlannerWire {
    static let messageLimit = 2_000_000
    static let inactivityLimit: Duration = .seconds(75)
    private let session: URLSession
    private let socket: URLSessionWebSocketTask
    let handshake = SocketClock()
    private let reportsHandshakeStatus: Bool
    init(_ handshake: URLRequest, reportsHandshakeStatus: Bool = true) {
        self.reportsHandshakeStatus = reportsHandshakeStatus
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = handshake.timeoutInterval
        session = URLSession(configuration:config, delegate:NoRedirects(handshake:self.handshake), delegateQueue:nil)
        socket = session.webSocketTask(with:handshake)
        socket.maximumMessageSize = Self.messageLimit
        LatencyTrace.record(.socketCreated,outcome:.started,kind:.socket,connection:self.handshake.id)
        socket.resume()
    }
    private func handshakeFailure(_ error: Error) -> Error {
        // Only the multiplexed caller accounts for rejected HTTP handshakes.
        if reportsHandshakeStatus, let http = socket.response as? HTTPURLResponse,
           (300...599).contains(http.statusCode) {
            return StatusFailure(http.statusCode)
        }
        return error
    }
    func send(_ text:String) async throws {
        do { try await socket.send(.string(text)) }
        catch { throw handshakeFailure(error) }
    }
    func next() async throws -> String {
        let message: URLSessionWebSocketTask.Message
        do { message = try await socket.receive() }
        catch { throw handshakeFailure(error) }
        switch message {
        case .string(let text): return text
        case .data(let bytes):
            guard let text = String(data: bytes, encoding: .utf8) else { throw SailError("长连接回复编码错误。") }
            return text
        @unknown default: throw SailError("无法处理长连接返回格式。")
        }
    }
    func ping() async throws {
        try await Self.awaitPong { handler in socket.sendPing { handler($0) } }
    }

    // A teardown error can arrive after a pong. Stream termination is thread-safe
    // and first-wins, including when a cancelled heartbeat outlives its socket.
    static func awaitPong(_ send: (@escaping @Sendable (Error?) -> Void) -> Void) async throws {
        try Task.checkCancellation()
        let (events, reply) = AsyncThrowingStream<Void, Error>.makeStream()
        send { error in reply.finish(throwing: error) }
        for try await _ in events {}
        try Task.checkCancellation()
    }
    // Cancellation of a dedicated request must interrupt receive immediately,
    // even if the main actor is busy processing another stream.
    nonisolated func interrupt() { socket.cancel(with:.goingAway, reason:nil) }
    nonisolated func close() {
        interrupt()
        session.invalidateAndCancel()
    }
    deinit { session.invalidateAndCancel() }
}

@MainActor final class PlannerConnection {
    // Local safety ceilings. Pending writes and undelivered response data
    // share a byte budget of two maximum replies. There are no preallocated
    // lanes, and keeping a parent never consumes a sender's reservation.
    static let capacity = 16
    // Responses WebSocket mode allows 32 distinct stream IDs over the
    // lifetime of a connection. Finishing a turn only frees local capacity.
    private static let distinctStreamLimit = 32
    // Start with room for a primary and a sibling in each of the visual
    // and quick queues. Only a completed, fully occupied window grows it.
    private static let initialWindow = 4
    static let historyLimit = 32
    private static let replyLimit = 8_000_000
    private static let maximumAge: Duration = .seconds(55 * 60)
    typealias Instant = ContinuousClock.Instant

    struct Head: Equatable, Sendable {
        let lane:String
        let id:String
        let tokens:Int
        let expires:Instant
    }
    struct Turn { let reply:ModelReply; let head:Head? }
    enum Fault:Error { case exhausted, ambiguous, disconnected, notDispatched, streamRejected }
    typealias Factory = @MainActor (URLRequest) -> any PlannerWire
    private typealias Events = AsyncThrowingStream<String, Error>
    private final class Active {
        let feed: Events.Continuation
        var last = Instant.now
        var sent = false
        weak var timing: PlannerTiming?
        var terminal = false
        var buffered = 0
        var received = 0
        var checkAt: Instant?
        init(feed: Events.Continuation) { self.feed = feed }
    }
    private let create: Factory
    private var wire: (any PlannerWire)?
    private var identity = UUID()
    private var reader: Task<Void,Never>?
    private var wakeup: Task<Void,Never>?
    private var scheduled: Instant?
    private var pendingPing: Task<Void,Never>?
    private var probeDeadline: Instant?
    private var born = Instant.now
    private var live = Instant.now
    private var idleSince = Instant.now
    // A call owns one transport, not an extension of any response's lifetime.
    var keepForCall = false
    var onIdleRetirement:(@MainActor () -> Void)?
    private static let idleHeartbeat: Duration = .seconds(22)
    private var keepingIdle: Bool {
        keepForCall && lanes.isEmpty && !retireWhenIdle && streamsRemaining > 0
    }
    private var firstEvent: Duration?
    private var probeGrace: Duration = .seconds(12)
    private var lanes = [String:Active]()
    private var writes = [String:Int]()
    private var streamsRemaining = distinctStreamLimit
    private var window = initialWindow
    private var draining = [String:Instant]()
    // Cancelled writes can still be buffered by URLSession. Retire the
    // connection only after its last live consumer has left.
    private var retireWhenIdle = false
    private var heads = [Head]()
    private var scope:URLRequest?
    private(set) var lastFailure:Instant?
    private(set) var health = SocketHealth()
    var count:Int { lanes.count + draining.count }
    // A cancelled consumer can disappear while URLSession still owns its
    // payload. Keep reserving that write until it returns or the wire closes.
    private var occupied: Int {
        writes.keys.reduce(lanes.count) { $0 + (lanes[$1] == nil ? 1 : 0) }
    }
    var ready:Bool {
        wire != nil && !retireWhenIdle && streamsRemaining > 0 && !retiring(at: .now) && (probeDeadline == nil || keepingIdle)
            && count < Self.capacity && occupied < window
    }
    init(create: @escaping Factory = { PlannerSocket($0) }) {
        self.create = create
    }
    deinit { reader?.cancel(); wakeup?.cancel(); pendingPing?.cancel() }

    func valid(_ head:Head?, cost:Int=0, cap:Int=Int.max) -> Bool {
        guard let head, wire != nil, !retiring(at: .now), head.expires > .now, heads.contains(head) else { return false }
        return ResponseChannel.fits(tokens:head.tokens, input:cost, cap:cap)
    }
    func discard(_ head:Head?) {
        if let head { heads.removeAll { $0 == head } }
    }
    private func remember(_ head: Head, cap: Int) {
        let now = Instant.now
        heads.removeAll { $0.expires <= now }
        // Most recently continued branches are at the end. Trim after a
        // successful turn only. An invalid envelope cannot evict a parent.
        var room = cap - head.tokens
        var keep = 0
        for older in heads.reversed() {
            guard keep < Self.historyLimit - 1, older.tokens <= room else { break }
            room -= older.tokens
            keep += 1
        }
        heads.removeFirst(heads.count - keep)
        heads.append(head)
    }

    func reset(_ failure:Error?=nil) {
        identity = UUID()
        reader?.cancel()
        wakeup?.cancel()
        reader = nil
        wakeup = nil
        scheduled = nil
        stopProbe()
        wire?.close()
        wire = nil
        scope = nil
        firstEvent = nil
        probeGrace = .seconds(12)
        heads.removeAll()
        draining.removeAll()
        retireWhenIdle = false
        writes.removeAll()
        streamsRemaining = Self.distinctStreamLimit
        window = Self.initialWindow
        let waiting = lanes
        lanes.removeAll()
        // A dropped wire is one outage, including a disconnect while idle.
        // Counting it on each waiting caller would multiply the backoff.
        lastFailure = failure == nil ? nil : .now
        if let lastFailure { health.disconnected(at: lastFailure) }
        else { health = SocketHealth() }
        for slot in waiting.values {
            if !slot.sent, failure is TemporaryTransportFailure {
                slot.feed.finish(throwing: Fault.notDispatched)
            } else {
                slot.feed.finish(throwing:failure ?? CancellationError())
            }
        }
    }
    private func down(_ note:Error, _ run:UUID) {
        guard identity == run else { return }
        let safe: Error
        if note is StatusFailure || note is SailError || note is TemporaryTransportFailure {
            safe = note
        } else if note is CancellationError || (note as? URLError)?.code == .cancelled {
            safe = CancellationError()
        } else if let failure = TemporaryTransportFailure(note) {
            safe = failure
        } else if let posix = note as? POSIXError, let failure = TemporaryTransportFailure(socket: posix) {
            safe = failure
        } else if let url = note as? URLError {
            safe = PrivateTransport.connectionError(url)
        } else {
            safe = SailError("规划连接未返回有效回复，未执行不完整的步骤。")
        }
        let idleLoss = keepForCall && lanes.isEmpty && safe is TemporaryTransportFailure
        reset(safe)
        if idleLoss { onIdleRetirement?() }
    }
    private func retireIdleConnection() {
        guard lanes.isEmpty else { return }
        reset()
        if keepForCall { onIdleRetirement?() }
    }
    func open(_ request:URLRequest) throws {
        let checked = try ResponseChannel.handshake(request)
        if let scope, !ResponseChannel.sameScope(scope, checked) {
            throw SailError("规划连接的地址或密钥发生变化。")
        }
        // A busy wire must finish its accepted work. Until it drains,
        // new requests can use standalone input over HTTP instead.
        if wire != nil, lanes.isEmpty,
           retireWhenIdle || streamsRemaining == 0 || retiring(at: .now) || count >= Self.capacity || occupied >= window {
            reset()
        }
        guard wire == nil else { return }
        let session = create(checked)
        wire = session
        scope = checked
        born = .now
        live = born
        idleSince = born
        let run = identity
        reader = Task { [weak self, weak session] in
            while !Task.isCancelled, let session {
                do {
                    let text = try await session.next()
                    guard let self, identity == run else { return }
                    try route(text)
                } catch { self?.down(error,run); return }
            }
        }
        schedule()
    }

    // A continuously busy connection drains before its maximum age.
    // Neither retirement nor ordinary idle cleanup counts as an outage.
    private func retiring(at now: Instant) -> Bool {
        now >= retireAt || (lanes.isEmpty && now >= idleDeadline)
    }
    private var retireAt: Instant { born + Self.maximumAge - PlannerSocket.inactivityLimit }
    private var quietWindow: Duration {
        min(.seconds(30), max(.seconds(8), (firstEvent ?? .seconds(8)) * 2))
    }
    private var idleDeadline: Instant {
        if keepingIdle { return retireAt }
        let latest = heads.lazy.map(\.expires).max() ?? idleSince
        return min(retireAt, max(latest, idleSince + quietWindow))
    }
    private func stopProbe() {
        pendingPing?.cancel()
        pendingPing = nil
        probeDeadline = nil
    }
    private func probe(at now: Instant, checkingFirstEvent: Bool = false) {
        let run = identity
        probeDeadline = now + (checkingFirstEvent ? min(.seconds(5),probeGrace) : probeGrace)
        pendingPing = Task { [weak self, weak wire] in
            guard !Task.isCancelled, self?.identity == run, let wire else { return }
            let start = Instant.now
            do {
                try await wire.ping()
                guard !Task.isCancelled, let self, identity == run else { return }
                live = .now
                let elapsed = start.duration(to: live)
                LatencyTrace.record(.socketRTT, LatencyTrace.ms(since:start), kind:.socket)
                // A pong can arrive after the entire useful first-response
                // window. Drain existing streams without routing new work
                // to this wire or making the next probe wait even longer.
                if elapsed >= .milliseconds(ResponsePace.minimum) {
                    retireWhenIdle = true
                } else {
                    health.pong(after: elapsed)
                    probeGrace = min(.seconds(20), max(.seconds(6), elapsed * 8))
                }
                pendingPing = nil
                probeDeadline = nil
                schedule()
            } catch {
                if !Task.isCancelled { self?.down(error,run) }
            }
        }
    }

    // At most one timer. Normal stream traffic only moves the next wake
    // later, so receiving a delta never needs to allocate a timer.
    private func schedule() {
        guard wire != nil else { return }
        var due = lanes.isEmpty ? idleDeadline : (probeDeadline ?? live + quietWindow)
        if keepingIdle { due = min(due, probeDeadline ?? live + Self.idleHeartbeat) }
        for slot in lanes.values where !slot.terminal { due = min(due, slot.last + PlannerSocket.inactivityLimit) }
        if probeDeadline == nil {
            for slot in lanes.values {
                if let first = slot.checkAt { due = min(due,first) }
            }
        }
        for deadline in draining.values { due = min(due, deadline) }
        if let scheduled, scheduled <= due { return }
        wakeup?.cancel()
        scheduled = due
        let run = identity
        wakeup = Task { [weak self] in
            do { try await Task.sleep(until: due, clock: .continuous) } catch { return }
            guard !Task.isCancelled, let self, identity == run, scheduled == due else { return }
            scheduled = nil
            maintain(at: .now)
        }
    }
    func maintain(at now: Instant) {
        guard wire != nil else { return }
        heads.removeAll { $0.expires <= now }
        draining = draining.filter { $0.value > now }
        expireRequests(lastActiveBefore: now - PlannerSocket.inactivityLimit)
        guard wire != nil else { return }
        let checkFirst = lanes.values.contains { slot in
            guard let due = slot.checkAt else { return false }
            return due <= now
        }
        if retiring(at:now), lanes.isEmpty { retireIdleConnection(); return }
        if lanes.isEmpty && !keepingIdle {
            stopProbe()
        } else if let probeDeadline {
            if now >= probeDeadline { down(URLError(.timedOut),identity); return }
        } else if now >= live + (keepingIdle ? Self.idleHeartbeat : quietWindow) || checkFirst {
            // One ping covers all currently silent lanes. It sends no
            // model input and does not count as a first response.
            for slot in lanes.values { slot.checkAt = nil }
            probe(at: now,checkingFirstEvent:checkFirst)
        }
        schedule()
    }

    // Only a short-lived tombstone survives cancellation. A UUID is never
    // reissued, so even an event arriving after cleanup has no recipient.
    private func release(_ lane: String, slot: Active) {
        guard lanes[lane] === slot else { return }
        lanes[lane] = nil
        let now = Instant.now
        if slot.sent && !slot.terminal {
            draining[lane] = now + quietWindow
            // A model stream can acknowledge and then stall. Stop assigning
            // work to it, but let unrelated lanes and HTTP finish normally.
            if slot.timing?.expired == true || (slot.received == 0 &&
                (slot.last.duration(to:now) >= .seconds(3) || draining.count >= Self.initialWindow)) {
                retireWhenIdle = true
            }
        }
        if lanes.isEmpty {
            if retireWhenIdle || (keepForCall && streamsRemaining == 0) {
                LatencyTrace.record(.socketRotation,outcome:.superseded,kind:.socket)
                retireIdleConnection()
                return
            }
            stopProbe()
            idleSince = now
        }
        schedule()
    }
    func expireRequests(lastActiveBefore cutoff: Instant) {
        let stalled = lanes.filter { !$0.value.terminal && $0.value.last < cutoff }
        guard !stalled.isEmpty else { return }
        guard stalled.count < lanes.count else {
            down(URLError(.timedOut), identity)
            return
        }
        window = max(2, window / 2)
        let timeout = URLError(.timedOut)
        for (lane, slot) in stalled {
            release(lane, slot: slot)
            slot.feed.finish(throwing: TemporaryTransportFailure(timeout) ?? timeout)
        }
    }

    private func route(_ text:String) throws {
        let bytes = text.utf8.count
        guard bytes <= PlannerSocket.messageLimit,
              let event = try? JSONSerialization.jsonObject(with:Data(text.utf8)) as? [String:Any],
              let type = event["type"] as? String else { throw Fault.ambiguous }
        let rejection = type == "error" ? ResponseChannel.Rejection(event, raw: text) : nil
        if rejection?.requiresRotation == true { streamsRemaining = 0 }
        let lane: String
        if let key = event["stream_id"] as? String { lane = key }
        else if lanes.isEmpty { return }
        // An unkeyed parent error cannot authorize a resend. It could be
        // the delayed failure of an already retired neighbour.
        else if type == "error", !ResponseChannel.missing(text), count == 1,
                let only = lanes.keys.first { lane = only }
        else { throw Fault.ambiguous }
        let terminal = ["error","response.completed","response.failed","response.incomplete",
                        "response.cancelled","response.canceled"].contains(type)
        guard let slot = lanes[lane], slot.sent, !slot.terminal else {
            if terminal { draining[lane] = nil }
            return
        }
        live = .now
        if pendingPing != nil { stopProbe() }
        if slot.received == 0 {
            let delay = slot.last.duration(to: live)
            firstEvent = firstEvent.map { ($0 * 3 + delay) / 4 } ?? delay
        }
        slot.last = live
        slot.checkAt = nil
        slot.terminal = terminal
        if let rejection {
            // Only a rejection of this exact, never-started stream authorizes
            // one standalone send. A late or unkeyed error cannot replay work.
            if slot.received == 0, rejection.streamRefused, event["stream_id"] as? String == lane {
                slot.feed.finish(throwing: Fault.streamRejected)
            } else if slot.received == 0, let status = rejection.status, !rejection.requiresRotation,
                      StatusFailure(status).rejectedBeforeGeneration {
                slot.feed.finish(throwing: StatusFailure(status))
            } else {
                slot.feed.finish(throwing: rejection)
            }
            return
        }
        slot.received += bytes
        slot.buffered += bytes
        let failure: SailError
        if slot.received > Self.replyLimit {
            failure = SailError("回复超出安全长度。")
        } else if case .dropped = slot.feed.yield(text) {
            failure = SailError("规划事件积压过多。")
        } else {
            if terminal { slot.feed.finish() }
            return
        }
        window = max(2, window / 2)
        release(lane, slot: slot)
        slot.feed.finish(throwing: failure)
    }

    private func admits(_ bytes: Int) -> Bool {
        guard ready else { return false }
        let outstanding = lanes.values.reduce(writes.values.reduce(0,+)) { $0 + $1.buffered }
        return bytes <= 2 * Self.replyLimit - outstanding
    }

    func fetch(_ request:URLRequest, parent:Head?, cap:Int, retainContext:Bool = true,
               update:@escaping @MainActor (PlanProgress)->Void, steps:StepReceiver?=nil,
               prepared: PlannerEncoding.Request? = nil, timing: PlannerTiming? = nil) async throws -> Turn {
        try Task.checkCancellation()
        let replacingFullWire = streamsRemaining == 0
        try open(request)
        guard let wire, let body = request.httpBody else { throw Fault.disconnected }
        guard admits(body.count) else { throw Fault.exhausted }
        if parent != nil, !valid(parent,cap:cap) { throw ResponseChannel.Problem.lostContext }
        let nonce = UUID()
        let lane = nonce.uuidString
        let text = try ResponseChannel.envelope(body,previous:parent?.id,lane:lane,prepared:prepared)
        try Task.checkCancellation()
        guard admits(text.utf8.count) else { throw Fault.exhausted }
        let run = identity
        let (stream, feed) = Events.makeStream(bufferingPolicy:.bufferingOldest(1024))
        let slot = Active(feed: feed)
        slot.timing = timing
        if lanes.isEmpty {
            // An idle ping never holds up the first write or supplies its timeout.
            stopProbe()
            live = .now
        }
        // Reserve synchronously with the lane, before the sending task
        // can suspend. A cancelled write may still reach the provider.
        streamsRemaining -= 1
        lanes[lane] = slot
        writes[lane] = text.utf8.count
        schedule()
        // An interrupted waiter must not cancel a send already handed to
        // the shared transport. Only unsent work may fall back to HTTP.
        Task { [weak self, weak wire] in
            guard let wire, self?.identity == run, self?.lanes[lane] === slot else { return }
            if let parent {
                guard let self, valid(parent,cap:cap) else {
                    feed.finish(throwing: ResponseChannel.Problem.lostContext)
                    return
                }
                discard(parent)
                heads.append(parent)
            }
            slot.sent = true
            slot.last = .now
            if retainContext && timing != nil, let self {
                slot.checkAt = slot.last + .milliseconds(1600)
                self.schedule()
            }
            timing?.start(.socket, rotated: replacingFullWire, handshake:(wire as? PlannerSocket)?.handshake)
            do {
                try await wire.send(text)
                timing?.socketWritten()
                if self?.identity == run { self?.writes[lane] = nil }
            } catch { self?.down(error,run) }
        }
        defer {
            feed.finish()
            if !slot.sent { writes[lane] = nil }
            release(lane, slot: slot)
        }
        var receiver = ResponseChannel.Receiver(nonce: nonce, parentTokens: parent?.tokens,
            tools: prepared?.menu?.names ?? [], actFormat:prepared?.menu?.actFormat ?? .original,
            retainContext: retainContext, timing: timing,
            update: update, steps: steps)
        for try await event in stream {
            try Task.checkCancellation()
            guard identity == run else { throw CancellationError() }
            guard lanes[lane] === slot else { continue }
            slot.buffered -= event.utf8.count
            guard let turn = try receiver.accept(event, current: { identity == run },
                                                  onMissing: { discard(parent) }) else { continue }
            if lanes.count == window { window = min(Self.capacity, window + 1) }
            health.succeeded()
            lastFailure = nil
            var head: Head?
            if let carry = turn.parent {
                let lifetime = carry.lifetime(cap: cap)
                if lifetime > .zero {
                    let candidate = Head(lane: lane, id: carry.id, tokens: carry.tokens, expires: .now + lifetime)
                    remember(candidate, cap: cap)
                    head = candidate
                }
            }
            return Turn(reply: turn.reply, head: head)
        }
        try Task.checkCancellation()
        throw Fault.disconnected
    }
}
