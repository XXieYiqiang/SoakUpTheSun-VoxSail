import CoreGraphics
import Foundation
import Testing
@testable import MacBridge
import SailCore

@MainActor
struct BrowserAddressTests {
    private let monitor = Monitor(id: 7, label: "主屏", bounds: CGRect(x: 0, y: 0, width: 1440, height: 900))
    private let focus = Focus(application: "浏览器", bundle: "com.google.Chrome", process: 321, window: 42,
                              field: "AXTextField-1", textFocus: true,
                              editorArea: .bounds(CGRect(x: 150, y: 75, width: 800, height: 30)),
                              launched: Date(timeIntervalSince1970: 123))
    private let original = SystemView.VisibleWindow(
        id: 42, process: 321, bounds: CGRect(x: 20, y: 30, width: 1200, height: 780), layer: 0, browserTitleID: 123)
    private let popup = SystemView.VisibleWindow(
        id: 43, process: 321, bounds: CGRect(x: 100, y: 65, width: 900, height: 360), layer: 0)
    private let target = "https://www.bilibili.com/"

    private func address(_ text: String, front: Bool = true) -> BrowserAddress {
        BrowserAddress(focus: focus, monitor: monitor, window: original.bounds, units: text.utf16.count,
                       title: original.browserTitleID, isFront: { front })
    }

    private func selection(_ sent: Int, suffix: Int = 0) -> AccessibilityProbe.Selection {
        .init(total: sent + suffix, range: NSRange(location: sent, length: suffix))
    }

    @Test func limitedToWebAddressesInMeasuredBrowserFields() throws {
        let shortcut = BrowserAddress(focus: focus, monitor: monitor, window: original.bounds, units: nil,
                                      title: original.browserTitleID, isFront: { true })
        func begin(_ text: String, in field: Focus) throws -> BrowserAddress? {
            var scene = Snapshot(monitor: monitor, focus: field, windowBounds: original.bounds)
            scene.browserTitleID = original.browserTitleID
            return try BrowserAddress.begin(text, in: scene, previous: shortcut) { _, afterShortcut in afterShortcut }
        }
        #expect(try begin(target, in: focus)?.units == target.utf16.count)
        #expect(try begin("http://example.org/搜索?q=🎵", in: focus) != nil)
        for text in ["https", "file:///tmp/a", "打开网页", "https://", "https://a:b@example.org", target + " a"] {
            #expect(try begin(text, in: focus) == nil)
        }
        var other = focus
        other.bundle = "com.apple.TextEdit"
        #expect(throws: SailError.self) { try begin(target, in: other) }
        other = focus
        other.editorArea = .bounds(CGRect(x: 100, y: 260, width: 300, height: 30))
        #expect(throws: SailError.self) { try begin(target, in: other) }
        other = focus
        other.secure = true
        #expect(throws: SailError.self) { try begin(target, in: other) }
        var scene = Snapshot(monitor: monitor, focus: focus, windowBounds: original.bounds)
        scene.browserTitleID = original.browserTitleID
        #expect(try BrowserAddress.begin(target, in: scene, previous: nil) { _, _ in false } == nil)
        #expect(throws: SailError.self) {
            try BrowserAddress.begin(target, in: scene, previous: shortcut) { _, _ in false }
        }
        scene.browserTitleID = 999
        #expect(throws: SailError.self) {
            try BrowserAddress.begin(target, in: scene, previous: shortcut) { _, _ in true }
        }
    }

    @Test func onlyTheEntireHistorySuffixCanBeReplaced() throws {
        let bar = address(target)
        let units = target.utf16.count
        var current = focus
        current.window = popup.id
        let rows = [popup, original]
        let history = selection(5, suffix: 80)
        #expect(!history.atEnd(of: 5))
        try bar.check(.typing(after: 5), current: current, in: rows, selection: history)
        try bar.check(.typing(after: 5), current: current, in: rows, selection: selection(5))
        for range in [NSRange(location: 5, length: 79), NSRange(location: 5, length: 0),
                      NSRange(location: 6, length: 79), NSRange(location: 85, length: 0)] {
            #expect(throws: SailError.self) {
                try bar.check(.typing(after: 5), current: current, in: rows, selection: .init(total: 85, range: range))
            }
        }
        #expect(throws: SailError.self) {
            try bar.check(.typing(after: 5), current: current, in: rows, selection: nil)
        }
        #expect(throws: SailError.self) {
            try bar.check(.submit, current: current, in: rows, selection: selection(units, suffix: 1))
        }
        try bar.check(.submit, current: current, in: rows, selection: selection(units))
    }

    @Test func suggestionsCanAppearImmediatelyAfterCommandLButCannotAuthorizeReturn() throws {
        var page = focus
        page.field = "AXWebArea-3"
        page.textFocus = false
        page.editorArea = .unavailable
        let shortcut = BrowserAddress(focus: page, monitor: monitor, window: original.bounds, units: nil,
                                      title: original.browserTitleID, isFront: { true })
        let rows = [popup, original]
        var current = focus
        current.window = popup.id
        #expect(shortcut.resolve(current, in: rows))
        #expect(throws: SailError.self) {
            try shortcut.check(.submit, current: current, in: rows, selection: selection(0))
        }
        let bar = address(target)
        try bar.check(.typing(after: 0), current: current, in: rows, selection: selection(0, suffix: 48))
        try bar.check(.typing(after: 0), current: current, in: rows, selection: selection(0))
        #expect(throws: SailError.self) {
            try bar.check(.typing(after: 0), current: current, in: rows, selection: selection(1, suffix: 48))
        }
        current.editorArea = .unavailable
        #expect(!shortcut.resolve(current, in: rows))
    }

    @Test func popupCannotHideAWindowTabFieldOrProcessChange() {
        let bar = address(target)
        var current = focus
        current.window = popup.id
        let rows = [popup, original]
        #expect(bar.resolve(current, in: rows))
        #expect(!address(target, front: false).resolve(current, in: rows))
        #expect(!bar.resolve(current, in: [popup]))
        var dialog = popup
        dialog.id = 44
        dialog.bounds = CGRect(x: 200, y: 200, width: 500, height: 200)
        #expect(!bar.resolve(current, in: [popup, dialog, original]))
        var controls = dialog
        controls.bounds = CGRect(x: 26, y: 36, width: 86, height: 28)
        #expect(bar.resolve(current, in: [popup, controls, original]))
        dialog.id = popup.id
        #expect(!bar.resolve(current, in: [dialog, original]))
        var tab = original
        tab.browserTitleID = 124
        #expect(!bar.resolve(current, in: [popup, tab]))
        var moved = original
        moved.bounds.origin.y += 10
        #expect(!bar.resolve(current, in: [popup, moved]))
        for change: (inout Focus) -> Void in [
            { $0.field = "other" }, { $0.secure = true }, { $0.textFocus = false }, { $0.process += 1 },
            { $0.launched = nil }, { $0.window = 0 }, { $0.isDesktop = true }
        ] {
            var changed = current
            change(&changed)
            #expect(!bar.resolve(changed, in: rows))
        }
    }

    // Capture the driver's actual Unicode events in memory, never post them.
    @Test(arguments: ["https://example.org", "https://www.bilibili.com/", "https://example.org/中文/🚢?q=测试"])
    func typesOnceThroughHistoryAndSubmitsOnce(url: String) async throws {
        let bar = address(url)
        let suggestions = url != "https://example.org"
        let lag = url.contains("🚢")
        var typed = ""
        var progress = 0
        var returns = 0
        var delays = 0
        let driver = InputDriver(emit: { event in
            guard event.type == .keyDown else { return }
            if event.getIntegerValueField(.keyboardEventKeycode) == 36 { returns += 1; return }
            var length = 0
            var units = [UniChar](repeating: 0, count: 20)
            event.keyboardGetUnicodeString(maxStringLength: 20, actualStringLength: &length, unicodeString: &units)
            typed += String(decoding: units.prefix(length), as: UTF16.self)
        }, position: { .zero }, restore: { _ in })
        func check(_ step: BrowserAddress.Step, sent: Int) throws {
            var current = focus
            if suggestions && sent >= 5 { current.window = popup.id }
            let rows = current.window == popup.id ? [popup, original] : [original]
            if lag && sent == 5 && delays < 2 {
                delays += 1
                try bar.check(step, current: current, in: rows, selection: selection(4, suffix: 70))
            }
            let suffix = suggestions && (5...9).contains(sent) ? 85 - sent : 0
            try bar.check(step, current: current, in: rows, selection: selection(typed.utf16.count, suffix: suffix))
        }
        try await driver.apply(.text(url), on: monitor, speed: .brisk, guardInput: {
            let sent = url.prefix(progress).utf16.count
            try check(.typing(after: sent), sent: sent)
        }, progress: { progress = $0 })
        try await driver.apply(.key(try Chord("return")), on: monitor, speed: .brisk, guardInput: {
            if driver.pressedCount == 0 { try check(.submit, sent: url.utf16.count) }
        }, progress: { _ in })
        #expect(typed == url)
        #expect(progress == url.count)
        #expect(returns == 1)
        #expect(delays == (lag ? 2 : 0))
        #expect(driver.pressedCount == 0)
    }

    @Test func staleSelectionTimesOutWithoutResendingOrSwitchingFields() async throws {
        let bar = address(target)
        var keys = 0
        var checks = 0
        let driver = InputDriver(emit: { if $0.type == .keyDown { keys += 1 } }, position: { .zero }, restore: { _ in })
        await #expect(throws: SailError.self) {
            try await driver.apply(.text(target), on: monitor, speed: .brisk, guardInput: {
                guard keys == 5 else { return }
                checks += 1
                try bar.check(.typing(after: 5), current: focus, in: [original], selection: selection(4))
            }, progress: { _ in })
        }
        #expect(keys == 5)
        #expect(checks == 4)
        #expect(driver.pressedCount == 0)
    }

    @Test func cancellationWhileWaitingNeverRepeatsThePrefix() async throws {
        var keys = 0
        let driver = InputDriver(emit: { if $0.type == .keyDown { keys += 1 } }, position: { .zero }, restore: { _ in })
        await #expect(throws: CancellationError.self) {
            try await driver.apply(.text(target), on: monitor, speed: .brisk, guardInput: {
                if keys == 5 {
                    driver.releaseAll()
                    throw InputDriver.PendingText()
                }
            }, progress: { _ in })
        }
        #expect(keys == 5)
        #expect(driver.pressedCount == 0)
    }

    @Test func focusChangeDuringRetryAndLeftoverCompletionBothPreventFurtherKeys() async throws {
        let bar = address(target)
        var keys = 0
        var checks = 0
        let driver = InputDriver(emit: { if $0.type == .keyDown { keys += 1 } }, position: { .zero }, restore: { _ in })
        await #expect(throws: SailError.self) {
            try await driver.apply(.text(target), on: monitor, speed: .brisk, guardInput: {
                guard keys == 5 else { return }
                checks += 1
                var current = focus
                if checks > 1 { current.field = "AXTextField-2" }
                try bar.check(.typing(after: 5), current: current, in: [original],
                              selection: selection(checks == 1 ? 4 : 5, suffix: 29))
            }, progress: { _ in })
        }
        #expect(checks == 2)
        #expect(keys == 5)
        await #expect(throws: SailError.self) {
            try await driver.apply(.key(try Chord("return")), on: monitor, speed: .brisk, guardInput: {
                try bar.check(.submit, current: focus, in: [original], selection: selection(target.utf16.count, suffix: 9))
            }, progress: { _ in })
        }
        #expect(keys == 5)
        #expect(driver.pressedCount == 0)
    }
}
