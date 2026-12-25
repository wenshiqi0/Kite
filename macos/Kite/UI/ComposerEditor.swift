import SwiftUI

struct ComposerEditor: NSViewRepresentable {
    let text: String
    let onEdit: (String) -> Void
    let onSubmit: () -> Void
    var keyboardActive = true
    var onFocusChange: ((Bool) -> Void)? = nil
    var controller: ComposerEditorController? = nil
    var onSelectionChange: ((String, NSRange, Bool) -> Void)? = nil
    var onSkillKeyDown: ((NSEvent) -> Bool)? = nil
    var onSkillCancel: (() -> Bool)? = nil
    var onBackspaceAtStart: (() -> Bool)? = nil

    func makeNSView(context: Context) -> ComposerScrollView { ComposerScrollView(frame: .zero) }

    func updateNSView(_ view: ComposerScrollView, context: Context) {
        controller?.textView = view.editor
        view.editor.onEdit = onEdit
        view.editor.onSubmit = onSubmit
        view.editor.onSelectionChange = onSelectionChange
        view.editor.onSkillKeyDown = onSkillKeyDown
        view.editor.onSkillCancel = onSkillCancel
        view.editor.onBackspaceAtStart = onBackspaceAtStart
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
    var onSelectionChange: ((String, NSRange, Bool) -> Void)?
    var onSkillKeyDown: ((NSEvent) -> Bool)?
    var onSkillCancel: (() -> Bool)?
    var onBackspaceAtStart: (() -> Bool)?

    private var placeholder = ""
    private let draftUndoManager = UndoManager()
    private var committedDraft = ""
    private var updatingMarkedText = false
    private var suppressingSelectionCallback = false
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

    func applyDraft(_ draft: String, selection: NSRange? = nil) {
        guard !hasMarkedText() else { return }
        let changedText = string != draft
        guard changedText || selection != nil else { return }
        suppressingSelectionCallback = true
        defer { suppressingSelectionCallback = false }
        if changedText {
            committedDraft = draft
            string = draft
            draftUndoManager.removeAllActions()
        }
        if let selection {
            let maxLoc = (string as NSString).length
            let loc = max(0, min(selection.location, maxLoc))
            let len = max(0, min(selection.length, maxLoc - loc))
            setSelectedRange(NSRange(location: loc, length: len))
        }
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

    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting stillSelectingFlag: Bool) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelectingFlag)
        guard !suppressingSelectionCallback, !updatingMarkedText else { return }
        onSelectionChange?(string, selectedRange(), hasMarkedText())
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        updatingMarkedText = true
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        updatingMarkedText = false
        needsDisplay = true
        onSelectionChange?(self.string, self.selectedRange(), hasMarkedText())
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
        guard !updatingMarkedText, !hasMarkedText() else { return }
        if string != committedDraft {
            committedDraft = string
            onEdit?(string)
        }
        onSelectionChange?(string, selectedRange(), false)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard keyboardActive else { return false }
        if handleSubmit(event) { return true }
        if !hasMarkedText(),
           window?.isKeyWindow == true,
           window?.firstResponder === self,
           event.type == .keyDown,
           event.keyCode == 53,
           onSkillCancel?() == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if !keyboardActive {
            nextResponder?.keyDown(with: event)
            return
        }
        if handleSubmit(event) { return }
        if !hasMarkedText(), onSkillKeyDown?(event) == true { return }
        if !hasMarkedText(), handleBackspaceAtStart(event) { return }
        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        if keyboardActive, !hasMarkedText(), onSkillCancel?() == true { return }
        super.cancelOperation(sender)
    }

    private func handleBackspaceAtStart(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown,
              event.keyCode == 51,
              !event.isARepeat,
              event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
              selectedRange() == NSRange(location: 0, length: 0) else { return false }
        return onBackspaceAtStart?() == true
    }

    private func handleSubmit(_ event: NSEvent) -> Bool {
        guard window?.isKeyWindow == true, window?.firstResponder === self, event.type == .keyDown,
              event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
              event.keyCode == 36 || event.keyCode == 76 else { return false }
        if !hasMarkedText(), !event.isARepeat { onSubmit?() }
        return true
    }
}
