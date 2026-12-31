import Foundation

/// Only this small set of flags goes to the local request builder. Process and
/// window identifiers stay with the frame, outside the cached tool definitions.
struct WorkspaceTools: OptionSet, Hashable, Sendable {
    let rawValue: Int
    static let control = Self(rawValue: 1)
    static let tabs = Self(rawValue: 2)
    static let sibling = Self(rawValue: 4)
    static let management = Self(rawValue: 8)
    static let all: Self = [.control, .tabs, .sibling, .management]

    static func available(in context: PlanningContext) -> Self {
        let frame = context.scene
        let focus = frame.focus
        guard context.trip.mode == .automatic, !context.trip.inspectionOnly, !context.trip.planFirst,
              !context.verifyReceiptOnly, context.markReview == nil,
              context.crop == nil, context.recalled == nil, context.comparison.isEmpty,
              frame.image != nil, focus.process > 0, focus.window != 0, !focus.isDesktop,
              !focus.secure, !Boundary.restricted(focus.bundle),
              let bounds = frame.windowBounds, frame.monitor.bounds.intersects(bounds) else { return [] }
        // A locator can be prepared before the utterance is closed. Tab
        // and workspace mutations still require the final request.
        if context.duringSpeech { return [.control] }
        var tools: Self = [.control]
        if context.trip.steps.isEmpty, let command = WorkspaceCommand(context.trip.goal) {
            // The request builder does not have the machine's app list. Named
            // applications are resolved locally before planning, never guessed.
            switch command.scope {
            case .named: break
            case .front, .frontBrowser, .browsers: tools.insert(.management)
            }
        }
        if BrowserNavigation.supports(focus.bundle) { tools.insert(.tabs) }
        if let peer = frame.otherWindow, peer != 0, peer != focus.window { tools.insert(.sibling) }
        return tools
    }

    static let operations = PlannerCapabilities.byName.compactMapValues { $0.action.workspace }

    var definitions: [PlannerTools.Map] {
        PlannerCapabilities.functions.compactMap { function in
            guard let required = function.action.workspace, contains(required) else { return nil }
            return function.definition()
        }
    }

    func instruction(_ name: String, fields: Fields) throws -> Instruction {
        guard let spec = PlannerCapabilities.byName[name], let required = spec.action.workspace, contains(required) else {
            throw ProposalError("本轮没有提供这个窗口工具。")
        }
        try spec.validate(fields)
        switch spec.action {
        case .activateControl:
            let label = try fields.string("label", max: 100)
            guard !label.trimmed.isEmpty, label.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw ProposalError("需要单个控件的完整名称。")
            }
            return .locate(label, .activate)
        case .navigateTab:
            guard let operation = BrowserNavigation(rawValue: try fields.string("operation", max: 24)) else {
                throw ProposalError("不支持这个标签页操作。")
            }
            let action = SailAction.key(try Chord(operation.shortcut))
            try Boundary().validate(action)
            var item = PlanItem(action)
            item.browserNavigation = operation
            return .direct(item)
        case .manageWorkspace:
            return .doAction(.manageWorkspace)
        case .switchWindow:
            return .doAction(.otherWindow)
        default: throw ProposalError("无法识别该窗口工具。")
        }
    }
}

package enum BrowserNavigation: String, CaseIterable, Sendable {
    case address, find, newTab = "new_tab", newWindow = "new_window", close = "close_tab", next = "next_tab", previous = "previous_tab", back, forward

    package static func supports(_ bundle: String) -> Bool {
        BrowserSearch.Browser.identified(by:bundle) != nil
    }

    package var shortcut: String {
        switch self {
        case .address: "command+l"
        case .find: "command+f"
        case .newTab: "command+t"
        case .newWindow: "command+n"
        case .close: "command+w"
        case .next: "control+tab"
        case .previous: "control+shift+tab"
        case .back: "command+leftbracket"
        case .forward: "command+rightbracket"
        }
    }
}
