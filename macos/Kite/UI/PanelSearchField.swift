import AppKit
import SwiftUI

struct PanelSearchField: NSViewRepresentable {
    @Binding var text: String
    let requestsFocus: Bool
    let active: Bool
    let onFocus: () -> Void
    let onMoveToResults: () -> Bool
    let onClose: () -> Void
    var onEditingChange: ((Bool) -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> SearchTextField {
        let field = SearchTextField(frame: .zero)
        field.delegate = context.coordinator
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13)
        field.textColor = KitePalette.textNS
        field.placeholderAttributedString = NSAttributedString(
            string: tr("session_island_search"),
            attributes: [
                .foregroundColor: KitePalette.mutedNS,
                .font: NSFont.systemFont(ofSize: 13)
            ]
        )
        field.usesSingleLineMode = true
        field.cell?.usesSingleLineMode = true
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.lineBreakMode = .byTruncatingTail
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setAccessibilityLabel(tr("search_sessions"))
        field.setAccessibilityIdentifier("workspace-session-search")
        field.onFocusChange = { [weak coordinator = context.coordinator] editing in
            coordinator?.setEditing(editing)
        }
        return field
    }

    func updateNSView(_ field: SearchTextField, context: Context) {
        let coordinator = context.coordinator
        coordinator.field = self
        field.isEnabled = active
        if let editor = field.currentEditor() as? NSTextView {
            coordinator.configureEditor(editor)
            if !editor.hasMarkedText(), editor.string != text {
                editor.string = text
            }
        } else if field.stringValue != text {
            field.stringValue = text
        }
        if active && requestsFocus {
            DispatchQueue.main.async { [weak field, weak coordinator] in
                guard let field, let coordinator, coordinator.field.active, coordinator.field.requestsFocus,
                      let window = field.window, window.attachedSheet == nil else { return }
                if field.currentEditor() != nil || window.makeFirstResponder(field) {
                    coordinator.configureEditor(field.currentEditor() as? NSTextView)
                    coordinator.setEditing(field.currentEditor() != nil)
                    coordinator.field.onFocus()
                }
            }
        }
    }

    final class SearchTextField: NSTextField {
        var onFocusChange: ((Bool) -> Void)?

        override func becomeFirstResponder() -> Bool {
            let accepted = super.becomeFirstResponder()
            if accepted {
                if let editor = currentEditor() as? NSTextView {
                    editor.drawsBackground = false
                    editor.backgroundColor = .clear
                    editor.insertionPointColor = KitePalette.focusNS
                    editor.selectedTextAttributes = [.backgroundColor: KitePalette.selectedNS]
                }
                onFocusChange?(true)
            }
            return accepted
        }

        override func textDidEndEditing(_ notification: Notification) {
            super.textDidEndEditing(notification)
            onFocusChange?(false)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var field: PanelSearchField
        private var editing = false

        init(_ field: PanelSearchField) { self.field = field }

        func configureEditor(_ editor: NSTextView?) {
            guard let editor else { return }
            editor.drawsBackground = false
            editor.backgroundColor = .clear
            editor.insertionPointColor = KitePalette.focusNS
            editor.selectedTextAttributes = [.backgroundColor: KitePalette.selectedNS]
        }

        func setEditing(_ newValue: Bool) {
            guard editing != newValue else { return }
            editing = newValue
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.field.onEditingChange?(self.editing)
            }
        }

        func controlTextDidBeginEditing(_ notification: Notification) {
            guard let control = notification.object as? NSTextField else { return }
            configureEditor(control.currentEditor() as? NSTextView)
            setEditing(true)
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            setEditing(false)
        }

        func controlTextDidChange(_ notification: Notification) {
            guard field.active, let control = notification.object as? NSTextField,
                  let editor = control.currentEditor() as? NSTextView, !editor.hasMarkedText() else { return }
            field.text = editor.string
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard field.active, control.window?.firstResponder === textView, !textView.hasMarkedText() else { return false }
            let modifiers = control.window?.currentEvent?.modifierFlags ?? []
            guard modifiers.intersection([.command, .control, .option, .shift]).isEmpty else { return false }
            if commandSelector == #selector(NSResponder.moveDown(_:)) {
                return field.onMoveToResults()
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                field.onClose()
                return true
            }
            return false
        }
    }
}

struct PanelInboxBackButton: View {
    let label: String
    let enabled: Bool
    let autoFocus: Bool
    let identifier: String
    let close: () -> Void

    @Environment(\.isEnabled) private var environmentEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false
    @State private var keyboardFocused = false

    init(
        label: String,
        enabled: Bool,
        autoFocus: Bool,
        identifier: String = "workspace-inbox-back",
        close: @escaping () -> Void
    ) {
        self.label = label
        self.enabled = enabled
        self.autoFocus = autoFocus
        self.identifier = identifier
        self.close = close
    }

    @MainActor
    static func deactivateActiveBackButton() {
        for window in NSApp.windows {
            if let button = window.firstResponder as? PanelInboxBackButtonRepresentable.BackButton {
                button.deactivateImmediately()
            }
        }
    }

    var body: some View {
        let effectiveEnabled = enabled && environmentEnabled
        let pillShape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        PanelInboxBackButtonRepresentable(
            label: label,
            enabled: effectiveEnabled,
            autoFocus: autoFocus && effectiveEnabled,
            identifier: identifier,
            hovering: hovering && effectiveEnabled,
            close: close,
            onKeyboardFocusChange: { keyboardFocused = $0 }
        )
        .background {
            pillShape
                .fill(hovering && effectiveEnabled ? KitePalette.iconHover : .clear)
                .frame(width: 28, height: 28)
                .kiteFocusRing(active: keyboardFocused && effectiveEnabled, cornerRadius: 8, lineWidth: 1.5)
                .allowsHitTesting(false)
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
        .onHover { hovering = effectiveEnabled && $0 }
    }
}

fileprivate struct PanelInboxBackButtonRepresentable: NSViewRepresentable {
    let label: String
    let enabled: Bool
    let autoFocus: Bool
    let identifier: String
    let hovering: Bool
    let close: () -> Void
    let onKeyboardFocusChange: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> BackButton {
        let button = BackButton(frame: .zero)
        button.isBordered = false
        button.focusRingType = .none
        button.imagePosition = .imageOnly
        button.image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .semibold))
        button.contentTintColor = KitePalette.mutedNS
        button.keyEquivalentModifierMask = []
        button.target = context.coordinator
        button.action = #selector(Coordinator.performClose(_:))
        button.setAccessibilityIdentifier(identifier)
        button.onKeyboardFocusChange = { [weak coordinator = context.coordinator] focused in
            coordinator?.reportKeyboardFocus(focused)
        }
        return button
    }

    func updateNSView(_ button: BackButton, context: Context) {
        let effectiveEnabled = !button.deactivatedForClose && enabled && context.environment.isEnabled
        context.coordinator.close = close
        context.coordinator.onKeyboardFocusChange = onKeyboardFocusChange
        button.isEnabled = effectiveEnabled
        button.autoFocus = autoFocus && effectiveEnabled
        button.keyEquivalent = autoFocus && effectiveEnabled ? "\u{1b}" : ""
        button.toolTip = label
        button.setAccessibilityLabel(label)
        button.contentTintColor = hovering && effectiveEnabled ? KitePalette.textNS : KitePalette.mutedNS
        button.alphaValue = effectiveEnabled ? 1.0 : 0.45
        if !effectiveEnabled {
            button.resetEntryFocus()
            if let window = button.window, window.firstResponder === button {
                DispatchQueue.main.async { [weak button] in
                    guard let button, !button.isEnabled, let window = button.window,
                          window.firstResponder === button else { return }
                    window.makeFirstResponder(nil)
                }
            }
        } else {
            button.focusOnEntry()
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        var close: (() -> Void)?
        var onKeyboardFocusChange: ((Bool) -> Void)?
        private var keyboardFocused = false

        @objc func performClose(_ sender: Any?) {
            if let button = sender as? BackButton {
                button.deactivateImmediately()
            }
            close?()
        }

        func reportKeyboardFocus(_ focused: Bool) {
            guard keyboardFocused != focused else { return }
            keyboardFocused = focused
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.onKeyboardFocusChange?(self.keyboardFocused)
            }
        }
    }

    final class BackButton: NSButton {
        var autoFocus = false
        var onKeyboardFocusChange: ((Bool) -> Void)?
        private(set) var deactivatedForClose = false
        private var receivedEntryFocus = false
        private var applyingAutoFocus = false

        override var acceptsFirstResponder: Bool { isEnabled && !deactivatedForClose }

        override func becomeFirstResponder() -> Bool {
            let accepted = super.becomeFirstResponder()
            if accepted {
                let fromKeyboard = !applyingAutoFocus && NSApp.currentEvent?.type == .keyDown
                onKeyboardFocusChange?(fromKeyboard)
            }
            return accepted
        }

        override func resignFirstResponder() -> Bool {
            let resigned = super.resignFirstResponder()
            if resigned {
                onKeyboardFocusChange?(false)
            }
            return resigned
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard autoFocus, isEnabled, (window?.firstResponder as? NSTextView)?.hasMarkedText() != true else { return false }
            return super.performKeyEquivalent(with: event)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                deactivatedForClose = false
                receivedEntryFocus = false
                onKeyboardFocusChange?(false)
            }
            focusOnEntry()
        }

        func resetEntryFocus() {
            receivedEntryFocus = false
            onKeyboardFocusChange?(false)
        }

        func deactivateImmediately() {
            deactivatedForClose = true
            isEnabled = false
            autoFocus = false
            keyEquivalent = ""
            receivedEntryFocus = false
            onKeyboardFocusChange?(false)
            if let window, window.firstResponder === self {
                window.makeFirstResponder(nil)
            }
        }

        func focusOnEntry() {
            if deactivatedForClose || !autoFocus || !isEnabled {
                receivedEntryFocus = false
                return
            }
            guard !receivedEntryFocus, window != nil else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, !deactivatedForClose, autoFocus, isEnabled, !receivedEntryFocus, let window, window.attachedSheet == nil else { return }
                applyingAutoFocus = true
                receivedEntryFocus = window.makeFirstResponder(self)
                applyingAutoFocus = false
            }
        }

        override func keyDown(with event: NSEvent) {
            if autoFocus, isEnabled, event.charactersIgnoringModifiers == keyEquivalent,
               event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
                performClick(nil)
            } else {
                super.keyDown(with: event)
            }
        }
    }
}
