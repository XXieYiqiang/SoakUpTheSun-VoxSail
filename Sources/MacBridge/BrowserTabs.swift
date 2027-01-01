import AppKit
import ApplicationServices
import Carbon.HIToolbox
import SailCore

/// Inspect the selected window's native tab strip or a single verified
/// link. Never enumerate a page, other windows, history or editor values.
enum BrowserTabs {
    private typealias AX = AccessibilityProbe
    private typealias Tab = BrowserDestination.Tab

    // The worker finishes before the main actor uses these immutable AX
    // references. Recheck both identities before sending an AXPress.
    private struct Hit: @unchecked Sendable {
        let window: AXUIElement
        let tab: AXUIElement?
        let selected: Bool
    }

    private static func element(_ value:CFTypeRef?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let item = value as! AXUIElement
        AXUIElementSetMessagingTimeout(item,0.045)
        return item
    }

    private static func children(_ item:AXUIElement, _ key:String) -> [AXUIElement] {
        var list: CFArray?
        guard AXUIElementCopyAttributeValues(item,key as CFString,0,96,&list) == .success,
              let items = list as? [AnyObject] else { return [] }
        return items.compactMap { element($0) }
    }

    private static func address(_ item:AXUIElement, _ key:String) -> URL? {
        let value = AX.attribute(item,key)
        if let url = value as? URL { return url }
        guard let text = value as? String, text.utf8.count <= 4096 else { return nil }
        return URL(string:text)
    }

    private static func selected(_ item:AXUIElement) -> Bool {
        if let flag = AX.attribute(item,kAXSelectedAttribute) as? NSNumber { return flag.boolValue }
        return (AX.attribute(item,kAXValueAttribute) as? NSNumber)?.boolValue == true
    }

    private static func tab(_ item:AXUIElement) -> Tab {
        let url = address(item,kAXURLAttribute) ?? address(item,kAXDocumentAttribute)
        let title = (AX.attribute(item,kAXTitleAttribute) as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? AX.attribute(item,kAXDescriptionAttribute) as? String
        return Tab(selected:selected(item),url:url,title:title)
    }

    private static func owned(_ item:AXUIElement, by pid:pid_t) -> Bool {
        var owner:pid_t = 0
        return AXUIElementGetPid(item,&owner) == .success && owner == pid
    }

    private static func focused(_ process:pid_t, bounds:CGRect) -> AXUIElement? {
        let app = AXUIElementCreateApplication(process)
        AXUIElementSetMessagingTimeout(app,0.045)
        guard let window = element(AX.attribute(app,kAXFocusedWindowAttribute)), owned(window,by:process),
              case .bounds(let rect) = AX.frame(of:window), AX.sameFrame(rect,bounds) else { return nil }
        return window
    }

    static func landing(_ search:BrowserDestination, process:pid_t, bounds:CGRect,
                        bundle:String) -> BrowserDestination.Landing {
        guard !Task.isCancelled, !IsSecureEventInputEnabled(),
              let window = focused(process,bounds:bounds), children(window,"AXSheets").isEmpty else { return .pending }
        let document = address(window,kAXDocumentAttribute)
        let title = AX.attribute(window,kAXTitleAttribute) as? String
        let state = search.landing(document:document,title:title,bundle:bundle)
        if state != .pending { return state }
        return inspectTabs(in:window,until:.now.advanced(by:.milliseconds(50))) { buttons in
            let active = buttons.filter(selected)
            guard active.count == 1, let current = active.first, owned(current,by:process) else { return nil }
            let entry = tab(current)
            return search.landing(document:document ?? entry.url,title:entry.title,bundle:bundle)
        } ?? .pending
    }

    static func vacant(_ focus:Focus, bounds:CGRect) -> Bool {
        guard let window = focused(focus.process,bounds:bounds), children(window,"AXSheets").isEmpty else { return false }
        func empty(_ document:URL) -> Bool {
            ["about:blank","about:newtab","about:home","chrome://newtab/","chrome://new-tab-page/",
             "edge://newtab/","favorites://","x-safari-start-page://"].contains(document.absoluteString.lowercased())
        }
        if let document = address(window,kAXDocumentAttribute) { return empty(document) }
        return inspectTabs(in:window,until:.now.advanced(by:.milliseconds(50))) { buttons -> Bool? in
            let active = buttons.filter(selected)
            guard active.count == 1, let item = active.first, owned(item,by:focus.process),
                  let url = address(item,kAXURLAttribute) ?? address(item,kAXDocumentAttribute) else { return nil }
            return empty(url)
        } ?? false
    }

    /// The AX URL here is evidence for matching only. Never open or send a
    /// page-provided URL, and never substitute the label of a nearby link.
    static func link(at point:CGPoint, in focus:Focus) -> BrowserDestination? {
        guard !focus.secure, !focus.isDesktop, BrowserNavigation.supports(focus.bundle) else { return nil }
        let app = AXUIElementCreateApplication(focus.process)
        AXUIElementSetMessagingTimeout(app,0.035)
        var hit:AXUIElement?
        guard AXUIElementCopyElementAtPosition(app,Float(point.x),Float(point.y),&hit) == .success,
              var node = hit else { return nil }
        let until = ContinuousClock.now.advanced(by:.milliseconds(45))
        for _ in 0..<5 {
            guard !Task.isCancelled, ContinuousClock.now < until, owned(node,by:focus.process) else { return nil }
            AXUIElementSetMessagingTimeout(node,0.025)
            guard let role = AX.attribute(node,kAXRoleAttribute) as? String else { return nil }
            if role == "AXLink" {
                guard let url = address(node,kAXURLAttribute) else { return nil }
                return BrowserDestination(page:url)
            }
            guard [kAXImageRole,kAXStaticTextRole,kAXGroupRole,"AXHeading"].contains(role),
                  let parent = element(AX.attribute(node,kAXParentAttribute)) else { return nil }
            node = parent
        }
        return nil
    }

    private static func locate(_ target:BrowserDestination, in focus:Focus, bounds:CGRect) -> Hit? {
        let deadline = ContinuousClock.now.advanced(by:.milliseconds(140))
        guard !Task.isCancelled, let window = focused(focus.process,bounds:bounds) else { return nil }
        let document = address(window,kAXDocumentAttribute)
        if let document, target.matches(document) { return Hit(window:window,tab:nil,selected:true) }
        return inspectTabs(in:window,until:deadline) { buttons in
            var tabs = [Tab](), elements = [AXUIElement]()
            for button in buttons {
                guard !Task.isCancelled, ContinuousClock.now < deadline else { return nil }
                guard let kind = AX.attribute(button,kAXRoleAttribute) as? String,
                      kind == kAXRadioButtonRole || kind == "AXTabButton",
                      owned(button,by:focus.process) else { continue }
                tabs.append(tab(button))
                elements.append(button)
            }
            switch target.match(tabs,document:document,bundle:focus.bundle) {
            case .current:
                guard let i = tabs.firstIndex(where:\.selected) else { return nil }
                return Hit(window:window,tab:elements[i],selected:true)
            case .select(let i): return Hit(window:window,tab:elements[i],selected:false)
            case .absent: return nil
            }
        }
    }

    // Query only the native strip. A partial, duplicated or ambiguous
    // result cannot expand a single-tab command into multiple closes.
    static func roster(_ focus:Focus, bounds:CGRect) -> BrowserTabRoster? {
        let deadline = ContinuousClock.now.advanced(by:.milliseconds(120))
        guard let window = focused(focus.process,bounds:bounds),
              children(window,"AXSheets").isEmpty else { return nil }
        return inspectTabs(in:window,until:deadline) { buttons in
            guard !buttons.isEmpty, buttons.count < 96 else { return nil }
            var keys = [UInt](), active:UInt?
            for button in buttons {
                guard !Task.isCancelled, ContinuousClock.now < deadline,
                      let role = AX.attribute(button,kAXRoleAttribute) as? String,
                      owned(button,by:focus.process) else { return nil }
                guard role == kAXRadioButtonRole || role == "AXTabButton" else { continue }
                let key = CFHash(button)
                keys.append(key)
                if selected(button) {
                    guard active == nil else { return nil }
                    active = key
                }
            }
            guard let active else { return nil }
            return BrowserTabRoster(tabs:keys,current:active)
        }
    }

    private static func inspectTabs<T>(in window:AXUIElement, until deadline:ContinuousClock.Instant,
                                       match:([AXUIElement]) -> T?) -> T? {
        var pending = [(window,0)]
        var cursor = 0
        let containers = [kAXWindowRole,kAXGroupRole,kAXToolbarRole,kAXSplitGroupRole,kAXScrollAreaRole]
        while cursor < pending.count && cursor < 90 {
            guard !Task.isCancelled, ContinuousClock.now < deadline else { return nil }
            let (node,depth) = pending[cursor]
            cursor += 1
            guard let role = AX.attribute(node,kAXRoleAttribute) as? String else { continue }
            if role != kAXTabGroupRole {
                guard depth < 8, containers.contains(role) else { continue }
                pending.append(contentsOf:children(node,kAXChildrenAttribute).map { ($0,depth+1) })
                continue
            }
            var buttons = children(node,kAXTabsAttribute)
            if buttons.isEmpty { buttons = children(node,kAXChildrenAttribute) }
            if let found = match(buttons) { return found }
        }
        return nil
    }

    /// A negative lookup can open the destination normally. Once the switch
    /// is sent, an uncertain receipt must never open a duplicate instead.
    @MainActor static func reuse(_ target:BrowserDestination, focus:Focus, bounds:CGRect, linkAt:CGPoint? = nil,
                                 ready:() -> Bool) async throws -> Bool {
        guard !focus.secure, !focus.isDesktop, focus.window != 0, BrowserNavigation.supports(focus.bundle),
              AXIsProcessTrusted(), !IsSecureEventInputEnabled() else { return false }
        let job = Task.detached(priority:.userInitiated) { locate(target,in:focus,bounds:bounds) }
        let found = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
        try Task.checkCancellation()
        let changed = SailError("浏览器窗口或目标页已切换，未重复打开。")
        if let linkAt {
            guard ready(), let newLink = link(at:linkAt,in:focus), target.matches(newLink.url) else { throw changed }
        }
        guard let hit = found else { return false }
        guard ready(), let window = focused(focus.process,bounds:bounds), CFEqual(hit.window,window)
        else { throw changed }
        let current = address(window,kAXDocumentAttribute)
        if let current, target.matches(current) { return true }
        guard let button = hit.tab, owned(button,by:focus.process),
              let owner = element(AX.attribute(button,kAXWindowAttribute)), CFEqual(owner,window)
        else { throw changed }
        let candidate = tab(button)
        let match = target.match([candidate],document:current,bundle:focus.bundle)
        if match == .current { return true }
        guard !hit.selected, match == .select(0),
              (AX.attribute(button,kAXEnabledAttribute) as? Bool) != false else { throw changed }
        var names:CFArray?
        let presses = AXUIElementCopyActionNames(button,&names) == .success &&
            (names as? [String])?.contains(kAXPressAction) == true
        var selectable:DarwinBoolean = false
        if !presses {
            guard AXUIElementIsAttributeSettable(button,kAXSelectedAttribute as CFString,&selectable) == .success,
                  selectable.boolValue else { return false }
        }
        try Task.checkCancellation()
        guard ready(), !IsSecureEventInputEnabled() else { throw changed }
        try InputMoment.current?.checkAdmission()
        InputMoment.current?.note(.control)
        let result = presses ? AXUIElementPerformAction(button,kAXPressAction as CFString)
            : AXUIElementSetAttributeValue(button,kAXSelectedAttribute as CFString,kCFBooleanTrue)
        guard result == .success else { throw changed }
        for delay in [0,22,55,100,175] {
            if delay > 0 { try await Task.sleep(for:.milliseconds(delay)) }
            try Task.checkCancellation()
            guard ready() else { throw changed }
            if selected(button) || address(window,kAXDocumentAttribute).map(target.matches) == true { return true }
        }
        throw SailError("已请求切到原标签页，尚未确认切换结果，未再次打开。")
    }
}
