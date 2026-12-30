import Foundation

/// Evidence for ending one wait only. It never certifies text, authorizes the
/// next action or replaces the raw frame used by the replay and target checks.
struct SettlingEvidence {
    enum Need: Equatable {
        case observe, type, submit, separate, other

        static func select(after action: SailAction, next: Instruction?, chain: ActionSequence?) -> Self {
            guard let next else { return .observe }
            guard case .direct(let item) = next else { return .other }
            switch item.action {
            case .text: return .type
            case .key(let key) where key.description == "return": return .submit
            case .key(let key) where key.focusesBrowserAddress || key.description == "command+f":
                // The next shortcut needs a recipient, not a quiet page.
                switch action {
                case .launch, .otherWindow, .click(_, .single): return .observe
                case .key(let previous) where previous.description == "command+n": return .observe
                default: return .other
                }
            case .click, .hover:
                guard let chain, case .visible = NextStepWait.select(after: action, next: next, chain: chain)
                else { return .other }
                return .separate
            default: return .other
            }
        }
    }
    private enum Effect { case focus(Spot?), input(Int), click(Spot), page }

    /// Two distinct post-input observations can establish an activation or
    /// focus change before background animation settles. This only ends the
    /// wait; crossing a window still discards the original queued controls.
    static func localEffect(_ action:SailAction, needs:Need, before:Snapshot,
                            prior:Snapshot, now:Snapshot) -> String? {
        guard prior.taken > before.taken, now.taken > prior.taken,
              now.monitor == before.monitor, now.monitors == before.monitors,
              now.canKeepCue(from:prior), now.browserTitleID == prior.browserTitleID,
              !now.focus.isDesktop, now.focus.window != 0, now.focus.process > 0,
              let box = now.windowBounds, !box.isEmpty, box.intersects(now.monitor.bounds)
        else { return nil }
        if needs == .observe, !now.focus.sameWindow(as:before.focus) {
            switch action {
            case .launch, .otherWindow, .click(_, .single): return "activation"
            case .key(let chord) where chord.description == "command+n" || chord.description == "command+grave":
                return "activation"
            default: return nil
            }
        }
        guard needs == .observe || needs == .type, now.sameEditor(as:prior),
              now.focus.sameWindow(as:before.focus), now.windowBounds == before.windowBounds,
              now.focus.field != before.focus.field || before.focus.textFocus != true,
              case .bounds(let field) = now.focus.editorArea else { return nil }
        switch action {
        case .click(let point,.single) where field.contains(now.monitor.position(point)): return "focused"
        case .key(let key) where BrowserNavigation.supports(now.focus.bundle)
            && (key.focusesBrowserAddress || key.description == "command+f"): return "focused"
        default: return nil
        }
    }
    private let effect: Effect
    private let next: Need
    private let quiet: TimeInterval
    private let short: TimeInterval
    private var anchor: Snapshot?
    private var area: Patch?
    private(set) var due: TimeInterval?

    init?(_ action: SailAction, after before: Snapshot, next: Need, delivered: Int, timing: Cadence) {
        guard before.focus.window != 0, !before.focus.isDesktop, !before.focus.secure,
              !Boundary.restricted(before.focus.bundle), let sample = before.sample,
              sample.width >= 64, sample.height >= 48 else { return nil }
        let browser = BrowserNavigation.supports(before.focus.bundle)
        switch action {
        case .key(let key) where browser && key.description == "command+l" && (next == .type || next == .observe):
            effect = .focus(nil)
        case .key(let key) where browser && key.description == "return" && next == .observe:
            effect = .page
        case .click(let p, .single) where p.valid && next == .type:
            effect = .focus(p)
        case .click(let p, .single) where p.valid && (next == .observe || next == .separate):
            effect = .click(p)
        case .text(let text) where (next == .observe || next == .submit) && (1...96).contains(delivered)
            && delivered == text.count && before.stableEditor(for: action, since: before):
            effect = .input(text.utf16.count)
        default: return nil
        }
        self.next = next
        quiet = timing.detector.quiet
        short = max(2 * FramePacing(timing).period, quiet / 2)
    }

    /// A cached frame can suggest where to look, never finish the wait. The
    /// caller spends at most one explicit capture, shared with the timing trial.
    mutating func ready(_ frame: Snapshot, after before: Snapshot, previous: Snapshot,
                        elapsed: TimeInterval, fresh: Bool, cursor: (Int) -> Bool) -> Bool {
        guard frame.taken > previous.taken, frame.taken > before.taken,
              frame.monitor == before.monitor, frame.monitors == before.monitors,
              frame.focus.sameWindow(as: before.focus), frame.windowBounds == before.windowBounds,
              !frame.focus.secure, let now = frame.sample, let old = before.sample,
              now.width == old.width, now.height == old.height else {
            due = nil
            return false
        }
        let target: Patch
        let interval: TimeInterval
        let sameTitle = frame.browserTitleID == before.browserTitleID
        switch effect {
        case .focus, .input:
            guard sameTitle, frame.stableEditor(for: .text(""), since: frame),
                  case .bounds(let rect) = frame.focus.editorArea else { due = nil; return false }
            if case .focus(let p) = effect {
                guard before.focus.field != frame.focus.field || before.focus.textFocus != true,
                      p.map({ rect.contains(frame.monitor.position($0)) }) ?? true else { due = nil; return false }
                interval = short
            } else {
                guard frame.stableEditor(for: .text(""), since: before) else { due = nil; return false }
                // Preserve the entire validation interval before a possible submit.
                interval = next == .submit ? quiet : short
            }
            let origin = frame.monitor.normalized(rect.origin)
            target = Patch(origin.x, origin.y, rect.width / frame.monitor.bounds.width,
                           rect.height / frame.monitor.bounds.height)
        case .click(let p) where sameTitle:
            target = Patch(around: p, width: min(0.4, 100 / frame.monitor.bounds.width),
                             height: min(0.4, 64 / frame.monitor.bounds.height))
            interval = quiet
        case .page, .click:
            // A spinner, autocomplete menu or address-bar update is not a new page.
            guard next == .observe, !sameTitle, before.browserTitleID != nil, frame.browserTitleID != nil,
                  let window = frame.windowBounds, frame.monitor.bounds.contains(window),
                  !window.isEmpty else { due = nil; return false }
            let origin = frame.monitor.normalized(window.origin)
            target = Patch(origin.x, origin.y + 0.2 * window.height / frame.monitor.bounds.height,
                           window.width / frame.monitor.bounds.width, 0.8 * window.height / frame.monitor.bounds.height)
            interval = quiet
        }
        let page = !sameTitle
        let threshold: Double
        if page { threshold = 0.05 }
        else if case .click = effect { threshold = 0.02 }
        else { threshold = 0.0015 }
        guard target.valid, now.difference(from: old, area: target) > threshold else { due = nil; return false }
        guard let due, let anchor, let earlier = anchor.sample, area == target,
              frame.canKeepCue(from: anchor), frame.focus.editorArea == anchor.focus.editorArea,
              frame.browserTitleID == anchor.browserTitleID,
              now.difference(from: earlier, area: target) <= (page ? 0.01 : 0) else {
            self.anchor = frame.motionReference(keepingWords: false)
            self.anchor?.browserTitleID = frame.browserTitleID
            self.area = target
            self.due = elapsed + interval
            return false
        }
        guard fresh, elapsed >= due else { return false }
        if case .input(let length) = effect { return cursor(length) }
        if case .click = effect, !page {
            guard now.difference(from: earlier) < 0.04 else { return false }
            return frame.persistentChange(comparedWith: before, also: anchor)
        }
        return !page || frame.persistentChange(comparedWith: before, also: anchor)
    }
}
