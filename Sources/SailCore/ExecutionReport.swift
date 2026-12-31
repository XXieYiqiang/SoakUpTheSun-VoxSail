import Foundation

/// Only describe the transition. A posted shortcut or an unrelated animation
/// must not be interpreted as completion of the user's goal.
struct ActionEvidence: Sendable {
    enum Change: String, Sendable {
        case display, application, window, page, editor, control, geometry, redraw, unchanged, unknown
        var summary: String {
            switch self {
            case .display: "显示器变化"
            case .application: "前台应用切换"
            case .window: "前台窗口切换"
            case .page: "页面标识变化"
            case .editor: "输入焦点变化"
            case .control: "操作位置附近变化"
            case .geometry: "窗口位置或大小变化"
            case .redraw: "只观察到画面刷新，目标效果未证实"
            case .unchanged: "未见变化，核对当前目标或换方法"
            case .unknown: "缺少可比较的画面"
            }
        }
    }
    let step: Int
    let kind: LatencyKind
    let change: Change

    static func inspect(_ action:SailAction, before:Snapshot, after:Snapshot,
                        redraw:Bool, click:SpeechDispatch.ClickEffect?) -> Change {
        let a = before.focus, b = after.focus
        guard !b.secure, after.taken > before.taken else { return .unknown }
        if before.monitor != after.monitor { return .display }
        if a.process != b.process || a.bundle != b.bundle || a.launched != b.launched { return .application }
        if !a.sameWindow(as:b) { return .window }
        if let old = before.browserTitleID, let new = after.browserTitleID, new != old { return .page }
        if click == .editor || (a.field != nil && b.field != nil && a.field != b.field) ||
            (a.textFocus != nil && b.textFocus != nil && a.textFocus != b.textFocus) { return .editor }
        if before.windowBounds != after.windowBounds { return .geometry }
        if let point = action.point {
            if click == .localPixels { return .control }
            if click == nil && after.localChange(near:point,from:before,width:40) == true { return .control }
        }
        if redraw { return .redraw }
        return before.sample != nil && after.sample != nil ? .unchanged : .unknown
    }
}

/// One cell per operation of the adopted reply, in original order. No raw
/// input, targets, or model-provided identifiers. A screen change is evidence
/// of a change only, never proof that the intended result was achieved.
struct ExecutionReport: Encodable, Sendable, Equatable {
    enum State: String, Encodable, Sendable {
        case queued, sent, changed, unchanged, handled, manual, skipped, uncertain
    }
    let reply: UUID
    private(set) var states: [State]

    init(reply: UUID, count: Int) {
        self.reply = reply
        states = Array(repeating: .queued, count: min(12, max(0, count)))
    }
    /// The stream can extend a reply. Never reset an existing receipt.
    mutating func extend(to count: Int) {
        guard count > states.count, count <= 12 else { return }
        states.append(contentsOf:repeatElement(.queued,count:count - states.count))
    }
    @discardableResult
    mutating func record(_ outcome: State) -> Int? {
        guard let index = states.firstIndex(of: .queued), outcome != .queued else { return nil }
        states[index] = outcome
        return index
    }

    mutating func observed(_ index: Int, changed: Bool) {
        guard states.indices.contains(index), states[index] == .sent else { return }
        states[index] = changed ? .changed : .unchanged
    }

    mutating func uncertain(_ index: Int) {
        guard states.indices.contains(index), states[index] == .sent else { return }
        states[index] = .uncertain
    }

    mutating func close(inFlight: Bool = false) {
        if inFlight { record(.uncertain) }
        for i in states.indices where states[i] == .queued { states[i] = .skipped }
    }
}

// Raw position history has no capture grid or OCR. Only the automatic
// click replay check can use Snapshot.nearbyControl's extra evidence.
private extension CGPoint {
    func nearReceipt(_ other: CGPoint) -> Bool { hypot(x - other.x, y - other.y) <= 12 }
}

/// Local to a running (or parked) task. Only the count enters the next
/// observation. No points or window identifiers go into the report.
struct DeliveredClicks: Sendable {
    private struct Entry: Sendable {
        let reply: UUID
        let point: CGPoint
        let kind: Press
        let display: UInt32
        let screen: CGRect
        let window: UInt32
        let process: Int32
        let bundle: String
        let launched: Date?
    }
    private var entries: [Entry] = []

    /// An intentional sequence within one reply is not a retry. Count its
    /// individual presses only if a later reply returns to the same place.
    mutating func record(_ spot: Spot, kind: Press, reply: UUID, on monitor: Monitor, in focus: Focus) -> Int? {
        guard spot.valid, focus.window != 0, !monitor.bounds.isEmpty else { return nil }
        let point = monitor.position(spot)
        var total = 1
        var repeated = false
        for entry in entries where entry.kind == kind && entry.display == monitor.id
            && entry.screen == monitor.bounds && entry.window == focus.window
            && entry.process == focus.process && entry.launched == focus.launched
            && entry.bundle == focus.bundle && point.nearReceipt(entry.point) {
            total += 1
            if entry.reply != reply { repeated = true }
        }
        entries.append(Entry(reply:reply, point:point, kind:kind, display:monitor.id, screen:monitor.bounds,
                             window:focus.window, process:focus.process, bundle:focus.bundle, launched:focus.launched))
        return repeated ? total : nil
    }
}

/// Count adopted answers that actually delivered input, not the number of
/// items drawn on screen or how often we looked at a loading page.
struct ActionInterval: Sendable {
    private var last: UUID?
    private var batches = 0
    private var checked = 0
    private var started = ContinuousClock.now

    mutating func delivered(reply: UUID?) {
        if let reply, reply == last { return }
        last = reply
        batches += 1
    }

    mutating func newRequest() {
        batches = 0
        checked = 0
        started = .now
    }

    mutating func reminder(every: Int) -> String? {
        guard every > 0, batches - checked >= every else { return nil }
        checked = batches
        let elapsed = started.duration(to:.now).components.seconds
        return " 距上一次用户要求约 \(elapsed) 秒，已下发 \(batches) 轮操作。核对当前目标、剩余工作和是否需要用户决定。"
    }
}

extension Monitor {
    // The settled click and its pre-dispatch receipt inspect the same
    // physical area. Scrolling uses a wider sample of the moving list.
    func pointerArea(at point: Spot, width: Double = 100) -> Patch {
        Patch(around: point, width: min(0.4, width / bounds.width), height: min(0.4, width * 0.64 / bounds.height))
    }
}

extension Luma {
    /// Keep just the cells around a delivered pointer for local comparison.
    func cropped(to area: Patch) -> Luma? {
        guard area.valid else { return nil }
        let box = area.rect(in: CGRect(x: 0, y: 0, width: width, height: height)).integral
        let x = max(0, Int(box.minX)), y = max(0, Int(box.minY))
        let columns = min(width, Int(box.maxX)) - x
        let rows = min(height, Int(box.maxY)) - y
        guard columns > 0, rows > 0 else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(columns * rows)
        for row in y..<(y + rows) {
            let start = row * width + x
            bytes.append(contentsOf: pixels[start..<(start + columns)])
        }
        return Luma(width: columns, height: rows, pixels: bytes)
    }
}

/// Text can stay in the same field across a resize. Pointer, selection and
/// tab receipts additionally require the original window geometry.
struct ReceiptTarget {
    let monitor: Monitor
    let focus: Focus
    let window: CGRect?

    init(_ scene: Snapshot) {
        monitor = scene.monitor
        focus = scene.focus
        window = scene.windowBounds
    }

    func matchesWindow(_ scene: Snapshot) -> Bool {
        monitor == scene.monitor && focus.sameWindow(as: scene.focus)
    }

    func matchesView(_ scene: Snapshot) -> Bool {
        matchesWindow(scene) && window == scene.windowBounds
    }
}

private extension PlanItem {
    // Both readings in a same-position transition must concern ordinary,
    // unnamed single clicks without a pending review.
    func unnamedControl(in scene: Snapshot, proposed: Snapshot?) -> String? {
        guard case .click(let point, .single) = action, target == nil,
              !needsPermission, !Boundary.sensitive(reason) else { return nil }
        return scene.controlName(at: point, proposed: proposed)
    }
}

/// Kept only for the active task. A new proposal (including a speech
/// extension) does not undo an input that already reached the driver.
struct AutomaticInputReceipts {
    private struct PointerReceipt {
        enum Kind: Equatable {
            case click(Press)
            case scroll(Int) // Direction only. Increasing the distance won't move a stuck list.
        }
        let target: ReceiptTarget
        let point: Spot
        let kind: Kind
        let label: String?
        let area: Patch
        var patch: Luma?

        init(_ point: Spot, _ kind: Kind, _ label: String?, in scene: Snapshot) {
            target = ReceiptTarget(scene)
            self.point = point
            self.kind = kind
            self.label = label
            switch kind {
            case .click: area = scene.monitor.pointerArea(at: point)
            case .scroll: area = scene.monitor.pointerArea(at: point, width: 360)
            }
            patch = scene.sample?.cropped(to: area)
        }

        // A small redraw can both match the previous receipt and support
        // a newly named control. Compute the crop and fraction only once.
        private func comparePixels(in scene: Snapshot) -> (stable: Bool?, changed: Bool) {
            guard let patch, let current = scene.sample?.cropped(to: area) else { return (nil, false) }
            let sameSize = current.width == patch.width && current.height == patch.height
            let difference = current.difference(from: patch)
            return (sameSize ? difference <= 0.02 : nil, difference > 0)
        }

        func unchanged(in scene: Snapshot) -> Bool? {
            guard target.matchesView(scene) else { return false }
            return comparePixels(in: scene).stable
        }

        enum Match { case noVisibleChange, redraw }

        func match(_ next: Spot, _ candidate: Kind, _ name: String?, in scene: Snapshot,
                   proposed: Snapshot? = nil) -> Match? {
            guard kind == candidate, target.matchesView(scene) else { return nil }
            if let label, let name, label.normalized != name.normalized { return nil }
            switch kind {
            case .click:
                guard scene.nearbyControl(point, next, proposed: proposed) else { return nil }
            case .scroll:
                let a = scene.monitor.position(point), b = scene.monitor.position(next)
                guard a.nearReceipt(b) else { return nil }
            }
            let pixels = comparePixels(in: scene)
            guard pixels.stable ?? (point == next) else { return nil }
            return pixels.changed ? .redraw : .noVisibleChange
        }
    }

    private var pointer: PointerReceipt?
    private var lastControl: String?
    private var unresponsive = [PointerReceipt]()
    private var write: (target: ReceiptTarget, value: String)?
    private var tab: (target: ReceiptTarget, chord: Chord)?
    private(set) var reconsidered = false
    private var consecutive = 0

    // A trailing transcript can extend the same trip for a few seconds.
    // Carry input identities across that boundary without keeping pixels.
    func withoutImages() -> Self {
        var result = self
        result.pointer?.patch = nil
        result.lastControl = nil
        result.unresponsive.removeAll()
        return result
    }

    mutating func delivered(_ item: PlanItem, in scene: Snapshot, proposed: Snapshot? = nil) {
        if case .hover = item.action { return }
        tab = nil
        lastControl = nil
        switch item.action {
        case .key(let chord) where BrowserNavigation.supports(scene.focus.bundle) &&
            BrowserNavigation.allCases.contains(where: { $0.shortcut == chord.description }):
            self = Self()
            tab = (ReceiptTarget(scene), chord)
        case .click(let point, let kind):
            consecutive = pointer?.match(point, .click(kind), item.target, in: scene, proposed: proposed) != nil
                ? consecutive + 1 : 1
            pointer = PointerReceipt(point, .click(kind), item.target, in: scene)
            lastControl = item.unnamedControl(in: scene, proposed: proposed)
            // A refocus can precede a second copy of the same text.
            if kind != .single || write?.target.focus.field?.isEmpty != false { write = nil }
        case .text(let value):
            consecutive = pointer == nil && sameEntry(value, in: scene) ? consecutive + 1 : 1
            pointer = nil
            unresponsive.removeAll()
            write = (ReceiptTarget(scene), value)
        case .scroll(let lines, let spot):
            write = nil
            consecutive = 0
            pointer = (spot ?? scene.mouse).map { PointerReceipt($0, .scroll(lines.signum()), nil, in: scene) }
        default:
            self = Self()
        }
        reconsidered = false
    }

    // A change around B, or an animation elsewhere, does not acknowledge A.
    // Retire A when its own area changes. Never keep a full frame here.
    mutating func observed(_ action: SailAction, changed: Bool, after: Snapshot? = nil) {
        if changed {
            tab = nil
            if case .scroll = action { pointer = nil }
        }
        if let after {
            unresponsive.removeAll { $0.unchanged(in: after) == false }
        }
        if case .click = action, let pointer, pointer.patch != nil,
           after.flatMap({ pointer.unchanged(in: $0) }) ?? !changed {
            if unresponsive.count == 12 { unresponsive.removeFirst() }
            unresponsive.append(pointer)
        }
    }

    mutating func requestedObservation() { reconsidered = true }

    private func sameEntry(_ value: String, in scene: Snapshot) -> Bool {
        guard let write, value == write.value, write.target.matchesWindow(scene) else { return false }
        let before = write.target.focus
        if let id = before.field, !id.isEmpty, let current = scene.focus.field, !current.isEmpty {
            return id == current
        }
        return before.editorArea == scene.focus.editorArea
    }

    // A quantity attached to a different button cannot authorize a repeat.
    // Match the complete click request, keeping quoted labels intact.
    private func countedClicks(_ goal: String, label: String?) -> Int? {
        guard goal.utf8.count <= 1800, !LocalIntent.isAsideOrRefusal(goal), !Boundary.sensitive(goal) else { return nil }
        let text = goal.normalized.trimmingCharacters(in: CharacterSet(charactersIn: "。！!."))
        let verb = #"(?:请帮我|请你|请|帮我|please)?(?:连续|连)?(?:点击|点按|点|按|click|tap)"#
        let quantity = #"([两一二三四五六七八九十\d]{1,3}(?:次|下|遍|times)|twice)"#
        guard let parts = text.captures(verb + #"(.{0,34}?)"# + quantity + #"(.{0,34})"#),
              parts[1].isEmpty || parts[3].isEmpty else { return nil }
        let name = (parts[1] + parts[3]).unquoted
        guard name.isEmpty || name == label?.normalized else { return nil }
        if parts[2] == "twice" { return 2 }
        return Commands.count(String(parts[2].prefix { $0.isNumber || "两一二三四五六七八九十".contains($0) }))
    }

    func replay(_ item: PlanItem, in scene: Snapshot, goal: String, withinSequence: Bool, proposed: Snapshot? = nil,
                sequence: ActionSequence? = nil,
                cursorAtEnd: (Int) -> Bool) -> Bool {
        switch item.action {
        case .key(let chord):
            // A late tab response must not turn a semantic call followed by
            // the equivalent shortcut (or vice versa) into two actions.
            guard !withinSequence, let tab else { return false }
            return tab.chord == chord && tab.target.matchesView(scene)
                && tab.target.focus.field == scene.focus.field
        case .click(let point, let kind):
            func match(_ receipt: PointerReceipt) -> PointerReceipt.Match? {
                receipt.match(point, .click(kind), item.target, in: scene, proposed: proposed)
            }
            let adjacent = pointer.flatMap(match)
            guard adjacent != nil || unresponsive.contains(where: { match($0) != nil }) else { return false }
            if withinSequence {
                if sequence?.requestedReturn(item, goal: goal, proposed: proposed) == true { return false }
                // A count such as "tap B twice" applies to adjacent taps only.
                guard adjacent != nil, kind == .single else { return true }
                let label = item.target ?? proposed?.controlWord(at: point)?.text ?? scene.controlWord(at: point)?.text
                guard let count = countedClicks(goal, label: label) else { return true }
                return consecutive >= count
            }
            // A fresh plan can address a newly revealed named control in
            // the same place. Require actual local pixel movement as well
            // as a new, explicitly requested name. OCR variation across
            // two identical frames must not authorize a second click.
            guard adjacent == .redraw, let lastControl, !Boundary.sensitive(goal),
                  let current = item.unnamedControl(in: scene, proposed: proposed),
                  !current.contains(lastControl), !lastControl.contains(current) else { return true }
            let request = goal.normalized
            return !request.contains(current) || request.contains(lastControl)
        case .text(let value):
            guard sameEntry(value, in: scene) else { return false }
            if pointer != nil && !cursorAtEnd(value.utf16.count) { return false }
            if withinSequence, !value.isEmpty, value.utf8.count <= goal.utf8.count / (consecutive + 1),
               goal.contains(String(repeating: value, count: consecutive + 1)) { return false }
        case .scroll(let lines, let spot):
            guard !withinSequence, let point = spot ?? scene.mouse else { return false }
            return pointer?.match(point, .scroll(lines.signum()), nil, in: scene) != nil
        default: return false
        }
        // Counted repetitions belong together in a single planned sequence.
        // A later proposal cannot reuse that permission to replay the series.
        guard withinSequence else { return true }
        let verb = "(?:输入|键入|写|type|enter)"
        let pattern = #".*?\#(verb)[^，。！？,;；\n]{0,32}?([两一二三四五六七八九十\d]{1,3})\s*(?:次|下|遍|times).*"#
        if let count = goal.captures(pattern).flatMap({ Commands.count($0[1]) }) {
            return consecutive >= count
        }
        let twice = #".*?\#(verb)[^，。！？,;；\n]{0,32}?\btwice\b.*"#
        return consecutive >= 2 || goal.captures(twice) == nil
    }
}


/// Detect a return to the opener of a list, even if opening/closing the
/// menu changed the pixels and several scrolls occurred in between. This
/// is evidence for taking another look, never proof of the selected value.
struct SelectionTrail {
    private struct Visit {
        let point: CGPoint
        let step: Int
        let label: String?
    }
    private var visits = [Visit]()
    private var target: ReceiptTarget?
    private var lastScroll = 0
    private var reviewed: Visit?

    /// A scroll followed by a click can be a selection. Put this in the
    /// next regular observation without an extra network round trip.
    mutating func delivered(_ item: PlanItem, in scene: Snapshot, step: Int) -> Bool {
        if target?.matchesView(scene) != true { self = Self() }
        switch item.action {
        case .click(let spot, .single):
            target = ReceiptTarget(scene)
            let followsScroll = visits.last.map { $0.step < lastScroll } ?? false
            if visits.count == 8 { visits.removeFirst() }
            visits.append(Visit(point: scene.monitor.position(spot), step: step, label: item.target))
            return followsScroll
        case .scroll: lastScroll = step
        case .hover: break
        default: self = Self()
        }
        return false
    }

    enum Return { case inspect(Int), cycling }
    mutating func returning(_ item: PlanItem, in scene: Snapshot) -> Return? {
        guard case .click(let spot, .single) = item.action, target?.matchesView(scene) == true,
              let last = visits.last else { return nil }
        let point = scene.monitor.position(spot)
        guard !last.point.nearReceipt(point), let prior = visits.last(where: { $0.point.nearReceipt(point) }) else { return nil }
        if let old = prior.label, let new = item.target, old.normalized != new.normalized { return nil }
        if let reviewed, reviewed.point.nearReceipt(point) {
            // A fresh observation can justify one correction. Never enter
            // another open-select-open cycle for the same control.
            return prior.step == reviewed.step ? nil : .cycling
        }
        guard prior.step < lastScroll, lastScroll < last.step else { return nil }
        reviewed = prior
        return .inspect(prior.step)
    }
}
