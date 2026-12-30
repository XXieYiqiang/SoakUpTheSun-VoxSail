import AppKit
import SailCore

/// Evidence for an optional Command-L, one URL and the immediately following Return.
/// No address, search history, or text read from the browser is retained.
@MainActor
struct BrowserAddress {
    let focus: Focus
    let monitor: Monitor
    let window: CGRect
    let units: Int? // nil only between Command-L and the first text action
    let title: Int?
    let isFront: () -> Bool

    static func capture(_ scene: Snapshot, units: Int? = nil) -> Self? {
        let focus = scene.focus
        guard BrowserNavigation.supports(focus.bundle), let window = scene.windowBounds,
              let owner = SystemView.external,
              let witness = AccessibilityProbe.WindowWitness(focus: focus, bounds: window, owner: owner)
        else { return nil }
        return Self(focus: focus, monitor: scene.monitor, window: window, units: units,
                    title: scene.browserTitleID, isFront: { witness.verifies(focus, bounds: window) && witness.isFront() })
    }

    static func begin(_ text: String, in scene: Snapshot, previous: Self?,
                      browserField: (Focus, Bool) -> Bool = AccessibilityProbe.browserField) throws -> Self? {
        guard (previous != nil || BrowserNavigation.supports(scene.focus.bundle)), webAddress(text) else { return nil }
        let invalid = SailError("无法确认原浏览器的地址栏，已停止输入网址。")
        let measured = scene.windowBounds.map { addressField(scene.focus, window: $0, monitor: scene.monitor) } ?? false
        if let prior = previous, prior.units == nil {
            // Do not fall back to normal typing if Command-L failed or focus
            // went back to the page. Bind the editor to the original window.
            guard measured, prior.monitor == scene.monitor, prior.focus.sameWindow(as: scene.focus),
                  prior.window == scene.windowBounds, prior.title == nil || scene.browserTitleID == prior.title,
                  prior.isFront(), browserField(scene.focus, true) else { throw invalid }
            return Self(focus: scene.focus, monitor: scene.monitor, window: prior.window, units: text.utf16.count,
                        title: scene.browserTitleID, isFront: prior.isFront)
        }
        guard measured, browserField(scene.focus, false) else { return nil }
        guard let address = capture(scene, units: text.utf16.count) else { throw invalid }
        return address
    }

    private static func addressField(_ focus: Focus, window: CGRect, monitor: Monitor) -> Bool {
        guard BrowserNavigation.supports(focus.bundle), focus.process > 0, focus.window != 0,
              focus.launched != nil, !focus.isDesktop, !focus.secure, focus.textFocus == true,
              focus.field?.isEmpty == false, case .bounds(let field) = focus.editorArea,
              window.contains(field), monitor.bounds.contains(field) else { return false }
        return field.minY - window.minY <= 150 && field.width >= 80 && (10...64).contains(field.height)
    }

    private static func webAddress(_ text: String) -> Bool {
        guard text.prefix(4).lowercased() == "http", text.utf8.count <= 4096, !text.contains(where: \.isWhitespace),
              let url = URLComponents(string: text), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", url.host?.isEmpty == false,
              url.user == nil, url.password == nil else { return false }
        return true
    }

    enum Step {
        case typing(after: Int)
        case submit
    }

    func check(_ step: Step, current: Focus, in rows: [SystemView.VisibleWindow],
               selection read: @autoclosure () -> AccessibilityProbe.Selection?) throws {
        guard let units, resolve(current, in: rows) else { throw SailError("地址栏或浏览器窗口已切换，已停止输入。") }
        guard let selection = read() else { throw SailError("无法核对地址栏选区，已停止输入。") }
        switch step {
        case .typing(let sent):
            guard sent >= 0, sent < units else { throw SailError("地址栏输入进度异常。") }
            if selection.atEnd(of: sent) { return }
            // Only an entirely selected suffix can be replaced by the next
            // character. The selection can briefly lag behind the last event.
            if selection.range.location < sent { throw InputDriver.PendingText() }
            guard selection.total > sent, selection.range.location == sent,
                  selection.range.length == selection.total - sent
            else { throw SailError("地址栏选区已变化，已停止输入。") }
        case .submit:
            guard selection.atEnd(of: units) else {
                throw SailError("地址栏仍有自动补全或内容已改变，未按回车。")
            }
        }
    }

    /// Quartz can list a browser's dropdown as a separate normal window.
    /// Resolve it only when the original AX window and editor still own input.
    func resolve(_ current: Focus, in rows: [SystemView.VisibleWindow]) -> Bool {
        // Command-L intentionally moves focus. Only observations can use
        // that state. Dispatch always requires a bound, identical editor.
        let editor = units == nil ? current : focus
        guard !current.secure, current.textFocus == true, current.field == editor.field,
              Self.addressField(editor, window: window, monitor: monitor),
              current.process == focus.process, current.launched == focus.launched,
              current.bundle == focus.bundle, !current.isDesktop,
              let original = rows.first(where: { $0.process == focus.process && $0.id == focus.window && $0.layer == 0 }),
              original.bounds == window else { return false }
        if current.window != focus.window {
            let stack = rows.lazy.filter {
                $0.process == focus.process && $0.layer == 0 && $0.bounds.width > 15 && $0.bounds.height > 12
            }
            guard let top = stack.first, top.id == current.window, top.id != 0,
                  case .bounds(let field) = editor.editorArea,
                  top.bounds.minY >= field.minY - 32, top.bounds.minY <= field.maxY + 32,
                  top.bounds.maxY > field.maxY, top.bounds.minX <= field.midX, top.bounds.maxX >= field.midX,
                  top.bounds.width <= window.width + 64, top.bounds.height < window.height,
                  // Apply the usual title-bar control rule beneath the popup.
                  // The AX witness below verifies the original frame and ID.
                  SystemView.frontWindow(process: focus.process, windows: Array(stack.dropFirst()),
                                         focusedBounds: { _ in window })?.id == focus.window
            else { return false }
        }
        return isFront() && (title == nil || SystemView.browserTitleID(of: focus, in: rows) == title)
    }
}
