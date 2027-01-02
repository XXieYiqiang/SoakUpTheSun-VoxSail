import AppKit
import ApplicationServices
import Carbon.HIToolbox
import SailCore

/// A view may reuse a row object for a different record. Retain a
/// selection only inside its original container, at its original index.
/// No title, cell value or document contents are needed for this check.
struct NavigationSelection: Equatable {
    static let roles = [kAXRowRole,kAXColumnRole,"AXTabButton"]
    let role:String
    let container:String
    let index:Int

    init?(role:String, container:String, index:NSNumber?, selected:Bool?, writable:Bool) {
        guard writable, selected == false, let index, CFGetTypeID(index) == CFNumberGetTypeID(),
              let position = Int(exactly:index.doubleValue), position >= 0 else { return nil }
        switch role {
        case kAXRowRole:
            guard [kAXTableRole,kAXListRole,kAXOutlineRole].contains(container) else { return nil }
        case kAXColumnRole:
            guard container == kAXTableRole else { return nil }
        case "AXTabButton":
            guard container == kAXTabGroupRole else { return nil }
        default: return nil
        }
        self.role = role
        self.container = container
        self.index = position
    }

    static func probe(_ node:AXUIElement, role:String, process:pid_t) -> (Self,AXUIElement)? {
        guard roles.contains(role) else { return nil }
        var writable:DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(node,kAXSelectedAttribute as CFString,&writable) == .success,
              writable.boolValue else { return nil }
        var result:CFArray?
        let keys = [kAXParentAttribute,kAXIndexAttribute,kAXSelectedAttribute] as CFArray
        guard AXUIElementCopyMultipleAttributeValues(node,keys,[],&result) == .success,
              let row = result as? [AnyObject], row.count == 3, CFGetTypeID(row[0]) == AXUIElementGetTypeID(),
              CFGetTypeID(row[2]) == CFBooleanGetTypeID() else { return nil }
        let parent = row[0] as! AXUIElement
        AXUIElementSetMessagingTimeout(parent,0.025)
        var pid:pid_t = 0
        guard AXUIElementGetPid(parent,&pid) == .success, pid == process,
              let container = AccessibilityProbe.attribute(parent,kAXRoleAttribute) as? String,
              let selection = Self(role:role,container:container,index:row[1] as? NSNumber,
                                   selected:row[2] as? Bool,writable:writable.boolValue) else { return nil }
        return (selection,parent)
    }
}

private struct NavigationHit {
    enum Kind {
        case toggle(String,Bool)
        case selection(NavigationSelection,AXUIElement)
    }
    let node:AXUIElement
    let bounds:CGRect
    let kind:Kind

    func matches(_ other:Self) -> Bool {
        guard CFEqual(node,other.node), bounds == other.bounds else { return false }
        switch (kind,other.kind) {
        case (.toggle(let role,let state),.toggle(let name,let value)):
            return role == name && state == value
        case (.selection(let item,let parent),.selection(let current,let container)):
            return item == current && CFEqual(parent,container)
        default: return false
        }
    }
}

extension MacSurface: NavigationTargetChecking {
    /// Bind a navigation-only step to the actual AX object. A matching
    /// title, nearby coordinates or another object in the same window
    /// cannot substitute for the original. Never read a control's text.
    package func navigationTarget(_ action:SailAction, in frame:Snapshot) -> (@MainActor () -> Bool)? {
        let focus = frame.focus
        guard focus.process > 0, focus.window != 0, !focus.secure, !focus.isDesktop,
              !Boundary.restricted(focus.bundle), AXIsProcessTrusted(),
              let bounds = frame.windowBounds else { return nil }
        func owned(_ point:CGPoint) -> Bool {
            (try? SystemView.checkOwner(at:point,expected:focus,automaticPointer:true)) == focus.window
        }
        switch action {
        case .scroll(_,let point?):
            let location = frame.monitor.position(point)
            guard bounds.contains(location), owned(location),
                  let pane = ScrollContainer.probe(location,in:focus),
                  let bar = pane.bar, let offset = pane.start else { return nil }
            return {
                guard owned(location), let current = ScrollContainer.probe(location,in:focus),
                      let other = current.bar, current.start == offset, current.bounds == pane.bounds,
                      CFEqual(bar,other), CFEqual(pane.element,current.element) else { return false }
                return true
            }
        case .click(let point,.single):
            let location = frame.monitor.position(point)
            guard bounds.contains(location), owned(location) else { return nil }
            func hit() -> NavigationHit? {
                guard !IsSecureEventInputEnabled() else { return nil }
                let app = AXUIElementCreateApplication(focus.process)
                AXUIElementSetMessagingTimeout(app,0.025)
                var found:AXUIElement?
                var pid:pid_t = 0
                guard AXUIElementCopyElementAtPosition(app,Float(location.x),Float(location.y),&found) == .success,
                      let node = found, AXUIElementGetPid(node,&pid) == .success, pid == focus.process else { return nil }
                AXUIElementSetMessagingTimeout(node,0.025)
                guard let role = AccessibilityProbe.attribute(node,kAXRoleAttribute) as? String,
                      role == kAXDisclosureTriangleRole || role == kAXRadioButtonRole || NavigationSelection.roles.contains(role),
                      AccessibilityProbe.attribute(node,kAXEnabledAttribute) as? Bool == true,
                      case .bounds(let rect) = AccessibilityProbe.frame(of:node), rect.contains(location) else { return nil }
                if role != kAXDisclosureTriangleRole && role != kAXRadioButtonRole {
                    guard let (item,owner) = NavigationSelection.probe(node,role:role,process:focus.process) else { return nil }
                    return NavigationHit(node:node,bounds:rect,kind:.selection(item,owner))
                }
                // The same object can already have been toggled by another
                // input. Only retain controls with a readable binary state.
                let expanded = role == kAXDisclosureTriangleRole
                    ? AccessibilityProbe.attribute(node,kAXExpandedAttribute) as? NSNumber : nil
                guard let state = expanded ?? (AccessibilityProbe.attribute(node,kAXValueAttribute) as? NSNumber),
                      state.doubleValue == 0 || state.doubleValue == 1 else { return nil }
                return NavigationHit(node:node,bounds:rect,kind:.toggle(role,state.boolValue))
            }
            guard let control = hit() else { return nil }
            return {
                guard owned(location), let current = hit() else { return false }
                return control.matches(current)
            }
        default: return nil
        }
    }
}

extension MacSurface: EditableTargetChecking {
    /// Hit-test only the proposed point. Preserve neither text nor the
    /// accessibility object after this one pending focus action.
    package func editableTarget(at point:Spot, in frame:Snapshot) -> (@MainActor () -> Bool)? {
        let focus = frame.focus
        guard focus.process > 0, focus.window != 0, !focus.secure, !focus.isDesktop,
              !Boundary.restricted(focus.bundle), AXIsProcessTrusted(),
              let bounds = frame.windowBounds else { return nil }
        let location = frame.monitor.position(point)
        guard bounds.contains(location) else { return nil }
        func hit() -> (AXUIElement,CGRect)? {
            let app = AXUIElementCreateApplication(focus.process)
            AXUIElementSetMessagingTimeout(app,0.025)
            var found: AXUIElement?
            var pid: pid_t = 0
            guard AXUIElementCopyElementAtPosition(app,Float(location.x),Float(location.y),&found) == .success,
                  let node = found, AXUIElementGetPid(node,&pid) == .success, pid == focus.process else { return nil }
            AXUIElementSetMessagingTimeout(node,0.025)
            guard let profile = AccessibilityProbe.profile(node,measureEditor:true), !profile.secure,
                  [kAXTextFieldRole,kAXTextAreaRole].contains(profile.role),
                  case .bounds(let rect) = profile.area, rect.contains(location),
                  AccessibilityProbe.attribute(node,kAXEnabledAttribute) as? Bool == true else { return nil }
            return (node,rect)
        }
        guard let (field,rect) = hit() else { return nil }
        return {
            guard let (now,area) = hit(), CFEqual(field,now), area == rect else { return false }
            return (try? SystemView.checkOwner(at:location,expected:focus,automaticPointer:true)) == focus.window
        }
    }
}

/// Retry a *check* inside one input lease. This never reissues a key.
enum EditorDelay: Error { case pending }

extension MacSurface: SearchTargetChecking {
    /// Capture only the AX identity, character count and empty insertion
    /// range. Never ask for the value of an editor filled before this task.
    package func currentSearch(in frame:Snapshot) -> (@MainActor () -> Bool)? {
        let focus = frame.focus
        guard focus.textFocus == true, !focus.secure, !focus.isDesktop, focus.window != 0,
              focus.process > 0, focus.process != SystemView.thisPID, case .bounds = focus.editorArea,
              !Boundary.restricted(focus.bundle), AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(focus.process)
        AXUIElementSetMessagingTimeout(app,0.055)
        func identify() -> (AXUIElement,Int)? {
            guard !IsSecureEventInputEnabled(), SystemView.foreground?.processIdentifier == focus.process,
                  let raw = AccessibilityProbe.attribute(app,kAXFocusedUIElementAttribute),
                  CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
            let field = raw as! AXUIElement
            AXUIElementSetMessagingTimeout(field,0.055)
            var pid:pid_t = 0
            guard AXUIElementGetPid(field,&pid) == .success, pid == focus.process,
                  focus.field == "\(kAXTextFieldRole)-\(CFHash(field))" else { return nil }
            let keys = [kAXRoleAttribute,kAXSubroleAttribute,"AXProtectedContent",kAXPositionAttribute,
                        kAXSizeAttribute,kAXEnabledAttribute,kAXNumberOfCharactersAttribute,kAXSelectedTextRangeAttribute]
            var values:CFArray?
            guard AXUIElementCopyMultipleAttributeValues(field,keys as CFArray,[],&values) == .success,
                  let row = values as? [AnyObject], row.count == keys.count,
                  row[0] as? String == kAXTextFieldRole, row[1] as? String == kAXSearchFieldSubrole,
                  let profile = AccessibilityProbe.decodeProfile(Array(row.prefix(5))),
                  profile.writable, !profile.secure, profile.area == focus.editorArea,
                  row[5] as? Bool == true, let length = row[6] as? NSNumber,
                  CFGetTypeID(length) == CFNumberGetTypeID(), let count = Int(exactly:length.doubleValue), count > 0,
                  CFGetTypeID(row[7]) == AXValueGetTypeID() else { return nil }
            var selection = CFRange()
            guard AXValueGetValue(row[7] as! AXValue,.cfRange,&selection),
                  selection.location == count, selection.length == 0,
                  !IsSecureEventInputEnabled(), SystemView.foreground?.processIdentifier == focus.process else { return nil }
            return (field,count)
        }
        guard let (element,length) = identify() else { return nil }
        return {
            guard let (field,count) = identify() else { return false }
            return count == length && CFEqual(field,element)
        }
    }
}

extension MacSurface: EditorWitnessSurface {
    package func checkOwnEntry(_ expected: String, in focus: Focus) -> EntryEvidence {
        checkEntry(expected,in:focus,overlay:editorOverlay)
    }
    func checkEntry(_ expected:String, in focus:Focus, overlay:EditorOverlay?) -> EntryEvidence {
        let count = expected.utf16.count
        guard (1...1024).contains(count), !expected.contains(where:\.isNewline),
              !focus.secure, focus.textFocus == true, !focus.isDesktop, focus.window != 0,
              case .bounds = focus.editorArea, !Boundary.restricted(focus.bundle),
              focus.process > 0, focus.process != SystemView.thisPID, !IsSecureEventInputEnabled(),
              SystemView.foreground?.processIdentifier == focus.process else { return .unavailable }
        let app = AXUIElementCreateApplication(focus.process)
        AXUIElementSetMessagingTimeout(app,0.055)
        guard let raw = AccessibilityProbe.attribute(app,kAXFocusedUIElementAttribute),
              CFGetTypeID(raw) == AXUIElementGetTypeID() else { return .unavailable }
        let field = raw as! AXUIElement
        AXUIElementSetMessagingTimeout(field,0.055)
        var pid:pid_t = 0
        guard AXUIElementGetPid(field,&pid) == .success, pid == focus.process,
              let p = AccessibilityProbe.profile(field,measureEditor:true) else { return .unavailable }
        guard p.writable, !p.secure, p.area == focus.editorArea,
              focus.field == "\(p.role)-\(CFHash(field))" else { return .changed }
        // Limit the read to the just-written single-line field. Never read a
        // selection, document, autocomplete suffix, other field or password.
        guard [kAXTextFieldRole,kAXComboBoxRole].contains(p.role) else { return .unavailable }
        var values: CFArray?
        let keys = [kAXNumberOfCharactersAttribute,kAXSelectedTextRangeAttribute] as CFArray
        guard AXUIElementCopyMultipleAttributeValues(field,keys,[],&values) == .success,
              let row = values as? [AnyObject], row.count == 2, let size = row[0] as? NSNumber,
              CFGetTypeID(row[1]) == AXValueGetTypeID() else { return .unavailable }
        var selection = CFRange()
        guard AXValueGetValue(row[1] as! AXValue,.cfRange,&selection) else { return .unavailable }
        if size.intValue > count && selection.location == count && selection.length == size.intValue - count {
            return .completion
        }
        guard size.intValue == count else { return .different }
        guard selection.length == 0, selection.location == count else { return .selection }
        var range = CFRange(location:0,length:count)
        var response: CFTypeRef?
        guard let param = AXValueCreate(.cfRange,&range), !IsSecureEventInputEnabled(),
              AXUIElementCopyParameterizedAttributeValue(field,kAXStringForRangeParameterizedAttribute as CFString,
                                                        param,&response) == .success,
              let value = response as? String else { return .unavailable }
        guard !IsSecureEventInputEnabled() else { return .changed }
        let rows = overlay.map { _ in SystemView.windows(browser:focus.process) }
        let front = SystemView.current(measureEditor:true,visibleWindows:rows).0
        if let overlay, let rows {
            guard overlay.covers(focus), front.editorArea == focus.editorArea,
                  overlay.resolve(front,windows:rows,display:overlay.monitor.id).verified
            else { return .changed }
        } else if front != focus { return .changed }
        return value.utf16.elementsEqual(expected.utf16) ? .exact : .different
    }
}

extension AccessibilityProbe {
    // Autocomplete may select a suffix after the characters we just posted.
    // Only the counted portion preceding that selection belongs to this lease.
    // Do not request the field's value, selection contents or the suggestion.
    @MainActor static func acceptsContinuation(_ focus:Focus, count:Int, window:WindowWitness) -> Bool {
        guard count > 0, focus.textFocus == true, !focus.secure, window.isFront(),
              !IsSecureEventInputEnabled(), !Boundary.restricted(focus.bundle),
              SystemView.external?.processIdentifier == focus.process else { return false }
        let app = AXUIElementCreateApplication(focus.process)
        AXUIElementSetMessagingTimeout(app,0.055)
        guard let raw = attribute(app,kAXFocusedUIElementAttribute),
              CFGetTypeID(raw) == AXUIElementGetTypeID() else { return false }
        let field = raw as! AXUIElement
        AXUIElementSetMessagingTimeout(field,0.055)
        var pid:pid_t = 0
        guard AXUIElementGetPid(field,&pid) == .success, pid == focus.process,
              let p = profile(field,measureEditor:false), p.writable, !p.secure,
              focus.field == "\(p.role)-\(CFHash(field))",
              let total = attribute(field,kAXNumberOfCharactersAttribute) as? NSNumber,
              let selected = attribute(field,kAXSelectedTextRangeAttribute),
              CFGetTypeID(selected) == AXValueGetTypeID() else { return false }
        var range = CFRange()
        guard AXValueGetValue(selected as! AXValue,.cfRange,&range), range.location == count,
              total.intValue >= count, range.length == total.intValue - count,
              range.length == 0 || BrowserNavigation.supports(focus.bundle) else { return false }
        return window.isFront() && !IsSecureEventInputEnabled() && SystemView.external?.processIdentifier == pid
    }
}

extension BrowserTabRoster {
    func provesNewSelection(after old:BrowserTabRoster) -> Bool {
        tabs.count == old.tabs.count + 1 && tabs.isSuperset(of:old.tabs) && !old.tabs.contains(current)
    }
}

extension MacSurface: ResultChecking {
    /// Compare a just-submitted, locally known entry only with its own
    /// browser window. Never retain the title, document or field contents.
    package func matchesSubmission(_ value: String, in scene: Snapshot) -> Bool {
        let focus = scene.focus
        guard (2...512).contains(value.count), !value.contains(where:\.isNewline),
              !focus.secure, !focus.isDesktop, focus.window != 0, focus.process > 0,
              !Boundary.restricted(focus.bundle), !IsSecureEventInputEnabled(),
              let page = scene.browserTitleID, let bounds = scene.windowBounds,
              SystemView.foreground?.processIdentifier == focus.process else { return false }
        let app = AXUIElementCreateApplication(focus.process)
        AXUIElementSetMessagingTimeout(app,0.055)
        guard let raw = AccessibilityProbe.attribute(app,kAXFocusedWindowAttribute),
              CFGetTypeID(raw) == AXUIElementGetTypeID() else { return false }
        let window = raw as! AXUIElement
        AXUIElementSetMessagingTimeout(window,0.055)
        var owner:pid_t = 0
        var response:CFArray?
        let attributes = [kAXPositionAttribute,kAXSizeAttribute,kAXTitleAttribute] as CFArray
        guard AXUIElementGetPid(window,&owner) == .success, owner == focus.process,
              AXUIElementCopyMultipleAttributeValues(window,attributes,[],&response) == .success,
              let row = response as? [AnyObject], AccessibilityProbe.titleWitness(row,matching:bounds) == page,
              let title = row[2] as? String, title.utf8.count <= 4096,
              !IsSecureEventInputEnabled() else { return false }
        let live = SystemView.current()
        guard live.0.sameWindow(as:focus), !live.0.secure, live.1 == bounds else { return false }
        return title.localizedStandardContains(value.trimmingCharacters(in:.whitespacesAndNewlines))
    }
}
