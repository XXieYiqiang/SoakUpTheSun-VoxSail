import Foundation

/// Recovery decisions belong to the last delivered step, not the current
/// request or the ASR turn. A candidate can fail before an input ever exists.
struct UnsentRecovery {
    private struct Attempt: Hashable {
        let process: Int32
        let launched: Date?
        let display: UInt32
        let window: UInt32
        let page: Int?
        let field: String?
        let action: SailAction
        let cause: String
    }
    private var owner: UUID?
    private var index = -1
    private var goal = ""
    private var attempts: Set<Attempt> = []

    mutating func permit(task: UUID, step: Int, in scene: Snapshot, action: SailAction,
                         reason: String, goal current: String) -> Bool {
        let target = RequestContinuity.latest(current)
        let sameWork = goal == target || StepContinuity.ongoing(target,goal:goal) == .same ||
            LiveRevision.ownsStep(goal,in:target)
        if owner != task || index != step || !sameWork {
            owner = task
            index = step
            goal = target
            attempts.removeAll(keepingCapacity:true)
        }
        let key = Attempt(process:scene.focus.process,launched:scene.focus.launched,
                          display:scene.monitor.id,window:scene.focus.window,
                          page:scene.browserTitleID,field:scene.focus.field,action:action,cause:reason)
        // A second approach is useful only for a different target or tool.
        guard attempts.count < 2 else { return false }
        return attempts.insert(key).inserted
    }
}

extension Snapshot {
    /// This is a proof of recipient identity for application-level commands.
    /// Never reuse it for typing, Return, a document, or positional input.
    func applicationRecipient(_ item:PlanItem, since old:Snapshot) -> Bool {
        guard case .key(let key) = item.action, !item.needsPermission,
              !Boundary.sensitive(item.reason), !Boundary.sensitive(item.target ?? ""),
              canKeepCue(from:old), focus.launched != nil, focus.process > 0,
              !focus.bundle.isEmpty, focus.editorArea == old.focus.editorArea,
              browserTitleID == old.browserTitleID else { return false }
        if BrowserNavigation.supports(focus.bundle) {
            return browserCommandTarget(item,since:old)
        }
        guard !focus.isDesktop else { return false }
        if focus.window == 0 {
            return key.description == "command+n" && windowBounds == nil &&
                focus.field == nil && focus.textFocus != true
        }
        guard let box = windowBounds, !box.isEmpty, box.intersects(monitor.bounds) else { return false }
        switch key.description {
        case "command+f", "command+n", "command+grave", "shift+command+grave": return true
        default: return false
        }
    }

    /// Describe just the class of recipient. No key contents, titles, editor
    /// identifiers, coordinates or pixels belong in the diagnostic reason.
    func recipientState(_ item:PlanItem, relativeTo prior:Snapshot) -> String {
        if focus.isDesktop || focus.window == 0 { return "noWindow" }
        if !focus.sameWindow(as:prior.focus) { return "window" }
        if browserTitleID != prior.browserTitleID { return "page" }
        if !canKeepCue(from:prior) || focus.editorArea != prior.focus.editorArea { return "focus" }
        if item.isBrowserShortcut(in:focus.bundle) { return "browser" }
        if focus.textFocus == true { return "editor" }
        guard let bounds = windowBounds, !bounds.isEmpty, monitor.bounds.contains(bounds),
              let sample, let earlier = prior.sample else { return "unknown" }
        let pos = monitor.normalized(bounds.origin)
        let region = Patch(pos.x,pos.y,bounds.width/monitor.bounds.width,bounds.height/monitor.bounds.height)
        guard region.valid else { return "unknown" }
        return sample.difference(from:earlier,area:region) == 0 ? "outside" : "inside"
    }

    // These commands target the browser itself. A windowless foreground
    // browser can create a window, but cannot receive a page or editor action.
    func browserCommandTarget(_ item:PlanItem, since old:Snapshot) -> Bool {
        guard case .key(let key) = item.action, item.isBrowserShortcut(in:focus.bundle),
              canKeepCue(from:old), focus.process > 0, focus.launched != nil,
              focus.editorArea == old.focus.editorArea, browserTitleID == old.browserTitleID,
              !item.needsPermission, !Boundary.sensitive(item.reason), !Boundary.sensitive(item.target ?? "")
        else { return false }
        if focus.isDesktop || focus.window == 0 {
            return key.description == BrowserNavigation.newWindow.shortcut && focus.window == 0
                && windowBounds == nil && focus.textFocus != true && focus.field == nil
        }
        guard let bounds = windowBounds, !bounds.isEmpty, bounds.intersects(monitor.bounds) else { return false }
        return key.focusesBrowserAddress || key.description == BrowserNavigation.newWindow.shortcut
            || key.description == BrowserNavigation.newTab.shortcut
            || key.description == BrowserNavigation.find.shortcut
    }
}
