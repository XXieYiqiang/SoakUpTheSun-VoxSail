import SwiftUI
import Testing
@testable import VoxSail

@MainActor
struct CommandEditorTests {
    // Compare the same offscreen field with and without its hint. No keyboard
    // layout, saved screenshot or particular system font is required.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXSAIL_TEST_UI"] == "1"),
          arguments: [false, true])
    func composingFromEmpty(floating: Bool) throws {
        _ = NSApplication.shared
        let studio = Studio(preview: true)
        let host = NSHostingView(rootView: CommandBox(studio: studio, voice: studio.voice, floating: floating))
        let frame = NSRect(x: 0, y: 0, width: 440, height: 72)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        host.frame = frame
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        func findEditor(_ view: NSView) -> LineEditor? {
            if let editor = view as? LineEditor { return editor }
            return view.subviews.lazy.compactMap(findEditor).first
        }
        let editor = try #require(findEditor(host))
        #expect(editor.placeholder == "输入指令…")

        func pixels() throws -> Data {
            let rep = try #require(editor.bitmapImageRepForCachingDisplay(in: editor.bounds))
            editor.cacheDisplay(in: editor.bounds, to: rep)
            return try #require(rep.representation(using: .png, properties: [:]))
        }
        func hintVisible() throws -> Bool {
            let prompt = editor.placeholder
            let withHint = try pixels()
            editor.placeholder = ""
            defer { editor.placeholder = prompt }
            return try withHint != pixels()
        }
        func compose(_ pinyin: String) {
            editor.setMarkedText(pinyin, selectedRange: NSRange(location: pinyin.utf16.count, length: 0),
                                 replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        #expect(try hintVisible())
        for pinyin in ["z", "za"] {
            compose(pinyin)
            #expect(editor.hasMarkedText())
            #expect(studio.draft.isEmpty)
            #expect(try !hintVisible())
        }
        compose("")
        editor.unmarkText()
        #expect(try hintVisible())

        editor.placeholder = "补充说明…"
        #expect(editor.accessibilityPlaceholderValue() == "补充说明…")
        compose("za")
        #expect(try !hintVisible())
        editor.insertText("杂", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(studio.draft == "杂")
        #expect(try !hintVisible())
        editor.selectAll(nil)
        editor.deleteBackward(nil)
        #expect(studio.draft.isEmpty)
        #expect(try hintVisible())
    }
}
