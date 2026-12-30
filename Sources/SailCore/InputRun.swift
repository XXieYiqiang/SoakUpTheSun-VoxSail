import Foundation

/// A rolling, task-local receipt for inputs that reached the driver. A new
/// proposal, a wait or a speech correction does not erase completed work.
/// Nothing here is serialized or shared with a model.
struct InputRun {
    private enum Event: Equatable {
        case key(Chord)
        case typed(Int)
        case click(Spot?, Press, Int?)

        init?(_ item: PlanItem) {
            switch item.action {
            case .key(let chord): self = .key(chord)
            case .text(let value): self = .typed(value.hashValue)
            case .click(let point, let kind): self = .click(point, kind, item.target?.normalized.nilIfEmpty?.hashValue)
            default: return nil
            }
        }

        // A pending named control has not yet been resolved. A name by
        // itself only matches another exact name, never an arbitrary point.
        init?(_ step: Instruction) {
            switch step {
            case .direct(let item):
                guard let event = Event(item) else { return nil }
                self = event
            case .locate(let name, .activate):
                self = .click(nil, .single, name.normalized.nilIfEmpty?.hashValue)
            case .locate(let name, .click(let kind, let modifiers)) where modifiers.isEmpty:
                self = .click(nil, kind, WordLocator.targetName(name).normalized.nilIfEmpty?.hashValue)
            default: return nil
            }
        }

        func matches(_ other: Event, on screen: Monitor) -> Bool {
            if case .click(let a, let first, let label) = self, case .click(let b, let second, let name) = other {
                guard first == second else { return false }
                if let label, let name, label != name { return false }
                guard let a, let b else { return label != nil && label == name }
                let p = screen.position(a), q = screen.position(b)
                return hypot(p.x - q.x, p.y - q.y) <= 8
            }
            return self == other
        }
    }

    private var tail = [Event]()
    private var window: Focus?
    private var bounds: CGRect?
    private var display: Monitor?
    private var page: Int?
    private var closures = 0
    private var initialWindow: ReceiptTarget?
    private var remainingTabs: Set<UInt>?

    // A new plan may continue only when the last targeted tab is gone,
    // no other member changed, and the next selected tab was in scope.
    func continuesTabs(in scene: Snapshot, roster: BrowserTabRoster?) -> Bool {
        guard closures > 0, let roster, let remainingTabs,
              initialWindow?.matchesView(scene) == true else { return false }
        return remainingTabs == roster.tabs && remainingTabs.contains(roster.current)
    }

    private func sameSurface(_ scene: Snapshot) -> Bool {
        window?.sameWindow(as: scene.focus) == true && display == scene.monitor &&
            bounds == scene.windowBounds && page == scene.browserTitleID
    }

    mutating func sent(_ item: PlanItem, in scene: Snapshot, roster:BrowserTabRoster? = nil) {
        if item.closesBrowserTab(in: scene.focus.bundle) {
            if closures == 0 {
                initialWindow = ReceiptTarget(scene)
                remainingTabs = roster?.tabs
            }
            if let roster { remainingTabs?.remove(roster.current) } else { remainingTabs = nil }
            closures += 1
        }
        if case .hover = item.action { return }
        guard let event = Event(item) else { tail.removeAll(); return }
        if !sameSurface(scene) {
            tail.removeAll()
            window = scene.focus
            bounds = scene.windowBounds
            display = scene.monitor
            page = scene.browserTitleID
        }
        // A model can deliver at most twelve desktop steps in one sequence.
        if tail.count == 24 { tail.removeFirst() }
        tail.append(event)
    }

    func repeats(_ item: PlanItem, pending: [Instruction], in scene: Snapshot, goal: String) -> Bool {
        if closures > 0, item.closesBrowserTab(in: scene.focus.bundle) {
            // The target *must* change after closing a tab. Do not interpret
            // that change as permission to close its neighbour.
            return closures >= NavigationPolicy.requestedTabClosures(goal)
        }
        guard tail.count >= 2, sameSurface(scene), let next = Event(item) else { return false }
        // Whole plans can be stopped before their first input. A streamed
        // or split plan is checked again as each new event becomes known.
        var ahead = [next]
        for step in pending.dropFirst().prefix(11) {
            if case .direct(let action) = step, case .pause = action.action { continue }
            guard let event = Event(step) else { break }
            ahead.append(event)
        }
        let combined = tail + ahead
        let last = min(12, tail.count, combined.count / 2)
        guard last >= 2 else { return false }
        for size in 2...last {
            guard tail[tail.count-size].matches(next, on: scene.monitor) else { continue }
            // A streamed prefix may already have reached the driver when
            // the rest of this cycle and its new suffix arrive together.
            let first = max(size, tail.count + 1 - size)
            let lastStart = min(tail.count, combined.count - size)
            guard first <= lastStart, let start = (first...lastStart).reversed().first(where: { start in
                zip(combined[(start-size)..<start], combined[start..<(start+size)])
                    .allSatisfy { $0.matches($1, on: scene.monitor) }
            }) else { continue }
            let proposed = combined[start..<(start+size)]
            // Repeated cursor keys, tabs or keypad digits are ordinary
            // navigation. Match a meaningful transaction, not a key rhythm.
            guard proposed.contains(where: { event in
                switch event {
                case .typed: return true
                case .key(let key):
                    // Opening the same field and selecting its contents
                    // can precede a different query. Compare the value.
                    return key.modifiers.contains(.command) &&
                        !["command+l","command+a","command+f","command+c"].contains(key.description)
                case .click: return proposed.contains { !$0.matches(event, on: scene.monitor) }
                }
            }) else { continue }
            if let count = goal.captures(#".*?(?:重复|循环|repeat)\s*(?:上述|以上|刚才的|这组)?(?:步骤|操作)?\s*([两一二三四五六七八九十\d]{1,3})\s*(?:遍|次|轮|times).*"#)
                .flatMap({ Commands.count($0[1]) }) {
                var runs = 1, cursor = start - size
                while cursor >= size, zip(combined[(cursor-size)..<cursor], proposed)
                    .allSatisfy({ $0.matches($1, on: scene.monitor) }) {
                    runs += 1
                    cursor -= size
                }
                if runs < count { continue }
            }
            return true
        }
        return false
    }
}
