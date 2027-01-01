import AppKit
import SailCore

/// Some browsers put completions in a separate WindowServer surface. It
/// can receive clicks while the original field continues to receive keys.
/// Only a surface witnessed during this write may be reconciled. Never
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
        guard display == monitor.id, front.window == layer, case .bounds(let field) = owner.editorArea else {
            return false
        }
        var underlying = front
        underlying.window = owner.window
        guard underlying == owner else { return false }
        let visible = windows.lazy.filter {
            $0.process == front.process && $0.ordinary
        }
        guard let top = visible.first, top.id == layer,
              let next = visible.dropFirst().first, next.id == owner.window, next.bounds == bounds,
              bounds.contains(top.bounds), top.bounds != bounds,
              top.bounds.minX < field.maxX, top.bounds.maxX > field.minX,
              top.bounds.intersects(field.insetBy(dx:0,dy:-field.height)),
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
