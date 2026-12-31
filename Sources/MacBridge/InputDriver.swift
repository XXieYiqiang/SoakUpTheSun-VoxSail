import AppKit
import Carbon.HIToolbox
import SailCore

enum KeyboardLayout {
    static let letters: [String: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19,
        "3": 20, "4": 21, "6": 22, "5": 23, "equal": 24, "9": 25, "7": 26, "minus": 27, "8": 28, "0": 29,
        "rightbracket": 30, "o": 31, "u": 32, "leftbracket": 33, "i": 34, "p": 35, "return": 36, "l": 37, "j": 38,
        "quote": 39,
        "k": 40, "semicolon": 41, "backslash": 42, "comma": 43, "slash": 44, "n": 45, "m": 46, "period": 47, "tab": 48,
        "space": 49,
        "grave": 50, "delete": 51, "escape": 53, "home": 115, "pageup": 116, "forwarddelete": 117, "end": 119,
        "pagedown": 121,
        "left": 123, "right": 124, "down": 125, "up": 126,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100, "f9": 101, "f10": 109,
        "f11": 103, "f12": 111,
    ]
    static func physical(_ m: Chord.Modifier) -> (CGKeyCode, CGEventFlags) {
        switch m {
        case .command: return (55, .maskCommand)
        case .shift: return (56, .maskShift)
        case .option: return (58, .maskAlternate)
        case .control: return (59, .maskControl)
        }
    }
    static func carbon(_ modifiers: [Chord.Modifier]) -> UInt32 {
        var bits: UInt32 = 0
        for m in modifiers {
            switch m {
            case .command: bits |= UInt32(cmdKey)
            case .control: bits |= UInt32(controlKey)
            case .option: bits |= UInt32(optionKey)
            case .shift: bits |= UInt32(shiftKey)
            }
        }
        return bits
    }
}

enum EventMark {
    static let cookie: Int64 = Int64.random(in: 1...Int64.max)
    static func isOurOwn(_ e: CGEvent) -> Bool { e.getIntegerValueField(.eventSourceUserData) == cookie }
}

/// Quartz points on a single display. Start with a definite pickup and
/// reserve the end of the gesture for braking, without crossing the drop
/// point. Durations include neither guard cost nor earlier event latency.
struct DragMotion {
    let from: CGPoint
    let to: CGPoint
    let approach: Duration
    let pickup: Duration
    let duration: Duration
    let landing: Duration
    let intervals: Int
    private let initial: Double
    private let braking: Double

    init(from: CGPoint, to: CGPoint, on display: Monitor, pace: Pace) {
        self.from = from
        self.to = to
        let distance = Double(hypot(to.x - from.x, to.y - from.y))
        let extent = max(1, Double(hypot(display.bounds.width, display.bounds.height)))
        let reach = min(1, distance / extent)
        let beat = Double(pace.travelMilliseconds) / 1000
        let frame = 1.0 / 60
        // The pickup leaves the mouse button down for at least two frames.
        // Longer reaches also need enough intermediate hit tests, even on
        // the fastest setting. Do not schedule repeated sub-point movements.
        approach = .seconds(max(frame, beat / 10))
        pickup = .seconds(max(2 * frame, beat / 5))
        landing = .seconds(max(2 * frame, beat / 8))
        let travel = max(4 * frame, beat / 2) + beat * sqrt(reach)
        let seconds = max(travel, reach / 3)
        duration = .seconds(seconds)
        intervals = max(2, Int(min(ceil(seconds / frame), floor(distance))))
        initial = min(0.5, 5 / max(1, distance))
        braking = 0.5 - 0.25 * reach
    }

    func offset(_ frame: Int) -> Duration {
        duration * (Double(frame) / Double(intervals))
    }

    func frame(at elapsed: Duration) -> Int {
        Int((min(1, max(0, elapsed / duration)) * Double(intervals)).rounded(.down))
    }

    func point(_ frame: Int) -> CGPoint {
        guard frame < intervals else { return to }
        let t = Double(max(0, frame)) / Double(intervals)
        // Integral of a raised-cosine velocity ramp, a constant-speed
        // middle and a longer braking ramp for fine positioning.
        func ramp(_ time: Double, _ length: Double) -> Double {
            (time - length / .pi * sin(.pi * time / length)) / 2
        }
        let acceleration = 0.25
        let area = 1 - (acceleration + braking) / 2
        let progress: Double
        if t < acceleration { progress = ramp(t, acceleration) }
        else if t > 1 - braking { progress = area - ramp(1 - t, braking) }
        else { progress = t - acceleration / 2 }
        let fraction = initial + (1 - initial) * progress / area
        return CGPoint(x: from.x + (to.x - from.x) * fraction, y: from.y + (to.y - from.y) * fraction)
    }
}

/// Ephemeral presentation events. These never carry a plan, screen content,
/// typed text or an instruction back into the input path.
package enum CursorFeedback {
    case moved(CGPoint), pressed(CGPoint), scrolled(CGPoint), activated(CGPoint)

    package static func postedByDriver(_ event: CGEvent) -> Bool { EventMark.isOurOwn(event) }
}

/// Keyboard and mouse releases are constructed and stored before their corresponding downs.
/// Cancellation can flush the stack synchronously, even while a drag or long press is asleep.
@MainActor final class InputDriver {
    typealias NativeInput = @MainActor (() throws -> Void) throws -> Bool
    private let source = CGEventSource(stateID: .privateState)
    private var releases = [CGEvent]()
    private let emit: (CGEvent) -> Void
    var cursorFeedback: ((CursorFeedback) -> Void)?
    private var lease: UUID?
    private(set) var retained: HeldInput?
    private var extending = false
    private var heldDisplay: Monitor?
    private var repeating: Task<Void,Never>?
    private var watching: Task<Void, Never>?
    var sustained: Bool { watching != nil && !releases.isEmpty }
    static let maximumSeconds: TimeInterval = 8
    private var lastMouse: CGPoint?
    private var restore: CGPoint?
    private let readPosition: () -> CGPoint
    private let putBack: (CGPoint) -> Void

    init(emit: @escaping (CGEvent) -> Void, position: @escaping () -> CGPoint, restore: @escaping (CGPoint) -> Void) {
        self.emit = emit
        self.readPosition = position
        self.putBack = restore
    }
    static func mac() -> InputDriver {
        InputDriver(
            emit: { $0.post(tap: .cghidEventTap) }, position: { SystemView.mouse },
            restore: { _ = CGWarpMouseCursorPosition($0) })
    }
    var pressedCount: Int { releases.count }
    private func send(_ e: CGEvent) {
        e.setIntegerValueField(.eventSourceUserData, value: EventMark.cookie)
        if let moment = InputMoment.current, moment.first == nil {
            switch e.type {
            case .leftMouseDown, .rightMouseDown, .otherMouseDown: moment.note(.pointer)
            case .keyDown: moment.note(.keyboard)
            case .scrollWheel: moment.note(.scroll)
            default: break
            }
        }
        emit(e)
        guard let cursorFeedback else { return }
        switch e.type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged: cursorFeedback(.moved(e.location))
        case .leftMouseDown, .rightMouseDown: cursorFeedback(.pressed(e.location))
        case .scrollWheel: cursorFeedback(.scrolled(e.location))
        default: break
        }
    }
    private func down(_ event: CGEvent, release: CGEvent) throws {
        try InputMoment.current?.checkAdmission()
        releases.append(release)
        send(event)
    }
    private func up() {
        if let release = releases.popLast() { send(release) }
    }
    func releaseAll() {
        retained = nil
        heldDisplay = nil
        extending = false
        repeating?.cancel()
        repeating = nil
        watching?.cancel()
        watching = nil
        lease = nil
        while !releases.isEmpty { up() }
        if let restore, let lastMouse {
            let now = readPosition()
            let dx = now.x - lastMouse.x, dy = now.y - lastMouse.y
            // Preserve small physical deltas while the synthetic click owned
            // the cursor. A real takeover always leaves it in the user's hand.
            if hypot(dx,dy) < 2.5 {
                putBack(CGPoint(x:restore.x+dx,y:restore.y+dy))
            }
        }
        lastMouse = nil
        restore = nil
    }
    static func characterDelay(_ speed:Pace, count:Int) -> Int {
        let ordinary = speed == .brisk ? 2 : speed == .regular ? 3 : 40
        return min(ordinary,max(2,1200/max(1,count)))
    }

    func apply(
        _ action: SailAction, on display: Monitor, speed: Pace,
        native: NativeInput? = nil, keepCursor: Bool = false,
        beforeFirstPress: (@MainActor (CGPoint) throws -> Void)? = nil,
        beforeDrag: (@MainActor (CGPoint) async throws -> Void)? = nil,
        guardInput: @escaping @MainActor () throws -> Void,
        progress: @escaping @MainActor (Int) -> Void
    ) async throws {
        try Boundary().validate(action)
        if let retained, let lease, sustained {
            try await continueHold(retained,with:action,on:display,speed:speed,lease:lease,guardInput:guardInput)
            return
        }
        guard lease == nil else { throw SailError("上一个输入动作尚未结束。") }
        let current = UUID()
        lease = current
        var retain = false
        defer { if lease == current && !retain { releaseAll() } }
        func check() throws {
            try Task.checkCancellation()
            guard lease == current else { throw CancellationError() }
            try guardInput()
            try Task.checkCancellation()
            guard lease == current else { throw CancellationError() }
        }
        func ensurePosition(_ expected: CGPoint) throws {
            let now = readPosition()
            guard hypot(now.x - expected.x, now.y - expected.y) < 2.5 else {
                throw SailError("你已经移动了鼠标，已取消剩余操作。")
            }
        }
        func delay(_ ms: Int) async throws {
            try await Task.sleep(for: .milliseconds(ms))
            try check()
        }
        try check()
        // Run a native action under the same exclusive input lease. Returning
        // false is permitted only before any event or AX operation was sent.
        if let native {
            let origin = readPosition()
            if try native(check) { return }
            try check()
            try ensurePosition(origin)
        }
        let point: (Spot) -> CGPoint = { display.position($0) }
        if !keepCursor && (action.point != nil || isScroll(action)) { restore = readPosition() }
        switch action {
        case .key(let combo):
            try keyDown(combo)
            try await delay(24)
        case .text(let text):
            let total = text.count
            let gap = Self.characterDelay(speed,count:total)
            for (i, character) in text.enumerated() {
                // Never split a composed character. Give takeover and focus
                // changes a chance to invalidate the lease before the next one.
                if i > 0 {
                    var delayIndex = 0
                    let settle = [12, 28, 55, 85]
                    while true {
                        do { try check(); break }
                        catch EditorDelay.pending {
                            guard delayIndex < settle.count else {
                                throw SailError("未能确认原输入框和插入点，已保留输入进度。")
                            }
                            try await Task.sleep(for:.milliseconds(settle[delayIndex]))
                            delayIndex += 1
                        }
                    }
                }
                let u = Array(String(character).utf16)
                guard u.count <= 20 else { throw SailError("这个字符包含过长的 Unicode 组合，已停止输入。") }
                let on = try keyEvent(0, pressed: true)
                let off = try keyEvent(0, pressed: false)
                u.withUnsafeBufferPointer { b in
                    on.keyboardSetUnicodeString(stringLength: b.count, unicodeString: b.baseAddress!)
                    off.keyboardSetUnicodeString(stringLength: b.count, unicodeString: b.baseAddress!)
                }
                try down(on, release: off)
                up()
                progress(i + 1)
                guard i + 1 < total else { break }
                // A cooperative yield can immediately resume the same job
                // several times before a pending stop event is delivered.
                // Make every grapheme a real scheduling boundary.
                try await Task.sleep(for: .milliseconds(gap), tolerance: .microseconds(250))
            }
        case .click(let spot, let kind):
            let p = point(spot)
            let short = speed != .gentle
            try move(p)
            try await delay(short ? (speed == .brisk ? 5 : 8) : 34)
            if let beforeFirstPress {
                try ensurePosition(p)
                try beforeFirstPress(p)
                try check()
            }
            try ensurePosition(p)
            try mouseDown(p, kind: kind, sequence: 1)
            try await Task.sleep(for: .milliseconds(short ? (speed == .brisk ? 9 : 13) : 35))
            guard current == lease else { throw CancellationError() }
            up()
            if kind == .double {
                try await delay(short ? 35 : 50)
                try ensurePosition(p)
                try mouseDown(p, kind: kind, sequence: 2)
                try await Task.sleep(for: .milliseconds(short ? 13 : 35))
            }
        case .modifiedClick(let spot, let mods):
            let p = point(spot)
            try move(p)
            try await delay(34)
            try ensurePosition(p)
            let flags = try press(mods)
            try mouseDown(p, kind: .single, flags: flags)
            try await Task.sleep(for: .milliseconds(45))
        case .hover(let spot):
            restore = nil
            try move(point(spot))
        case .scroll(let lines, let spot):
            let p =
                spot.map(point) ?? (display.bounds.contains(readPosition()) ? readPosition() : point(Spot(0.5, 0.5)))
            try move(p)
            try await delay(36)
            try ensurePosition(p)
            try beforeFirstPress?(p)
            try check()
            try ensurePosition(p)
            guard
                let wheel = CGEvent(
                    scrollWheelEvent2Source: source, units: .line, wheelCount: 1,
                    wheel1: Int32(lines), wheel2: 0, wheel3: 0)
            else { throw SailError("无法生成滚动事件。") }
            wheel.location = p
            wheel.flags = []
            try InputMoment.current?.checkAdmission()
            send(wheel)
        case .drag(let start, let end):
            let a = point(start)
            let b = point(end)
            guard a != b else { throw SailError("拖动起点和终点重合，未按下鼠标。") }
            let path = DragMotion(from: a, to: b, on: display, pace: speed)
            try move(a)
            try await Task.sleep(for: path.approach)
            try check()
            try ensurePosition(a)
            if let beforeDrag {
                try await beforeDrag(a)
                try check()
                try ensurePosition(a)
            }
            try mouseDown(a, kind: .single)
            try await Task.sleep(for: path.pickup)
            try await drag(path, right: false, check: check)
        case .hold(let input, _), .sustain(let input):
            switch input {
            case .combo(let combo): try keyDown(combo)
            case .modifier(let m): _ = try press([m])
            case .button(let button, let position):
                let p = point(position)
                try move(p)
                try await delay(34)
                try ensurePosition(p)
                try mouseDown(p, kind: button)
            }
            if case .combo(let key) = input, key.modifiers.isEmpty,
               ["left","right","up","down","pageup","pagedown"].contains(key.key),
               let code = KeyboardLayout.letters[key.key] {
                // Do not synthesize repeats for submit, deletion or shortcuts.
                repeating = Task { [weak self] in
                    do {
                        try await Task.sleep(for:.milliseconds(500))
                        while !Task.isCancelled {
                            guard let self, self.lease == current else { return }
                            try guardInput()
                            guard self.lease == current && !Task.isCancelled else { return }
                            let repeatKey = try self.keyEvent(code,pressed:true)
                            repeatKey.setIntegerValueField(.keyboardEventAutorepeat,value:1)
                            self.send(repeatKey)
                            try await Task.sleep(for:.milliseconds(33))
                        }
                    } catch {
                        if self?.lease == current { self?.releaseAll() }
                    }
                }
            }
            if case .sustain = action {
                try check()
                retain = true
                retained = input
                heldDisplay = display
                let end = ProcessInfo.processInfo.systemUptime + Self.maximumSeconds
                watching = Task { [weak self] in
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: .milliseconds(45)) } catch { return }
                        guard let self, !Task.isCancelled, lease == current else { return }
                        do {
                            guard ProcessInfo.processInfo.systemUptime < end else {
                                releaseAll()
                                return
                            }
                            try guardInput()
                            if let p = lastMouse {
                                let now = readPosition()
                                guard hypot(now.x - p.x, now.y - p.y) < 2.5 else {
                                    releaseAll()
                                    return
                                }
                            }
                        } catch {
                            releaseAll()
                            return
                        }
                    }
                }
                return
            }
            guard case .hold(_, let ms) = action else { throw SailError("长按参数无效。") }
            var left = ms
            while left > 0 {
                let chunk = min(80, left)
                try await delay(chunk)
                left -= chunk
            }
        default: throw SailError("无法转换为键鼠操作。")
        }
    }

    /// A late scheduler tick consumes elapsed motion, not another full
    /// delay. Never skip the pickup, exact endpoint, or takeover checks.
    private func drag(_ path: DragMotion, right: Bool, check: @MainActor () throws -> Void) async throws {
        func verify() throws {
            try check()
            let position = readPosition()
            guard let lastMouse, hypot(position.x - lastMouse.x, position.y - lastMouse.y) < 2.5
            else { throw SailError("你已接手鼠标。") }
        }
        try verify()
        guard path.from != path.to else { return }
        let start = ContinuousClock.now
        var index = 0
        try move(path.point(index), dragging: true, right: right)
        while index < path.intervals {
            let due = start.advanced(by: path.offset(index + 1))
            try await Task.sleep(until: due, tolerance: .milliseconds(1), clock: .continuous)
            try verify()
            index = max(index + 1, path.frame(at: start.duration(to: .now)))
            let next = path.point(index)
            if index < path.intervals, let lastMouse,
               hypot(next.x - lastMouse.x, next.y - lastMouse.y) < 1 { continue }
            try move(next, dragging: true, right: right)
        }
        try await Task.sleep(for: path.landing)
        try verify()
    }

    /// Extend one existing lease without pressing the original input
    /// again or restarting its deadline. A cancelled movement releases at
    /// the last emitted position, not at the original down position.
    private func continueHold(_ input:HeldInput, with action:SailAction, on display:Monitor, speed:Pace,
                              lease id:UUID, guardInput:@MainActor () throws -> Void) async throws {
        guard !extending, heldDisplay == display, input.permitsFollowing(action), let spot = action.point else {
            if lease == id { releaseAll() }
            throw SailError("已松开，当前操作与按住的键或鼠标不匹配。")
        }
        extending = true
        defer { if lease == id { extending = false } }
        func check() throws {
            try Task.checkCancellation()
            guard lease == id && sustained else { throw CancellationError() }
            try guardInput()
            guard lease == id && sustained else { throw CancellationError() }
        }
        let destination = display.position(spot)
        do {
            try check()
            switch input {
            case .button(let side,_):
                guard let start = lastMouse else { throw CancellationError() }
                let path = DragMotion(from: start, to: destination, on: display, pace: speed)
                try await drag(path, right: side == .secondary, check: check)
            case .modifier(let mod):
                if restore == nil { restore = readPosition() }
                try move(destination)
                try await Task.sleep(for:.milliseconds(18))
                try check()
                let current = readPosition()
                guard hypot(current.x-destination.x,current.y-destination.y) < 2.5 else { throw SailError("你已接手鼠标。") }
                try mouseDown(destination,kind:.single,flags:KeyboardLayout.physical(mod).1)
                try await Task.sleep(for:.milliseconds(17))
                guard lease == id else { throw CancellationError() }
                up()
            case .combo: throw CancellationError()
            }
            try check()
        } catch {
            if lease == id { releaseAll() }
            throw error
        }
    }

    private func isScroll(_ action: SailAction) -> Bool {
        if case .scroll = action { return true }
        return false
    }
    private func keyEvent(_ code: CGKeyCode, pressed: Bool, flags: CGEventFlags = []) throws -> CGEvent {
        guard let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: pressed) else {
            throw SailError("无法构造键盘事件。")
        }
        e.flags = flags
        return e
    }
    private func press(_ modifiers: [Chord.Modifier]) throws -> CGEventFlags {
        var flags = CGEventFlags()
        for mod in modifiers {
            let (code, flag) = KeyboardLayout.physical(mod)
            let off = try keyEvent(code, pressed: false, flags: flags)
            flags.insert(flag)
            let on = try keyEvent(code, pressed: true, flags: flags)
            on.type = .flagsChanged
            off.type = .flagsChanged
            try down(on, release: off)
        }
        return flags
    }
    private func keyDown(_ combo: Chord) throws {
        guard let code = KeyboardLayout.letters[combo.key] else { throw SailError("没有这个物理键。") }
        let flags = try press(combo.modifiers)
        let off = try keyEvent(code, pressed: false, flags: flags)
        let on = try keyEvent(code, pressed: true, flags: flags)
        try down(on, release: off)
    }
    private func move(_ position: CGPoint, dragging: Bool = false, right:Bool = false) throws {
        let kind: CGEventType = dragging ? (right ? .rightMouseDragged : .leftMouseDragged) : .mouseMoved
        guard
            let e = CGEvent(
                mouseEventSource: source, mouseType: kind, mouseCursorPosition: position, mouseButton: right ? .right : .left)
        else {
            throw SailError("无法构造指针移动事件。")
        }
        e.flags = []
        // Publish the matching release only after constructing this event,
        // but before an observer can revoke the lease inside emit().
        if dragging { releases.last?.location = position }
        lastMouse = position
        send(e)
    }
    private func mouseDown(_ point: CGPoint, kind: Press, sequence: Int64 = 1, flags: CGEventFlags = []) throws {
        let right = kind == .secondary
        let button: CGMouseButton = right ? .right : .left
        let begin: CGEventType = right ? .rightMouseDown : .leftMouseDown
        let end: CGEventType = right ? .rightMouseUp : .leftMouseUp
        guard
            let on = CGEvent(
                mouseEventSource: source, mouseType: begin, mouseCursorPosition: point, mouseButton: button),
            let off = CGEvent(mouseEventSource: source, mouseType: end, mouseCursorPosition: point, mouseButton: button)
        else {
            throw SailError("无法产生配对的鼠标事件。")
        }
        for e in [on, off] {
            e.flags = flags
            e.setIntegerValueField(.mouseEventClickState, value: sequence)
        }
        lastMouse = point
        try down(on, release: off)
    }
}
