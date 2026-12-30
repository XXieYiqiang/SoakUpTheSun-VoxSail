import SwiftUI

final class LineEditor: NSTextView {
    var send: (() -> Void)?
    var dismiss: (() -> Void)?
    var placeholder = "" {
        didSet {
            guard oldValue != placeholder else { return }
            setAccessibilityPlaceholderValue(placeholder)
            needsDisplay = true
        }
    }

    // IME pre-edit text is visible before the SwiftUI draft changes.
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !hasMarkedText(), let font else { return }
        (placeholder as NSString).draw(at: textContainerOrigin, withAttributes: [
            .font: font, .foregroundColor: NSColor(Color.subtle)
        ])
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        let wasEmpty = self.string.isEmpty
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        // AppKit can invalidate only the new glyphs, leaving the rest of the hint.
        if wasEmpty || self.string.isEmpty { needsDisplay = true }
    }

    override func unmarkText() {
        super.unmarkText()
        if string.isEmpty { needsDisplay = true }
    }

    override func keyDown(with event: NSEvent) {
        if !hasMarkedText() {
            if (event.keyCode == 36 || event.keyCode == 76) && !event.modifierFlags.contains(.shift) {
                if !event.isARepeat { send?() }
                return
            }
            if event.keyCode == 53, let dismiss {
                dismiss()
                return
            }
        }
        super.keyDown(with: event)
    }
    override func paste(_ sender: Any?) { pasteAsPlainText(sender) }
}

/// An AppKit plain text editor keeps IME composition and multiline paste intact.
/// Return submits once, Shift-Return inserts a line break.
struct CommandEditor: NSViewRepresentable {
    @Binding var text: String
    var ticket: Int
    var placeholder: String
    var size: CGFloat = 17
    var onCancel: (() -> Void)?
    var send: () -> Void
    final class Coordinator: NSObject, NSTextViewDelegate {
        var owner: CommandEditor
        var lastTicket = Int.min
        init(_ owner: CommandEditor) { self.owner = owner }
        func textDidChange(_ note: Notification) {
            guard let view = note.object as? NSTextView else { return }
            if owner.text.isEmpty != view.string.isEmpty { view.needsDisplay = true }
            owner.text = view.string
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        let editor = LineEditor(frame: .zero)
        editor.delegate = context.coordinator
        editor.drawsBackground = false
        editor.isRichText = false
        editor.allowsUndo = true
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isHorizontallyResizable = false
        editor.isVerticallyResizable = true
        editor.autoresizingMask = [.width]
        editor.font = .systemFont(ofSize: size)
        editor.textColor = .labelColor
        editor.insertionPointColor = .controlAccentColor
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.minSize = NSSize(width: 0, height: 0)
        editor.textContainer?.containerSize = NSSize(width: 1, height: CGFloat.greatestFiniteMagnitude)
        editor.textContainer?.widthTracksTextView = true
        editor.textContainer?.lineFragmentPadding = 0
        editor.textContainerInset = NSSize(width: 0, height: 0)
        editor.setAccessibilityLabel("指令内容")
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 5
        editor.defaultParagraphStyle = paragraph
        editor.string = text
        scroll.documentView = editor
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.owner = self
        guard let editor = scroll.documentView as? LineEditor else { return }
        editor.placeholder = placeholder
        editor.send = send
        editor.dismiss = onCancel
        if editor.string != text && !editor.hasMarkedText() {
            editor.string = text
            editor.needsDisplay = true
            editor.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
            editor.scrollToEndOfDocument(nil)
        }
        if context.coordinator.lastTicket != ticket {
            context.coordinator.lastTicket = ticket
            if ticket > 0 {
                DispatchQueue.main.async { [weak editor] in
                    guard let editor, let window = editor.window, window.isVisible else { return }
                    window.makeFirstResponder(editor)
                }
            }
        }
    }
}
