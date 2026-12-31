import AppKit
import ApplicationServices
import SailCore

/// A system menu bar can belong to a different compositor window. Only an
/// application-owned item in the active app's menu tree may bypass that test.
@MainActor enum NativeMenu {
    private struct Hit {
        let item: AXUIElement
        let title: String
        let bounds: CGRect
    }

    private static func resolve(_ point:CGPoint, focus:Focus, label:String?) -> Hit? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system,0.045)
        var raw:AXUIElement?
        let pid = focus.process
        guard AXUIElementCopyElementAtPosition(system,Float(point.x),Float(point.y),&raw) == .success,
              let hit = NativeElement.owned(raw,by:pid),
              let role = AccessibilityProbe.attribute(hit,kAXRoleAttribute) as? String,
              role == kAXMenuBarItemRole || role == kAXMenuItemRole,
              let title = AccessibilityProbe.attribute(hit,kAXTitleAttribute) as? String,
              !title.trimmed.isEmpty, label == nil || label?.trimmed == title.trimmed,
              AccessibilityProbe.attribute(hit,kAXEnabledAttribute) as? Bool == true,
              case .bounds(let bounds) = AccessibilityProbe.frame(of:hit),
              bounds.contains(point), !bounds.isEmpty else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app,0.045)
        guard let bar = NativeElement.child(app,kAXMenuBarAttribute,owner:pid) else { return nil }
        var node = hit
        for _ in 0..<12 {
            guard let parent = NativeElement.child(node,kAXParentAttribute,owner:pid) else { return nil }
            if CFEqual(parent,bar) {
                var actions: CFArray?
                guard AXUIElementCopyActionNames(hit,&actions) == .success,
                      (actions as? [String])?.contains(kAXPressAction) == true else { return nil }
                return Hit(item:hit,title:title,bounds:bounds)
            }
            node = parent
        }
        return nil
    }

    static func press(_ point:CGPoint, focus:Focus, label:String?, ready:() -> Bool) throws -> Bool {
        guard let first = resolve(point,focus:focus,label:label) else { return false }
        guard ready(), !AccessibilityProbe.isSecure(at:point),
              let final = resolve(point,focus:focus,label:first.title),
              CFEqual(first.item,final.item), first.bounds == final.bounds, ready()
        else { throw ObstructedTarget(reason:.unresolved) }
        try Task.checkCancellation()
        try InputMoment.current?.checkAdmission()
        InputMoment.current?.note(.control)
        guard AXUIElementPerformAction(final.item,kAXPressAction as CFString) == .success else {
            throw SailError("已请求操作菜单，系统未确认，未重复点击。")
        }
        return true
    }
}
