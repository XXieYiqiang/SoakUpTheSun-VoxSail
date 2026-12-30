import AppKit
import ApplicationServices
import Carbon.HIToolbox
import SailCore

/// Retry a *check* inside one input lease. This never reissues a key.
enum EditorDelay: Error { case pending }

extension MacSurface: OwnEntryChecking {
    package func checkOwnEntry(_ expected: String, in focus: Focus) -> EntryEvidence {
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
        guard !IsSecureEventInputEnabled(), SystemView.current(measureEditor:true).0 == focus else { return .changed }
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
