import SwiftUI

struct PanelSearchField: NSViewRepresentable {
    @Binding var text: String
    let requestsFocus: Bool
    let active: Bool
    let onFocus: () -> Void
    let onMoveToResults: () -> Bool
    let onClose: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(frame: .zero)
        field.delegate = context.coordinator
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.font = .systemFont(ofSize: 13)
        field.textColor = .labelColor
        field.placeholderString = tr("session_island_search")
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingTail
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setAccessibilityLabel(tr("search_sessions"))
        field.setAccessibilityIdentifier("workspace-session-search")
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        let coordinator = context.coordinator
        coordinator.field = self
        field.isEnabled = active
        if field.currentEditor() == nil, field.stringValue != text { field.stringValue = text }
        if active && requestsFocus {
            DispatchQueue.main.async { [weak field, weak coordinator] in
                guard let field, let coordinator, coordinator.field.active, coordinator.field.requestsFocus,
                      let window = field.window, window.attachedSheet == nil else { return }
                if field.currentEditor() != nil || window.makeFirstResponder(field) {
                    coordinator.field.onFocus()
                }
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var field: PanelSearchField

        init(_ field: PanelSearchField) { self.field = field }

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

struct PanelInboxBackButton: NSViewRepresentable {
    let label: String
    let enabled: Bool
    let autoFocus: Bool
    var identifier = "workspace-inbox-back"
    let close: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> BackButton {
        let button = BackButton(frame: .zero)
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .semibold))
        button.contentTintColor = .secondaryLabelColor
        button.keyEquivalentModifierMask = []
        button.target = context.coordinator
        button.action = #selector(Coordinator.performClose)
        button.setAccessibilityIdentifier(identifier)
        return button
    }

    func updateNSView(_ button: BackButton, context: Context) {
        context.coordinator.close = close
        button.isEnabled = enabled
        button.autoFocus = autoFocus
        button.keyEquivalent = autoFocus && enabled ? "\u{1b}" : ""
        button.toolTip = label
        button.setAccessibilityLabel(label)
        button.focusOnEntry()
    }

    @MainActor
    final class Coordinator: NSObject {
        var close: (() -> Void)?

        @objc func performClose() { close?() }
    }

    final class BackButton: NSButton {
        var autoFocus = false
        private var receivedEntryFocus = false

        override var acceptsFirstResponder: Bool { isEnabled }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard autoFocus, isEnabled, (window?.firstResponder as? NSTextView)?.hasMarkedText() != true else { return false }
            return super.performKeyEquivalent(with: event)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { receivedEntryFocus = false }
            focusOnEntry()
        }

        func focusOnEntry() {
            if !autoFocus || !isEnabled {
                receivedEntryFocus = false
                return
            }
            guard !receivedEntryFocus, window != nil else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, autoFocus, isEnabled, !receivedEntryFocus, let window, window.attachedSheet == nil else { return }
                receivedEntryFocus = window.makeFirstResponder(self)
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
