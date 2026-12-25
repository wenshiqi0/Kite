import AppKit
import Observation
import SwiftUI

private struct ChatSearchEntriesBox: @unchecked Sendable {
    let entries: [ChatEntry]
}

enum ChatFindRefreshMode: Equatable {
    case userInitiated
    case passive
}

struct ChatFindContinueIntent: Equatable, Sendable {
    let context: String
    let query: String
    let includeTools: Bool
    let requestGeneration: UInt64
    let baseVersion: ChatTimelineVersion
}

enum ChatFindLoadOlderOutcome: Equatable, Sendable {
    case failed
    case disconnected
    case noProgress
}

@MainActor @Observable
final class ChatFindController {
    var isPresented = false
    var query = "" {
        didSet {
            if let intent = continueIntent, intent.query != trimmedQuery {
                cancelLoadOlderContinue()
            }
        }
    }
    var includeTools = false {
        didSet {
            if let intent = continueIntent, intent.includeTools != includeTools {
                cancelLoadOlderContinue()
            }
        }
    }
    var requestsFocus = false
    private(set) var matches: [ChatTranscriptSearchMatch] = []
    private(set) var selectedIndex: Int?
    private(set) var isSearching = false
    private(set) var appliedQuery = ""
    private(set) var appliedIncludeTools = false
    private(set) var continueIntent: ChatFindContinueIntent?

    var pendingLoadOlderSearch: Bool { continueIntent != nil }
    var pendingContinueBaseVersion: ChatTimelineVersion? { continueIntent?.baseVersion }

    /// Optional test hook allowing deterministic suspension/cancellation testing of search commits.
    @ObservationIgnored var searchExecutor: (@MainActor (
        _ query: String,
        _ entries: [ChatEntry],
        _ options: ChatTranscriptSearchOptions
    ) async -> [ChatTranscriptSearchMatch])?

    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var continueSettleTask: Task<Void, Never>?
    @ObservationIgnored private var searchGeneration: UInt64 = 0
    @ObservationIgnored private var navigationGeneration: UInt64 = 0
    @ObservationIgnored private var continueRequestGeneration: UInt64 = 0
    @ObservationIgnored private var inFlightContinueRequestGeneration: UInt64?
    @ObservationIgnored private var queuedPassiveEntries: [ChatEntry]?
    @ObservationIgnored private var queuedPassiveChange: ChatTimelineChange?
    @ObservationIgnored private var queuedPassiveNavigate: (@MainActor (ChatEntry.ID) -> Void)?

    var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var currentMatch: ChatTranscriptSearchMatch? {
        guard let selectedIndex, matches.indices.contains(selectedIndex) else { return nil }
        return matches[selectedIndex]
    }

    /// True only when current `matches` correspond to the active `trimmedQuery` and `includeTools`.
    /// Disables stale result stepping during query-change debounce or option transitions (N2).
    var canStepMatches: Bool {
        !matches.isEmpty
            && !trimmedQuery.isEmpty
            && appliedQuery == trimmedQuery
            && appliedIncludeTools == includeTools
    }

    func canLoadOlderAndContinue(hasOlderHistory: Bool, historyLoading: Bool) -> Bool {
        hasOlderHistory && !historyLoading && !trimmedQuery.isEmpty && continueIntent == nil
    }

    var countLabel: String {
        guard !trimmedQuery.isEmpty else { return "" }
        guard appliedQuery == trimmedQuery && appliedIncludeTools == includeTools else { return "" }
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
        cancelLoadOlderContinue()
        isPresented = false
        requestsFocus = false
        query = ""
        matches = []
        selectedIndex = nil
        appliedQuery = ""
        appliedIncludeTools = includeTools
        isSearching = false
    }

    func reset(clearOptions: Bool = false) {
        dismiss()
        if clearOptions {
            includeTools = false
            appliedIncludeTools = false
        }
    }

    /// Starts an explicit single-page "Load older & continue" operation bound to the exact
    /// `(context, query, includeTools, requestGeneration, baseVersion)`. Rejects blank queries
    /// and duplicate in-flight continue requests.
    @discardableResult
    func beginLoadOlderAndContinue(
        context: String,
        baseVersion: ChatTimelineVersion
    ) -> ChatFindContinueIntent? {
        let needle = trimmedQuery
        guard !context.isEmpty, !needle.isEmpty, continueIntent == nil else {
            return nil
        }
        continueSettleTask?.cancel()
        continueSettleTask = nil
        continueRequestGeneration &+= 1
        let intent = ChatFindContinueIntent(
            context: context,
            query: needle,
            includeTools: includeTools,
            requestGeneration: continueRequestGeneration,
            baseVersion: baseVersion
        )
        continueIntent = intent
        return intent
    }

    func cancelLoadOlderContinue() {
        continueSettleTask?.cancel()
        continueSettleTask = nil
        inFlightContinueRequestGeneration = nil
        continueIntent = nil
    }

    /// Records a user-initiated manual navigation (match step, turn-rail selection, or direct jump)
    /// so any pending or in-flight continue-search/auto-navigation degrades into a passive refresh
    /// that updates results and counts without overriding the user's newer navigation target.
    func noteManualNavigation() {
        navigationGeneration &+= 1
        cancelLoadOlderContinue()
    }

    func handleTimelineReset() {
        cancelLoadOlderContinue()
    }

    func finishLoadOlder(requestGeneration: UInt64, outcome: ChatFindLoadOlderOutcome) {
        guard continueIntent?.requestGeneration == requestGeneration else { return }
        switch outcome {
        case .failed, .disconnected, .noProgress:
            cancelLoadOlderContinue()
        }
    }

    /// Called when page-loading status finishes while waiting for the corresponding timeline delta.
    /// Keeps the intent alive briefly when status arrives ahead of the prepended body, and clears
    /// it automatically if no prepended page lands within `graceNanoseconds`.
    func noteLoadOlderStatusCompleted(
        requestGeneration: UInt64,
        currentChange: ChatTimelineChange?,
        graceNanoseconds: UInt64 = 250_000_000
    ) {
        guard let intent = continueIntent, intent.requestGeneration == requestGeneration else { return }
        if let currentChange {
            if currentChange.reset || currentChange.to.context != intent.context {
                cancelLoadOlderContinue()
                return
            }
            if !currentChange.prepended.isEmpty {
                return
            }
        }
        guard graceNanoseconds > 0 else {
            cancelLoadOlderContinue()
            return
        }
        continueSettleTask?.cancel()
        continueSettleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: graceNanoseconds)
            guard !Task.isCancelled, let self,
                  self.continueIntent?.requestGeneration == requestGeneration else { return }
            self.cancelLoadOlderContinue()
        }
    }

    func cancelSearch() {
        searchTask?.cancel()
        searchTask = nil
        inFlightContinueRequestGeneration = nil
        queuedPassiveEntries = nil
        queuedPassiveChange = nil
        queuedPassiveNavigate = nil
        searchGeneration &+= 1
        isSearching = false
    }

    func scheduleSearch(
        in entries: [ChatEntry],
        debounceNanoseconds: UInt64 = 120_000_000,
        preserveSelection: Bool = false,
        mode: ChatFindRefreshMode? = nil,
        timelineChange: ChatTimelineChange? = nil,
        onNavigate: @escaping @MainActor (ChatEntry.ID) -> Void
    ) {
        let effectiveMode = mode ?? (preserveSelection ? .passive : .userInitiated)
        let needle = trimmedQuery
        guard !needle.isEmpty else {
            cancelSearch()
            cancelLoadOlderContinue()
            matches = []
            selectedIndex = nil
            appliedQuery = ""
            appliedIncludeTools = includeTools
            return
        }

        if effectiveMode == .userInitiated {
            cancelLoadOlderContinue()
        } else if let intent = continueIntent {
            if intent.query != needle || intent.includeTools != includeTools {
                cancelLoadOlderContinue()
            } else if let timelineChange,
                      timelineChange.reset || timelineChange.to.context != intent.context {
                cancelLoadOlderContinue()
            }
        }

        let matchingContinueIntent: ChatFindContinueIntent?
        if let intent = continueIntent,
           let timelineChange,
           !timelineChange.reset,
           timelineChange.to.context == intent.context,
           intent.query == needle,
           intent.includeTools == includeTools,
           !timelineChange.prepended.isEmpty {
            matchingContinueIntent = intent
        } else {
            matchingContinueIntent = nil
        }

        // Coalesce passive transcript updates while a search is already in flight so rapid streaming
        // deltas neither starve a user-initiated query nor restart an already-running continue scan.
        let olderPageArrivedNow = matchingContinueIntent != nil
            && inFlightContinueRequestGeneration != matchingContinueIntent?.requestGeneration
        if effectiveMode == .passive, searchTask != nil, !olderPageArrivedNow {
            queuedPassiveEntries = entries
            queuedPassiveChange = timelineChange
            queuedPassiveNavigate = onNavigate
            return
        }

        searchTask?.cancel()
        searchTask = nil
        inFlightContinueRequestGeneration = matchingContinueIntent?.requestGeneration
        queuedPassiveEntries = nil
        queuedPassiveChange = nil
        queuedPassiveNavigate = nil
        searchGeneration &+= 1
        let generation = searchGeneration
        let capturedNavigationGeneration = navigationGeneration

        isSearching = true
        let options = ChatTranscriptSearchOptions(includeTools: includeTools)
        let boxed = ChatSearchEntriesBox(entries: entries)
        let effectiveDebounce: UInt64 = effectiveMode == .userInitiated ? debounceNanoseconds : 0
        let executor = searchExecutor
        let prependedForIntent = matchingContinueIntent != nil ? timelineChange?.prepended : nil

        searchTask = Task { @MainActor [weak self] in
            if effectiveDebounce > 0 {
                try? await Task.sleep(nanoseconds: effectiveDebounce)
            }
            guard !Task.isCancelled, let self, self.searchGeneration == generation else { return }

            let found: [ChatTranscriptSearchMatch]
            if let executor {
                found = await executor(needle, boxed.entries, options)
            } else {
                let worker = Task.detached(priority: .userInitiated) {
                    ChatTranscriptSearcher.search(
                        query: needle,
                        in: boxed.entries,
                        options: options,
                        checkCancellation: true
                    )
                }
                found = await withTaskCancellationHandler {
                    await worker.value
                } onCancel: {
                    worker.cancel()
                }
            }

            guard !Task.isCancelled, self.searchGeneration == generation else { return }

            // Re-read the live selected entry ID at commit time (N2) so any manual `step`
            // performed while the scan was in flight is preserved rather than overwritten.
            let liveSelectedEntryID: ChatEntry.ID? = (self.appliedQuery == needle && self.appliedIncludeTools == options.includeTools)
                ? self.currentMatch?.entryID
                : nil

            self.searchTask = nil
            self.inFlightContinueRequestGeneration = nil
            self.isSearching = false
            self.appliedQuery = needle
            self.appliedIncludeTools = options.includeTools
            self.matches = found

            let navigationUnchanged = self.navigationGeneration == capturedNavigationGeneration
            let consumedPrepended: [String: ChatEntry.ID]?
            if let intent = matchingContinueIntent,
               self.continueIntent == intent,
               navigationUnchanged,
               let prependedForIntent,
               !prependedForIntent.isEmpty {
                self.cancelLoadOlderContinue()
                consumedPrepended = prependedForIntent
            } else {
                if let intent = matchingContinueIntent, self.continueIntent == intent {
                    self.cancelLoadOlderContinue()
                }
                consumedPrepended = nil
            }

            if found.isEmpty {
                self.selectedIndex = nil
            } else if let prepended = consumedPrepended {
                // N3: Match strictly by newly prepended item IDs mapped to their final entry ID,
                // including calls merged into an existing leading `.work` group (even with 0 net new rows).
                if let olderMatchIndex = found.firstIndex(where: { match in
                    match.itemIDs.contains { itemID in prepended[itemID] == match.entryID }
                }) {
                    self.selectedIndex = olderMatchIndex
                    onNavigate(found[olderMatchIndex].entryID)
                } else if let liveSelectedEntryID,
                          let preservedIndex = found.firstIndex(where: { $0.entryID == liveSelectedEntryID }) {
                    self.selectedIndex = preservedIndex
                } else {
                    self.selectedIndex = 0
                }
            } else if effectiveMode == .passive || !navigationUnchanged {
                // Passive refreshes (streaming deltas, normal upward pagination, or scans whose
                // auto-navigation was superseded by a newer manual step/turn jump) must never
                // hijack the user's reading anchor.
                if let liveSelectedEntryID,
                   let preservedIndex = found.firstIndex(where: { $0.entryID == liveSelectedEntryID }) {
                    self.selectedIndex = preservedIndex
                } else {
                    self.selectedIndex = 0
                }
            } else {
                // User-initiated query or option change.
                if preserveSelection,
                   let liveSelectedEntryID,
                   let preservedIndex = found.firstIndex(where: { $0.entryID == liveSelectedEntryID }) {
                    self.selectedIndex = preservedIndex
                } else {
                    self.selectedIndex = 0
                    onNavigate(found[0].entryID)
                }
            }

            if let nextEntries = self.queuedPassiveEntries, let nextNavigate = self.queuedPassiveNavigate {
                let nextChange = self.queuedPassiveChange
                self.queuedPassiveEntries = nil
                self.queuedPassiveChange = nil
                self.queuedPassiveNavigate = nil
                self.scheduleSearch(
                    in: nextEntries,
                    debounceNanoseconds: 0,
                    preserveSelection: true,
                    mode: .passive,
                    timelineChange: nextChange,
                    onNavigate: nextNavigate
                )
            }
        }
    }

    func step(forward: Bool, onNavigate: (ChatEntry.ID) -> Void) {
        guard canStepMatches,
              let next = ChatTranscriptSearcher.steppedIndex(
                  current: selectedIndex,
                  count: matches.count,
                  forward: forward
              ) else { return }
        noteManualNavigation()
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
                .disabled(!controller.canStepMatches)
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
                .disabled(!controller.canStepMatches)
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

                    if historyLoading || controller.pendingLoadOlderSearch {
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
                        let canContinue = controller.canLoadOlderAndContinue(
                            hasOlderHistory: hasOlderHistory,
                            historyLoading: historyLoading
                        )
                        Button(action: onLoadOlderAndContinue) {
                            Text(chatExtra("find_load_older_and_continue"))
                                .font(.caption.weight(.medium))
                                .foregroundStyle(canContinue ? KitePalette.link : KitePalette.muted)
                                .lineLimit(1)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(
                                    (canContinue && loadOlderHovering) ? KitePalette.selected : KitePalette.field,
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
                        .disabled(!canContinue)
                        .opacity(canContinue ? 1 : 0.55)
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
