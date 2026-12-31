import AppKit
import ApplicationServices
import SailCore

/// One short-lived read of the actual scroll ancestor. Never keep an AX
/// reference across commands or request text from the hit-tested element.
@MainActor
struct ScrollContainer {
    let element: AXUIElement
    let bounds: CGRect
    let bar: AXUIElement?
    let start: Double?

    static func probe(_ point: CGPoint, in focus: Focus) -> Self? {
        guard !focus.secure, focus.process > 0, focus.window != 0 else { return nil }
        let root = AXUIElementCreateApplication(focus.process)
        AXUIElementSetMessagingTimeout(root,0.025)
        let until = ContinuousClock.now + .milliseconds(60)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(root,Float(point.x),Float(point.y),&hit) == .success,
              var node = hit else { return nil }
        for _ in 0..<12 {
            guard ContinuousClock.now < until else { break }
            AXUIElementSetMessagingTimeout(node,0.018)
            guard let role = AccessibilityProbe.attribute(node,kAXRoleAttribute) as? String else { break }
            if [kAXScrollAreaRole,"AXWebArea",kAXTableRole,kAXOutlineRole].contains(role),
               case .bounds(let box) = AccessibilityProbe.frame(of:node), box.contains(point) {
                let bar = child(node,kAXVerticalScrollBarAttribute)
                return Self(element:node,bounds:box,bar:bar,start:bar.flatMap(value))
            }
            if role == kAXWindowRole { break }
            guard let parent = child(node,kAXParentAttribute) else { break }
            node = parent
        }
        return nil
    }

    private static func child(_ node:AXUIElement,_ key:String) -> AXUIElement? {
        guard let item = AccessibilityProbe.attribute(node,key), CFGetTypeID(item) == AXUIElementGetTypeID()
        else { return nil }
        let child = item as! AXUIElement
        AXUIElementSetMessagingTimeout(child,0.018)
        return child
    }

    private static func value(_ bar:AXUIElement) -> Double? {
        guard AccessibilityProbe.attribute(bar,kAXRoleAttribute) as? String == kAXScrollBarRole,
              let v = AccessibilityProbe.attribute(bar,kAXValueAttribute) as? NSNumber, v.doubleValue.isFinite
        else { return nil }
        return v.doubleValue
    }

    func bind(_ moment:InputMoment?, monitor:Monitor, lines:Int) throws {
        let visible = bounds.intersection(monitor.bounds)
        guard !visible.isEmpty else { throw SailError("滚动区域已离开共享屏幕。") }
        let corner = monitor.normalized(visible.origin)
        moment?.scrollPane = Patch(corner.x,corner.y,visible.width/monitor.bounds.width,visible.height/monitor.bounds.height)
        guard let bar, let start else { return }
        if let lo = AccessibilityProbe.attribute(bar,kAXMinValueAttribute) as? NSNumber,
           let hi = AccessibilityProbe.attribute(bar,kAXMaxValueAttribute) as? NSNumber,
           hi.doubleValue > lo.doubleValue, (lo.doubleValue...hi.doubleValue).contains(start),
           (lines < 0 && start == hi.doubleValue || lines > 0 && start == lo.doubleValue) {
            throw SailError(lines < 0 ? "当前区域已到底部，未继续向下滚动。" : "当前区域已到顶部，未继续向上滚动。")
        }
        moment?.readDisplacement = {
            guard let current = Self.child(element,kAXVerticalScrollBarAttribute),
                  CFEqual(current,bar), let end = Self.value(current) else { return nil }
            return end-start
        }
    }
}
