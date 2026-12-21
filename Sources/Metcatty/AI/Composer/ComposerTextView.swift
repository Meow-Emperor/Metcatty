// Metcatty — GPL-3.0-or-later.
// Composer text view (docs/ai/spec-appendix-ui.md §6.6): an NSTextView so
// that ⏎ sends, ⇧⏎ / ⌥⏎ insert a newline, Return during IME composition only
// confirms the candidate, and smart quotes / dashes / autocorrect never
// rewrite a command. Grows with its content up to `maxHeight`.
import AppKit
import SwiftUI

struct ComposerTextView: NSViewRepresentable {
    @Binding var text: String
    @Binding var height: CGFloat
    var minHeight: CGFloat = 22
    var maxHeight: CGFloat = 200
    /// Increment to move keyboard focus into the text view.
    var focusToken: Int = 0
    var accessibilityLabel: String = ""
    /// Return without modifiers. Returns true when the text was sent.
    var onSubmit: () -> Void
    /// Esc (no popover in P0): stop the running turn.
    var onEscape: () -> Void = {}
    /// Up / Down while a picker is open. Return true when the key was consumed.
    var onMoveUp: () -> Bool = { false }
    var onMoveDown: () -> Bool = { false }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder

        let textView = SubmitTextView()
        textView.delegate = context.coordinator
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.font = .systemFont(ofSize: NSFont.systemFontSize)
        textView.textColor = .labelColor
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.textContainerInset = NSSize(width: 0, height: 2)
        textView.textContainer?.lineFragmentPadding = 2
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.setAccessibilityLabel(accessibilityLabel)
        textView.string = text
        scroll.documentView = textView
        context.coordinator.textView = textView
        DispatchQueue.main.async { context.coordinator.recalcHeight() }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = context.coordinator.textView else { return }
        if textView.string != text, !textView.hasMarkedText() {
            textView.string = text
            DispatchQueue.main.async { context.coordinator.recalcHeight() }
        }
        if context.coordinator.lastFocusToken != focusToken {
            context.coordinator.lastFocusToken = focusToken
            DispatchQueue.main.async { textView.window?.makeFirstResponder(textView) }
        }
    }

    final class SubmitTextView: NSTextView {}

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ComposerTextView
        weak var textView: NSTextView?
        var lastFocusToken: Int

        init(_ parent: ComposerTextView) {
            self.parent = parent
            lastFocusToken = parent.focusToken
        }

        func textDidChange(_ notification: Notification) {
            guard let textView else { return }
            parent.text = textView.string
            recalcHeight()
        }

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                // IME composition: Return confirms the candidate, never sends.
                if textView.hasMarkedText() { return false }
                let flags = NSApp.currentEvent?.modifierFlags ?? []
                if flags.contains(.shift) || flags.contains(.option) {
                    textView.insertNewlineIgnoringFieldEditor(nil)
                    return true
                }
                parent.onSubmit()
                return true
            case #selector(NSResponder.insertLineBreak(_:)), #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
                textView.insertNewlineIgnoringFieldEditor(nil)
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                if textView.hasMarkedText() { return false }
                parent.onEscape()
                return true
            case #selector(NSResponder.moveUp(_:)):
                // IME composition: up/down belong to the candidate window.
                if textView.hasMarkedText() { return false }
                return parent.onMoveUp()
            case #selector(NSResponder.moveDown(_:)):
                if textView.hasMarkedText() { return false }
                return parent.onMoveDown()
            default:
                return false
            }
        }

        func recalcHeight() {
            guard let textView, let container = textView.textContainer, let layout = textView.layoutManager else { return }
            layout.ensureLayout(for: container)
            let used = layout.usedRect(for: container).height + textView.textContainerInset.height * 2
            let h = min(max(ceil(used), parent.minHeight), parent.maxHeight)
            if abs(parent.height - h) > 0.5 { parent.height = h }
        }
    }
}
