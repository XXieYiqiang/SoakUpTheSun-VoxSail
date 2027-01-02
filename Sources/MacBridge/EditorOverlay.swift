import AppKit
import SailCore

/// Some browsers put completions in a separate WindowServer surface. It
/// can receive clicks while the original field continues to receive keys.
/// Bind the write to the actual editor. A list can disappear, resize or
/// be recreated. It never receives keyboard authority of its own.
@MainActor struct EditorOverlay {
    let version:UUID
    let owner:Focus
    let monitor:Monitor
    let bounds:CGRect
    let page:Int
    let count:Int
    private let inspect:@MainActor (Focus,CGRect) -> Resolution

    enum Resolution:String {
        case host, suggestion, display, application, field, protectedInput, geometry, window, page
        case missingField, missingWindow, missingPage, inaccessible, layoutPending, modal, textLength, selection

        var verified:Bool { self == .host || self == .suggestion }
        var transient:Bool {
            switch self {
            case .missingField, .missingWindow, .missingPage, .inaccessible, .layoutPending: return true
            default: return false
            }
        }
    }

    // A completion list may already be visible when typing starts.
    // Bind the keyboard window before recording the write. The list may
    // change height or disappear. The keyboard owner must stay the same.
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

    init?(write:UUID, in scene:Snapshot, overlay:UInt32?, units:Int,
          ownsKeyboard:@escaping @MainActor () -> Bool) {
        self.init(write:write,in:scene,overlay:overlay,units:units,
                  insertion:{ ownsKeyboard() ? .host : .inaccessible })
    }

    init?(write:UUID, in scene:Snapshot, overlay:UInt32?, units:Int,
          insertion:@escaping @MainActor () -> Resolution) {
        // An identity-free cursor callback cannot vouch for a relocated field.
        let original = scene.focus, bounds = scene.windowBounds
        self.init(write:write,in:scene,overlay:overlay,units:units,inspect:{ focus,rect in
            guard focus == original, rect == bounds else { return .geometry }
            return insertion()
        })
    }

    init?(write:UUID, in scene:Snapshot, overlay:UInt32?, units:Int,
          inspect:@escaping @MainActor (Focus,CGRect) -> Resolution) {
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
        count = units
        self.inspect = inspect
    }

    func covers(_ focus:Focus) -> Bool {
        focus.sameWindow(as:owner) && !focus.secure && focus.field == owner.field && focus.textFocus == true
    }

    /// Report the current measured frame. The original rectangle must not be
    /// substituted for a new one in visual, pointer or OCR checks.
    func resolve(_ front:Focus, windows:[SystemView.VisibleWindow], display:UInt32?,
                 measured:((Focus,CGRect) -> Void)? = nil) -> Resolution {
        guard display == monitor.id else { return .display }
        guard !front.secure else { return .protectedInput }
        guard front.process == owner.process, front.bundle == owner.bundle,
              front.launched == owner.launched, !front.isDesktop else { return .application }
        guard front.window != 0 else { return .missingWindow }
        guard front.field != nil, front.textFocus != nil else { return .missingField }
        guard front.field == owner.field, front.textFocus == true else { return .field }
        guard case .bounds(let field) = front.editorArea, !field.isEmpty else { return .missingField }
        var candidate = front
        candidate.window = owner.window
        let same = front.window == owner.window
        let host: SystemView.VisibleWindow
        if same {
            guard let top = windows.first(where:{ $0.process == owner.process && $0.ordinary })
            else { return .missingWindow }
            host = top
        } else {
            guard let parent = Self.parent(of:front,in:windows) else { return .window }
            host = parent
        }
        guard host.id == owner.window else { return .window }
        guard host.bounds.contains(field), monitor.bounds.contains(field) else { return .geometry }
        guard let title = SystemView.browserTitleID(of:owner,in:windows) else { return .missingPage }
        guard title == page else { return .page }
        let result = inspect(candidate,host.bounds)
        guard result == .host else { return result }
        measured?(candidate,host.bounds)
        return same ? .host : .suggestion
    }

    func matches(_ front:Focus, windows:[SystemView.VisibleWindow], display:UInt32?) -> Bool {
        resolve(front,windows:windows,display:display) == .suggestion
    }

    func permits(_ action:SailAction, in frame:Snapshot, moment:InputMoment?,
                 read: (String) -> EntryEvidence) -> Bool {
        guard case .key(let key) = action, key.key == "return", key.modifiers.isEmpty,
              frame.monitor == monitor, covers(frame.focus),
              frame.editorWrite == nil || frame.editorWrite == version,
              (frame.windowBounds == bounds && frame.focus == owner) || frame.confirmsWrite(version,from:owner),
              frame.browserTitleID == page, moment?.entryVersion == version,
              let value = moment?.submittingEntry, value.utf16.count == count else { return false }
        switch read(value) {
        case .exact: return true
        case .unavailable:
            // Only the mandatory, fresh preflight can supply an OCR fallback.
            return frame.focus.editorArea.containsDraft(value,on:monitor,words:frame.words)
        default: return false
        }
    }
}
