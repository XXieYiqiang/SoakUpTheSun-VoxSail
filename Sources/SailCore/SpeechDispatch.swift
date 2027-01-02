import Foundation

/// Retaining a location across speech revisions requires both the
/// appropriate model verdict and an independent native identity witness.
@MainActor package protocol EditableTargetChecking:AnyObject {
    func editableTarget(at point:Spot, in frame:Snapshot) -> (@MainActor () -> Bool)?
}

@MainActor package protocol NavigationTargetChecking: AnyObject {
    func navigationTarget(_ action:SailAction, in frame:Snapshot) -> (@MainActor () -> Bool)?
}

/// Only a native focused search field may witness an existing query.
/// A text role, an OCR caption or a model-supplied name cannot opt in.
@MainActor package protocol SearchTargetChecking:AnyObject {
    func currentSearch(in frame:Snapshot) -> (@MainActor () -> Bool)?
}

struct RetainedTarget {
    let action: SailAction
    let frame: Snapshot
    let current: @MainActor () -> Bool
    var requiresIndependentStep = false
    var protectsHead = false
    var existingSearch = false
    var stillAuthorized: (@MainActor () -> Bool)?

    @MainActor func matches(_ item:PlanItem,in scene:Snapshot) -> Bool {
        guard item.action == action, !item.needsPermission, !item.requiresMenuPress,
              !item.requiresNativePress, item.replyPin == nil,
              item.destinationWindow == nil, !item.reuseLinkTab, item.browserNavigation == nil,
              scene.monitor == frame.monitor, scene.focus == frame.focus, !scene.focus.secure,
              frame.browserTitleID == scene.browserTitleID, frame.windowBounds == scene.windowBounds,
              scene.taken >= frame.taken else { return false }
        switch action {
        case .key(let key) where existingSearch && key.description == "return":
            return scene.stableEditor(for:action,since:frame) && current()
        case .click(_, .single), .scroll(_, .some): return current()
        case .launch: return requiresIndependentStep && current()
        default: return false
        }
    }
}

/// An argument or a submission is tied to the exact admitted spelling.
/// Pointer actions also require an independently retained, rechecked target.
enum InputDependency {
    case currentArgument, verifiedTarget
    init(_ action:SailAction) {
        switch action {
        case .click, .scroll, .launch: self = .verifiedTarget
        default: self = .currentArgument
        }
    }
    var allowsRetainedHead: Bool { self == .verifiedTarget }

    /// A ready first step need not include a finished payload. While the
    /// microphone is still extending this utterance, only a byte-exact,
    /// closed literal can be typed. A planned submission waits separately.
    static func needsEnd(_ action:SailAction, spoken:String) -> Bool {
        switch action {
        case .text(let value):
            guard !value.isEmpty else { return true }
            for (left,right) in QuoteScanner.pairs {
                let wrapped = String(left) + value + String(right)
                if !value.contains(left), !value.contains(right),
                   spoken.range(of:wrapped,options:.literal) != nil { return false }
            }
            return true
        case .key,.modifiedClick,.drag,.hold,.sustain,.otherWindow,
             .webSearch,.visit,.manageWorkspace: return true
        default: return false
        }
    }
}

/// Scoped to one call to the input driver. A move toward a target is
/// reversible. A mouse down, key, wheel event or AX press is already issued.
@MainActor package final class InputMoment {
    package enum Kind: String { case pointer, keyboard, scroll, control }
    @TaskLocal package static var current: InputMoment?
    private(set) var posted: Date?
    package private(set) var first: (time: TimeInterval, kind: Kind)?

    static func tracking(_ action: SailAction) -> InputMoment? {
        switch action {
        case .hold(.modifier,_), .sustain(.modifier): return nil
        case .click, .modifiedClick, .key, .text, .scroll, .drag, .hold, .sustain,
             .launch, .webSearch, .visit, .manageWorkspace: return InputMoment()
        default: return nil
        }
    }

    package struct Superseded: Error {}
    var permitsFirstInput: (@MainActor () -> Bool)?
    package var currentAdmission: Bool { first != nil || permitsFirstInput?() != false }
    package func checkAdmission() throws {
        if !currentAdmission { throw Superseded() }
    }

    package var scrollPane: Patch?
    package var scrollRange: ScrollRange?
    package var scrollReceiver:LatencyOutcome = .unverified
    package internal(set) var entryVersion:UUID?
    // Available only during the final check of a complete, owned entry.
    package internal(set) var submittingEntry:String?
    // Set only after the native executor matched a new window to this key.
    package var createdWindow: UInt32?
    // Read-only, scoped to the browser that received this exact URL.
    package var searchLanding:(@MainActor () async -> BrowserDestination.Landing)?
    // Check the existing tab. Never launch another navigation.
    func reviewSearch(while current:() -> Bool) async throws -> BrowserDestination.Landing? {
        guard let probe = searchLanding else { return nil }
        searchLanding = nil
        let start = first?.time ?? ProcessInfo.processInfo.systemUptime
        for offset in [0] + ReceiptReview.offsets {
            try Task.checkCancellation()
            guard current() else { return nil }
            let wait = start + offset - ProcessInfo.processInfo.systemUptime
            if wait > 0 {
                try await Task.sleep(for:.seconds(wait))
                guard current() else { return nil }
            } else if offset != 0 { continue }
            let state = await probe()
            try Task.checkCancellation()
            guard current() else { return nil }
            if state != .pending { return state }
        }
        return .pending
    }
    package var sameScrollPane: (@MainActor () -> Bool)?
    package var readDisplacement: (@MainActor () -> Double?)?
    var onFirst: ((TimeInterval) -> Void)?
    package func note(_ kind: Kind, at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard first == nil, time.isFinite, time >= 0 else { return }
        permitsFirstInput = nil
        posted = Date()
        first = (time,kind)
        onFirst?(time)
        onFirst = nil
    }
}

/// Ephemeral ordering for one driver call. A speech admission can refer to
/// its ID while the driver is suspended. Only a successful return can attach
/// evidence for an independently requested repeat. No pixels or transcript.
struct SpeechDispatch {
    let id = UUID()
    let began = ProcessInfo.processInfo.systemUptime
    let task: UUID
    let worker: UUID
    let turn: Int?
    let step: Int
    var moment: InputMoment?
    // Preserve driver-time semantics for operations with no input event
    // (such as an application launch). A pending press has no timestamp.
    @MainActor var issued: TimeInterval? {
        guard let moment else { return began }
        guard let first = moment.first, first.time >= began else { return nil }
        return first.time
    }
    var receipt: NavigationReceipt?
    var tabChange: ObservedTabChange?
    // Identity only. The complete value, if any, remains in DraftFields.
    var writtenField: (screen:UInt32, page:Int?, focus:Focus)?
    struct FollowUp {
        let dispatch: UUID
        let turn: Int
        let onset: TimeInterval

        init?(after sent: SpeechDispatch?, task: UUID?, worker: UUID, turn: Int, onset: TimeInterval?) {
            guard let task, let sent, let change = sent.tabChange, let onset,
                  sent.precedes(turn, task: task, worker: worker), onset > change.observedAt else { return nil }
            dispatch = sent.id
            self.turn = turn
            self.onset = onset
        }

        func covers(_ item: PlanItem, in scene: Snapshot, goal: String, after sent: SpeechDispatch,
                    task: UUID, worker: UUID, turn: Int?, step: Int, now: TimeInterval) -> Bool {
            guard sent.id == dispatch, self.turn == turn, step == sent.step,
                  sent.precedes(turn,task:task,worker:worker), let change = sent.tabChange else { return false }
            return change.matches(item,goal:goal,scene:scene,onset:onset,now:now)
        }
    }
    // Movement elsewhere in the window cannot retire a spoken clause.
    var clickEffect: ClickEffect?
    // A verified focus transition can anticipate one independent reading
    // when the next part of the same utterance is admitted. No text, image
    // or permission to enter a value is retained here.
    var readingTarget: (source:ReceiptTarget, page:Int?)?
    struct FocusedEditor {
        let editor:EmptyEditor
        let sameElement:@MainActor () -> Bool

        @MainActor func matches(_ scene:Snapshot, on surface:any WorkSurface) -> Bool {
            editor.matches(scene) && sameElement() && editor.isCurrent(on:surface)
        }
    }
    var focusedEditor: FocusedEditor?
    // Independent of a speculative value read, which can be consumed
    // before a visual proposal returns. Contains no text or image.
    var emptyOpening:(source:SpeechRequest, editor:EmptyEditor)?
    var enteredPage: SearchSurface.Page?
    var observedSingleClick:Bool { clickEffect?.observed == true }
    // An exact label can disprove a putative reminder of the final
    // clause. Only a transient button label, never an input field's value.
    var clickedName:String?

    enum ClickEffect: String, Sendable {
        case page, window, editor, localPixels, unrelatedMotion, unchanged, inconclusive

        var observed:Bool {
            switch self {
            case .page,.window,.editor,.localPixels: true
            case .unrelatedMotion,.unchanged,.inconclusive: false
            }
        }

        // Keep only the type of evidence. No screenshot, URL or field
        // content is held on the receipt or recorded in diagnostics.
        static func inspect(_ point:Spot, before:Snapshot, after:Snapshot, sceneChanged:Bool) -> Self {
            guard point.valid, before.monitor == after.monitor, before.monitors == after.monitors,
                  !before.focus.secure, !after.focus.secure, after.focus.process > 0,
                  after.focus.window != 0, !after.focus.isDesktop,
                  !Boundary.restricted(after.focus.bundle), !Boundary.restricted(before.focus.bundle) else {
                return .inconclusive
            }
            if !before.focus.sameWindow(as:after.focus) {
                let sameApp = before.focus.process == after.focus.process &&
                    before.focus.bundle == after.focus.bundle && before.focus.launched == after.focus.launched
                guard before.focus.isDesktop || (sameApp && before.focus.window != 0 &&
                    before.focus.window != after.focus.window) else { return .inconclusive }
                return .window
            }
            if BrowserNavigation.supports(after.focus.bundle),
               let old = before.browserTitleID, let new = after.browserTitleID, old != new {
                return .page
            }
            guard before.windowBounds == after.windowBounds else { return .inconclusive }
            let hit = before.monitor.position(point)
            guard after.windowBounds?.contains(hit) != false else { return .inconclusive }
            if after.focus.textFocus == true,
               before.focus.textFocus == false || (before.focus.field != nil && after.focus.field != nil &&
                   after.focus.field != before.focus.field),
               case .bounds(let editor) = after.focus.editorArea, !editor.isEmpty,
               after.monitor.bounds.contains(editor), editor.contains(hit) { return .editor }
            // The broad preview guard also sees adjacent menu rows. To
            // retire an instruction look inside the central hit region.
            guard before.sample != nil, after.sample != nil,
                  let visible = after.localChange(near:point,from:before,width:32) else { return .inconclusive }
            if visible { return .localPixels }
            return sceneChanged ? .unrelatedMotion : .unchanged
        }
    }

    func precedes(_ next: Int?, task: UUID, worker: UUID) -> Bool {
        guard let turn, let next else { return false }
        return self.task == task && self.worker == worker && turn < next
    }

    struct NavigationReceipt {
        private let action: SailAction
        private let display: Monitor
        private let focus: Focus
        private let bounds: CGRect?
        private let page: Int?

        init?(_ item: PlanItem, in scene: Snapshot) {
            guard !scene.focus.secure, !scene.focus.isDesktop, scene.focus.window != 0,
                  scene.focus.process > 0, !Boundary.restricted(scene.focus.bundle),
                  !item.needsPermission, !Boundary.sensitive(item.reason),
                  item.target == nil, item.replyPin == nil else { return nil }
            switch item.action {
            case .scroll(let lines, let point):
                guard let location = point ?? scene.mouse, lines != 0 else { return nil }
                action = .scroll(lines, location)
            case .key(let key):
                guard BrowserNavigation.supports(scene.focus.bundle),
                      [BrowserNavigation.next.shortcut, BrowserNavigation.previous.shortcut].contains(key.description)
                else { return nil }
                action = item.action
            default: return nil
            }
            display = scene.monitor
            focus = scene.focus
            bounds = scene.windowBounds
            page = scene.browserTitleID
        }

        func matches(_ item: PlanItem, in scene: Snapshot) -> Bool {
            guard let candidate = Self(item, in: scene), candidate.action == action,
                  display == candidate.display, focus == candidate.focus, bounds == candidate.bounds else { return false }
            if case .scroll = action { return candidate.page == page }
            return true
        }
    }
}

/// A tab that became current *after* one successful close. Receipts are
/// held only on the last private dispatch and contain no title or image.
struct ObservedTabChange {
    let observedAt: TimeInterval
    private let focus: Focus
    private let window: CGRect
    private let screen: Monitor
    private let page: Int

    init?(_ item: PlanItem, before: Snapshot, after: Snapshot, observedAt: TimeInterval) {
        guard case .key(let key) = item.action, key.description == BrowserNavigation.close.shortcut,
              BrowserNavigation.supports(before.focus.bundle), !item.needsPermission,
              !before.focus.secure, !after.focus.secure, !before.focus.isDesktop,
              before.focus.window != 0, before.focus.process > 0,
              before.focus.sameWindow(as:after.focus), before.monitor == after.monitor,
              let window = after.windowBounds, window == before.windowBounds,
              let old = before.browserTitleID, let page = after.browserTitleID, old != page else { return nil }
        self.observedAt = observedAt
        self.focus = after.focus
        self.screen = after.monitor
        self.window = window
        self.page = page
    }

    /// A new utterance must refer to *another* tab. Filler, a question,
    /// a quote or a plain restatement never grants another close.
    static func asksForAnother(_ goal: String) -> Bool {
        let words = RequestContinuity.latest(goal)
        guard !LiveRevision.literal(words), !LocalIntent.isAsideOrRefusal(words) else { return false }
        let text = words.normalized.trimmingCharacters(in: CharacterSet(charactersIn:"，。,.!！"))
        guard text.count <= 48 else { return false }
        let opener = #"(?:那|然后|你|帮我|请|麻烦|好|现在|[,，]){0,5}"#
        let verb = #"(?:关闭|关掉|关上|关了|关)(?:一下|下)?"#
        let tab = #"(?:标签页?|选项卡|网页|页面)"#
        let one = "(?:(?:这一个|这个)(?:\(tab))?|当前的?\(tab))"
        let end = #"(?:吧|呀|啊|了){0,2}"#
        let forms = [
            "(?:也)?再" + verb + "(?:1|一)个(?:\(tab))?",
            "(?:把|将)?\(one)(?:也|也给我|也帮我|也给)" + verb,
            "也" + verb + "(?:这个|这一个)(?:\(tab))?",
            "(?:把|将)?(?:下一个|另一个)\(tab)也" + verb
        ]
        if forms.contains(where: { text.captures(opener + $0 + end) != nil }) { return true }
        return text.captures(#"(?:please)?close(?:another(?:tab|one)|onemore(?:tab)?|this(?:tab|one)too)(?:please)?"#) != nil
    }

    func matches(_ candidate: PlanItem, goal: String, scene: Snapshot, onset: TimeInterval, now: TimeInterval) -> Bool {
        guard observedAt < onset, onset <= now, now - onset <= 15, onset - observedAt <= 30,
              case .key(let key) = candidate.action, key.description == BrowserNavigation.close.shortcut,
              !candidate.needsPermission, !Boundary.sensitive(candidate.reason),
              !scene.focus.secure, focus.sameWindow(as:scene.focus), scene.monitor == screen,
              scene.windowBounds == window, scene.browserTitleID == page else { return false }
        return Self.asksForAnother(goal)
    }
}
