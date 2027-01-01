import AppKit
import SailCore

/// Some browsers put completions in a separate WindowServer surface. It
/// can receive clicks while the original field continues to receive keys.
/// Only a surface witnessed at or during this write can be bound. Never
/// adjust hit testing, the media stream or the global window ordering.
@MainActor struct EditorOverlay {
    let version:UUID
    let owner:Focus
    let monitor:Monitor
    let bounds:CGRect
    let page:Int
    let layer:UInt32
    let count:Int
    private let ownsKeyboard:@MainActor () -> Bool

    // A completion list may already be visible when typing starts.
    // Bind the keyboard window before recording the write. The list may
    // change height or disappear after Return, the host must not move.
    private static func parent(of front:Focus, in windows:[SystemView.VisibleWindow]) -> SystemView.VisibleWindow? {
        guard front.process > 0, front.window != 0, front.launched != nil, front.textFocus == true,
              !front.secure, !front.isDesktop, front.field?.isEmpty == false,
              BrowserNavigation.supports(front.bundle), !Boundary.restricted(front.bundle),
              case .bounds(let field) = front.editorArea, !field.isEmpty else { return nil }
        let rows = windows.lazy.filter { $0.process == front.process && $0.ordinary }
        guard let top = rows.first, top.id == front.window,
              let next = rows.dropFirst().first, next.id != 0, next.id != top.id,
              next.bounds.contains(field), next.bounds.contains(top.bounds), top.bounds != next.bounds,
              top.bounds.minX < field.maxX, top.bounds.maxX > field.minX,
              top.bounds.intersects(field.insetBy(dx:0,dy:-field.height)) else { return nil }
        return next
    }

    static func initialTarget(_ front:Focus, windows:[SystemView.VisibleWindow], screen:CGRect,
                              ownsEmptyField:@MainActor (Focus,CGRect) -> Bool = ownsEmptyEditor)
        -> (focus:Focus,bounds:CGRect,page:Int)? {
        guard let host = parent(of:front,in:windows),
              case .bounds(let field) = front.editorArea, screen.contains(field) else { return nil }
        var owner = front
        owner.window = host.id
        guard ownsEmptyField(owner,host.bounds),
              let page = SystemView.browserTitleID(of:owner,in:windows) else { return nil }
        return (owner,host.bounds,page)
    }

    private static func ownsEmptyEditor(_ focus:Focus,_ bounds:CGRect) -> Bool {
        guard let app = SystemView.external,
              let window = AccessibilityProbe.WindowWitness(focus:focus,bounds:bounds,owner:app) else { return false }
        return window.ownsInsertionPoint(in:bounds,units:0)
    }

    init?(write:UUID, in scene:Snapshot, overlay:UInt32, units:Int,
          ownsKeyboard:@escaping @MainActor () -> Bool) {
        let f = scene.focus
        guard f.process > 0, f.launched != nil, f.window != 0, overlay != 0, overlay != f.window,
              !f.isDesktop, !f.secure, f.textFocus == true, f.field?.isEmpty == false,
              BrowserNavigation.supports(f.bundle), !Boundary.restricted(f.bundle),
              let title = scene.browserTitleID, let window = scene.windowBounds,
              case .bounds(let field) = f.editorArea, !field.isEmpty, window.contains(field),
              scene.monitor.bounds.contains(field), (1...1024).contains(units) else { return nil }
        version = write
        owner = f
        monitor = scene.monitor
        bounds = window
        page = title
        layer = overlay
        count = units
        self.ownsKeyboard = ownsKeyboard
    }

    func matches(_ front:Focus, windows:[SystemView.VisibleWindow], display:UInt32?) -> Bool {
        guard display == monitor.id, front.window == layer else {
            return false
        }
        var underlying = front
        underlying.window = owner.window
        guard underlying == owner else { return false }
        guard let next = Self.parent(of:front,in:windows), next.id == owner.window, next.bounds == bounds,
              SystemView.browserTitleID(of:owner,in:windows) == page else { return false }
        return ownsKeyboard()
    }

    func permits(_ action:SailAction, in frame:Snapshot, moment:InputMoment?,
                 read: (String) -> EntryEvidence) -> Bool {
        guard case .key(let key) = action, key.key == "return", key.modifiers.isEmpty,
              frame.monitor == monitor, frame.windowBounds == bounds, frame.focus == owner,
              frame.browserTitleID == page, moment?.entryVersion == version,
              let value = moment?.submittingEntry, value.utf16.count == count else { return false }
        switch read(value) {
        case .exact: return true
        case .unavailable:
            // Only the mandatory, fresh preflight can supply an OCR fallback.
            return owner.editorArea.containsDraft(value,on:monitor,words:frame.words)
        default: return false
        }
    }
}
