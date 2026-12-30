import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation
import SailCore

extension NSScreen {
    public var quartzID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
    @MainActor public static func corresponding(to monitor: Monitor) -> NSScreen? {
        screens.first(where: { $0.quartzID == monitor.id })
    }
}

@MainActor public enum SystemView {
    public static func monitors() -> [Monitor] {
        let all = NSScreen.screens.compactMap { screen -> Monitor? in
            guard let id = screen.quartzID else { return nil }
            return Monitor(id: id, label: screen.localizedName, bounds: CGDisplayBounds(id))
        }
        return all.sorted { a, b in
            if a.id == CGMainDisplayID() { return b.id != a.id }
            if b.id == CGMainDisplayID() { return false }
            if a.bounds.minX == b.bounds.minX { return a.bounds.minY < b.bounds.minY }
            return a.bounds.minX < b.bounds.minX
        }
    }
    public static var mouse: CGPoint { CGEvent(source: nil)?.location ?? .zero }

    struct VisibleWindow {
        var id: UInt32
        var process: pid_t
        var bounds: CGRect
        var layer: Int
        var browserTitleID: Int?
    }

    static func windows(includeDesktop: Bool = false, browser: pid_t? = nil) -> [VisibleWindow] {
        let options: CGWindowListOption = includeDesktop ? .optionOnScreenOnly : [.optionOnScreenOnly, .excludeDesktopElements]
        guard
            let rows = CGWindowListCopyWindowInfo(options, kCGNullWindowID)
                as? [[String: Any]]
        else { return [] }
        return rows.compactMap { row in
            guard let pid = row[kCGWindowOwnerPID as String] as? NSNumber,
                let id = row[kCGWindowNumber as String] as? NSNumber,
                let layer = row[kCGWindowLayer as String] as? NSNumber,
                let b = row[kCGWindowBounds as String] as? NSDictionary,
                let rect = CGRect(dictionaryRepresentation: b),
                (row[kCGWindowAlpha as String] as? Double ?? 1) > 0.02,
                rect.width > 1, rect.height > 1
            else { return nil }
            var window = VisibleWindow(id: id.uint32Value, process: pid.int32Value, bounds: rect, layer: layer.intValue)
            // Keep no title text. Hashes are only comparable inside this process.
            if browser == window.process, window.layer == 0,
               let title = row[kCGWindowName as String] as? String,
               !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                window.browserTitleID = title.hashValue
            }
            return window
        }
    }

    static func browserTitleID(of focus: Focus, in windows: [VisibleWindow]) -> Int? {
        guard !focus.secure, !focus.isDesktop, focus.window != 0,
              BrowserNavigation.supports(focus.bundle),
              let row = windows.first(where: { $0.process == focus.process && $0.id == focus.window })
        else { return nil }
        if let title = row.browserTitleID { return title }
        // Some browsers omit the WindowServer name. Only ask the front
        // browser, and only for the window matched to this observation.
        guard let app = external, app.processIdentifier == focus.process,
              app.bundleIdentifier == focus.bundle, app.launchDate == focus.launched,
              !IsSecureEventInputEnabled(), AXIsProcessTrusted() else { return nil }
        return AccessibilityProbe.browserTitleID(process: focus.process, bounds: row.bounds)
    }

    // Never skip over an intervening window to activate an older one.
    // On a fresh app launch there may not yet have been an activation
    // notification. In that case use the ordinary window just revealed.
    static func returnCandidate(previous: pid_t?, windows: [VisibleWindow], screen: Monitor) -> pid_t? {
        guard let top = windows.first(where: {
            $0.process > 0 && $0.process != thisPID && $0.layer == 0 &&
            $0.bounds.width > 15 && $0.bounds.height > 12 &&
            screen.bounds.contains(CGPoint(x: $0.bounds.midX, y: $0.bounds.midY))
        }), previous == nil || previous == top.process,
        let leading = windows.first(where: {
            $0.process == top.process && $0.layer == 0 && $0.bounds.width > 15 && $0.bounds.height > 12
        }), leading.id == top.id else { return nil }
        return top.process
    }

    static var thisPID: pid_t { ProcessInfo.processInfo.processIdentifier }
    public static var foreground: NSRunningApplication? { NSWorkspace.shared.frontmostApplication }
    public static var external: NSRunningApplication? {
        foreground.flatMap { $0.processIdentifier == thisPID ? nil : $0 }
    }

    // WindowServer may list the title-bar controls as a separate normal
    // window. Only resolve that small leading surface when AX identifies
    // the immediately underlying window. Never skip an intervening dialog.
    static func frontWindow(
        process: pid_t, windows: [VisibleWindow],
        focusedBounds: @MainActor (pid_t) -> CGRect? = { AccessibilityProbe.WindowWitness.focusedBounds($0) }
    ) -> VisibleWindow? {
        let candidates = windows.lazy.filter {
            $0.process == process && $0.layer == 0 && $0.bounds.width > 15 && $0.bounds.height > 12
        }
        guard let top = candidates.first else { return nil }
        let box = top.bounds
        guard box.width <= 110, box.height <= 36,
              let next = candidates.dropFirst().first, next.bounds.width >= 200, next.bounds.height >= 100,
              next.bounds.contains(box), box.minX - next.bounds.minX <= 32, box.minY - next.bounds.minY <= 40,
              let focused = focusedBounds(process), AccessibilityProbe.sameFrame(next.bounds, focused)
        else { return top }
        return next
    }

    static var dashboardIsVisible: Bool {
        NSApp?.windows.contains { $0.isVisible && !$0.isMiniaturized && $0.level == .normal && !($0 is NSPanel) } == true
    }

    static func desktopFocus(_ front: Focus, dashboardVisible: Bool) -> Focus {
        guard front.process > 0, !front.secure, !Boundary.restricted(front.bundle),
              front.process == thisPID ? !dashboardVisible : front.window == 0 && front.textFocus != true
        else { return front }
        var desktop = front
        desktop.application = "桌面"
        desktop.isDesktop = true
        desktop.window = 0
        desktop.field = nil
        desktop.textFocus = false
        desktop.editorArea = .unavailable
        return desktop
    }

    /// Use the same z-order snapshot for both windows. Do not select an
    /// off-screen peer, a system panel or two indistinguishable windows.
    static func sibling(of focus: Focus, in rows: [VisibleWindow], on display: Monitor) -> VisibleWindow? {
        guard !focus.isDesktop, !focus.secure, focus.process > 0, focus.window != 0,
              !Boundary.restricted(focus.bundle) else { return nil }
        let app = rows.filter { $0.process == focus.process && $0.layer == 0 }
        guard let index = app.firstIndex(where: { $0.id == focus.window }),
              display.bounds.intersects(app[index].bounds),
              let peer = app.dropFirst(index + 1).first(where: {
                  $0.bounds.width >= 200 && $0.bounds.height >= 100 &&
                  display.bounds.contains(CGPoint(x: $0.bounds.midX, y: $0.bounds.midY))
              }), peer.id != 0, peer.id != focus.window,
              !app.contains(where: { $0.id != peer.id && AccessibilityProbe.sameFrame($0.bounds, peer.bounds) })
        else { return nil }
        return peer
    }

    static func current(measureEditor: Bool = false, desktopOn display: UInt32? = nil,
                        visibleWindows: [VisibleWindow]? = nil, address: BrowserAddress? = nil) -> (Focus, CGRect?) {
        let front = foreground
        let pid = front?.processIdentifier ?? -1
        let visible = frontWindow(process: pid, windows: visibleWindows ?? windows())
        let locatingAddress = address.map { $0.units == nil && $0.focus.window != visible?.id } ?? false
        let element = AccessibilityProbe.focused(
            process: pid,
            measureEditor: (measureEditor || locatingAddress) && !IsSecureEventInputEnabled()
                && !Boundary.restricted(front?.bundleIdentifier ?? ""))
        var focus = Focus(
            application: front?.localizedName ?? "当前应用", bundle: front?.bundleIdentifier ?? "",
            process: pid, window: visible?.id ?? 0, field: element?.identifier,
            secure: IsSecureEventInputEnabled() || element?.secure == true, textFocus: element?.textRole,
            editorArea: element?.area ?? .unavailable, launched: front?.launchDate)
        if let address, let visibleWindows, focus.window != address.focus.window,
           display == nil || display == address.monitor.id, address.resolve(focus, in: visibleWindows) {
            focus.window = address.focus.window
            return (focus, address.window)
        }
        if let display {
            let away = visible.map { !CGDisplayBounds(display).intersects($0.bounds) } == true
            var witness = focus
            if away {
                // Never send text to the active window on a different screen.
                witness.window = 0
                witness.textFocus = false
            }
            let selected = desktopFocus(witness, dashboardVisible: pid == thisPID && dashboardIsVisible)
            if selected.isDesktop { return (selected, nil) }
        }
        return (focus, visible?.bounds)
    }

    // Quartz reports rectangles, including transparent windows that ignore
    // mouse events. AppKit hit testing uses global points with a bottom-left origin.
    static func eventWindow(at point: CGPoint) -> UInt32? {
        let primary = CGDisplayBounds(CGMainDisplayID())
        let location = CGPoint(x: point.x, y: primary.maxY - point.y)
        let number = NSWindow.windowNumber(at: location, belowWindowWithWindowNumber: 0)
        return number > 0 ? UInt32(exactly: number) : nil
    }

    static func validateOwner(
        at point: CGPoint, windows: [VisibleWindow], expected: Focus,
        hitTest: (CGPoint) -> UInt32? = { _ in nil }
    ) throws {
        if let reason = ownershipIssue(at: point, windows: windows, expected: expected, hitTest: hitTest) {
            throw SailError(reason.rawValue)
        }
    }

    private static func ownershipIssue(
        at point: CGPoint, windows: [VisibleWindow], expected: Focus, hitTest: (CGPoint) -> UInt32?
    ) -> ObstructedTarget.Reason? {
        let covering = windows.lazy.filter {
            $0.bounds.contains(point) && $0.layer >= 0 && $0.process != thisPID
        }
        guard let top = covering.first else { return .missing }
        if top.process == expected.process && (top.layer != 0 || top.id == expected.window) { return nil }
        // Resolve a raised overlay only when both the first ordinary window
        // AND the actual mouse recipient are the original foreground window.
        // Never infer ownership from the application name or PID alone.
        if top.layer > 0, expected.window != 0,
           let base = covering.first(where: { $0.layer == 0 }),
           base.id == expected.window, base.process == expected.process {
            guard let receiver = hitTest(point), receiver != 0 else { return .unresolved }
            return receiver == expected.window ? nil : .covered
        }
        if !covering.contains(where: { $0.id == expected.window && $0.process == expected.process }) {
            return .outside
        }
        return .covered
    }

    static func validateCurrentOwner(at point: CGPoint, expected: Focus) throws {
        try validateOwner(at: point, windows: windows(), expected: expected, hitTest: eventWindow)
    }
    // A browser may receive the click in a second window of the same app.
    // Resolve the actual recipient once, then pin that ID until mouse-down.
    static func automaticRecipient(
        at point: CGPoint, windows: [VisibleWindow], expected: Focus, hitTest: (CGPoint) -> UInt32?
    ) throws -> UInt32 {
        guard let id = hitTest(point), id != 0,
              let receiver = windows.first(where: { $0.id == id }) else {
            throw ObstructedTarget(reason: .unresolved)
        }
        guard receiver.process == expected.process, receiver.process > 0, receiver.process != thisPID,
              receiver.layer >= 0 else { throw ObstructedTarget(reason: .covered) }
        return id
    }

    // The desktop is not an application window. Bind input to the actual
    // hit-tested surface, not a guessed Finder PID or the first rectangle.
    static func desktopRecipient(at point: CGPoint, on display: Monitor, windows: [VisibleWindow],
                                 hit: UInt32?, bundle: (pid_t) -> String?) throws -> VisibleWindow {
        guard display.bounds.contains(point), let hit, hit != 0,
              let target = windows.first(where: { $0.id == hit && $0.bounds.contains(point) }),
              target.process > 0, target.process != thisPID,
              let id = bundle(target.process)?.lowercased(), !id.isEmpty,
              id != Bundle.main.bundleIdentifier?.lowercased(), !Boundary.restricted(id),
              id == "com.apple.finder" || id == "com.apple.dock" || target.layer == 0
        else { throw ObstructedTarget(reason: .covered) }
        return target
    }

    static func desktopTarget(at point: CGPoint, on display: Monitor) throws -> VisibleWindow {
        let target = try desktopRecipient(at: point, on: display, windows: windows(includeDesktop: true),
                                          hit: eventWindow(at: point)) {
            NSRunningApplication(processIdentifier: $0)?.bundleIdentifier
        }
        guard !AccessibilityProbe.isSecure(at: point) else { throw SailError("不能对密码框发送鼠标事件。") }
        return target
    }

    @discardableResult static func checkOwner(
        at point: CGPoint, expected: Focus, automaticClick: Bool = false
    ) throws -> UInt32? {
        // Only preflight is known to precede all input. The driver's own
        // checks continue to throw an ordinary non-retryable error.
        let rows = windows()
        let recipient: UInt32?
        if automaticClick {
            recipient = try automaticRecipient(at: point, windows: rows, expected: expected, hitTest: eventWindow)
        } else if let reason = ownershipIssue(at: point, windows: rows, expected: expected, hitTest: eventWindow) {
            throw ObstructedTarget(reason: reason)
        } else {
            recipient = nil
        }
        if let app = NSRunningApplication(processIdentifier: expected.process),
            Boundary.restricted(app.bundleIdentifier ?? "")
        {
            throw SailError("目标位于受保护窗口，请亲自操作。")
        }
        if AccessibilityProbe.isSecure(at: point) { throw SailError("不能对密码框发送鼠标事件。") }
        return recipient
    }

    public static func canReadScreen() -> Bool { CGPreflightScreenCaptureAccess() }
    public static func canControl() -> Bool { AXIsProcessTrusted() }
    public static func canListen() -> Bool { CGPreflightListenEventAccess() }
}

enum AccessibilityProbe {
    struct Element {
        var identifier: String
        var secure: Bool
        var textRole: Bool?
        var area: EditorArea = .unavailable
    }
    static func attribute(_ source: AXUIElement, _ name: String) -> CFTypeRef? {
        var output: CFTypeRef?
        guard AXUIElementCopyAttributeValue(source, name as CFString, &output) == .success else { return nil }
        return output
    }
    static func browserTitleID(process: pid_t, bounds: CGRect) -> Int? {
        let app = AXUIElementCreateApplication(process)
        AXUIElementSetMessagingTimeout(app, 0.08)
        guard let value = attribute(app, kAXFocusedWindowAttribute), CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return nil }
        let window = value as! AXUIElement
        AXUIElementSetMessagingTimeout(window, 0.08)
        var owner: pid_t = 0
        guard AXUIElementGetPid(window, &owner) == .success, owner == process,
              case .bounds(let rect) = frame(of: window), sameFrame(rect, bounds),
              let title = attribute(window, kAXTitleAttribute) as? String,
              !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return title.hashValue
    }
    private static func secure(_ element: AXUIElement) -> Bool {
        let role = attribute(element, kAXSubroleAttribute) as? String
        let protected = (attribute(element, "AXProtectedContent") as? Bool) ?? false
        return role == kAXSecureTextFieldSubrole || protected
    }
    static func isSecure(at p: CGPoint) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let root = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(root, 0.15)
        var result: AXUIElement?
        guard AXUIElementCopyElementAtPosition(root, Float(p.x), Float(p.y), &result) == .success, let element = result
        else { return false }
        return secure(element)
    }
    // Query geometry only. Do not read AXValue, content, titles or selected text.
    static func frame(of field: AXUIElement) -> EditorArea {
        let keys = [kAXPositionAttribute, kAXSizeAttribute] as CFArray
        var output: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(field, keys, [], &output) == .success,
            let values = output as? [AnyObject], values.count == 2,
            CFGetTypeID(values[0]) == AXValueGetTypeID(), CFGetTypeID(values[1]) == AXValueGetTypeID()
        else { return .unavailable }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(values[0] as! AXValue, .cgPoint, &origin),
            AXValueGetValue(values[1] as! AXValue, .cgSize, &size),
            origin.x.isFinite, origin.y.isFinite, size.width.isFinite, size.height.isFinite,
            size.width > 1, size.height > 1
        else { return .unavailable }
        return .bounds(CGRect(origin: origin, size: size))
    }

    static func focused(process: pid_t, measureEditor: Bool = false) -> Element? {
        guard AXIsProcessTrusted(), process > 0 else { return nil }
        let app = AXUIElementCreateApplication(process)
        AXUIElementSetMessagingTimeout(app, 0.15)
        guard let value = attribute(app, kAXFocusedUIElementAttribute), CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return nil }
        let element = value as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.12)
        let role = (attribute(element, kAXRoleAttribute) as? String) ?? "unknown"
        let protected = secure(element)
        let writable = [kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole].contains(role)
        let area: EditorArea = measureEditor && writable && !protected ? frame(of: element) : .unavailable
        // Only compare the opaque identity. Never fetch the contents of the focused field.
        return Element(
            identifier: "\(role)-\(CFHash(element))", secure: protected,
            textRole: role == "unknown" ? nil : writable, area: area)
    }
}

extension AccessibilityProbe {
    /// Match by unique geometry only after the public window list has identified the exact ID.
    /// The caller checks foreground PID and window ID again after the raise.
    static func raise(process: pid_t, matching area: CGRect, ready: () -> Bool = { true }) -> Bool {
        guard AXIsProcessTrusted(), process > 0 else { return false }
        let owner = AXUIElementCreateApplication(process)
        AXUIElementSetMessagingTimeout(owner, 0.14)
        guard let entries = attribute(owner, kAXWindowsAttribute) as? [AXUIElement], entries.count <= 50 else {
            return false
        }
        let choices = entries.filter { window in
            AXUIElementSetMessagingTimeout(window, 0.08)
            var origin = CGPoint.zero
            var size = CGSize.zero
            guard let p = attribute(window, kAXPositionAttribute), let s = attribute(window, kAXSizeAttribute),
                CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID(),
                AXValueGetValue(p as! AXValue, .cgPoint, &origin),
                AXValueGetValue(s as! AXValue, .cgSize, &size)
            else { return false }
            return sameFrame(area, CGRect(origin: origin, size: size))
        }
        guard choices.count == 1, let match = choices.first, ready() else { return false }
        return AXUIElementPerformAction(match, kAXRaiseAction as CFString) == .success
    }
}

extension AccessibilityProbe {
    // Query counts and selection geometry only, never AXValue or AXSelectedText.
    static func insertionAtEnd(ofUTF16 size: Int, expected: Focus) -> Bool {
        guard size >= 0, let selection = selection(expected: expected) else { return false }
        return selection.atEnd(of: size)
    }

    struct Selection: Equatable {
        let total: Int
        let range: NSRange

        func atEnd(of count: Int) -> Bool {
            total == count && range.location == count && range.length == 0
        }
    }

    private static func focusedEditor(expected: Focus, addressBar: Bool) -> AXUIElement? {
        guard expected.process > 0, expected.field != nil, expected.textFocus == true,
            !expected.secure, !Boundary.restricted(expected.bundle), AXIsProcessTrusted(),
            !IsSecureEventInputEnabled()
        else { return nil }
        let process = AXUIElementCreateApplication(expected.process)
        AXUIElementSetMessagingTimeout(process, 0.12)
        guard let raw = attribute(process, kAXFocusedUIElementAttribute),
            CFGetTypeID(raw) == AXUIElementGetTypeID()
        else { return nil }
        let field = raw as! AXUIElement
        AXUIElementSetMessagingTimeout(field, 0.12)
        guard !secure(field), let role = attribute(field, kAXRoleAttribute) as? String,
            role == kAXTextFieldRole || role == (addressBar ? kAXComboBoxRole : kAXTextAreaRole),
            expected.field == "\(role)-\(CFHash(field))"
        else { return nil }
        return field
    }

    static func selection(expected: Focus, addressBar: Bool = false) -> Selection? {
        guard let field = focusedEditor(expected: expected, addressBar: addressBar) else { return nil }
        let keys = [kAXNumberOfCharactersAttribute, kAXSelectedTextRangeAttribute] as CFArray
        var list: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(field, keys, [], &list) == .success,
            let values = list as? [AnyObject], values.count == 2, let total = values[0] as? NSNumber,
            CFGetTypeID(values[1]) == AXValueGetTypeID()
        else { return nil }
        var range = CFRange()
        guard AXValueGetValue(values[1] as! AXValue, .cfRange, &range),
              range.location >= 0, range.length >= 0, range.location <= total.intValue,
              range.length <= total.intValue - range.location else { return nil }
        return Selection(total: total.intValue, range: NSRange(location: range.location, length: range.length))
    }

    // Even after Command-L a web page may have reclaimed focus. A click
    // also needs a positive toolbar match, never just a field near the top.
    static func browserField(_ focus: Focus, afterShortcut: Bool) -> Bool {
        guard var element = focusedEditor(expected: focus, addressBar: true) else { return false }
        var toolbar = false
        for _ in 0..<12 {
            guard let parent = attribute(element, kAXParentAttribute),
                  CFGetTypeID(parent) == AXUIElementGetTypeID() else { return false }
            element = parent as! AXUIElement
            AXUIElementSetMessagingTimeout(element, 0.08)
            guard let role = attribute(element, kAXRoleAttribute) as? String else { return false }
            if role == "AXWebArea" || role == kAXSheetRole { return false }
            if role == kAXToolbarRole { toolbar = true }
            if role == kAXWindowRole { return toolbar || afterShortcut }
        }
        return false
    }
}

extension AccessibilityProbe {
    /// An opaque AX window, retained solely by the current or a parked task.
    /// Never inspect the window title, document URL, text or child list.
    @MainActor final class WindowWitness {
        private let original: AXUIElement
        private let application: NSRunningApplication
        private let identity: Focus

        init?(focus: Focus, bounds: CGRect, owner: NSRunningApplication) {
            guard !owner.isTerminated, owner.processIdentifier == focus.process,
                owner.launchDate == focus.launched, owner.bundleIdentifier == focus.bundle,
                let front = Self.frontWindow(focus.process), Self.belongs(front, to: focus.process, bounds: bounds)
            else { return nil }
            original = front
            application = owner
            identity = focus
        }
        static func focusedBounds(_ pid: pid_t) -> CGRect? {
            guard let window = frontWindow(pid) else { return nil }
            AXUIElementSetMessagingTimeout(window, 0.08)
            var owner: pid_t = 0
            guard AXUIElementGetPid(window, &owner) == .success, owner == pid,
                  case .bounds(let bounds) = frame(of: window) else { return nil }
            return bounds
        }
        private static func frontWindow(_ pid: pid_t) -> AXUIElement? {
            guard AXIsProcessTrusted(), pid > 0 else { return nil }
            let owner = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(owner, 0.13)
            guard let raw = attribute(owner, kAXFocusedWindowAttribute), CFGetTypeID(raw) == AXUIElementGetTypeID()
            else { return nil }
            return (raw as! AXUIElement)
        }
        private static func belongs(_ window: AXUIElement, to pid: pid_t, bounds: CGRect) -> Bool {
            AXUIElementSetMessagingTimeout(window, 0.10)
            var owner: pid_t = 0
            guard AXUIElementGetPid(window, &owner) == .success, owner == pid,
                (attribute(window, kAXRoleAttribute) as? String) == kAXWindowRole,
                (attribute(window, kAXMinimizedAttribute) as? Bool) != true,
                case .bounds(let actual) = frame(of: window)
            else { return false }
            return AccessibilityProbe.sameFrame(bounds, actual)
        }
        func verifies(_ focus: Focus, bounds: CGRect) -> Bool {
            identity.sameWindow(as: focus) && !application.isTerminated && AXIsProcessTrusted()
                && Self.belongs(original, to: focus.process, bounds: bounds)
        }
        func isFront() -> Bool {
            guard !application.isTerminated, let current = Self.frontWindow(identity.process) else { return false }
            return CFEqual(original, current)
        }
        func raise(_ focus: Focus, bounds: CGRect) -> Bool {
            guard verifies(focus, bounds: bounds) else { return false }
            return AXUIElementPerformAction(original, kAXRaiseAction as CFString) == .success
        }
    }

    static func sameFrame(_ first: CGRect, _ second: CGRect) -> Bool {
        guard !first.isEmpty, !second.isEmpty, !first.isInfinite, !second.isInfinite else { return false }
        return abs(first.minX - second.minX) <= 1 && abs(first.minY - second.minY) <= 1
            && abs(first.width - second.width) <= 1 && abs(first.height - second.height) <= 1
    }
}

extension AccessibilityProbe {
    /// Called only for an opted-in draft that started in an empty editor.
    /// The parameterized query is bounded at the API. Never ask the target
    /// application for its whole value, selection text, or nearby context.
    @MainActor static func matchesShortRange(_ literal: String, expected: Focus) -> Bool {
        let count = literal.utf16.count
        guard (1...2).contains(count), literal.unicodeScalars.allSatisfy({ (0x4E00...0x9FFF).contains($0.value) }),
            expected.process > 0, expected.process != SystemView.thisPID, expected.window > 0,
            expected.launched != nil, !expected.bundle.isEmpty, expected.textFocus == true,
            !expected.secure, !Boundary.restricted(expected.bundle),
            case .bounds(let area) = expected.editorArea, !area.isEmpty,
            AXIsProcessTrusted(), !IsSecureEventInputEnabled(),
            SystemView.current(measureEditor: true).0 == expected,
            insertionAtEnd(ofUTF16: count, expected: expected)
        else { return false }
        let client = AXUIElementCreateApplication(expected.process)
        AXUIElementSetMessagingTimeout(client, 0.12)
        guard let raw = attribute(client, kAXFocusedUIElementAttribute),
            CFGetTypeID(raw) == AXUIElementGetTypeID() else { return false }
        let element = raw as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.12)
        var pid: pid_t = 0
        var request = CFRange(location: 0, length: count)
        var response: CFTypeRef?
        guard AXUIElementGetPid(element, &pid) == .success, pid == expected.process,
            !secure(element), (attribute(element, kAXRoleAttribute) as? String) == kAXTextAreaRole,
            expected.field == "\(kAXTextAreaRole)-\(CFHash(element))",
            frame(of: element) == expected.editorArea,
            !IsSecureEventInputEnabled(), SystemView.foreground?.processIdentifier == expected.process,
            let parameter = AXValueCreate(.cfRange, &request),
            AXUIElementCopyParameterizedAttributeValue(
                element, kAXStringForRangeParameterizedAttribute as CFString, parameter, &response) == .success,
            let result = response as? String, result.utf16.elementsEqual(literal.utf16)
        else { return false }
        return !IsSecureEventInputEnabled() && !secure(element)
            && insertionAtEnd(ofUTF16: count, expected: expected)
            && SystemView.current(measureEditor: true).0 == expected
    }
}
