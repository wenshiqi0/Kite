import SwiftUI

struct ComposerEditor: NSViewRepresentable {
    let text: String
    let onEdit: (String) -> Void
    let onSubmit: () -> Void

    func makeNSView(context: Context) -> ComposerScrollView { ComposerScrollView(frame: .zero) }

    func updateNSView(_ view: ComposerScrollView, context: Context) {
        view.editor.onEdit = onEdit
        view.editor.onSubmit = onSubmit
        view.editor.applyDraft(text)
    }
}

final class ComposerScrollView: NSScrollView {
    let editor = ComposerTextView(placeholder: tr("message_input"))

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        drawsBackground = false
        hasVerticalScroller = true
        autohidesScrollers = true
        automaticallyAdjustsContentInsets = false
        documentView = editor
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let viewport = contentSize
        editor.minSize = NSSize(width: 0, height: viewport.height)
        let size = NSSize(width: viewport.width, height: max(editor.frame.height, viewport.height))
        if editor.frame.size != size { editor.setFrameSize(size) }
    }
}

final class ComposerTextView: NSTextView {
    var onEdit: ((String) -> Void)?
    var onSubmit: (() -> Void)?

    private var placeholder = ""
    private let draftUndoManager = UndoManager()
    private var committedDraft = ""
    private var updatingMarkedText = false
    private var windowObservers: [NSObjectProtocol] = []

    override var undoManager: UndoManager? { draftUndoManager }

    var showsPlaceholder: Bool {
        string.isEmpty && !hasMarkedText() && (window?.isKeyWindow != true || window?.firstResponder !== self)
    }

    convenience init(placeholder: String) {
        self.init(frame: .zero)
        self.placeholder = placeholder
        isRichText = false
        allowsUndo = true
        drawsBackground = false
        isHorizontallyResizable = false
        isVerticallyResizable = true
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        autoresizingMask = [.width]
        self.textContainer?.widthTracksTextView = true
        self.textContainer?.lineFragmentPadding = 0
        textContainerInset = NSSize(width: 6, height: 4)
        font = .systemFont(ofSize: NSFont.systemFontSize)
        textColor = .textColor
        insertionPointColor = .textColor
        setAccessibilityLabel(placeholder)
    }

    deinit { windowObservers.forEach(NotificationCenter.default.removeObserver) }

    func applyDraft(_ draft: String) {
        guard !hasMarkedText(), string != draft else { return }
        committedDraft = draft
        string = draft
        draftUndoManager.removeAllActions()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if showsPlaceholder, let font {
            (placeholder as NSString).draw(at: textContainerOrigin, withAttributes: [
                .font: font, .foregroundColor: NSColor.placeholderTextColor
            ])
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowObservers.forEach(NotificationCenter.default.removeObserver)
        windowObservers.removeAll()
        if let window {
            windowObservers = [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification].map { name in
                NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.needsDisplay = true }
                }
            }
        }
        needsDisplay = true
    }

    override func becomeFirstResponder() -> Bool {
        needsDisplay = true
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        needsDisplay = true
        return super.resignFirstResponder()
    }

    override func didChangeText() {
        super.didChangeText()
        draftDidChange()
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        updatingMarkedText = true
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        updatingMarkedText = false
        needsDisplay = true
    }

    override func unmarkText() {
        super.unmarkText()
        draftDidChange()
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        super.insertText(string, replacementRange: replacementRange)
        draftDidChange()
    }

    private func draftDidChange() {
        needsDisplay = true
        // NSTextView includes marked candidates in its string during conversion.
        guard !updatingMarkedText, !hasMarkedText(), string != committedDraft else { return }
        committedDraft = string
        onEdit?(string)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        handleSubmit(event) || super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if !handleSubmit(event) { super.keyDown(with: event) }
    }

    private func handleSubmit(_ event: NSEvent) -> Bool {
        guard window?.isKeyWindow == true, window?.firstResponder === self, event.type == .keyDown,
              event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
              event.keyCode == 36 || event.keyCode == 76 else { return false }
        if !hasMarkedText(), !event.isARepeat { onSubmit?() }
        return true
    }
}
