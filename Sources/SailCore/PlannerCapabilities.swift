import Foundation

/// The model describes intent. Only PlanDecoder and the navigator can turn a
/// validated desktop operation into input. A task route never has an op code.
enum PlannerAction: Hashable, Sendable {
    enum Family: CaseIterable, Sendable {
        case desktop, observation, annotation, task, interaction, execution
    }

    enum Wheel: Sendable { case up, down, signed }
    case launch, click(Press), tap, select, hover, drag, scroll(Wheel), type, shortcut, hold, sustain, release
    case activateControl, navigateTab, switchWindow, manageWorkspace
    case locate, detail, history, display
    case draw, adjustMark, editCaption, moveMark, style, erase, restore
    case nameTask, takeNote, recordContext, route(LiveIntent)
    case ask, handoff, confirmIntent, answer, finding
    case batch, delay, watch, waitForUser, waitForStep, wait, finish, deferToScreen

    var family: Family {
        switch self {
        case .launch, .click, .tap, .select, .hover, .drag, .scroll, .type, .shortcut, .hold, .sustain,
             .release, .activateControl, .navigateTab, .switchWindow, .manageWorkspace: return .desktop
        case .locate, .detail, .history, .display: return .observation
        case .draw, .adjustMark, .editCaption, .moveMark, .style, .erase, .restore: return .annotation
        case .route(.pause), .batch, .delay, .watch, .waitForUser, .waitForStep, .wait, .finish, .deferToScreen:
            return .execution
        case .route(.uncertain), .ask, .handoff, .confirmIntent, .answer, .finding: return .interaction
        case .nameTask, .takeNote, .recordContext, .route: return .task
        }
    }

    var workspace: WorkspaceTools? {
        switch self {
        case .activateControl: return .control
        case .navigateTab: return .tabs
        case .switchWindow: return .sibling
        case .manageWorkspace: return .management
        default: return nil
        }
    }

    var canChain: Bool {
        switch self {
        case .click, .tap, .select, .hover, .drag, .scroll, .type, .shortcut, .hold, .delay: return true
        default: return false
        }
    }

    var isAside: Bool { self == .nameTask || self == .takeNote }
    var isDrawing: Bool { self == .locate || family == .annotation }
    var needsMarkReview: Bool { self == .draw || self == .adjustMark || self == .moveMark || self == .style || self == .editCaption }
}

/// All spellings, including pre-function JSON aliases, enter here. A fixed
/// spelling has no trailing arguments that may change the physical action.
enum PlannerCapabilities {
    struct Operation: Sendable {
        enum Form: Sendable { case fixed, ordinary, exact }
        let name: String
        let action: PlannerAction
        let form: Form
        let required: Set<String>
        let allowed: Set<String>

        init(_ name: String, _ action: PlannerAction, _ required: String = "", optional: String = "",
             form: Form = .ordinary) {
            self.name = name
            self.action = action
            self.form = form
            self.required = Set(required.split(separator: " ").map(String.init)).union(["op"])
            var fields = self.required.union(optional.split(separator: " ").map(String.init))
            if form != .exact { fields.insert("why") }
            if form == .ordinary { fields.insert("review") }
            self.allowed = fields
        }

        func validate(_ row: Fields) throws {
            guard row.raw.keys.allSatisfy(allowed.contains), required.allSatisfy({ row.raw[$0] != nil }) else {
                if form == .fixed {
                    throw ProposalError("固定动作的参数不完整或有多余字段。需要修饰键或核对时请使用普通动作。")
                }
                throw ProposalError("\(name) 的参数不完整或有多余字段。必填 \(required.sorted().joined(separator: "、"))。")
            }
        }

        var canAim: Bool { action.canChain && allowed.contains("at") }

        /// A final why is a delimiter for a few legacy forms. In particular
        /// a bare tap can still become a double, secondary or modified click.
        func readyBeforeReason(_ fields: Set<String>) -> Bool {
            guard !fields.contains("why"), fields.isSubset(of: allowed), fields.isSuperset(of: required) else { return false }
            if form == .fixed { return fields == required }
            switch action {
            case .type, .shortcut, .launch, .hover, .drag, .delay: return true
            case .tap: return fields.contains("kind") || fields.contains("modifiers")
            case .scroll: return fields.contains("at")
            case .hold: return fields.contains("chord") || fields.isSuperset(of: ["at", "kind"])
            default: return false
            }
        }
    }

    // The streaming form is sealed as soon as the application name closes.
    // A normal open may still receive a trailing review request.
    static let immediateLaunch = Operation("activate_application", .launch, "app", form: .fixed)
    // Native tools always identify a viewport and an unambiguous direction.
    // The old signed form belongs to the standalone JSON decoder only.
    static let wheelUp = Operation("scroll_up", .scroll(.up), "at lines", form: .fixed)
    static let wheelDown = Operation("scroll_down", .scroll(.down), "at lines", form: .fixed)
    static let signedWheel = Operation("scroll", .scroll(.signed), "lines", optional: "at")

    // The first spelling is the canonical JSON step for a native function.
    static let operations: [Operation] = [
        immediateLaunch, .init("open", .launch, "app"),
        .init("click", .click(.single), "at", form: .fixed),
        .init("double_click", .click(.double), "at", form: .fixed),
        .init("right_click", .click(.secondary), "at", form: .fixed),
        .init("tap", .tap, "at", optional: "kind modifiers"),
        .init("select", .select, "text", optional: "kind", form: .exact),
        .init("hover_at", .hover, "at", form: .fixed), .init("hover", .hover, "at"),
        .init("drag_to", .drag, "at end", form: .fixed), .init("drag", .drag, "at end"),
        wheelUp, wheelDown, signedWheel,
        .init("type_text", .type, "text", form: .fixed), .init("type", .type, "text"),
        .init("hotkey", .shortcut, "chord", form: .fixed), .init("key", .shortcut, "chord"),
        .init("hold", .hold, "ms", optional: "chord at kind"),
        .init("sustain", .sustain, optional: "chord at kind"), .init("release", .release),
        .init("press_control", .activateControl, "label", form: .exact),
        .init("navigate_tab", .navigateTab, "operation", form: .exact),
        .init("switch_window", .switchWindow, form: .exact),
        .init("manage_workspace", .manageWorkspace, form: .exact),
        .init("point_out", .locate, "rect text", form: .exact),
        .init("detail", .detail, optional: "rect"), .init("past", .history, optional: "page pages"),
        .init("screen", .display, "index"),
        .init("mark", .draw, "pins", optional: "replace track"),
        .init("caption", .editCaption, "id text", optional: "line edit"),
        .init("move", .moveMark, "id at"),
        .init("style", .style, optional: "id ink size background"),
        .init("clear", .erase, optional: "id"), .init("restore", .restore, optional: "id"),
        .init("record_context", .recordContext, form: .exact),
        .init("ask", .ask, "text"), .init("handoff", .handoff, "text"),
        .init("verify", .confirmIntent, "text"),
        .init("say", .answer, "text", optional: "at id ink life size background"),
        .init("finding", .finding, "text", optional: "at ink life size background outcome", form: .exact),
        .init("delay", .delay, "ms"), .init("watch", .watch, "seconds"),
        .init("wait_user", .waitForUser, form: .exact), .init("wait_step", .waitForStep, form: .exact)
    ]
    static let byName = Dictionary(uniqueKeysWithValues: operations.map { ($0.name, $0) })
    static let canonical = Dictionary(operations.map { ($0.action, $0.name) }, uniquingKeysWith: { first, _ in first })
    static let chainOps = Set(operations.filter { $0.action.canChain && $0.action != .scroll(.signed) }.map(\.name))

    /// The classifier selects a suggestion already present in the local
    /// snapshot. No parsing of an arbitrary suffix into a new task number.
    struct TaskChoice: Equatable, Sendable {
        let intent: LiveIntent
        let slot: Int?
        var action: PlannerAction { .route(intent) }
        var wire: String { intent.rawValue + (slot.map { "_\($0)" } ?? "") }
    }

    static func taskChoices(slots: [Int]) -> [TaskChoice] {
        let standalone: [LiveIntent] = [.begin, .pause, .uncertain]
        let targeted: [LiveIntent] = [.extend, .change, .returnTo]
        return standalone.map { TaskChoice(intent: $0, slot: nil) } + slots.flatMap { slot in
            targeted.map { TaskChoice(intent: $0, slot: slot) }
        }
    }
}
