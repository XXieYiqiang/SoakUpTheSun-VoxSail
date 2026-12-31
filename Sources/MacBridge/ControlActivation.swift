import AppKit
import ApplicationServices
import SailCore

/// The screen already supplied the name and hit point. Resolve just that hit,
/// never enumerate a window's controls, or read a field's contents.
enum ControlActivation {
    enum Route: Equatable { case pointer, press, reject }

    /// The navigator resolves the label on an OCR frame, then checks the
    /// pixels on a newer frame which normally contains no OCR results.
    /// Automatic input pins the actual event recipient, even for the front window.
    static func candidate(_ item: PlanItem, verified frame: Snapshot, recipient: UInt32?) -> String? {
        guard case .click(let spot, .single) = item.action,
              let label = item.target, (1...100).contains(label.trimmed.count), !item.needsPermission,
              !frame.focus.secure, !frame.focus.isDesktop, frame.focus.window != 0,
              recipient == frame.focus.window else { return nil }
        if !frame.words.isEmpty {
            guard let hit = try? WordLocator.locate(label, in: frame.words, partial: false),
                  !hit.requiresReview, hit.area.contains(spot) else { return nil }
        }
        return label
    }

    static func route(label: String, title: String?, enabled: Bool?, supportsPress: Bool) -> Route {
        if enabled == false { return .reject }
        guard let title, !title.trimmed.isEmpty else { return .pointer }
        guard !label.trimmed.isEmpty, title.trimmed == label.trimmed else { return .reject }
        return enabled == true && supportsPress ? .press : .pointer
    }

    // Some applications expose an accessible name instead of a title.
    // Use it only for the exact hit and an exact name match. Never switch
    // targets because a neighbouring control has a plausible description.
    static func route(label:String, title:String?, description:String?, enabled:Bool?,
                      supportsPress:Bool, area:EditorArea, point:CGPoint) -> Route {
        guard enabled != false else { return .reject }
        guard case .bounds(let box) = area else { return .pointer }
        guard box.contains(point) else { return .reject }
        if title?.trimmed.isEmpty != false, description?.trimmed == label.trimmed {
            return route(label:label,title:description,enabled:enabled,supportsPress:supportsPress)
        }
        return route(label:label,title:title,enabled:enabled,supportsPress:supportsPress)
    }

    private static let roles: Set<String> = [
        kAXButtonRole, kAXCheckBoxRole, kAXRadioButtonRole, kAXPopUpButtonRole,
        kAXMenuButtonRole, kAXMenuItemRole, "AXLink"
    ]

    // Short-lived identity for the gap between a cursor move and button-down.
    // Use the actual control, not its colour, hover decoration or text.
    static func pointerControl(at p:CGPoint, in focus:Focus) -> AXUIElement? {
        let app = AXUIElementCreateApplication(focus.process)
        AXUIElementSetMessagingTimeout(app,0.025)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app,Float(p.x),Float(p.y),&hit) == .success,
              var node = hit else { return nil }
        for _ in 0..<3 {
            var owner:pid_t = 0
            guard AXUIElementGetPid(node,&owner) == .success, owner == focus.process else { return nil }
            AXUIElementSetMessagingTimeout(node,0.025)
            guard let role = AccessibilityProbe.attribute(node,kAXRoleAttribute) as? String else { return nil }
            if roles.contains(role) || role == "AXTabButton" { return node }
            guard role == kAXStaticTextRole || role == kAXImageRole,
                  let parent = AccessibilityProbe.attribute(node,kAXParentAttribute),
                  CFGetTypeID(parent) == AXUIElementGetTypeID() else { return nil }
            node = parent as! AXUIElement
        }
        return nil
    }

    private static func eligible(_ element: AXUIElement, pid: pid_t) throws -> String? {
        var owner: pid_t = 0
        guard AXUIElementGetPid(element, &owner) == .success, owner == pid else {
            throw SailError("控件所属应用已改变，未发送点击。")
        }
        AXUIElementSetMessagingTimeout(element, 0.07)
        guard let view = AccessibilityProbe.profile(element,measureEditor:false) else { return nil }
        guard !view.secure else { throw SailError("不能操作受保护的控件。") }
        return view.role
    }

    private static func pressable(
        label: String, at point: CGPoint, in focus: Focus
    ) throws -> AXUIElement? {
        let app = AXUIElementCreateApplication(focus.process)
        AXUIElementSetMessagingTimeout(app, 0.07)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success,
              var control = hit, var role = try eligible(control, pid: focus.process) else { return nil }
        // A label painted inside a button can be the hit-test result. Never
        // follow an arbitrary ancestor chain looking for a clickable container.
        if role == kAXStaticTextRole || role == kAXImageRole {
            guard let parent = AccessibilityProbe.attribute(control, kAXParentAttribute),
                  CFGetTypeID(parent) == AXUIElementGetTypeID() else { return nil }
            control = parent as! AXUIElement
            guard let container = try eligible(control, pid: focus.process) else { return nil }
            role = container
        }
        guard roles.contains(role) else { return nil }
        var values: CFArray?
        let keys = [kAXEnabledAttribute,kAXTitleAttribute,kAXDescriptionAttribute,kAXPositionAttribute,kAXSizeAttribute]
        guard AXUIElementCopyMultipleAttributeValues(control, keys as CFArray, [], &values) == .success,
              let row = values as? [AnyObject], row.count == keys.count else { return nil }
        let enabled = row[0] as? Bool
        let title = row[1] as? String
        let area = AccessibilityProbe.geometry(row[3],row[4])
        var actions: CFArray?
        let canPress = AXUIElementCopyActionNames(control, &actions) == .success &&
            (actions as? [String])?.contains(kAXPressAction) == true
        switch route(label:label,title:title,description:row[2] as? String,enabled:enabled,
                     supportsPress:canPress,area:area,point:point) {
        case .pointer: return nil
        case .reject: throw SailError("控件名称或可用状态已改变，未发送点击。")
        case .press: return control
        }
    }

    // AX round trips can block on the other application's UI thread.
    // Probe off the input actor. Never return an AX object to the caller.
    static func matches(_ label:String, at point:CGPoint, in focus:Focus) async -> Bool {
        let job = Task.detached(priority:.userInitiated) {
            guard !Task.isCancelled else { return false }
            return (try? pressable(label:label,at:point,in:focus)) != nil
        }
        return await withTaskCancellationHandler {
            await job.value
        } onCancel: { job.cancel() }
    }

    @MainActor static func perform(
        label: String, at point: CGPoint, in focus: Focus, beforeSend: () throws -> Void
    ) throws -> Bool {
        guard let control = try pressable(label:label,at:point,in:focus) else { return false }
        try beforeSend()
        // An AX timeout can mean that the target already received the
        // operation. Never synthesize a second click in that case.
        try InputMoment.current?.checkAdmission()
        InputMoment.current?.note(.control)
        guard AXUIElementPerformAction(control, kAXPressAction as CFString) == .success else {
            throw SailError("无法确认控件是否响应，已停止重复点击。")
        }
        return true
    }
}
