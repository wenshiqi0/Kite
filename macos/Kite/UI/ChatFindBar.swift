import AppKit
import Observation
import SwiftUI

private struct ChatSearchEntriesBox: @unchecked Sendable {
    let entries: [ChatEntry]
}

@MainActor @Observable
final class ChatFindController {
    var isPresented = false
    var query = ""
    var includeTools = false
    var requestsFocus = false
    private(set) var matches: [ChatTranscriptSearchMatch] = []
    private(set) var selectedIndex: Int?
    private(set) var isSearching = false
    private(set) var pendingLoadOlderSearch = false

    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var searchGeneration: UInt64 = 0

    var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var currentMatch: ChatTranscriptSearchMatch? {
        guard let selectedIndex, matches.indices.contains(selectedIndex) else { return nil }
        return matches[selectedIndex]
    }

    var countLabel: String {
        guard !trimmedQuery.isEmpty else { return "" }
        guard !matches.isEmpty else { return chatExtra("find_no_matches") }
        let position = (selectedIndex ?? 0) + 1
        return String(format: chatExtra("find_match_count"), position, matches.count)
    }

    func open() {
        isPresented = true
        requestsFocus = true
    }

    func refocus() {
        isPresented = true
        requestsFocus = true
    }

    func dismiss() {
        cancelSearch()
        isPresented = false
        requestsFocus = false
        query = ""
        matches = []
        selectedIndex = nil
        isSearching = false
        pendingLoadOlderSearch = false
    }

    func reset(clearOptions: Bool = false) {
        dismiss()
        if clearOptions {
            includeTools = false
        }
    }

    func beginLoadOlderAndContinue() {
        pendingLoadOlderSearch = !trimmedQuery.isEmpty
    }

    func finishLoadOlderWithoutNewEntries() {
        pendingLoadOlderSearch = false
    }

    func cancelSearch() {
        searchTask?.cancel()
        searchTask = nil
        searchGeneration &+= 1
        isSearching = false
    }

    func scheduleSearch(
        in entries: [ChatEntry],
        debounceNanoseconds: UInt64 = 120_000_000,
        preserveSelection: Bool = false,
        onNavigate: @escaping @MainActor (ChatEntry.ID) -> Void
    ) {
        searchTask?.cancel()
        searchTask = nil
        searchGeneration &+= 1
        let generation = searchGeneration

        let needle = trimmedQuery
        guard !needle.isEmpty else {
            matches = []
            selectedIndex = nil
            isSearching = false
            pendingLoadOlderSearch = false
            return
        }

        isSearching = true
        let options = ChatTranscriptSearchOptions(includeTools: includeTools)
        let boxed = ChatSearchEntriesBox(entries: entries)
        let previousEntryID = preserveSelection ? currentMatch?.entryID : nil
        let preferNewOlder = pendingLoadOlderSearch
        let previousMatchIDs = preferNewOlder ? Set(matches.map(\.entryID)) : []

        searchTask = Task { @MainActor [weak self] in
            if debounceNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: debounceNanoseconds)
            }
            guard !Task.isCancelled, let self, self.searchGeneration == generation else { return }

            let found = await Task.detached(priority: .userInitiated) {
                ChatTranscriptSearcher.search(
                    query: needle,
                    in: boxed.entries,
                    options: options,
                    checkCancellation: true
                )
            }.value

            guard !Task.isCancelled, self.searchGeneration == generation else { return }
            self.searchTask = nil
            self.isSearching = false
            self.matches = found

            guard !found.isEmpty else {
                self.selectedIndex = nil
                if preferNewOlder {
                    self.pendingLoadOlderSearch = false
                }
                return
            }

            if preferNewOlder {
                self.pendingLoadOlderSearch = false
                if let newOlderIndex = found.firstIndex(where: { !previousMatchIDs.contains($0.entryID) }) {
                    self.selectedIndex = newOlderIndex
                    onNavigate(found[newOlderIndex].entryID)
                    return
                }
            }

            if preserveSelection,
               let previousEntryID,
               let preservedIndex = found.firstIndex(where: { $0.entryID == previousEntryID }) {
                self.selectedIndex = preservedIndex
                return
            }

            self.selectedIndex = 0
            onNavigate(found[0].entryID)
        }
    }

    func step(forward: Bool, onNavigate: (ChatEntry.ID) -> Void) {
        guard let next = ChatTranscriptSearcher.steppedIndex(
            current: selectedIndex,
            count: matches.count,
            forward: forward
        ) else { return }
        selectedIndex = next
        onNavigate(matches[next].entryID)
    }
}

struct ChatFindBar: View {
    @Bindable var controller: ChatFindController
    let keyboardActive: Bool
    let hasOlderHistory: Bool
    let historyLoading: Bool
    let onScheduleSearch: (_ debounce: Bool) -> Void
    let onNavigate: @MainActor (ChatEntry.ID) -> Void
    let onLoadOlderAndContinue: () -> Void
    let onClose: () -> Void

    @State private var editing = false
    @State private var loadOlderHovering = false

    var body: some View {
        let fieldShape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(KitePalette.muted)
                        .accessibilityHidden(true)

                    ChatFindField(
                        text: $controller.query,
                        requestsFocus: controller.requestsFocus,
                        active: keyboardActive,
                        onFocus: { controller.requestsFocus = false },
                        onNext: { controller.step(forward: true, onNavigate: onNavigate) },
                        onPrevious: { controller.step(forward: false, onNavigate: onNavigate) },
                        onClose: onClose,
                        onEditingChange: { editing = $0 }
                    )
                    .frame(maxWidth: .infinity)
                    .frame(height: 18)

                    if controller.isSearching {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(KitePalette.running)
                    } else if !controller.trimmedQuery.isEmpty {
                        Text(controller.countLabel)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(controller.matches.isEmpty ? KitePalette.error : KitePalette.muted)
                            .fixedSize()
                            .accessibilityIdentifier("chat-find-count")
                    }

                    if !controller.query.isEmpty {
                        Button {
                            controller.query = ""
                            controller.requestsFocus = true
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 12, weight: .regular))
                        }
                        .buttonStyle(KiteIconButtonStyle(hitSize: 22, visualSize: 20, cornerRadius: 6))
                        .help(chatExtra("clear_search"))
                        .accessibilityLabel(chatExtra("clear_search"))
                        .accessibilityIdentifier("chat-find-clear")
                    }
                }
                .padding(.leading, 8)
                .padding(.trailing, controller.query.isEmpty ? 8 : 3)
                .frame(height: 28)
                .background(KitePalette.field, in: fieldShape)
                .overlay {
                    fieldShape
                        .strokeBorder(
                            editing ? KitePalette.focus : KitePalette.outline,
                            lineWidth: editing ? 1.5 : 1
                        )
                        .allowsHitTesting(false)
                }

                Button {
                    controller.includeTools.toggle()
                } label: {
                    Image(systemName: "terminal")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(KiteIconButtonStyle(
                    active: controller.includeTools,
                    hitSize: 28,
                    visualSize: 24,
                    cornerRadius: 6
                ))
                .help(chatExtra(controller.includeTools ? "find_include_tools_on" : "find_include_tools_off"))
                .accessibilityLabel(chatExtra("find_include_tools"))
                .accessibilityAddTraits(controller.includeTools ? .isSelected : [])
                .accessibilityIdentifier("chat-find-include-tools")

                Button {
                    controller.step(forward: false, onNavigate: onNavigate)
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(KiteIconButtonStyle(hitSize: 28, visualSize: 24, cornerRadius: 6))
                .disabled(controller.matches.isEmpty)
                .keyboardShortcut(keyboardActive ? KeyboardShortcut("g", modifiers: [.command, .shift]) : nil)
                .help(chatExtra("find_previous_shortcut"))
                .accessibilityLabel(chatExtra("find_previous"))
                .accessibilityIdentifier("chat-find-previous")

                Button {
                    controller.step(forward: true, onNavigate: onNavigate)
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(KiteIconButtonStyle(hitSize: 28, visualSize: 24, cornerRadius: 6))
                .disabled(controller.matches.isEmpty)
                .keyboardShortcut(keyboardActive ? KeyboardShortcut("g", modifiers: .command) : nil)
                .help(chatExtra("find_next_shortcut"))
                .accessibilityLabel(chatExtra("find_next"))
                .accessibilityIdentifier("chat-find-next")

                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(KiteIconButtonStyle(hitSize: 28, visualSize: 24, cornerRadius: 6))
                .help(chatExtra("find_close_shortcut"))
                .accessibilityLabel(chatExtra("find_close"))
                .accessibilityIdentifier("chat-find-close")
            }

            if hasOlderHistory {
                HStack(spacing: 8) {
                    Label(chatExtra("find_loaded_only"), systemImage: "clock.arrow.circlepath")
                        .font(.caption)
                        .foregroundStyle(KitePalette.muted)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    if historyLoading {
                        HStack(spacing: 5) {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(KitePalette.running)
                            Text(chatExtra("find_loading_older"))
                                .font(.caption)
                                .foregroundStyle(KitePalette.muted)
                                .lineLimit(1)
                        }
                    } else {
                        Button(action: onLoadOlderAndContinue) {
                            Text(chatExtra("find_load_older_and_continue"))
                                .font(.caption.weight(.medium))
                                .foregroundStyle(KitePalette.link)
                                .lineLimit(1)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(
                                    loadOlderHovering ? KitePalette.selected : KitePalette.field,
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                )
                                .overlay {
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(KitePalette.line, lineWidth: 1)
                                        .allowsHitTesting(false)
                                }
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .focusEffectDisabled()
                        .onHover { loadOlderHovering = $0 }
                        .accessibilityIdentifier("chat-find-load-older")
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(KitePalette.surface)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(KitePalette.line)
                .frame(height: 1)
                .allowsHitTesting(false)
        }
        .background {
            // Re-pressing ⇧⌘F while the bar is already open refocuses the input field.
            Button("") {
                controller.refocus()
            }
            .labelsHidden()
            .opacity(0)
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .keyboardShortcut(keyboardActive ? KeyboardShortcut("f", modifiers: [.command, .shift]) : nil)
        }
        .onChange(of: controller.query) { _, _ in
            onScheduleSearch(true)
        }
        .onChange(of: controller.includeTools) { _, _ in
            onScheduleSearch(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-find-bar")
    }
}

struct ChatFindTriggerButton: View {
    let keyboardActive: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        Button(action: action) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(hovering ? KitePalette.text : KitePalette.muted)
                .frame(width: 28, height: 28)
                .background(hovering ? KitePalette.surfaceHover : KitePalette.surface, in: shape)
                .overlay {
                    shape
                        .strokeBorder(hovering ? KitePalette.outline : KitePalette.line, lineWidth: 1)
                        .allowsHitTesting(false)
                }
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .onHover { hovering = $0 }
        .keyboardShortcut(keyboardActive ? KeyboardShortcut("f", modifiers: [.command, .shift]) : nil)
        .help(chatExtra("find_open_shortcut"))
        .accessibilityLabel(chatExtra("find_open_button"))
        .accessibilityIdentifier("chat-open-find")
    }
}

private struct ChatFindField: NSViewRepresentable {
    @Binding var text: String
    let requestsFocus: Bool
    let active: Bool
    let onFocus: () -> Void
    let onNext: () -> Void
    let onPrevious: () -> Void
    let onClose: () -> Void
    var onEditingChange: ((Bool) -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> FindTextField {
        let field = FindTextField(frame: .zero)
        field.delegate = context.coordinator
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13)
        field.textColor = KitePalette.textNS
        field.placeholderAttributedString = NSAttributedString(
            string: chatExtra("find_placeholder"),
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
        field.setAccessibilityLabel(chatExtra("find_placeholder"))
        field.setAccessibilityIdentifier("chat-find-input")
        field.onFocusChange = { [weak coordinator = context.coordinator] editing in
            coordinator?.setEditing(editing)
        }
        return field
    }

    func updateNSView(_ field: FindTextField, context: Context) {
        let coordinator = context.coordinator
        coordinator.field = self
        field.isEnabled = active

        if !active {
            if let window = field.window,
               let editor = field.currentEditor(),
               window.firstResponder === editor {
                DispatchQueue.main.async { [weak window, weak field] in
                    guard let window, let field, !field.isEnabled,
                          let editor = field.currentEditor(),
                          window.firstResponder === editor else { return }
                    window.makeFirstResponder(nil)
                }
            }
            return
        }

        if let editor = field.currentEditor() as? NSTextView {
            coordinator.configureEditor(editor)
            if !editor.hasMarkedText(), editor.string != text {
                editor.string = text
            }
        } else if field.stringValue != text {
            field.stringValue = text
        }

        if requestsFocus {
            DispatchQueue.main.async { [weak field, weak coordinator] in
                guard let field, let coordinator,
                      coordinator.field.active, coordinator.field.requestsFocus,
                      let window = field.window, window.attachedSheet == nil else { return }
                let alreadyFocused = field.currentEditor() != nil
                if alreadyFocused || window.makeFirstResponder(field) {
                    let editor = field.currentEditor() as? NSTextView
                    coordinator.configureEditor(editor)
                    if let editor, !editor.hasMarkedText(), !editor.string.isEmpty {
                        editor.selectAll(nil)
                    }
                    coordinator.setEditing(editor != nil)
                    coordinator.field.onFocus()
                }
            }
        }
    }

    final class FindTextField: NSTextField {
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
        var field: ChatFindField
        private var editing = false

        init(_ field: ChatFindField) {
            self.field = field
        }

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
            guard field.active,
                  let control = notification.object as? NSTextField,
                  let editor = control.currentEditor() as? NSTextView,
                  !editor.hasMarkedText() else { return }
            field.text = editor.string
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard field.active,
                  control.window?.firstResponder === textView,
                  !textView.hasMarkedText() else { return false }
            let modifiers = control.window?.currentEvent?.modifierFlags ?? []
            if commandSelector == #selector(NSResponder.insertNewline(_:))
                || commandSelector == #selector(NSResponder.insertLineBreak(_:)) {
                guard modifiers.intersection([.command, .control, .option]).isEmpty else { return false }
                if modifiers.contains(.shift) {
                    field.onPrevious()
                } else {
                    field.onNext()
                }
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                guard modifiers.intersection([.command, .control, .option, .shift]).isEmpty else { return false }
                field.onClose()
                return true
            }
            return false
        }
    }
}
