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

    struct VisibleWindow: Sendable {
        var id: UInt32
        var process: pid_t
        var bounds: CGRect
        var layer: Int
        var browserTitleID: Int?
        var ordinary:Bool { layer == 0 && bounds.width > 15 && bounds.height > 12 }
    }

    // A restored or previously hidden browser window is not a new one.
    // Compare opaque ids only within this application lifetime.
    static func browserWindows(_ pid:pid_t) -> Set<UInt32>? {
        guard pid > 0, let rows = CGWindowListCopyWindowInfo([.optionAll,.excludeDesktopElements],
            kCGNullWindowID) as? [[String:Any]] else { return nil }
        return Set(rows.compactMap { row in
            guard (row[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                  (row[kCGWindowLayer as String] as? NSNumber)?.intValue == 0 else { return nil }
            return (row[kCGWindowNumber as String] as? NSNumber)?.uint32Value
        })
    }

    struct WindowCreation {
        let original:Focus
        let display:Monitor
        let windows:Set<UInt32>
        init?(scene:Snapshot, windows:Set<UInt32>?) {
            let f = scene.focus
            guard !f.secure, !f.isDesktop, f.process > 0, f.launched != nil,
                  BrowserNavigation.supports(f.bundle), let windows,
                  f.window == 0 || windows.contains(f.window) else { return nil }
            original = f
            display = scene.monitor
            self.windows = windows
        }

        func accepts(_ f:Focus, bounds:CGRect?, focused:(CGRect) -> Bool) -> Bool {
            guard f.process == original.process, f.launched == original.launched, f.bundle == original.bundle,
                  !f.isDesktop, !f.secure, f.window != 0, !windows.contains(f.window),
                  let bounds, !bounds.isEmpty, display.bounds.intersects(bounds) else { return false }
            return focused(bounds)
        }
    }

    nonisolated static func windows(includeDesktop: Bool = false, browser: pid_t? = nil) -> [VisibleWindow] {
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
            $0.process > 0 && $0.process != thisPID && $0.ordinary &&
            screen.bounds.contains(CGPoint(x: $0.bounds.midX, y: $0.bounds.midY))
        }), previous == nil || previous == top.process,
        let leading = windows.first(where: {
            $0.process == top.process && $0.ordinary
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
            $0.process == process && $0.ordinary
        }
        guard let top = candidates.first else { return nil }
        let box = top.bounds
        guard box.width <= 460, box.height <= 180,
              let next = candidates.dropFirst().first, next.bounds.width >= 200, next.bounds.height >= 100,
              next.bounds.contains(box), let focused = focusedBounds(process),
              AccessibilityProbe.sameFrame(next.bounds, focused) else { return top }
        if box.width <= 110, box.height <= 36,
           box.minX - next.bounds.minX <= 32, box.minY - next.bounds.minY <= 40 { return next }
        // Only ignore a hover surface if the underlying window still
        // receives input through it. Sheets and interactive popovers stay.
        return eventWindow(at:CGPoint(x:box.midX,y:box.midY)) == next.id ? next : top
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
                        visibleWindows: [VisibleWindow]? = nil) -> (Focus, CGRect?) {
        let front = foreground
        let pid = front?.processIdentifier ?? -1
        let visible = frontWindow(process: pid, windows: visibleWindows ?? windows())
        let element = AccessibilityProbe.focused(
            process: pid,
            measureEditor: measureEditor && !IsSecureEventInputEnabled()
                && !Boundary.restricted(front?.bundleIdentifier ?? ""))
        return assemble(front:front,visible:visible,element:element,desktopOn:display)
    }

    private static func assemble(front:NSRunningApplication?, visible:VisibleWindow?,
                                 element:AccessibilityProbe.Element?, desktopOn display:UInt32?) -> (Focus,CGRect?) {
        let pid = front?.processIdentifier ?? -1
        let focus = Focus(
            application: front?.localizedName ?? "当前应用", bundle: front?.bundleIdentifier ?? "",
            process: pid, window: visible?.id ?? 0, field: element?.identifier,
            secure: IsSecureEventInputEnabled() || element?.secure == true, textFocus: element?.textRole,
            editorArea: element?.area ?? .unavailable, launched: front?.launchDate)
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

    struct ProcessIdentity: Equatable, Sendable {
        let pid: pid_t
        let bundle: String
        let launched: Date?
    }

    private static func identity(of app:NSRunningApplication?) -> ProcessIdentity {
        ProcessIdentity(pid:app?.processIdentifier ?? -1, bundle:app?.bundleIdentifier ?? "", launched:app?.launchDate)
    }

    /// The screen pump and the foreground planner both need read-only
    /// witnesses. Neither may wait for another application's AX server on
    /// the audio/UI actor. The synchronous check at actual input is separate.
    /// Never cache this result or carry an AX handle over a suspension.
    static func sample(desktopOn display:UInt32?, browser:pid_t?) async throws
        -> (focus:Focus, bounds:CGRect?, windows:[VisibleWindow]) {
        try Task.checkCancellation()
        let key = identity(of:foreground)
        let editor = !IsSecureEventInputEnabled() && !Boundary.restricted(key.bundle)
        let probe = Task.detached(priority:.userInitiated) {
            guard !Task.isCancelled else { return nil as AccessibilityProbe.Element? }
            return AccessibilityProbe.focused(process:key.pid,measureEditor:editor)
        }
        let list = Task.detached(priority:.userInitiated) {
            guard !Task.isCancelled else { return [VisibleWindow]() }
            return windows(browser:browser)
        }
        let (element, rows) = await withTaskCancellationHandler {
            await (probe.value,list.value)
        } onCancel: {
            probe.cancel()
            list.cancel()
        }
        try Task.checkCancellation()
        let app = foreground
        guard identity(of:app) == key else {
            // The old sample has no authority over a new application.
            let fresh = windows(browser:browser)
            let (focus, rect) = current(measureEditor:true,desktopOn:display,visibleWindows:fresh)
            return (focus,rect,fresh)
        }
        let visible = frontWindow(process:key.pid, windows:rows)
        let (focus,rect) = assemble(front:app,visible:visible,element:element,desktopOn:display)
        return (focus,rect,rows)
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
        if top.process == expected.process && top.id == expected.window { return nil }
        if top.layer == 0, top.process == expected.process, expected.window != 0,
           let next = covering.dropFirst().first, next.process == expected.process, next.id == expected.window,
           next.layer == 0, hitTest(point) == expected.window {
            // A passive tooltip can also be a normal-layer window.
            return nil
        }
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
    // Hover and click can target a second window of the same app, including
    // floating controls. Pin the hit-tested ID until pointer dispatch.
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
        at point: CGPoint, expected: Focus, automaticPointer: Bool = false
    ) throws -> UInt32? {
        // Only preflight is known to precede all input. The driver's own
        // checks continue to throw an ordinary non-retryable error.
        let rows = windows()
        let recipient: UInt32?
        if automaticPointer {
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
    struct Element: Sendable {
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
        guard AXUIElementGetPid(window, &owner) == .success, owner == process else { return nil }
        var response:CFArray?
        let fields = [kAXPositionAttribute, kAXSizeAttribute, kAXTitleAttribute] as CFArray
        if AXUIElementCopyMultipleAttributeValues(window,fields,[],&response) == .success,
           let row = response as? [AnyObject], row.count == 3 {
            if let title = titleWitness(row,matching:bounds) { return title }
            guard case .bounds(let rect) = geometry(row[0],row[1]), sameFrame(rect,bounds) else { return nil }
        } else {
            guard case .bounds(let rect) = frame(of:window), sameFrame(rect,bounds) else { return nil }
            if let title = attribute(window,kAXTitleAttribute) as? String,
               !title.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty { return title.hashValue }
        }
        // A title-less tab may still expose its document. Only retain a
        // process-local digest. This value never enters the model or logs.
        let documentValue = attribute(window,kAXDocumentAttribute)
        guard let document = (documentValue as? URL)?.absoluteString ?? (documentValue as? String),
              !document.isEmpty, document.utf8.count <= 4096 else { return nil }
        var h = Hasher()
        h.combine(kAXDocumentAttribute)
        h.combine(document)
        return h.finalize()
    }
    static func titleWitness(_ row:[AnyObject],matching bounds:CGRect) -> Int? {
        guard row.count == 3, case .bounds(let rect) = geometry(row[0],row[1]), sameFrame(rect,bounds),
              let title = row[2] as? String,
              !title.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { return nil }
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
              let values = output as? [AnyObject], values.count == 2 else { return .unavailable }
        return geometry(values[0],values[1])
    }
    static func geometry(_ position:AnyObject, _ dimensions:AnyObject) -> EditorArea {
        guard CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(dimensions) == AXValueGetTypeID()
        else { return .unavailable }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
            AXValueGetValue(dimensions as! AXValue, .cgSize, &size),
            origin.x.isFinite, origin.y.isFinite, size.width.isFinite, size.height.isFinite,
            size.width > 1, size.height > 1
        else { return .unavailable }
        return .bounds(CGRect(origin: origin, size: size))
    }

    struct Profile {
        let role:String
        let secure:Bool
        let area:EditorArea
        var writable: Bool { [kAXTextAreaRole,kAXTextFieldRole,kAXComboBoxRole].contains(role) }
    }

    // Unsupported optional flags are normal. A transport error or malformed
    // row cannot be taken as evidence that a control is safe.
    private static func absent(_ value:AnyObject) -> Bool {
        if value is NSNull { return true }
        guard CFGetTypeID(value) == AXValueGetTypeID() else { return false }
        var status = AXError.failure
        guard AXValueGetValue(value as! AXValue,.axError,&status) else { return false }
        return status == .attributeUnsupported || status == .noValue
    }

    static func decodeProfile(_ row:[AnyObject]) -> Profile? {
        guard row.count == 3 || row.count == 5, let role = row[0] as? String, !role.isEmpty else { return nil }
        let subrole = row[1] as? String, protected = row[2] as? Bool
        let sensitive = subrole == kAXSecureTextFieldSubrole || protected == true
        if !sensitive {
            guard subrole != nil || absent(row[1]), protected != nil || absent(row[2]) else { return nil }
        }
        let box = !sensitive && row.count == 5 ? geometry(row[3],row[4]) : .unavailable
        return Profile(role:role,secure:sensitive,area:box)
    }

    static func profile(_ control:AXUIElement, measureEditor:Bool) -> Profile? {
        var keys = [kAXRoleAttribute,kAXSubroleAttribute,"AXProtectedContent"]
        if measureEditor { keys += [kAXPositionAttribute,kAXSizeAttribute] }
        var response:CFArray?
        guard AXUIElementCopyMultipleAttributeValues(control,keys as CFArray,[],&response) == .success,
              let row = response as? [AnyObject], row.count == keys.count else { return nil }
        return decodeProfile(row)
    }

    static func focused(process: pid_t, measureEditor: Bool = false) -> Element? {
        guard AXIsProcessTrusted(), process > 0 else { return nil }
        let app = AXUIElementCreateApplication(process)
        AXUIElementSetMessagingTimeout(app, 0.15)
        guard let value = attribute(app, kAXFocusedUIElementAttribute), CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return nil }
        let element = value as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.12)
        if let view = profile(element,measureEditor:measureEditor) {
            return Element(identifier:"\(view.role)-\(CFHash(element))",secure:view.secure,
                           textRole:view.role == "unknown" ? nil : view.writable,
                           area:view.writable && !view.secure ? view.area : .unavailable)
        }
        // Older AX bridges do not implement multiple attribute reads.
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
        guard size >= 0, expected.process > 0, expected.field != nil, expected.textFocus == true,
            !expected.secure, !Boundary.restricted(expected.bundle), AXIsProcessTrusted(),
            !IsSecureEventInputEnabled()
        else { return false }
        let process = AXUIElementCreateApplication(expected.process)
        AXUIElementSetMessagingTimeout(process, 0.12)
        guard let raw = attribute(process, kAXFocusedUIElementAttribute),
            CFGetTypeID(raw) == AXUIElementGetTypeID()
        else { return false }
        let field = raw as! AXUIElement
        AXUIElementSetMessagingTimeout(field, 0.12)
        guard !secure(field), let role = attribute(field, kAXRoleAttribute) as? String,
            [kAXTextAreaRole, kAXTextFieldRole].contains(role),
            expected.field == "\(role)-\(CFHash(field))"
        else { return false }
        let keys = [kAXNumberOfCharactersAttribute, kAXSelectedTextRangeAttribute] as CFArray
        var list: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(field, keys, [], &list) == .success,
            let values = list as? [AnyObject], values.count == 2, let total = values[0] as? NSNumber,
            total.intValue == size,
            CFGetTypeID(values[1]) == AXValueGetTypeID()
        else { return false }
        var range = CFRange()
        guard AXValueGetValue(values[1] as! AXValue, .cfRange, &range) else { return false }
        return range.location == size && range.length == 0
    }
}

extension AccessibilityProbe {
    /// An opaque AX window, retained solely by the current or a parked task.
    /// Never inspect the window title, document URL, text or child list.
    @MainActor final class WindowWitness {
        private let original: AXUIElement
        private let application: NSRunningApplication
        private let identity: Focus
        private let initialBounds: CGRect
        private let editor: AXUIElement?

        init?(focus: Focus, bounds: CGRect, owner: NSRunningApplication, trackEditor:Bool = false) {
            guard !owner.isTerminated, owner.processIdentifier == focus.process,
                owner.launchDate == focus.launched, owner.bundleIdentifier == focus.bundle,
                let front = Self.frontWindow(focus.process), Self.belongs(front, to: focus.process, bounds: bounds)
            else { return nil }
            original = front
            application = owner
            identity = focus
            initialBounds = bounds
            editor = trackEditor ? Self.focusedEditor(focus,window:front) : nil
        }
        // Retain the actual object before typing. Its geometry can change as
        // the browser lays out completions. Neither geometry nor a hash alone
        // is evidence that a different object may receive the pending key.
        private static func focusedEditor(_ focus:Focus, window:AXUIElement) -> AXUIElement? {
            guard !focus.secure, !IsSecureEventInputEnabled(), focus.textFocus == true,
                  !Boundary.restricted(focus.bundle), BrowserNavigation.supports(focus.bundle)
            else { return nil }
            let app = AXUIElementCreateApplication(focus.process)
            AXUIElementSetMessagingTimeout(app,0.055)
            guard let value = attribute(app,kAXFocusedUIElementAttribute),
                  CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            let element = value as! AXUIElement
            AXUIElementSetMessagingTimeout(element,0.055)
            guard let role = attribute(element,kAXRoleAttribute) as? String,
                  focus.field == "\(role)-\(CFHash(element))",
                  let parent = attribute(element,kAXWindowAttribute),
                  CFGetTypeID(parent) == AXUIElementGetTypeID(), CFEqual(parent,window) else { return nil }
            return element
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
        var isDocumentWindow: Bool {
            guard isFront(), attribute(original,kAXModalAttribute) as? Bool != true,
                  (attribute(original,"AXSheets") as? [Any])?.isEmpty != false else { return false }
            return attribute(original,kAXSubroleAttribute) as? String == kAXStandardWindowSubrole
        }
        // A selected completion is acceptable *during* typing. It must
        // never authorize Return. Check the field's actual AX window as
        // well as the application focus and the collapsed insertion point.
        func ownsInsertionPoint(in bounds:CGRect, units:Int) -> Bool {
            insertionPoint(in:bounds,units:units) == .host
        }
        func insertionPoint(in bounds:CGRect, units:Int, observed:Focus? = nil) -> EditorOverlay.Resolution {
            let current = observed ?? identity
            guard current.sameWindow(as:identity), current.field == identity.field,
                  !current.secure, current.textFocus == true else { return .field }
            if editor == nil && (current.editorArea != identity.editorArea || initialBounds != bounds) {
                return .geometry
            }
            guard units >= 0, !IsSecureEventInputEnabled() else { return .protectedInput }
            guard SystemView.external == application else { return .application }
            guard verifies(identity,bounds:bounds), isFront() else { return .missingWindow }
            guard attribute(original,kAXModalAttribute) as? Bool != true,
                  (attribute(original,"AXSheets") as? [Any])?.isEmpty != false else { return .modal }
            let app = AXUIElementCreateApplication(identity.process)
            AXUIElementSetMessagingTimeout(app,0.055)
            guard let raw = attribute(app,kAXFocusedUIElementAttribute),
                  CFGetTypeID(raw) == AXUIElementGetTypeID() else { return .missingField }
            let field = raw as! AXUIElement
            AXUIElementSetMessagingTimeout(field,0.055)
            if let editor, !CFEqual(field,editor) { return .field }
            let keys = [kAXRoleAttribute,kAXSubroleAttribute,"AXProtectedContent",kAXPositionAttribute,
                        kAXSizeAttribute,kAXEnabledAttribute,kAXWindowAttribute,
                        kAXNumberOfCharactersAttribute,kAXSelectedTextRangeAttribute]
            var values:CFArray?
            var pid:pid_t = 0
            guard AXUIElementGetPid(field,&pid) == .success, pid == identity.process,
                  AXUIElementCopyMultipleAttributeValues(field,keys as CFArray,[],&values) == .success,
                  let row = values as? [AnyObject], row.count == keys.count,
                  let p = decodeProfile(Array(row.prefix(5))) else { return .inaccessible }
            guard !p.secure else { return .protectedInput }
            guard [kAXTextFieldRole,kAXComboBoxRole].contains(p.role),
                  identity.field == "\(p.role)-\(CFHash(field))", row[5] as? Bool == true else { return .field }
            guard p.area == current.editorArea else { return .layoutPending }
            guard CFGetTypeID(row[6]) == AXUIElementGetTypeID(), CFEqual(row[6],original) else { return .window }
            guard let size = row[7] as? NSNumber, CFGetTypeID(size) == CFNumberGetTypeID(),
                  CFGetTypeID(row[8]) == AXValueGetTypeID() else { return .inaccessible }
            guard Int(exactly:size.doubleValue) == units else { return .textLength }
            var range = CFRange()
            guard AXValueGetValue(row[8] as! AXValue,.cfRange,&range) else { return .inaccessible }
            guard range.location == units, range.length == 0 else { return .selection }
            guard isFront(), SystemView.external == application else { return .window }
            return IsSecureEventInputEnabled() ? .protectedInput : .host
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
