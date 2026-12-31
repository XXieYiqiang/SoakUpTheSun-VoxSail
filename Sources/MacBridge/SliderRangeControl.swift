import ApplicationServices
import Foundation
import SailCore

/// A short-lived, in-process AX witness. Never read AXValue from arbitrary
/// hits (especially editors), pass AX objects to the planner or persist them.
struct SliderRangeControl {
    let node, parent, window: AXUIElement
    let area: CGRect
    let role, label: String
    let vertical, writable: Bool
    let scale: SliderRangeScale?
    let track: SliderRangeTrack?

    func same(as original: Self) -> Bool {
        CFEqual(node,original.node) && CFEqual(parent,original.parent) && CFEqual(window,original.window) &&
        area == original.area && role == original.role && label == original.label &&
        vertical == original.vertical && writable == original.writable &&
        scale?.low == original.scale?.low && scale?.high == original.scale?.high && scale?.step == original.scale?.step
    }

    private static func element(_ node: AXUIElement, _ key: String) -> AXUIElement? {
        guard let field = AccessibilityProbe.attribute(node,key), CFGetTypeID(field) == AXUIElementGetTypeID() else { return nil }
        let result = field as! AXUIElement
        AXUIElementSetMessagingTimeout(result,0.04)
        return result
    }

    private static func label(of node: AXUIElement) -> String {
        [kAXTitleAttribute, kAXDescriptionAttribute, kAXIdentifierAttribute].compactMap {
            AccessibilityProbe.attribute(node, $0) as? String
        }.joined(separator: " ")
    }

    /// In native players the transport panel can be hidden until the pointer
    /// enters the movie. Keep the model point as a surface hint only. A rail
    /// discovered here still has to pass hit testing before every operation.
    enum Target {
        case original, reveal
        case rail(CGPoint)
    }

    static func playbackTarget(near point: CGPoint, request: SliderRangeRequest, in frame: Snapshot) -> Target {
        guard request.kind == .playback, !BrowserNavigation.supports(frame.focus.bundle),
              let bounds = frame.windowBounds, bounds.contains(point) else { return .original }
        let app = AXUIElementCreateApplication(frame.focus.process)
        AXUIElementSetMessagingTimeout(app, 0.04)
        var raw: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &raw) == .success,
              let hit = raw, let window = element(app, kAXFocusedWindowAttribute),
              case .bounds(let rect) = AccessibilityProbe.frame(of: window), AccessibilityProbe.sameFrame(rect, bounds),
              let view = AccessibilityProbe.profile(hit, measureEditor: true), !view.secure,
              [kAXScrollAreaRole, kAXGroupRole, kAXWindowRole, "AXVideo", "AXCanvas", kAXImageRole].contains(view.role),
              case .bounds(let area) = view.area, area.contains(point),
              CFEqual(hit, window) || element(hit, kAXWindowAttribute).map({ CFEqual($0, window) }) == true,
              !SliderRangeRequest.obstruction(label(of: hit).normalized) else { return .original }

        // Only search the media surface, never the document tree of a web
        // view. An incomplete traversal cannot establish uniqueness.
        let limit = ContinuousClock.now.advanced(by: .milliseconds(100))
        // Some transports are siblings of the movie, overlaid inside
        // its rectangle. Include siblings only for a window-filling surface.
        let coversWindow = area.width >= rect.width * 0.85 && area.height >= rect.height * 0.75
        var pending = [coversWindow ? window : hit]
        var budget = 72
        var candidate: CGPoint?
        while let node = pending.popLast() {
            guard !Task.isCancelled, ContinuousClock.now < limit, budget > 0 else { return .original }
            budget -= 1
            AXUIElementSetMessagingTimeout(node, 0.025)
            guard let role = AccessibilityProbe.attribute(node, kAXRoleAttribute) as? String,
                  role != "AXWebArea" else { return .original }
            if role == kAXSliderRole {
                guard request.matches(label(of: node)) else { continue }
                guard candidate == nil, case .bounds(let box) = AccessibilityProbe.frame(of: node),
                      area.contains(box), bounds.contains(box), box.width > box.height else { return .original }
                candidate = CGPoint(x: box.midX, y: box.midY)
            } else if [kAXWindowRole, kAXGroupRole, kAXScrollAreaRole, "AXVideo", "AXCanvas", kAXImageRole].contains(role) {
                var count: CFIndex = 0
                let status = AXUIElementGetAttributeValueCount(node, kAXChildrenAttribute as CFString, &count)
                if status == .attributeUnsupported || status == .noValue { continue }
                guard status == .success, count <= budget - pending.count else { return .original }
                if count == 0 { continue }
                guard let children = AccessibilityProbe.attribute(node, kAXChildrenAttribute) as? [AXUIElement],
                      children.count == count else { return .original }
                pending.append(contentsOf: children)
            }
        }
        if let candidate { return .rail(candidate) }
        return .reveal
    }

    static func hit(_ point: CGPoint, request: SliderRangeRequest, in frame: Snapshot,
                    clock: SliderRangeClock?) throws -> Self {
        let focus = frame.focus
        let app = AXUIElementCreateApplication(focus.process)
        AXUIElementSetMessagingTimeout(app,0.04)
        var raw: AXUIElement?
        let unavailable = SailError("无法核实滑杆或其所属窗口，未沿用旧坐标。")
        guard AXUIElementCopyElementAtPosition(app,Float(point.x),Float(point.y),&raw) == .success,
              var node = raw, let bounds = frame.windowBounds else { throw unavailable }
        func profile(_ node: AXUIElement) throws -> AccessibilityProbe.Profile {
            var owner: pid_t = 0
            AXUIElementSetMessagingTimeout(node,0.04)
            guard AXUIElementGetPid(node,&owner) == .success, owner == focus.process,
                  let view = AccessibilityProbe.profile(node,measureEditor:true), !view.secure else { throw unavailable }
            return view
        }
        var view = try profile(node)
        if view.role == kAXValueIndicatorRole || view.role == "AXThumb" {
            guard let slider = element(node,kAXParentAttribute) else { throw unavailable }
            node = slider
            view = try profile(node)
            guard view.role == kAXSliderRole else { throw unavailable }
        }
        guard case .bounds(let box) = view.area, box.contains(point),
              let parent = element(node,kAXParentAttribute), let window = element(node,kAXWindowAttribute),
              let front = element(app,kAXFocusedWindowAttribute), CFEqual(window,front),
              case .bounds(let rect) = AccessibilityProbe.frame(of:window), AccessibilityProbe.sameFrame(rect,bounds)
        else { throw unavailable }
        let role = view.role
        let label = Self.label(of: node)
        guard !SliderRangeRequest.obstruction(label.normalized) else { throw unavailable }
        if role != kAXSliderRole {
            // A known read-only progress indicator or interactive overlay
            // cannot acquire slider capabilities from a painted line behind it.
            guard request.kind == .playback, ["AXWebArea",kAXGroupRole,"AXVideo","AXCanvas",kAXImageRole].contains(role),
                  !label.normalized.hasAny(["音量","volume","brightness","亮度"]) else { throw unavailable }
            return Self(node:node,parent:parent,window:window,area:box,role:role,label:label,vertical:false,
                        writable:false,scale:nil,track:nil)
        }
        guard request.matches(label), bounds.contains(box), frame.monitor.bounds.contains(box),
              AccessibilityProbe.attribute(node,kAXEnabledAttribute) as? Bool == true else {
            throw SailError("滑杆名称、范围或启用状态与要求不符，未调节。")
        }
        func number(_ key: String) -> Double? {
            guard let value = AccessibilityProbe.attribute(node,key) as? NSNumber,
                  CFGetTypeID(value) != CFBooleanGetTypeID() else { return nil }
            return value.doubleValue
        }
        var settable = DarwinBoolean(false)
        let axis = AccessibilityProbe.attribute(node,kAXOrientationAttribute) as? String
        let vertical = axis == kAXVerticalOrientationValue || (axis == nil && box.height > box.width)
        let linkedClock = request.kind == .playback && clock.map { box.insetBy(dx:-40,dy:-90).contains(CGPoint(x:$0.box.midX,y:$0.box.midY)) } == true ? clock : nil
        guard AXUIElementIsAttributeSettable(node,kAXValueAttribute as CFString,&settable) == .success,
              let low = number(kAXMinValueAttribute), let high = number(kAXMaxValueAttribute),
              let value = number(kAXValueAttribute),
              let scale = SliderRangeScale(low,high,value,step:number("AXValueIncrement"),duration:linkedClock?.duration)
        else { throw SailError("无法读取滑杆数值或可调范围。") }
        if let linkedClock, abs(scale.fraction - linkedClock.ratio) > max(0.01,2/linkedClock.duration) {
            throw SailError("播放时间与滑杆读数不一致，未能确认当前播放器。")
        }
        var track: SliderRangeTrack?
        // A writable AX attribute can acknowledge a seek yet leave the
        // playback clock untouched. Measure a real thumb before choosing
        // the input method, never retry a write with a second gesture.
        if (!settable.boolValue || request.kind == .playback),
           let children = AccessibilityProbe.attribute(node,kAXChildrenAttribute) as? [AXUIElement],
           children.count == 1, let child = children.first,
           let indicator = try? profile(child), [kAXValueIndicatorRole,"AXThumb"].contains(indicator.role),
           case .bounds(let knob) = indicator.area {
            track = SliderRangeTrack.indicator(knob,in:box,vertical:vertical,fraction:scale.fraction)
        }
        return Self(node:node,parent:parent,window:window,area:box,role:role,label:label,vertical:vertical,
                    writable:settable.boolValue,scale:scale,track:track)
    }
}
