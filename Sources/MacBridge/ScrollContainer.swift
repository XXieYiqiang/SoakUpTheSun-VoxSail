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
        var candidate:Self?
        for _ in 0..<12 {
            guard ContinuousClock.now < until else { break }
            AXUIElementSetMessagingTimeout(node,0.018)
            guard let role = AccessibilityProbe.attribute(node,kAXRoleAttribute) as? String else { break }
            if [kAXScrollAreaRole,"AXWebArea",kAXTableRole,kAXOutlineRole].contains(role),
               case .bounds(let box) = AccessibilityProbe.frame(of:node), box.contains(point) {
                let bar = child(node,kAXVerticalScrollBarAttribute)
                let pane = Self(element:node,bounds:box,bar:bar,start:bar.flatMap(value))
                // A table or web document frequently exposes its vertical
                // bar on a wrapping scroll area. Never borrow a different
                // pane's offset when the nested regions differ.
                if let candidate, !AccessibilityProbe.sameFrame(candidate.bounds,box) { break }
                if pane.start != nil { return pane }
                if candidate == nil { candidate = pane }
            }
            if role == kAXWindowRole { break }
            guard let parent = child(node,kAXParentAttribute) else { break }
            node = parent
        }
        return candidate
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

    func bind(_ moment:InputMoment?, monitor:Monitor, window:CGRect?, lines:Int) throws {
        let visible = bounds.intersection(monitor.bounds).intersection(window ?? monitor.bounds)
        guard !visible.isEmpty else {
            moment?.scrollReceiver = .outside
            throw ObstructedTarget(reason:.outside)
        }
        moment?.scrollReceiver = .ok
        moment?.sameScrollPane = {
            guard case .bounds(let current) = AccessibilityProbe.frame(of:element),
                  AccessibilityProbe.sameFrame(bounds,current) else { return false }
            guard let bar else { return true }
            guard let currentBar = Self.child(element,kAXVerticalScrollBarAttribute) else { return false }
            return CFEqual(bar,currentBar)
        }
        let corner = monitor.normalized(visible.origin)
        moment?.scrollPane = Patch(corner.x,corner.y,visible.width/monitor.bounds.width,visible.height/monitor.bounds.height)
        guard let bar, let start else { return }
        if let lo = AccessibilityProbe.attribute(bar,kAXMinValueAttribute) as? NSNumber,
           let hi = AccessibilityProbe.attribute(bar,kAXMaxValueAttribute) as? NSNumber,
           let range = ScrollRange(low:lo.doubleValue,high:hi.doubleValue,start:start) {
            moment?.scrollRange = range
            if lines < 0 && start == range.high || lines > 0 && start == range.low {
                moment?.scrollReceiver = .paneBoundary
                throw ScrollBoundary(bottom:lines < 0)
            }
        }
        moment?.readDisplacement = { [weak moment] in
            guard let end = Self.value(bar) else { return nil }
            if let range = moment?.scrollRange,
               (AccessibilityProbe.attribute(bar,kAXMinValueAttribute) as? NSNumber)?.doubleValue != range.low ||
               (AccessibilityProbe.attribute(bar,kAXMaxValueAttribute) as? NSNumber)?.doubleValue != range.high {
                // A lazy-loaded page can grow. Preserve local displacement
                // but revoke any inference about global endpoints.
                moment?.scrollRange = nil
            }
            return end-start
        }
    }
}

// Only unpositioned requests may choose a receiver. An explicit point is
// always checked at that point. Never move the cursor to probe a candidate.
extension MacSurface: ScrollTargeting {
    package func scrollTarget(in scene:Snapshot) -> Spot? {
        guard !scene.focus.secure, !scene.focus.isDesktop,
              !Boundary.restricted(scene.focus.bundle), scene.focus.window != 0 else { return nil }
        let window = scene.windowBounds ?? scene.monitor.bounds
        let deadline = ContinuousClock.now + .milliseconds(80)
        var fallback:Spot?
        var candidate:(point:Spot,area:CGFloat)?
        for spot in scene.scrollCandidates {
            let point = scene.monitor.position(spot)
            guard !covered(point), SystemView.eventWindow(at:point) == scene.focus.window else { continue }
            if fallback == nil { fallback = spot }
            guard ContinuousClock.now < deadline else { break }
            guard let receiver = ScrollContainer.probe(point,in:scene.focus) else { continue }
            let visible = receiver.bounds.intersection(window).intersection(scene.monitor.bounds)
            let area = visible.width * visible.height
            if area > (candidate?.area ?? 0) { candidate = (spot,area) }
            if area >= window.width * window.height * 0.5 { break }
        }
        return candidate?.point ?? fallback
    }
}
