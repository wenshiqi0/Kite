import SwiftUI

struct ComposerEditor: NSViewRepresentable {
    let text: String
    let onEdit: (String) -> Void
    let onSubmit: () -> Void
    var keyboardActive = true
    var onFocusChange: ((Bool) -> Void)? = nil

    func makeNSView(context: Context) -> ComposerScrollView { ComposerScrollView(frame: .zero) }

    func updateNSView(_ view: ComposerScrollView, context: Context) {
        view.editor.onEdit = onEdit
        view.editor.onSubmit = onSubmit
        view.onFocusChange = onFocusChange
        view.editor.applyDraft(text)
        view.editor.setKeyboardActive(keyboardActive)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ComposerScrollView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        return CGSize(width: width, height: nsView.draftHeight(for: text, width: width))
    }
}

final class ComposerScrollView: NSScrollView {
    static let minimumEditorHeight: CGFloat = 54
    static let maximumEditorHeight: CGFloat = 108
    let editor = ComposerTextView(placeholder: tr("message_input"))
    var onFocusChange: ((Bool) -> Void)?
    private var measurement: (draft: String, width: CGFloat, height: CGFloat)?
    private var editorFocused = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        drawsBackground = false
        hasVerticalScroller = true
        autohidesScrollers = true
        scrollerKnobStyle = .light
        focusRingType = .none
        automaticallyAdjustsContentInsets = false
        documentView = editor
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: Self.minimumEditorHeight)
    }

    func draftHeight(for draft: String, width: CGFloat) -> CGFloat {
        let inset = editor.textContainerInset
        let lineWidth = max(1, floor(width - 2 * inset.width))
        if let measurement, measurement.width == lineWidth && measurement.draft == draft {
            return measurement.height
        }
        // Only measure enough text for the visible lines. The editor's own TextKit
        // layout keeps the full draft available after the field reaches its cap.
        var head = String(draft.prefix(2_048))
        if head.last?.isNewline == true { head += " " }
        let font = editor.font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let rect = (head as NSString).boundingRect(
            with: NSSize(width: lineWidth, height: Self.maximumEditorHeight),
            options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font]
        )
        let height = min(Self.maximumEditorHeight, max(Self.minimumEditorHeight, ceil(rect.height) + 2 * inset.height))
        measurement = (draft, lineWidth, height)
        return height
    }

    func setEditorFocused(_ focused: Bool) {
        guard editorFocused != focused else { return }
        editorFocused = focused
        onFocusChange?(focused)
    }

    override func layout() {
        super.layout()
        let viewport = contentSize
        editor.minSize = NSSize(width: 0, height: viewport.height)
        let height = editor.textStorage?.length == 0 ? viewport.height : max(editor.frame.height, viewport.height)
        let size = NSSize(width: viewport.width, height: height)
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
    private(set) var keyboardActive = true
    private var windowObservers: [NSObjectProtocol] = []

    override var undoManager: UndoManager? { draftUndoManager }
    override var acceptsFirstResponder: Bool { keyboardActive && super.acceptsFirstResponder }

    var showsPlaceholder: Bool {
        string.isEmpty && !hasMarkedText() && (window?.isKeyWindow != true || window?.firstResponder !== self)
    }

    convenience init(placeholder: String) {
        self.init(frame: .zero)
        self.placeholder = placeholder
        isRichText = false
        allowsUndo = true
        drawsBackground = false
        focusRingType = .none
        isHorizontallyResizable = false
        isVerticallyResizable = true
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        autoresizingMask = [.width]
        self.textContainer?.widthTracksTextView = true
        self.textContainer?.lineFragmentPadding = 0
        textContainerInset = NSSize(width: 14, height: 8)
        font = .systemFont(ofSize: NSFont.systemFontSize)
        textColor = KitePalette.textNS
        insertionPointColor = KitePalette.focusNS
        selectedTextAttributes = [.backgroundColor: KitePalette.selectedNS]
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

    func setKeyboardActive(_ active: Bool) {
        guard keyboardActive != active else { return }
        keyboardActive = active
        guard !active, window?.firstResponder === self else { return }
        // Resigning the native editor can finish an IME edit and publish the draft.
        DispatchQueue.main.async { [weak self] in
            guard let self, !keyboardActive, let window, window.firstResponder === self else { return }
            window.makeFirstResponder(nil)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if showsPlaceholder, let font {
            (placeholder as NSString).draw(at: textContainerOrigin, withAttributes: [
                .font: font, .foregroundColor: KitePalette.mutedNS
            ])
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        if let hit = super.hitTest(point) { return hit }
        guard !isHidden, let superview,
              bounds.contains(convert(point, from: superview)) else { return nil }
        return self
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowObservers.forEach(NotificationCenter.default.removeObserver)
        windowObservers.removeAll()
        if let window {
            windowObservers = [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification].map { name in
                NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.updateFocusAppearance() }
                }
            }
        }
        updateFocusAppearance()
    }

    override func becomeFirstResponder() -> Bool {
        guard keyboardActive else { return false }
        let accepted = super.becomeFirstResponder()
        if accepted { updateFocusAppearance(focused: true) }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        if accepted { updateFocusAppearance(focused: false) }
        return accepted
    }

    private func updateFocusAppearance(focused: Bool? = nil) {
        needsDisplay = true
        (enclosingScrollView as? ComposerScrollView)?.setEditorFocused(
            window?.isKeyWindow == true && (focused ?? (window?.firstResponder === self))
        )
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
        keyboardActive && (handleSubmit(event) || super.performKeyEquivalent(with: event))
    }

    override func keyDown(with event: NSEvent) {
        if !keyboardActive { nextResponder?.keyDown(with: event) }
        else if !handleSubmit(event) { super.keyDown(with: event) }
    }

    private func handleSubmit(_ event: NSEvent) -> Bool {
        guard window?.isKeyWindow == true, window?.firstResponder === self, event.type == .keyDown,
              event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
              event.keyCode == 36 || event.keyCode == 76 else { return false }
        if !hasMarkedText(), !event.isARepeat { onSubmit?() }
        return true
    }
}
